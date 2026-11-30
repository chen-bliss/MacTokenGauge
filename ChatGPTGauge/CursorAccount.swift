import CommonCrypto
import Foundation
import LocalAuthentication
import Security

enum CursorAccountLoader {
    static func load(allowKeychainPrompt: Bool = false) async -> ProviderAccount {
        switch await CursorAuthReader.load(allowKeychainPrompt: allowKeychainPrompt) {
        case .missing:
            return account(status: L10n.s(.cursorNoLogin))
        case .encryptedUnreadable:
            return account(status: L10n.s(.cursorKeychain))
        case .session(let session):
            var result = await loadAuthenticated(session: session)
            result.accountIdentity = AccountIdentity.fingerprint(session.userID ?? session.email ?? session.accessToken)
            return result
        }
    }

    private static func loadAuthenticated(session: CursorAuthReader.Session) async -> ProviderAccount {
        do {
            let parsed = try await CursorUsageClient.fetch(session: session)
            return ProviderAccount(
                id: "cursor",
                name: "Cursor",
                menuTitle: "Cursor",
                plan: UsageFormatting.planName(session.membership, fallback: "Cursor"),
                accountLabel: session.email,
                windows: parsed.windows,
                status: parsed.windows.isEmpty ? L10n.s(.cursorEmpty) : L10n.s(.official),
                capturedAt: Date(),
                creditsBalance: nil,
                note: parsed.note,
                state: parsed.windows.isEmpty ? .failed : .current,
                attemptedAt: Date(),
                accountIdentity: AccountIdentity.fingerprint(session.userID ?? session.email ?? session.accessToken)
            )
        } catch UsageClientError.rateLimited(let date) {
            var result = account(status: L10n.f(.cursorHTTP, 429), email: session.email)
            result.retryAfter = date
            return result
        } catch UsageClientError.unrecognized {
            return account(status: L10n.s(.formatChanged), email: session.email)
        } catch UsageClientError.unauthorized {
            return account(status: L10n.s(.cursorUnauthorized), email: session.email)
        } catch UsageClientError.transport(let error) {
            return account(status: transport(error), email: session.email)
        } catch UsageClientError.http(let code) {
            return account(status: L10n.f(.cursorHTTP, code), email: session.email)
        } catch {
            return account(status: L10n.s(.cursorTemporary), email: session.email)
        }
    }

    private static func account(status: String, email: String? = nil) -> ProviderAccount {
        ProviderAccount(
            id: "cursor",
            name: "Cursor",
            menuTitle: "Cursor",
            plan: nil,
            accountLabel: email,
            windows: [],
            status: status,
            capturedAt: nil,
            creditsBalance: nil,
            note: nil,
            state: .failed,
            attemptedAt: Date()
        )
    }

    private static func transport(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            return L10n.s(.cursorOffline)
        case .timedOut:
            return L10n.s(.cursorTimeout)
        default:
            return L10n.s(.cursorUnreachable)
        }
    }
}

enum CursorAuthReader {
    struct Session: Sendable {
        var accessToken: String
        var userID: String?
        var email: String?
        var membership: String?
    }

    enum LoadResult {
        case session(Session)
        case missing
        case encryptedUnreadable
    }

    enum TokenFailure: Error, Equatable {
        case missing
        case encryptedUnreadable
    }

    static let encryptedPrefix = "cursor-safe-storage:"

    static func load(allowKeychainPrompt: Bool) async -> LoadResult {
        let values = databaseValues()
        let stored = values?["cursorAuth/accessToken"]
        var keychain: String?
        if let stored = usable(stored), stored.hasPrefix(encryptedPrefix) {
            keychain = await CursorSafeStorage.shared.accessToken(stored, allowPrompt: allowKeychainPrompt)
        }
        if keychain == nil, needsKeychain(stored) { keychain = keychainToken() }
        switch resolveAccessToken(stored: stored, keychainToken: keychain) {
        case .failure(.missing):
            return .missing
        case .failure(.encryptedUnreadable):
            return .encryptedUnreadable
        case .success(let accessToken):
            let authID = values?["cursorAuth/stripeMembershipAuthId"]
            return .session(Session(
                accessToken: accessToken,
                userID: userID(from: authID) ?? userID(inToken: accessToken),
                email: values?["cursorAuth/cachedEmail"],
                membership: values?["cursorAuth/stripeMembershipType"]
            ))
        }
    }

