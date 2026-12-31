import Foundation
import CEngine

/// In-process wrapper around the embedded ipatool engine (Go c-archive + Unicorn
/// x86 interpreter). Runs locally in the app sandbox; no helper or server.
final class StoreBridge: @unchecked Sendable {
    static let shared = StoreBridge()

    private let queue = DispatchQueue(label: "com.heydecrypt.store-engine", qos: .userInitiated)
    private let keychainPassphrase = "heydecrypt-local-ipatool-v1"
    private let outputCapacity = 8 << 20

    /// A writable home for the Go engine. On recent iOS the app data container
    /// root rejects newly-created top-level entries such as `.ipatool` with
    /// EPERM, so the engine gets its own directory under Library/Application
    /// Support (Library is writable and not exposed in the Files app).
    static let engineHomeURL: URL = {
        let manager = FileManager.default
        // 1. Preferred: a real App Group container. A signed App Group survives
        // re-signing/reinstalls (its container is shared by Apple), so the
        // login session survives sideload updates. containerURL() returns nil
        // unless the entitlements actually grant the group.
        let preferredGroups = preferredAppGroupIdentifiers()
        for group in preferredGroups {
            if let url = manager.containerURL(forSecurityApplicationGroupIdentifier: group) {
                let home = url.appendingPathComponent("HeyDecryptEngine", isDirectory: true)
                try? manager.createDirectory(at: home, withIntermediateDirectories: true)
                // Only adopt a group container that is actually writable.
                if isWritableDirectory(home) {
                    return home
                }
            }
        }
        // 2. Fallback: Library/Application Support inside this app's own
        // container. This survives relaunching (killed app, cold start) but
        // NOT a reinstall/re-sign with a new container — use (1) for that.
        let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let home = base.appendingPathComponent("HeyDecryptEngine", isDirectory: true)
        try? manager.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }()

    /// Migration flag that remembers "this home was the best available when it
    /// was created" — set so we only auto-migrate a fallback home into a newly
    /// granted App Group container, never the reverse.
    private static let homeMigratedKey = "heydecrypt.engineHome.migratedToAppGroup.v1"

    private static func preferredAppGroupIdentifiers() -> [String] {
        var result: [String] = []
        if let configured = Bundle.main.object(forInfoDictionaryKey: "HEYDecryptAppGroup") as? String,
           !configured.isEmpty {
            result.append(configured)
        }
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let plistData = embeddedPlist(in: data),
           let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
           let entitlements = plist["Entitlements"] as? [String: Any],
           let groups = entitlements["com.apple.security.application-groups"] as? [String] {
            result.append(contentsOf: groups)
        }
        result.append("group.com.dan1165.heydecrypt")
        var seen = Set<String>()
        return result.filter { seen.insert($0).inserted }
    }

