import CryptoKit
import Foundation
import SwiftUI
import UIKit

enum AppTab: Hashable {
    case home
    case store
    case purchased
    case files
    case setup
}

/// Thread-safe cancellation flag shared with background decryption work.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

@MainActor
final class AppModel: ObservableObject {
    // Navigation
    @Published var selectedTab: AppTab = .home
    @Published var showAppleIDSheet = false

    // On-device engine
    @Published var account: StoreAccount = .signedOut
    @Published var staging: StagingInfo?
    @Published var isResolvingStaging = false
    @Published var diagnostics: [String] = []

    // Jobs
    @Published var jobs: [Job] = []
    @Published var activeJobID: String?
    @Published var completedByJobID: [String: LibraryItem] = [:]
    @Published var isProcessingJob = false

    // Import
    @Published var isImporting = false
    @Published var importProgress: Double = 0

    // Library
    @Published var library: [LibraryItem] = []

    // Purchased apps
    @Published var ownedApps: [OwnedApp] = []
    @Published var isLoadingOwnedApps = false
    @Published var ownedAppsError: String?
    @Published var ownedAppsLoaded = false

    // Search
    @Published var searchResults: [StoreApp] = []
    @Published var isSearching = false
    @Published var searchError: String?
    @Published var lastSearchTerm = ""

    // Errors
    @Published var errorBanner: String?

    private let bridge = StoreBridge.shared
    private var searchGeneration = 0
    private var ownedAppsGeneration = 0
    private var didBootstrap = false
    private var cancelFlags: [String: CancelFlag] = [:]
    private var activeTask: Task<Void, Never>?

    init() {
        library = LibraryStore.scan()
        // Restore the non-secret identity from the previous run so the UI
        // shows the account immediately. The real session is verified by
        // refreshAccount() -> auth info against the encrypted file keyring;
        // until then this is display-only state, never a security grant.
        let defaults = UserDefaults.standard
        if let email = defaults.string(forKey: "heydecrypt.account.email"), !email.isEmpty {
            account = StoreAccount(
                signedIn: true,
                email: email,
                name: defaults.string(forKey: "heydecrypt.account.name")?.nonEmpty
            )
        }
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        refreshLibrary()
        await resolveStaging()
        await refreshAccount()
    }

    func refresh() async {
        refreshLibrary()
        guard !isProcessingJob else { return }
        await refreshAccount()
    }

    func resolveStaging() async {
        guard !isResolvingStaging else { return }
        isResolvingStaging = true
        appendDiagnostic("Resolving FairPlay staging path…")
        let info = await Task.detached(priority: .userInitiated) { StagingResolver.resolve() }.value
        staging = info
        isResolvingStaging = false
        for line in info.logs { appendDiagnostic(line) }
        appendDiagnostic("Staging result: \(info.mode.title) — \(info.available ? info.path : info.detail)")
        if let root = info.rootURL {
            await Task.detached(priority: .utility) { StandaloneDecryptor.cleanupStale(under: root) }.value
        }
    }

    var stagingAvailable: Bool { staging?.available == true }

    // MARK: - Apple ID