    /// A read from the Keychain may supply either the decrypted token or a legacy session entry.
    static func resolveAccessToken(stored: String?, keychainToken: String?) -> Result<String, TokenFailure> {
        if let storedValue = usable(stored) {
            if storedValue.hasPrefix(encryptedPrefix) {
                guard let keychain = usable(keychainToken), !keychain.hasPrefix(encryptedPrefix) else {
                    return .failure(.encryptedUnreadable)
                }
                return .success(keychain)
            }
            return .success(storedValue)
        }
        if let keychain = usable(keychainToken), !keychain.hasPrefix(encryptedPrefix) {
            return .success(keychain)
        }
        return .failure(.missing)
    }

    private static func needsKeychain(_ stored: String?) -> Bool {
        guard let storedValue = usable(stored) else { return true }
        return storedValue.hasPrefix(encryptedPrefix)
    }

    private static func usable(_ token: String?) -> String? {
        guard let token else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func keychainToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "cursor-access-token",
            kSecAttrAccount as String: "cursor-user",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func databaseValues() -> [String: String]? {
        let database = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }
        let sql = """
        SELECT replace(replace(key, char(10), ''), char(13), '') || '|~|' || replace(replace(IFNULL(value, ''), char(10), ''), char(13), '')
        FROM ItemTable
        WHERE key IN (
          'cursorAuth/accessToken',
          'cursorAuth/cachedEmail',
          'cursorAuth/stripeMembershipType',
          'cursorAuth/stripeMembershipAuthId'
        );
        """
        guard let rows = sqlite(database.path, sql: sql) else { return nil }
        var values: [String: String] = [:]
        for row in rows.split(separator: "\n") {
            let parts = row.split(separator: "|~|", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = String(parts[1])
        }
        return values
    }

    private static func userID(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        if let match = raw.split(separator: "|").first(where: { $0.hasPrefix("user_") }) {
            return String(match)
        }
        if raw.hasPrefix("user_") { return raw }
        return nil
    }

    private static func userID(inToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return userID(from: json["sub"] as? String) ?? userID(from: json["user_id"] as? String)
    }

    private static func sqlite(_ path: String, sql: String) -> String? {
        var components = URLComponents()
        components.scheme = "file"
        components.path = path
        guard let base = components.string else { return nil }
        let uri = base + "?mode=ro"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [uri, sql]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Reads Cursor's macOS Electron storage through the system Keychain permission check.
private actor CursorSafeStorage {
    static let shared = CursorSafeStorage()
    private var cached: (record: String, token: String)?

    func accessToken(_ record: String, allowPrompt: Bool) -> String? {
        if let cached, cached.record == record { return cached.token }
        cached = nil
        guard let cipher = CursorSafeStorageFormat.ciphertext(in: record),
              let password = keychainPassword(allowPrompt: allowPrompt),
              let token = CursorSafeStorageFormat.decrypt(cipher, password: password) else { return nil }
        cached = (record, token)
        return token
    }

    private func keychainPassword(allowPrompt: Bool) -> Data? {
        let context = LAContext()
        context.interactionNotAllowed = !allowPrompt
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Cursor Safe Storage",
            kSecAttrAccount as String: "Cursor Key",
            kSecUseAuthenticationContext as String: context,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }
}

enum CursorSafeStorageFormat {
    static func ciphertext(in record: String) -> Data? {
        let envelope = CursorAuthReader.encryptedPrefix + "v1:"
        let header = Data("v10".utf8)
        guard record.hasPrefix(envelope),
              let bytes = Data(base64Encoded: String(record.dropFirst(envelope.count))),
              bytes.starts(with: header) else { return nil }
        let ciphertext = bytes.dropFirst(header.count)
        guard !ciphertext.isEmpty, ciphertext.count.isMultiple(of: kCCBlockSizeAES128) else { return nil }
        return ciphertext
    }

    static func decrypt(_ ciphertext: Data, password: Data) -> String? {
        guard !password.isEmpty else { return nil }
        // Chromium's macOS v10 storage format uses PBKDF2 and AES-128-CBC.
        let salt = Array("saltysalt".utf8)
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let keySize = key.count
        let derivation = password.withUnsafeBytes { bytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes.bindMemory(to: CChar.self).baseAddress,
                                  bytes.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                                  1003, &key, keySize)
        }
        guard derivation == kCCSuccess else { return nil }
        let outputSize = ciphertext.count + kCCBlockSizeAES128
        var plaintext = Data(count: outputSize)
        var length = 0
        let result = ciphertext.withUnsafeBytes { input in
            plaintext.withUnsafeMutableBytes { output in
                CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        key, keySize, iv, input.baseAddress, input.count, output.baseAddress, outputSize, &length)
            }
        }
        guard result == kCCSuccess, let token = String(data: plaintext.prefix(length), encoding: .utf8) else {
            return nil
        }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        let base64URL = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(base64URL.contains) }) else {
            return nil
        }
        return token
    }
}