    private static func embeddedPlist(in data: Data) -> Data? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.endIndex) else {
            return nil
        }
        return data.subdata(in: start.lowerBound..<end.upperBound)
    }

    private static func isWritableDirectory(_ directory: URL) -> Bool {
        let probe = directory.appendingPathComponent(".heyd-engine-probe-\(UUID().uuidString)")
        do {
            try Data("ok".utf8).write(to: probe, options: .atomic)
            try? FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }

    /// One-time, best-effort move of the `.ipatool` session from the fallback
    /// (own-container) home into a granted App Group container, so a user who
    /// later re-signs with an App Group does not lose the login they already
    /// made. Copies first, verifies by byte count, then removes the source.
    /// Called from init() before any engine command runs.
    static func migrateSessionIfNeeded() {
        let manager = FileManager.default
        let target = engineHomeURL
        guard isAppGroupHome(target) else { return }
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: homeMigratedKey) { return }
        let targetState = target.appendingPathComponent(".ipatool", isDirectory: true)
        if manager.fileExists(atPath: targetState.path) { return }

        // Recompute the fallback (own-container) home exactly as engineHomeURL
        // did, and look for a session there.
        let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let fallbackHome = base.appendingPathComponent("HeyDecryptEngine", isDirectory: true)
        guard fallbackHome.path != target.path else { return }
        let sourceState = fallbackHome.appendingPathComponent(".ipatool", isDirectory: true)
        guard manager.fileExists(atPath: sourceState.path) else { return }

        do {
            try manager.createDirectory(at: targetState, withIntermediateDirectories: true)
            let items = try manager.contentsOfDirectory(atPath: sourceState.path)
            for item in items {
                let from = sourceState.appendingPathComponent(item)
                let to = targetState.appendingPathComponent(item)
                if manager.fileExists(atPath: to.path) { continue }
                try manager.copyItem(at: from, to: to)
                guard let copied = try? manager.attributesOfItem(atPath: to.path),
                      let original = try? manager.attributesOfItem(atPath: from.path),
                      (copied[.size] as? NSNumber)?.int64Value == (original[.size] as? NSNumber)?.int64Value
                else {
                    try? manager.removeItem(at: to)
                    throw NSError(domain: "HeyDecrypt.SessionMigration", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Session copy verification failed for \(item)"])
                }
            }
            for item in items {
                try? manager.removeItem(at: sourceState.appendingPathComponent(item))
            }
            defaults.set(true, forKey: homeMigratedKey)
        } catch {
            // Best effort only — the fallback session remains untouched and the
            // next launch can retry. The Go engine surfaces the real error.
        }
    }

    private static func isAppGroupHome(_ home: URL) -> Bool {
        let path = home.path
        return path.contains("/Containers/Shared/AppGroup/")
    }

    private init() {
        Self.migrateSessionIfNeeded()
        let home = Self.engineHomeURL
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("HOME", home.path, 1)
        unsetenv("XDG_STATE_HOME")
        unsetenv("XDG_DATA_HOME")
        let stateDir = home.appendingPathComponent(".ipatool", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        } catch {
            // The Go engine will report a precise state-directory error if this
            // still fails (for example due to a full data volume).
        }
    }

    struct RawResult {
        let code: Int32
        let output: String
    }

    private struct EngineLog: Decodable {
        let level: String?
        let message: String?
        let error: String?
        let success: Bool?
        let email: String?
        let name: String?
        let output: String?
        let apps: [StoreApp]?
        let count: Int?
        let totalCount: Int?
        let page: Int?
    }

    // MARK: - Raw bridge

    private func runSync(_ extraArgs: [String]) -> RawResult {
        let args = ["--non-interactive", "--format", "json", "--keychain-passphrase=\(keychainPassphrase)"] + extraArgs
        // Send the app container home explicitly: the Go bridge calls os.Setenv
        // before initialising, so HOME is correct even if launchd's environment
        // was missing it or the RFC3339 path differs from Foundation's.
        let payload: [String: Any] = ["home": Self.engineHomeURL.path, "args": args]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: jsonData, encoding: .utf8) else {
            return RawResult(code: 2, output: "")
        }
        var buffer = [CChar](repeating: 0, count: outputCapacity)
        let code = json.withCString { pointer in
            HeyDecryptRun(UnsafeMutablePointer(mutating: pointer), &buffer, Int32(buffer.count))
        }
        return RawResult(code: code, output: String(cString: buffer))
    }

    func run(_ extraArgs: [String]) async -> RawResult {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.runSync(extraArgs))
            }
        }
    }

    private func parseLogs(_ output: String) -> [EngineLog] {
        let decoder = JSONDecoder()
        var logs: [EngineLog] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.hasPrefix("{"), let data = text.data(using: .utf8) else { continue }
            if let entry = try? decoder.decode(EngineLog.self, from: data) {
                logs.append(entry)
            }
        }
        return logs
    }

    private func accountFrom(_ logs: [EngineLog]) -> StoreAccount? {
        for entry in logs.reversed() {
            if entry.success == true, let email = entry.email, !email.isEmpty {
                return StoreAccount(signedIn: true, email: email, name: entry.name)
            }
        }
        return nil
    }

    /// Non-secret, single-line summary of everything the engine logged.
    /// Kept for diagnostics: it carries HOME / stateDirectory /
    /// keychainPassphraseSet (booleans only, never the value) so a
    /// persistence bug can be diagnosed from a screenshot.
    private static func diagnosticSummary(of logs: [EngineLog]) -> String {
        var parts: [String] = []
        for entry in logs {
            let msg = entry.message ?? entry.error ?? ""
            if !msg.isEmpty { parts.append(msg) }
        }
        return parts.joined(separator: " | ")
    }

    private func summarize(_ logs: [EngineLog], output: String, code: Int32) -> String {
        var parts: [String] = []
        for entry in logs {
            if let error = entry.error, !error.isEmpty {
                parts.append(error)
            } else if entry.level == "error", let message = entry.message, !message.isEmpty {
                parts.append(message)
            }
        }
        if parts.isEmpty {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(String(trimmed.prefix(800))) }
        }
        if parts.isEmpty { parts.append("engine exited with code \(code)") }
        return parts.joined(separator: " | ")
    }

    private func classify(_ message: String, raw: String?) -> APIErrorEnvelope {
        let lower = message.lowercased()
        let code: String
        let userMessage: String
        let hint: String?
        switch true {
        case lower.contains("2fa code is required"):
            code = "two_factor_required"
            userMessage = "Apple ID two-factor authentication is required."
            hint = "Enter the 6-digit code sent to your devices."
        case lower.contains("auth code"), lower.contains("2fa"), lower.contains("verification code"):
            code = "invalid_two_factor_code"
            userMessage = "That verification code was not accepted."
            hint = "Request a new code and try again."
        case lower.contains("could not be found in the key"), lower.contains("failed to get account"),
             lower.contains("failed to get item"), lower.contains("not signed in"),
             lower.contains("password token expired"), lower.contains("sign in required"):
            code = "not_signed_in"
            userMessage = "Sign in with your Apple ID first."
            hint = "Sign in from Home or App Store."
        case lower.contains("license is required"), lower.contains("license required"):
            code = "license_required"
            userMessage = "This Apple ID does not own this app."
            hint = "Get the app in the App Store with the same Apple ID, then try again."
        case lower.contains("app not found"):
            code = "app_not_found"
            userMessage = "The App Store did not return that app."
            hint = "Check the bundle identifier or search for the app again."
        case lower.contains("invalid credentials"), lower.contains("incorrect"), lower.contains("wrong password"),
             lower.contains("bad login"), lower.contains("authentication failed"), lower.contains("could not sign in"),
             lower.contains("password was"), lower.contains("password is"), lower.contains("account or password"):
            code = "invalid_credentials"
            userMessage = "Apple ID or password was not accepted."
            hint = "Check your Apple ID and password, then try again."
        default:
            code = "store_engine_failed"
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let short = detail.count > 320 ? String(detail.prefix(320)) + "…" : detail
            if short.isEmpty {
                userMessage = "The store request failed."
            } else {
                userMessage = "Store error: \(short)"
            }
            hint = "Check your connection, then try again. Details are in Setup → Diagnostics."
        }
        return APIErrorEnvelope(code: code, message: userMessage, hint: hint, raw: raw)
    }

    private func failure(logs: [EngineLog], result: RawResult) -> APIErrorEnvelope {
        let summary = summarize(logs, output: result.output, code: result.code)
        let diag = Self.diagnosticSummary(of: logs)
        let raw = diag.isEmpty ? summary : "\(summary) || engine: \(String(diag.prefix(1200)))"
        return classify(summary, raw: raw)
    }

    // MARK: - High-level store operations

    func accountInfo() async throws -> StoreAccount {
        let result = await run(["auth", "info"])
        let logs = parseLogs(result.output)
        if result.code == 0, let account = accountFrom(logs) {
            return account
        }
        let error = failure(logs: logs, result: result)
        if error.code == "not_signed_in" {
            return .signedOut
        }
        throw error
    }

    func login(email: String, password: String, code: String?) async throws -> AuthResult {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else {
            throw APIErrorEnvelope(code: "missing_email", message: "Enter your Apple ID.", hint: nil)
        }
        guard !password.isEmpty else {
            throw APIErrorEnvelope(code: "missing_password", message: "Enter your Apple ID password.", hint: nil)
        }
        var args = ["auth", "login", "--email=\(trimmedEmail)", "--password=\(password)"]
        if let code, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append("--auth-code=\(code.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let result = await run(args)
        let logs = parseLogs(result.output)
        if let account = accountFrom(logs) {
            return AuthResult(state: "authenticated", account: account, message: nil)
        }
        if logs.contains(where: { ($0.message ?? "").lowercased().contains("2fa code is required") }) {
            return AuthResult(state: "twofa_required", account: nil, message: "Enter the 6-digit code sent to your devices.")
        }
        throw failure(logs: logs, result: result)
    }

    func logout() async throws {
        let result = await run(["auth", "revoke"])
        if result.code == 0 { return }
        let logs = parseLogs(result.output)
        let error = failure(logs: logs, result: result)
        if error.code == "not_signed_in" { return }
        throw error
    }

    func search(term: String, limit: Int = 20) async throws -> [StoreApp] {
        let query = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let result = await run(["search", "--limit=\(limit)", "--platform=iphone", "--", query])
        let logs = parseLogs(result.output)
        if result.code != 0 {
            throw failure(logs: logs, result: result)
        }
        for entry in logs.reversed() {
            if let apps = entry.apps {
                return apps
            }
        }
        return []
    }

    /// Fetches every iPhone/iPad app in the signed-in account's App Store
    /// purchase history. ipatool refetches the whole history for every page, so
    /// we ask for one large page (the engine patch raises the limit to 5000)
    /// instead of walking 100-app pages and multiplying the work.
    func ownedApps() async throws -> [StoreApp] {
        let result = await run([
            "list-purchases",
            "--platform=iphone",
            "--page=1",
            "--max-results=5000"
        ])
        let logs = parseLogs(result.output)
        if result.code != 0 {
            throw failure(logs: logs, result: result)
        }
        for entry in logs.reversed() {
            if let apps = entry.apps {
                return apps
            }
        }
        return []
    }

    /// Reads Apple's Commerce purchase history and extracts what was actually
    /// paid for each app, when Apple exposes the amount in an invoice/item.
    func commercePayments() async throws -> CommerceHistoryResult {
        let result = await run(["__commerce_history"])
        let logs = parseLogs(result.output)
        if result.code != 0 {
            throw failure(logs: logs, result: result)
        }
        let candidates = result.output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("{") && $0.hasSuffix("}") }
        guard let line = candidates.last, let data = line.data(using: .utf8) else {
            throw APIErrorEnvelope(
                code: "purchase_history_unavailable",
                message: "Purchase history returned no usable data.",
                hint: "Falling back to App Store listing prices."
            )
        }
        let decoded: CommerceHistoryResult
        do {
            decoded = try JSONDecoder().decode(CommerceHistoryResult.self, from: data)
        } catch {
            throw APIErrorEnvelope(
                code: "purchase_history_unavailable",
                message: "Could not read Apple's purchase history response.",
                hint: "Falling back to App Store listing prices.",
                raw: line
            )
        }
        if let error = decoded.error, !error.isEmpty {
            throw APIErrorEnvelope(code: "purchase_history_unavailable", message: error, hint: nil, raw: line)
        }
        return decoded
    }

    @discardableResult
    func download(appID: Int64?, bundleID: String?, outputURL: URL) async throws -> URL {
        var args = ["download", "--platform=iphone", "--purchase", "--output=\(outputURL.path)"]
        if let bundleID, !bundleID.isEmpty {
            args.append("--bundle-identifier=\(bundleID)")
        }
        if let appID, appID != 0 {
            args.append("--app-id=\(appID)")
        }
        let result = await run(args)
        let logs = parseLogs(result.output)
        if result.code != 0 {
            throw failure(logs: logs, result: result)
        }
        var produced = outputURL
        if let reported = logs.reversed().compactMap(\.output).first(where: { !$0.isEmpty }) {
            produced = URL(fileURLWithPath: reported)
        }
        guard FileManager.default.fileExists(atPath: produced.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: produced.path),
              let size = attrs[.size] as? NSNumber, size.int64Value > 0 else {
            throw APIErrorEnvelope(
                code: "download_failed",
                message: "No IPA was produced.",
                hint: "Try again, or check Setup → Diagnostics."
            )
        }
        return produced
    }
}