    func refreshAccount() async {
        do {
            let refreshed = try await bridge.accountInfo()
            if account.signedIn && (!refreshed.signedIn || account.email != refreshed.email) {
                clearOwnedApps()
            }
            account = refreshed
            // Persist *only* the non-secret identity so the UI can restore the
            // account name/email immediately on cold start, before the engine
            // answers. The actual session (token + cookies) stays in the
            // encrypted file keyring in $HOME/.ipatool — never in UserDefaults.
            if refreshed.signedIn {
                let defaults = UserDefaults.standard
                defaults.set(refreshed.email ?? "", forKey: "heydecrypt.account.email")
                defaults.set(refreshed.name ?? "", forKey: "heydecrypt.account.name")
            } else {
                UserDefaults.standard.removeObject(forKey: "heydecrypt.account.email")
                UserDefaults.standard.removeObject(forKey: "heydecrypt.account.name")
            }
        } catch {
            appendDiagnostic("Account check failed: \(error.heyDisplayMessage)")
            if let api = error as? APIErrorEnvelope, let raw = api.raw {
                appendDiagnostic("Engine detail: \(raw)")
            }
            // Do NOT sign the user out on a transient engine failure: the
            // session file may simply not have answered yet (cold RAM, first
            // run download...). Keep the last known account and let the next
            // refresh converge; reset only on an explicit "not_signed_in".
            if let api = error as? APIErrorEnvelope, api.code == "not_signed_in" {
                account = .signedOut
                clearOwnedApps()
                UserDefaults.standard.removeObject(forKey: "heydecrypt.account.email")
                UserDefaults.standard.removeObject(forKey: "heydecrypt.account.name")
            }
        }
    }

    func login(email: String, password: String, code: String?) async throws -> AuthResult {
        do {
            let result = try await bridge.login(email: email, password: password, code: code)
            if result.isAuthenticated, let account = result.account {
                clearOwnedApps()
                self.account = account
                // Persist the non-secret identity alongside the engine session
                // so a cold start restores the account immediately.
                UserDefaults.standard.set(account.email ?? "", forKey: "heydecrypt.account.email")
                UserDefaults.standard.set(account.name ?? "", forKey: "heydecrypt.account.name")
                appendDiagnostic("Signed in as \(account.email ?? "Apple ID")")
            } else if result.requiresTwoFactor {
                appendDiagnostic("Apple ID sign-in requires a 2FA code")
            }
            return result
        } catch {
            appendDiagnostic("Apple ID sign-in failed: \(error.heyDisplayMessage)")
            if let api = error as? APIErrorEnvelope, let raw = api.raw {
                appendDiagnostic("Engine detail: \(raw)")
            }
            throw error
        }
    }

    func logoutAppleID() async {
        do {
            try await bridge.logout()
            account = .signedOut
            UserDefaults.standard.removeObject(forKey: "heydecrypt.account.email")
            UserDefaults.standard.removeObject(forKey: "heydecrypt.account.name")
            clearOwnedApps()
            clearSearch()
            appendDiagnostic("Signed out of the local App Store engine")
        } catch {
            errorBanner = error.heyDisplayMessage
        }
    }

    // MARK: - Purchased apps

    var freeOwnedApps: [OwnedApp] {
        ownedApps.filter { $0.isFree }
    }

    var paidOwnedApps: [OwnedApp] {
        ownedApps.filter { $0.isPaid }
    }

    var unknownPriceOwnedApps: [OwnedApp] {
        ownedApps.filter { !$0.isPriceKnown }
    }

    func clearOwnedApps() {
        ownedApps = []
        ownedAppsError = nil
        ownedAppsLoaded = false
        isLoadingOwnedApps = false
        ownedAppsGeneration += 1
    }