enum CursorUsageClient {
    struct Parsed: Sendable {
        var windows: [UsageWindow]
        var note: String?
        var onDemandDisabled: Bool = false
    }

    static func fetch(session: CursorAuthReader.Session, defaults: UserDefaults = .standard,
                      sendRequest: @Sendable (URLRequest) async throws -> (Data, Int) = { try await send($0) }) async throws -> Parsed {
        var merged: [UsageWindow] = []
        var note: String?
        var last: Error = UsageClientError.unrecognized
        let deadline = Date().addingTimeInterval(25)
        let remembered = defaults.string(forKey: "cursorPreferredEndpoint")
        let requests = requests(for: session).sorted { ($0.url?.path == remembered ? 0 : 1) < ($1.url?.path == remembered ? 0 : 1) }
        var disabled = false
        requestsLoop: for var request in requests {
            try Task.checkCancellation()
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            request.timeoutInterval = min(request.timeoutInterval, remaining)
            do {
                let (data, code) = try await sendRequest(request)
                switch code {
                case 200:
                    guard let parsed = parse(data), !parsed.windows.isEmpty else {
                        last = UsageClientError.unrecognized
                        continue
                    }
                    let replacesTotal = parsed.windows.contains { $0.id == "cursor-auto" }
                        && parsed.windows.contains { $0.id == "cursor-api" }
                    merged = mergeWindows(merged, parsed.windows, replaceTotal: replacesTotal)
                    if note == nil { note = parsed.note }
                    disabled = disabled || parsed.onDemandDisabled
                    let hasPlan = merged.contains { $0.id == "cursor-total" || $0.id == "cursor-auto" }
                    let hasOnDemand = merged.contains { $0.id == "cursor-ondemand" }
                    if hasPlan {
                        defaults.set(request.url?.path, forKey: "cursorPreferredEndpoint")
                    }
                    if hasPlan && (hasOnDemand || disabled) { break requestsLoop }
                case 401, 403:
                    last = UsageClientError.unauthorized
                default:
                    last = UsageClientError.http(code)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch UsageClientError.rateLimited(let date) {
                // Stop fallback requests on rate limiting, including to another host.
                throw UsageClientError.rateLimited(date)
            } catch { last = error }
        }
        try Task.checkCancellation()
        guard !merged.isEmpty else { throw last }
        return Parsed(windows: ordered(merged), note: note, onDemandDisabled: disabled)
    }

    private static func mergeWindows(_ current: [UsageWindow], _ incoming: [UsageWindow], replaceTotal: Bool) -> [UsageWindow] {
        var merged = current
        for window in incoming {
            if replaceTotal, window.id == "cursor-total", let index = merged.firstIndex(where: { $0.id == window.id }) {
                merged[index] = window
                continue
            }
            guard !merged.contains(where: { $0.id == window.id }) else { continue }
            merged.append(window)
        }
        return merged
    }

    private static func ordered(_ windows: [UsageWindow]) -> [UsageWindow] {
        let order = ["cursor-total", "cursor-auto", "cursor-api", "cursor-ondemand", "cursor-requests"]
        return windows.sorted {
            (order.firstIndex(of: $0.id) ?? 99) < (order.firstIndex(of: $1.id) ?? 99)
        }
    }

    private static func requests(for session: CursorAuthReader.Session) -> [URLRequest] {
        var items: [URLRequest] = []
        if let cookie = sessionCookie(session) {
            items.append(webRequest(
                url: "https://cursor.com/api/dashboard/get-current-period-usage",
                method: "POST",
                cookie: cookie,
                token: session.accessToken,
                body: Data("{}".utf8)
            ))
            items.append(webRequest(
                url: "https://cursor.com/api/usage-summary",
                method: "GET",
                cookie: cookie,
                token: session.accessToken,
                body: nil
            ))
        }
        if let url = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage") {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            items.append(request)
        }
        if let userID = session.userID,
           var components = URLComponents(string: "https://cursor.com/api/usage") {
            components.queryItems = [URLQueryItem(name: "user", value: userID)]
            if let url = components.url, let cookie = sessionCookie(session) {
                items.append(webRequest(url: url.absoluteString, method: "GET", cookie: cookie, token: session.accessToken, body: nil))
            }
        }
        return items
    }

    private static func webRequest(url: String, method: String, cookie: String, token: String, body: Data?) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
        request.setValue("https://cursor.com/dashboard", forHTTPHeaderField: "Referer")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        return request
    }