    /// Loads the signed-in account's App Store purchases, then enriches them
    /// with current prices so the UI can split free and paid apps.
    func loadOwnedApps(force: Bool = false) async {
        guard account.signedIn else {
            clearOwnedApps()
            return
        }
        if isLoadingOwnedApps { return }
        if ownedAppsLoaded && !force { return }

        ownedAppsGeneration += 1
        let generation = ownedAppsGeneration
        isLoadingOwnedApps = true
        ownedAppsError = nil
        defer {
            if generation == ownedAppsGeneration {
                isLoadingOwnedApps = false
            }
        }

        do {
            let apps = try await bridge.ownedApps()
            guard generation == ownedAppsGeneration else { return }

            // First try Apple's actual purchase history amounts (what was really
            // paid). If Apple's response does not expose an amount for an app,
            // fall back to the current App Store listing price for that app.
            var payments: [Int64: PurchasePayment] = [:]
            do {
                let history = try await bridge.commercePayments()
                for payment in history.apps {
                    payments[payment.id] = payment
                }
                appendDiagnostic("Purchase history prices: \(payments.count) app(s) from \(history.invoices ?? 0) invoice(s)")
            } catch {
                appendDiagnostic("Purchase history price lookup unavailable: \(error.heyDisplayMessage)")
            }
            guard generation == ownedAppsGeneration else { return }

            let region = Locale.current.region?.identifier.lowercased() ?? "us"
            let needListingPrice = apps.map(\.id).filter { payments[$0] == nil }
            var prices = await PriceLookup.lookup(ids: needListingPrice, country: region)
            let missing = needListingPrice.filter { prices[$0] == nil }
            if !missing.isEmpty, region != "us" {
                let fallback = await PriceLookup.lookup(ids: missing, country: "us")
                prices.merge(fallback) { current, _ in current }
            }
            guard generation == ownedAppsGeneration else { return }

            ownedApps = apps.map { app in
                if let payment = payments[app.id] {
                    return OwnedApp(
                        id: app.id,
                        bundleID: app.bundleID,
                        name: app.name,
                        version: app.version,
                        price: payment.price,
                        currency: payment.currency,
                        source: .purchaseHistory
                    )
                }
                let lookup = prices[app.id]
                let fallbackPaidPrice = (app.price ?? 0) > 0 ? app.price : nil
                let resolvedPrice = lookup?.amount ?? fallbackPaidPrice
                return OwnedApp(
                    id: app.id,
                    bundleID: app.bundleID,
                    name: app.name,
                    version: app.version,
                    price: resolvedPrice,
                    currency: lookup?.currency,
                    source: resolvedPrice == nil ? .unavailable : .storeListing
                )
            }
            ownedAppsLoaded = true
            let actualCount = ownedApps.filter { $0.source == .purchaseHistory }.count
            appendDiagnostic("Loaded \(ownedApps.count) purchased app(s): \(freeOwnedApps.count) free, \(paidOwnedApps.count) paid, \(unknownPriceOwnedApps.count) unknown price; \(actualCount) from actual purchase history")
        } catch {
            guard generation == ownedAppsGeneration else { return }
            ownedAppsError = error.heyDisplayMessage
            appendDiagnostic("Purchased apps load failed: \(error.heyDisplayMessage)")
            if let api = error as? APIErrorEnvelope, let raw = api.raw {
                appendDiagnostic("Engine detail: \(raw)")
            }
        }
    }

    // MARK: - Search

    func search(_ rawQuery: String) async {
        searchGeneration += 1
        let generation = searchGeneration
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searchResults = []
            searchError = nil
            isSearching = false
            lastSearchTerm = ""
            return
        }
        guard account.signedIn else {
            searchResults = []
            searchError = nil
            isSearching = false
            return
        }
        isSearching = true
        searchError = nil
        do {
            let apps = try await bridge.search(term: query)
            guard generation == searchGeneration else { return }
            searchResults = apps
            lastSearchTerm = query
            isSearching = false
        } catch {
            guard generation == searchGeneration else { return }
            searchResults = []
            lastSearchTerm = query
            searchError = error.heyDisplayMessage
            isSearching = false
            if let api = error as? APIErrorEnvelope, let raw = api.raw { appendDiagnostic("Search: \(raw)") }
        }
    }

    func clearSearch() {
        searchGeneration += 1
        searchResults = []
        searchError = nil
        isSearching = false
        lastSearchTerm = ""
    }

    // MARK: - Jobs

    var activeJob: Job? {
        guard let id = activeJobID else { return nil }
        return jobs.first(where: { $0.id == id })
    }

    var completedItemForActiveJob: LibraryItem? {
        guard let id = activeJobID else { return nil }
        return completedByJobID[id]
    }

    func canStartDecryptForCurrentState() -> Bool {
        account.signedIn && stagingAvailable && !isProcessingJob
    }

    func beginAppStoreJob(_ app: StoreApp) async {
        guard !isProcessingJob else {
            errorBanner = "Wait for the current job to finish."
            return
        }
        guard account.signedIn else {
            errorBanner = "Sign in with your Apple ID first."
            showAppleIDSheet = true
            return
        }
        guard let root = staging?.rootURL, staging?.available == true else {
            errorBanner = "No FairPlay staging path is available. Open Setup and check the diagnostics."
            selectedTab = .setup
            return
        }
        errorBanner = nil
        let title = app.version.map { $0.isEmpty ? app.name : "\(app.name) \($0)" } ?? app.name
        let job = Job.queued(type: "appstore", title: title, bundleID: app.bundleID, appID: app.id)
        let flag = CancelFlag()
        cancelFlags[job.id] = flag
        completedByJobID.removeValue(forKey: job.id)
        upsert(job)
        activeJobID = job.id
        isProcessingJob = true
        appendDiagnostic("Job \(job.id) started: \(title) [\(app.bundleID)]")
        activeTask = Task { [weak self] in
            await self?.runAppStoreJob(jobID: job.id, app: app, title: title, stagingRoot: root, flag: flag)
        }
    }

    private func runAppStoreJob(jobID: String, app: StoreApp, title: String, stagingRoot: URL, flag: CancelFlag) async {
        let manager = FileManager.default
        let work = stagingRoot.appendingPathComponent("HeyDecrypt-dl-\(jobID)", isDirectory: true)
        defer {
            try? manager.removeItem(at: work)
            finishJobBookkeeping(jobID)
        }
        do {
            try manager.createDirectory(at: work, withIntermediateDirectories: true)
            update(jobID) { job in
                job.status = "running"
                job.stage = "downloading"
                job.progress = 0.05
                job.message = "Starting the local App Store engine…"
            }
            let output = work.appendingPathComponent("encrypted.ipa")
            let downloaded = try await bridge.download(appID: app.id, bundleID: app.bundleID, outputURL: output)
            if flag.isCancelled { throw CancellationError() }
            appendDiagnostic("Downloaded encrypted IPA (\(fileSize(downloaded).byteCountText))")
            update(jobID) { job in
                job.stage = "decrypting"
                job.progress = 0.35
                job.message = "Unpacking and starting FairPlay…"
            }
            let outcome = try await decryptInBackground(
                ipaURL: downloaded,
                stagingRoot: stagingRoot,
                title: title,
                jobID: jobID,
                flag: flag
            )
            guard !flag.isCancelled else { throw CancellationError() }
            try finishJob(jobID: jobID, outcome: outcome, title: title)
        } catch {
            failJob(jobID: jobID, error: error, cancelled: flag.isCancelled)
        }
    }

    func importIPA(from url: URL) async {
        guard !isProcessingJob else {
            errorBanner = "Wait for the current job to finish."
            return
        }
        guard let root = staging?.rootURL, staging?.available == true else {
            errorBanner = "No FairPlay staging path is available. Open Setup and check the diagnostics."
            selectedTab = .setup
            return
        }
        guard url.pathExtension.lowercased() == "ipa" else {
            errorBanner = "Pick a file ending in .ipa."
            return
        }
        errorBanner = nil
        let title = url.deletingPathExtension().lastPathComponent
        let job = Job.queued(type: "import", title: title.isEmpty ? "App" : title, bundleID: nil, appID: nil)
        let flag = CancelFlag()
        cancelFlags[job.id] = flag
        completedByJobID.removeValue(forKey: job.id)
        upsert(job)
        activeJobID = job.id
        isProcessingJob = true
        isImporting = true
        importProgress = 0
        appendDiagnostic("Import job \(job.id) started: \(title).ipa")

        let scoped = url.startAccessingSecurityScopedResource()
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.runImportJob(jobID: job.id, sourceURL: url, title: title, stagingRoot: root, flag: flag)
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    private func runImportJob(jobID: String, sourceURL: URL, title: String, stagingRoot: URL, flag: CancelFlag) async {
        let manager = FileManager.default
        let work = stagingRoot.appendingPathComponent("HeyDecrypt-dl-\(jobID)", isDirectory: true)
        defer {
            try? manager.removeItem(at: work)
            finishJobBookkeeping(jobID)
        }
        do {
            try manager.createDirectory(at: work, withIntermediateDirectories: true)
            update(jobID) { job in
                job.status = "running"
                job.stage = "decrypting"
                job.progress = 0.12
                job.message = "Copying IPA into staging…"
            }
            let copied = work.appendingPathComponent("input.ipa")
            let source = sourceURL
            let destination = copied
            try await Task.detached(priority: .userInitiated) {
                if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
                try manager.copyItem(at: source, to: destination)
            }.value
            isImporting = false
            importProgress = 1
            if flag.isCancelled { throw CancellationError() }
            update(jobID) { job in
                job.progress = 0.35
                job.message = "Unpacking and starting FairPlay…"
            }
            let outcome = try await decryptInBackground(
                ipaURL: copied,
                stagingRoot: stagingRoot,
                title: title,
                jobID: jobID,
                flag: flag
            )
            guard !flag.isCancelled else { throw CancellationError() }
            try finishJob(jobID: jobID, outcome: outcome, title: title)
        } catch {
            isImporting = false
            importProgress = 0
            failJob(jobID: jobID, error: error, cancelled: flag.isCancelled)
        }
    }

    private func decryptInBackground(
        ipaURL: URL,
        stagingRoot: URL,
        title: String,
        jobID: String,
        flag: CancelFlag
    ) async throws -> DecryptOutcome {
        let outputDirectory = LibraryStore.decryptedDirectory
        let input = ipaURL
        let staging = stagingRoot
        let baseName = title
        return try await Task.detached(priority: .userInitiated) { [weak self] in
            try StandaloneDecryptor.decrypt(
                ipaURL: input,
                stagingRoot: staging,
                outputDirectory: outputDirectory,
                outputBaseName: baseName,
                report: { progress in
                    Task { @MainActor [weak self] in
                        self?.applyDecryptProgress(jobID: jobID, progress: progress)
                    }
                },
                log: { line in
                    Task { @MainActor [weak self] in
                        self?.appendDiagnostic("[\(line.kind.rawValue)] \(line.text)")
                    }
                },
                isCancelled: { flag.isCancelled }
            )
        }.value
    }

    private func applyDecryptProgress(jobID: String, progress: DecryptProgress) {
        let repacking = progress.phase == "Repacking IPA" || progress.phase == "Done"
        update(jobID) { job in
            guard job.status == "running" else { return }
            job.stage = repacking ? "saving" : "decrypting"
            job.progress = min(0.95, max(job.progress, 0.35 + 0.6 * progress.fraction))
            job.message = "\(progress.phase): \(progress.detail)"
        }
    }

    private func finishJob(jobID: String, outcome: DecryptOutcome, title: String) throws {
        let manager = FileManager.default
        let size = fileSize(outcome.outputURL)
        let sha = try fileSHA256(outcome.outputURL)
        let modified = (try? outcome.outputURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let item = LibraryItem(url: outcome.outputURL, filename: outcome.outputURL.lastPathComponent, bytes: size, modified: modified)
        completedByJobID[jobID] = item
        refreshLibrary()
        update(jobID) { job in
            job.status = "done"
            job.stage = "done"
            job.progress = 1
            job.error = nil
            job.message = "Decrypted IPA saved to Files."
            job.result = JobResult(filename: item.filename, bytes: size, sha256: sha, downloadPath: "")
        }
        appendDiagnostic("Job \(jobID) finished: \(item.filename) (\(size.byteCountText)), decrypted \(outcome.decrypted) of \(outcome.machOCount) encrypted Mach-O file(s) in \(String(format: "%.1f", outcome.elapsed))s")
        if outcome.decrypted == 0 {
            appendDiagnostic("Note: the imported IPA was already decrypted; a stripped clean copy was saved.")
        }
    }

    private func finishJobBookkeeping(_ jobID: String) {
        cancelFlags.removeValue(forKey: jobID)
        isProcessingJob = false
        activeTask = nil
    }

    private func failJob(jobID: String, error: Error, cancelled: Bool) {
        if cancelled || error is CancellationError {
            update(jobID) { job in
                job.status = "canceled"
                job.stage = "canceled"
                job.message = "Job canceled. Nothing was saved."
                job.error = nil
            }
            appendDiagnostic("Job \(jobID) canceled")
            return
        }
        let api: APIError
        if let envelope = error as? APIErrorEnvelope {
            api = APIError(code: envelope.code, message: envelope.message, hint: envelope.hint)
            if let raw = envelope.raw { appendDiagnostic("Engine error: \(raw)") }
        } else {
            api = APIError(code: "local_error", message: error.heyDisplayMessage, hint: "Check Setup → Diagnostics.")
        }
        update(jobID) { job in
            job.status = "failed"
            job.stage = "failed"
            job.error = api
            job.message = api.message
        }
        appendDiagnostic("Job \(jobID) failed [\(api.code)]: \(api.message)")
    }

    /// Removes the embedded engine's local session/cookies. Useful if a failed
    /// sign-in left the file-backed keyring or cookies in a bad state.
    func resetStoreEngineState() {
        let manager = FileManager.default
        let engineHome = StoreBridge.engineHomeURL
        try? manager.removeItem(at: engineHome.appendingPathComponent(".ipatool", isDirectory: true))
        try? manager.createDirectory(
            at: engineHome.appendingPathComponent(".ipatool", isDirectory: true),
            withIntermediateDirectories: true
        )
        account = .signedOut
        UserDefaults.standard.removeObject(forKey: "heydecrypt.account.email")
        UserDefaults.standard.removeObject(forKey: "heydecrypt.account.name")
        clearOwnedApps()
        clearSearch()
        appendDiagnostic("Cleared local App Store engine state at \(engineHome.path)/.ipatool. Sign in again.")
    }

    func cancelActiveJob() {
        guard let id = activeJobID else { return }
        cancelFlags[id]?.cancel()
        update(id) { job in
            if job.isActive {
                job.message = "Canceling… (the current store request must return first)"
            }
        }
    }

    func dismissActiveJob() {
        guard let job = activeJob, job.isTerminal else { return }
        activeJobID = nil
    }

    private func update(_ jobID: String, _ mutate: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        mutate(&jobs[index])
        jobs[index].updatedAt = ISO8601DateFormatter().string(from: Date())
    }

    private func upsert(_ job: Job) {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index] = job
        } else {
            jobs.insert(job, at: 0)
        }
        if jobs.count > 30 { jobs = Array(jobs.prefix(30)) }
    }

    // MARK: - Library

    func refreshLibrary() {
        library = LibraryStore.scan()
    }

    func deleteLibraryItem(_ item: LibraryItem) {
        do {
            try LibraryStore.delete(item)
            refreshLibrary()
        } catch {
            errorBanner = "Couldn't delete \(item.filename): \(error.localizedDescription)"
        }
    }

    func requestExport(_ item: LibraryItem) {
        DocumentExporterPresenter.present(url: item.url)
    }

    // MARK: - Diagnostics

    func appendDiagnostic(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let clean = line.replacingOccurrences(of: "\n", with: " ")
        diagnostics.append("[\(formatter.string(from: Date()))] \(clean)")
        if diagnostics.count > 500 {
            diagnostics.removeFirst(diagnostics.count - 500)
        }
    }

    func clearDiagnostics() {
        diagnostics = []
    }

    var diagnosticsText: String {
        diagnostics.joined(separator: "\n")
    }

    // MARK: - File helpers

    private func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func fileSHA256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