    private static func sessionCookie(_ session: CursorAuthReader.Session) -> String? {
        guard let userID = session.userID, !userID.isEmpty else { return nil }
        return "WorkosCursorSessionToken=\(userID)%3A%3A\(session.accessToken)"
    }

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, http) = try await UsageHTTP.send(request)
        return (data, http.statusCode)
    }

    static func parse(_ data: Data) -> Parsed? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let plan = planDictionary(in: json)
        let resetAt = JSONValues.date(json["billingCycleEnd"] ?? plan?["billingCycleEnd"] ?? json["endOfMonth"])
        let start = JSONValues.date(json["billingCycleStart"] ?? plan?["billingCycleStart"] ?? json["startOfMonth"])
        let windowSeconds = start.flatMap { opened in resetAt.map { $0.timeIntervalSince(opened) } }
        var windows: [UsageWindow] = []

        let onDemand = onDemandDictionary(in: json)
        let spend = spendLimitDictionary(in: json)
        if let plan {
            if let total = combinedSplitUsedPercent(plan, onDemand: onDemand, spend: spend) {
                windows.append(window(id: "cursor-total", title: "本月", used: total, resetAt: resetAt, windowSeconds: windowSeconds))
            } else if let used = includedUsedPercent(plan) {
                windows.append(window(id: "cursor-total", title: "本月", used: used, resetAt: resetAt, windowSeconds: windowSeconds))
            } else if let total = JSONValues.number(plan["totalPercentUsed"]) {
                windows.append(window(id: "cursor-total", title: "本月", used: total, resetAt: resetAt, windowSeconds: windowSeconds))
            }
            if let auto = JSONValues.number(plan["autoPercentUsed"]) {
                windows.append(window(id: "cursor-auto", title: "Auto", used: auto, resetAt: resetAt, windowSeconds: windowSeconds))
            }
            if let api = JSONValues.number(plan["apiPercentUsed"]) {
                windows.append(window(id: "cursor-api", title: "API", used: api, resetAt: resetAt, windowSeconds: windowSeconds))
            }
        }

        if !windows.contains(where: { $0.id == "cursor-total" }),
           let message = json["displayMessage"] as? String,
           let used = percent(in: message) {
            windows.insert(window(id: "cursor-total", title: "本月", used: used, resetAt: resetAt, windowSeconds: windowSeconds), at: 0)
        }
        if !windows.contains(where: { $0.id == "cursor-auto" }),
           let message = json["autoModelSelectedDisplayMessage"] as? String,
           let used = percent(in: message) {
            windows.append(window(id: "cursor-auto", title: "Auto", used: used, resetAt: resetAt, windowSeconds: windowSeconds))
        }
        if !windows.contains(where: { $0.id == "cursor-api" }),
           let message = json["namedModelSelectedDisplayMessage"] as? String,
           let used = percent(in: message) {
            windows.append(window(id: "cursor-api", title: "API", used: used, resetAt: resetAt, windowSeconds: windowSeconds))
        }

        appendOnDemand(json, to: &windows, resetAt: resetAt, windowSeconds: windowSeconds)

        let legacyModel = (json["gpt-4"] as? [String: Any]) ?? (plan?["gpt-4"] as? [String: Any])
        if !windows.contains(where: { $0.id == "cursor-total" || $0.id == "cursor-requests" }),
           let model = legacyModel,
           let used = JSONValues.number(model["numRequests"]),
           let max = JSONValues.number(model["maxRequestUsage"]),
           max > 0 {
            let monthStart = JSONValues.date(json["startOfMonth"])
            let end = monthStart.flatMap { Calendar(identifier: .gregorian).date(byAdding: .month, value: 1, to: $0) } ?? resetAt
            windows.append(window(id: "cursor-requests", title: "本月请求", used: used / max * 100, resetAt: end, windowSeconds: windowSeconds))
        }

        guard !windows.isEmpty else { return nil }
        let usedCombinedTotal = plan.flatMap { combinedSplitUsedPercent($0, onDemand: onDemand, spend: spend) } != nil
        var notes = usedCombinedTotal ? [] : [plan.flatMap(dollarNote)].compactMap { $0 }
        if let plan, let numeric = includedUsedPercent(plan),
           let message = json["displayMessage"] as? String, let textual = percent(in: message),
           abs(numeric - textual) > 1 {
            notes.append(L10n.s(.cursorConflict))
        }
        return Parsed(windows: windows, note: notes.isEmpty ? nil : notes.joined(separator: L10n.period),
                      onDemandDisabled: onDemandDictionary(in: json)?["enabled"] as? Bool == false)
    }

    private static func planDictionary(in json: [String: Any]) -> [String: Any]? {
        if let plan = json["planUsage"] as? [String: Any] { return plan }
        if let individual = json["individualUsage"] as? [String: Any],
           let plan = individual["plan"] as? [String: Any] {
            return plan
        }
        return nil
    }

    private static func onDemandDictionary(in json: [String: Any]) -> [String: Any]? {
        if let individual = json["individualUsage"] as? [String: Any],
           let onDemand = individual["onDemand"] as? [String: Any] {
            return onDemand
        }
        if let team = json["teamUsage"] as? [String: Any],
           let onDemand = team["onDemand"] as? [String: Any] {
            return onDemand
        }
        return nil
    }

    /// Auto and API are separate allowances. The monthly total is their combined fill,
    /// plus capped extra spend only when the user has set that allowance.
    /// Each pool counts as one full share, so the result is their average rather than a raw sum of percents.
    /// `totalPercentUsed` is only the Auto included-usage meter and is not this total.
    private static func combinedSplitUsedPercent(_ plan: [String: Any], onDemand: [String: Any]?, spend: [String: Any]?) -> Double? {
        var parts: [Double] = []
        if let auto = JSONValues.number(plan["autoPercentUsed"]) { parts.append(min(100, max(0, auto))) }
        if let api = JSONValues.number(plan["apiPercentUsed"]) { parts.append(min(100, max(0, api))) }
        guard parts.count == 2 else { return nil }
        if let extra = extraUsedPercent(onDemand: onDemand, spend: spend) { parts.append(extra) }
        return parts.reduce(0, +) / Double(parts.count)
    }

    private static func extraUsedPercent(onDemand: [String: Any]?, spend: [String: Any]?) -> Double? {
        if let spend {
            let used = JSONValues.number(spend["individualUsed"] ?? spend["pooledUsed"] ?? spend["used"])
            let limit = JSONValues.number(spend["individualLimit"] ?? spend["pooledLimit"] ?? spend["limit"])
            if let used, let limit, limit > 0 { return min(100, max(0, used / limit * 100)) }
        }
        guard let onDemand else { return nil }
        if let enabled = onDemand["enabled"] as? Bool, !enabled { return nil }
        guard let used = JSONValues.number(onDemand["used"]),
              let limit = JSONValues.number(onDemand["limit"]), limit > 0 else { return nil }
        return min(100, max(0, used / limit * 100))
    }

    /// Structured included-budget fields win over dashboard prose.
    /// `remaining` wins when it is present, so a leftover included budget is not shown as empty.
    private static func includedUsedPercent(_ plan: [String: Any]) -> Double? {
        guard let limit = JSONValues.number(plan["limit"]), limit > 0 else { return nil }
        if let remaining = JSONValues.number(plan["remaining"]) {
            return min(100, max(0, (limit - remaining) / limit * 100))
        }
        if let included = JSONValues.number(plan["includedSpend"]) ?? JSONValues.number(plan["used"]) {
            return min(100, max(0, included / limit * 100))
        }
        return nil
    }

    private static func appendOnDemand(_ json: [String: Any], to windows: inout [UsageWindow], resetAt: Date?, windowSeconds: TimeInterval?) {
        guard !windows.contains(where: { $0.id == "cursor-ondemand" }) else { return }
        if let spend = spendLimitDictionary(in: json) {
            let used = JSONValues.number(spend["individualUsed"] ?? spend["pooledUsed"] ?? spend["used"])
            let limit = JSONValues.number(spend["individualLimit"] ?? spend["pooledLimit"] ?? spend["limit"])
            if let window = onDemandWindow(used: used, limit: limit, resetAt: resetAt, windowSeconds: windowSeconds) {
                windows.append(window)
                return
            }
        }
        guard let onDemand = onDemandDictionary(in: json) else { return }
        if let enabled = onDemand["enabled"] as? Bool, !enabled { return }
        let used = JSONValues.number(onDemand["used"])
        let limit = JSONValues.number(onDemand["limit"])
        if let window = onDemandWindow(used: used, limit: limit, resetAt: resetAt, windowSeconds: windowSeconds) {
            windows.append(window)
        }
    }

    private static func onDemandWindow(used: Double?, limit: Double?, resetAt: Date?, windowSeconds: TimeInterval?) -> UsageWindow? {
        guard let used, used >= 0 else { return nil }
        if let limit, limit > 0 {
            return window(id: "cursor-ondemand", title: "按量", used: used / limit * 100, resetAt: resetAt, windowSeconds: windowSeconds)
        }
        return UsageWindow(id: "cursor-ondemand", title: "按量", amount: Decimal(used) / 100,
                           currency: "USD", resetAt: resetAt, windowSeconds: windowSeconds)
    }

    private static func spendLimitDictionary(in json: [String: Any]) -> [String: Any]? {
        json["spendLimitUsage"] as? [String: Any]
    }

    private static func percent(in text: String) -> Double? {
        guard let range = text.range(of: #"(\d+(?:\.\d+)?)\s*%"#, options: .regularExpression) else { return nil }
        let number = text[range].filter { $0.isNumber || $0 == "." }
        return Double(number)
    }

    private static func window(id: String, title: String, used: Double, resetAt: Date?, windowSeconds: TimeInterval?) -> UsageWindow {
        UsageWindow(id: id, title: title, usedPercent: min(100, max(0, used)), resetAt: resetAt, windowSeconds: windowSeconds)
    }

    private static func dollarNote(_ plan: [String: Any]) -> String? {
        guard let limit = JSONValues.number(plan["limit"]), limit > 0 else { return nil }
        let used = JSONValues.number(plan["includedSpend"]) ?? JSONValues.number(plan["used"])
        guard let used else { return nil }
        return L10n.f(.dollarNote, money(used), money(limit))
    }

    private static func money(_ cents: Double) -> String {
        String(format: "%.2f", cents / 100)
    }
}

enum JSONValues {
    static func number(_ any: Any?) -> Double? {
        if let number = any as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        switch any {
        case let value as Double: return value.isFinite ? value : nil
        case let value as Int: return Double(value)
        case let value as NSNumber: return value.doubleValue
        case let value as String: return Double(value).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }

    static func date(_ any: Any?) -> Date? {
        if let number = number(any) {
            let seconds = number > 10_000_000_000 ? number / 1000 : number
            return Date(timeIntervalSince1970: seconds)
        }
        guard let text = any as? String, !text.isEmpty else { return nil }
        if let number = Double(text) { return date(number) }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
