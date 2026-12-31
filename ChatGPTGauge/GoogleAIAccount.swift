import Foundation

enum GoogleAIAccountLoader {
    struct Dependencies: Sendable {
        var findAgy: @Sendable () -> URL?
        var runAgy: @Sendable (URL) async -> GoogleAIAgyClient.RunResult
        var loadOAuth: @Sendable () -> GoogleAIOAuthReader.LoadResult
        var fetchQuota: @Sendable (GoogleAIOAuthReader.Session) async throws -> GoogleAIParsed

        static let live = Dependencies(
            findAgy: { GoogleAIAgyClient.findExecutable() },
            runAgy: { await GoogleAIAgyClient.fetch(executable: $0) },
            loadOAuth: { GoogleAIOAuthReader.load() },
            fetchQuota: { try await GoogleAIQuotaClient.fetch(session: $0) }
        )
    }

    static func load(dependencies: Dependencies = .live) async -> ProviderAccount {
        var agyFailure: GoogleAIAgyClient.Failure?
        if let executable = dependencies.findAgy() {
            switch await dependencies.runAgy(executable) {
            case .success(let parsed):
                return makeAccount(from: parsed, fallbackPlan: "Google AI", identity: parsed.accountIdentity ?? AccountIdentity.fingerprint("agy:\(executable.path)"))
            case .failure(let failure):
                agyFailure = failure
                if case .rateLimited(let retryAfter) = failure {
                    var result = empty(L10n.f(.googleHTTP, 429))
                    result.retryAfter = retryAfter
                    return result
                }
            }
        }

        let oauth = dependencies.loadOAuth()
        switch oauth {
        case .ready(let session):
            var result = await loadOAuthSession(session, fetchQuota: dependencies.fetchQuota)
            result.accountIdentity = session.identity
            return result
        case .expired(let session):
            var result = empty(L10n.s(.googleExpired), email: session.email)
            result.accountIdentity = session.identity
            return result
        case .apiKeyOnly:
            if let agyFailure { return account(forAgyFailure: agyFailure) }
            return empty(L10n.s(.googleAPIKey))
        case .unreadable:
            if let agyFailure { return account(forAgyFailure: agyFailure) }
            return empty(L10n.s(.googleUnreadable))
        case .missing:
            if let agyFailure { return account(forAgyFailure: agyFailure) }
            return empty(L10n.s(.googleMissing))
        }
    }

    private static func loadOAuthSession(
        _ session: GoogleAIOAuthReader.Session,
        fetchQuota: @Sendable (GoogleAIOAuthReader.Session) async throws -> GoogleAIParsed
    ) async -> ProviderAccount {
        do {
            let parsed = try await fetchQuota(session)
            return makeAccount(
                from: parsed,
                fallbackPlan: "Gemini CLI",
                email: parsed.accountLabel ?? session.email,
                identity: session.identity
            )
        } catch UsageClientError.rateLimited(let date) {
            var result = empty(L10n.f(.googleHTTP, 429), email: session.email)
            result.retryAfter = date
            return result
        } catch UsageClientError.unrecognized {
            return empty(L10n.s(.formatChanged), email: session.email)
        } catch UsageClientError.unauthorized {
            return empty(L10n.s(.googleUnauthorized), email: session.email)
        } catch UsageClientError.transport(let error) {
            return empty(transport(error), email: session.email)
        } catch UsageClientError.http(let code) {
            return empty(L10n.f(.googleHTTP, code), email: session.email)
        } catch {
            return empty(L10n.s(.googleTemporary), email: session.email)
        }
    }

    private static func makeAccount(
        from parsed: GoogleAIParsed,
        fallbackPlan: String,
        email: String? = nil,
        identity: String?
    ) -> ProviderAccount {
        let now = Date()
        let plan = UsageFormatting.planName(parsed.plan, fallback: fallbackPlan)
        return ProviderAccount(
            id: "google",
            name: "Google AI",
            menuTitle: "Gemini",
            plan: plan,
            accountLabel: email ?? parsed.accountLabel,
            windows: parsed.windows,
            status: parsed.windows.isEmpty ? L10n.s(.googleEmpty) : L10n.s(.official),
            capturedAt: parsed.capturedAt,
            creditsBalance: parsed.creditsBalance,
            note: parsed.note,
            origin: .live,
            state: parsed.windows.isEmpty ? .failed : .current,
            attemptedAt: now,
            accountIdentity: identity
        )
    }

    private static func account(forAgyFailure failure: GoogleAIAgyClient.Failure) -> ProviderAccount {
        switch failure {
        case .notSignedIn:
            return empty(L10n.s(.googleSignInRequired))
        case .apiKeyOnly:
            return empty(L10n.s(.googleAPIKey))
        case .noQuota:
            return empty(L10n.s(.googleNoQuota))
        case .rateLimited(let retryAfter):
            var result = empty(L10n.f(.googleHTTP, 429))
            result.retryAfter = retryAfter
            return result
        case .timeout:
            return empty(L10n.s(.googleTimeout))
        case .offline:
            return empty(L10n.s(.googleOffline))
        case .unrecognized:
            return empty(L10n.s(.formatChanged))
        case .failed:
            return empty(L10n.s(.googleTemporary))
        }
    }

    private static func empty(_ status: String, email: String? = nil) -> ProviderAccount {
        ProviderAccount(
            id: "google",
            name: "Google AI",
            menuTitle: "Gemini",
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
            return L10n.s(.googleOffline)
        case .timedOut:
            return L10n.s(.googleTimeout)
        default:
            return L10n.s(.googleUnreachable)
        }
    }
}

struct GoogleAIParsed: Equatable, Sendable {
    var plan: String?
    var accountLabel: String?
    var accountIdentity: String?
    var windows: [UsageWindow]
    var creditsBalance: String?
    var note: String?
    var capturedAt: Date
}

enum GoogleAIAgyClient {
    enum Failure: Equatable, Sendable {
        case notSignedIn
        case apiKeyOnly
        case noQuota
        case rateLimited(Date?)
        case timeout
        case offline
        case unrecognized
        case failed
    }

    enum RunResult: Equatable, Sendable {
        case success(GoogleAIParsed)
        case failure(Failure)
    }

    static func findExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        var candidates: [String] = []
        if let explicit = environment["AGY_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            candidates.append(explicit)
        }
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("agy").path)
            }
        }
        candidates.append(contentsOf: [
            "/Applications/Gemini.app/Contents/Helpers/agy",
            home.appendingPathComponent("Applications/Gemini.app/Contents/Helpers/agy").path,
            "/Applications/Antigravity.app/Contents/Helpers/agy",
            home.appendingPathComponent("Applications/Antigravity.app/Contents/Helpers/agy").path,
            "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
            home.appendingPathComponent(".local/bin/agy").path,
            home.appendingPathComponent(".antigravity/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ])
        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted {
            if isExecutable(path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    static func fetch(executable: URL, timeout: TimeInterval = 20) async -> RunResult {
        do {
            try Task.checkCancellation()
        } catch {
            return .failure(.failed)
        }
        let outcome = await runProcess(executable: executable, arguments: ["usage", "--json"], timeout: timeout)
        if outcome.timedOut { return .failure(.timeout) }
        if outcome.exitCode == 0 {
            if let parsed = GoogleAIUsageParser.parseAgyJSON(outcome.stdout, capturedAt: Date()) {
                return .success(parsed)
            }
            if let classified = classifyError(stdout: outcome.stdout, stderr: outcome.stderr) {
                return .failure(classified)
            }
            return .failure(.unrecognized)
        }
        if let parsed = GoogleAIUsageParser.parseAgyJSON(outcome.stdout, capturedAt: Date()), !parsed.windows.isEmpty {
            return .success(parsed)
        }
        return .failure(classifyError(stdout: outcome.stdout, stderr: outcome.stderr) ?? .failed)
    }

    static func classifyError(stdout: Data, stderr: Data) -> Failure? {
        let combined = (String(decoding: stderr, as: UTF8.self) + "\n" + String(decoding: stdout, as: UTF8.self)).lowercased()
        let trimmed = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("api key") || trimmed.contains("aistudio.google.com") {
            return .apiKeyOnly
        }
        if trimmed.contains("please sign in") || trimmed.contains("not signed in") || trimmed.contains("unauthenticated")
            || trimmed.contains("launch the cli without arguments to sign in") || trimmed.contains("agy login") {
            return .notSignedIn
        }
        if trimmed.contains("429") || trimmed.contains("rate limit") || trimmed.contains("too many requests") {
            return .rateLimited(Date().addingTimeInterval(120))
        }
        if trimmed.contains("no account quota") || trimmed.contains("enterprise") && trimmed.contains("quota")
            || trimmed.contains("pay-as-you-go") && trimmed.contains("quota") {
            return .noQuota
        }
        if trimmed.contains("no such host") || trimmed.contains("network is unreachable")
            || trimmed.contains("offline") || trimmed.contains("connection refused") || trimmed.contains("dns") {
            return .offline
        }
        if trimmed.contains("deadline exceeded") || trimmed.contains("timed out") || trimmed.contains("timeout") {
            return .timeout
        }
        return nil
    }

    private struct ProcessOutcome: Sendable {
        var exitCode: Int32
        var stdout: Data
        var stderr: Data
        var timedOut: Bool
    }

    private static func runProcess(executable: URL, arguments: [String], timeout: TimeInterval) async -> ProcessOutcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let currentPath = env["PATH"] ?? ""
        let merged = (currentPath.isEmpty ? extraPaths : [currentPath] + extraPaths).joined(separator: ":")
        env["PATH"] = merged
        env["NO_COLOR"] = "1"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        final class SharedState: @unchecked Sendable {
            private let lock = NSLock()
            var finished = false
            var timedOut = false
            var stdout = Data()
            var stderr = Data()

            func tryFinish(timedOut: Bool = false) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if finished { return false }
                finished = true
                self.timedOut = timedOut
                return true
            }
        }

        let state = SharedState()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    state.stdout = data
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    state.stderr = data
                    group.leave()
                }

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + max(1, timeout))
                timer.setEventHandler {
                    if state.tryFinish(timedOut: true) {
                        if process.isRunning { process.terminate() }
                        continuation.resume(returning: ProcessOutcome(exitCode: -1, stdout: Data(), stderr: Data(), timedOut: true))
                    }
                }
                timer.resume()

                process.terminationHandler = { proc in
                    timer.cancel()
                    group.notify(queue: DispatchQueue.global(qos: .utility)) {
                        if state.tryFinish(timedOut: false) {
                            continuation.resume(returning: ProcessOutcome(
                                exitCode: proc.terminationStatus,
                                stdout: state.stdout,
                                stderr: state.stderr,
                                timedOut: false
                            ))
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    timer.cancel()
                    if state.tryFinish(timedOut: false) {
                        continuation.resume(returning: ProcessOutcome(exitCode: -1, stdout: Data(), stderr: Data(), timedOut: false))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

enum GoogleAIOAuthReader {
    struct Session: Equatable, Sendable {
        var accessToken: String
        var email: String?
        var subject: String?
        var projectID: String?

        var identity: String {
            if let subject, !subject.isEmpty { return AccountIdentity.fingerprint("google:\(subject)") }
            if let email, !email.isEmpty { return AccountIdentity.fingerprint("google:\(email.lowercased())") }
            return AccountIdentity.tokenFingerprint(accessToken)
        }
    }

    enum LoadResult: Equatable, Sendable {
        case ready(Session)
        case expired(Session)
        case apiKeyOnly
        case missing
        case unreadable
    }

    static func load(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: Date = Date()
    ) -> LoadResult {
        let geminiDir: URL
        if let custom = environment["GEMINI_CLI_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            geminiDir = URL(fileURLWithPath: custom)
        } else {
            geminiDir = home.appendingPathComponent(".gemini")
        }

        let credsURL = geminiDir.appendingPathComponent("oauth_creds.json")
        let settingsURL = geminiDir.appendingPathComponent("settings.json")
        let envProject = environment["GOOGLE_CLOUD_PROJECT"] ?? environment["GOOGLE_CLOUD_PROJECT_ID"]

        if FileManager.default.fileExists(atPath: credsURL.path) {
            guard let data = try? Data(contentsOf: credsURL), !data.isEmpty else {
                return .unreadable
            }
            return parseCredentials(data, projectID: envProject, settingsData: try? Data(contentsOf: settingsURL), now: now)
        }

        if let settingsData = try? Data(contentsOf: settingsURL), usesAPIKey(settingsData) {
            return .apiKeyOnly
        }
        return .missing
    }

    static func parseCredentials(
        _ data: Data,
        projectID: String? = nil,
        settingsData: Data? = nil,
        now: Date = Date()
    ) -> LoadResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .unreadable
        }
        guard let token = (json["access_token"] as? String ?? json["accessToken"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            if let settingsData, usesAPIKey(settingsData) { return .apiKeyOnly }
            return .missing
        }

        let claims = (json["id_token"] as? String ?? json["idToken"] as? String).flatMap(decodeJWTClaims)
        let email = (claims?["email"] as? String) ?? (json["email"] as? String)
        let subject = claims?["sub"] as? String
        let session = Session(accessToken: token, email: email, subject: subject, projectID: projectID)

        if let expiry = JSONValues.number(json["expiry_date"] ?? json["expires_at"] ?? json["expiryDate"]) {
            let expiryDate = expiry > 10_000_000_000
                ? Date(timeIntervalSince1970: expiry / 1000)
                : Date(timeIntervalSince1970: expiry)
            if expiryDate.timeIntervalSince(now) < 60 {
                return .expired(session)
            }
        }
        return .ready(session)
    }

    static func usesAPIKey(_ settingsData: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any] else { return false }
        let selected = (json["selectedAuthType"] as? String)
            ?? ((json["security"] as? [String: Any])?["auth"] as? [String: Any])?["selectedType"] as? String
        guard let selected = selected?.lowercased() else { return false }
        return selected.contains("api-key") || selected.contains("api_key") || selected == "gemini"
    }

    private static func decodeJWTClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload.append("=") }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json
    }
}

enum GoogleAIQuotaClient {
    static let loadCodeAssistURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    static let retrieveUserQuotaURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!

    static func fetch(
        session: GoogleAIOAuthReader.Session,
        sendRequest: @Sendable (URLRequest) async throws -> (Data, Int) = { try await send($0) }
    ) async throws -> GoogleAIParsed {
        var projectID = session.projectID?.trimmingCharacters(in: .whitespacesAndNewlines)
        var tierPlan: String?

        if projectID == nil || projectID?.isEmpty == true {
            if let meta = try? await loadCodeAssist(session: session, sendRequest: sendRequest) {
                projectID = meta.projectID
                tierPlan = meta.plan
            }
        } else if let meta = try? await loadCodeAssist(session: session, sendRequest: sendRequest) {
            tierPlan = meta.plan
        }

        var bodyObject: [String: Any] = [:]
        if let projectID, !projectID.isEmpty {
            bodyObject["project"] = projectID
        }
        let body = (try? JSONSerialization.data(withJSONObject: bodyObject)) ?? Data("{}".utf8)
        let request = makeRequest(url: retrieveUserQuotaURL, token: session.accessToken, body: body)
        let (data, code) = try await sendRequest(request)
        switch code {
        case 200:
            guard var parsed = GoogleAIUsageParser.parseQuotaAPI(data, capturedAt: Date()) else {
                throw UsageClientError.unrecognized
            }
            if parsed.plan == nil { parsed.plan = tierPlan }
            if parsed.accountLabel == nil { parsed.accountLabel = session.email }
            return parsed
        case 401, 403:
            throw UsageClientError.unauthorized
        default:
            throw UsageClientError.http(code)
        }
    }

    private struct CodeAssistMeta: Sendable {
        var projectID: String?
        var plan: String?
    }

    private static func loadCodeAssist(
        session: GoogleAIOAuthReader.Session,
        sendRequest: @Sendable (URLRequest) async throws -> (Data, Int)
    ) async throws -> CodeAssistMeta {
        let payload = Data(#"{"metadata":{"ideType":"IDE_UNSPECIFIED","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#.utf8)
        let request = makeRequest(url: loadCodeAssistURL, token: session.accessToken, body: payload)
        let (data, code) = try await sendRequest(request)
        guard code == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return CodeAssistMeta(projectID: nil, plan: nil)
        }
        let project = json["cloudaicompanionProject"] as? String
        let tier = json["currentTier"] as? [String: Any]
        let tierName = (tier?["name"] as? String) ?? (tier?["id"] as? String)
        return CodeAssistMeta(projectID: project, plan: tierName)
    }

    private static func makeRequest(url: URL, token: String, body: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacTokenGauge", forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, http) = try await UsageHTTP.send(request)
        return (data, http.statusCode)
    }
}

enum GoogleAIUsageParser {
    private static let minValidResetTimestamp: TimeInterval = 946_684_800 // 2000-01-01T00:00:00Z

    static func parseAgyJSON(_ data: Data, capturedAt: Date = Date()) -> GoogleAIParsed? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let payload: [String: Any]
        if let command = root["command"] as? [String: Any],
           let commandData = command["data"] as? [String: Any] {
            payload = commandData
        } else if let directData = root["data"] as? [String: Any] {
            payload = directData
        } else {
            payload = root
        }

        if let status = (root["status"] as? String)?.uppercased(),
           status != "SUCCESS",
           payload["groups"] == nil,
           payload["buckets"] == nil {
            return nil
        }

        return parseQuotaPayload(payload, capturedAt: capturedAt)
    }

    static func parseQuotaAPI(_ data: Data, capturedAt: Date = Date()) -> GoogleAIParsed? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parseQuotaPayload(root, capturedAt: capturedAt)
    }

    private static func parseQuotaPayload(_ payload: [String: Any], capturedAt: Date) -> GoogleAIParsed? {
        var windows: [UsageWindow] = []

        if let groups = payload["groups"] as? [[String: Any]] {
            for group in groups {
                let groupName = (group["name"] as? String) ?? (group["displayName"] as? String) ?? (group["display_name"] as? String) ?? ""
                let buckets = (group["buckets"] as? [[String: Any]]) ?? []
                for bucket in buckets {
                    if let window = parseGroupBucket(bucket, groupName: groupName, capturedAt: capturedAt) {
                        if !windows.contains(where: { $0.id == window.id }) {
                            windows.append(window)
                        }
                    }
                }
            }
        }

        if windows.isEmpty, let buckets = payload["buckets"] as? [[String: Any]] {
            windows = parseModelBuckets(buckets, capturedAt: capturedAt)
        }

        guard !windows.isEmpty else { return nil }

        let plan = extractPlan(from: payload)
        let email = (payload["email"] as? String)
            ?? (payload["account"] as? String)
            ?? ((payload["account"] as? [String: Any])?["email"] as? String)
        let credits = extractCredits(from: payload)
        let identity = email.map { AccountIdentity.fingerprint("google:\($0.lowercased())") }

        return GoogleAIParsed(
            plan: plan,
            accountLabel: email,
            accountIdentity: identity,
            windows: ordered(windows),
            creditsBalance: credits,
            note: nil,
            capturedAt: capturedAt
        )
    }

    private static func parseGroupBucket(_ bucket: [String: Any], groupName: String, capturedAt: Date) -> UsageWindow? {
        let rawID = (bucket["id"] as? String)
            ?? (bucket["bucket_id"] as? String)
            ?? (bucket["bucketId"] as? String)
        let windowKind = (bucket["window"] as? String)
            ?? (bucket["window_type"] as? String)
            ?? (bucket["windowType"] as? String)
        let displayName = (bucket["display_name"] as? String)
            ?? (bucket["displayName"] as? String)
            ?? (bucket["label"] as? String)

        let resetAt = validResetDate(bucket["reset_time"] ?? bucket["resetTime"] ?? bucket["resets_at"] ?? bucket["resetsAt"])
        guard let usedPercent = extractUsedPercent(from: bucket, resetAt: resetAt, capturedAt: capturedAt) else {
            return nil
        }

        let normalizedID = canonicalGroupBucketID(rawID: rawID, groupName: groupName, windowKind: windowKind, displayName: displayName)
        let windowSeconds = durationSeconds(windowKind: windowKind, bucketID: normalizedID, bucket: bucket)
        let title = fallbackTitle(bucketID: normalizedID, groupName: groupName, displayName: displayName, windowKind: windowKind)

        return UsageWindow(
            id: normalizedID,
            title: title,
            usedPercent: min(100, max(0, usedPercent)),
            resetAt: resetAt,
            windowSeconds: windowSeconds
        )
    }

    private static func parseModelBuckets(_ buckets: [[String: Any]], capturedAt: Date) -> [UsageWindow] {
        struct Aggregate {
            var id: String
            var title: String
            var maxUsedPercent: Double
            var earliestReset: Date?
            var windowSeconds: TimeInterval?
        }

        var grouped: [String: Aggregate] = [:]
        for bucket in buckets {
            let modelID = (bucket["modelId"] as? String)
                ?? (bucket["model_id"] as? String)
                ?? (bucket["id"] as? String)
                ?? (bucket["bucketId"] as? String)
                ?? ""
            guard !modelID.isEmpty else { continue }
            let resetAt = validResetDate(bucket["resetTime"] ?? bucket["reset_time"])
            guard let usedPercent = extractUsedPercent(from: bucket, resetAt: resetAt, capturedAt: capturedAt) else { continue }

            let lower = modelID.lowercased()
            let bucketID: String
            let title: String
            if lower.contains("flash") {
                bucketID = "gemini-flash"
                title = "Gemini Flash"
            } else if lower.contains("pro") {
                bucketID = "gemini-pro"
                title = "Gemini Pro"
            } else {
                bucketID = sanitizeID(lower)
                title = modelID
            }

            let seconds = durationSeconds(windowKind: bucket["window"] as? String, bucketID: bucketID, bucket: bucket) ?? 86_400
            if var existing = grouped[bucketID] {
                if usedPercent > existing.maxUsedPercent {
                    existing.maxUsedPercent = usedPercent
                    existing.earliestReset = resetAt ?? existing.earliestReset
                } else if usedPercent == existing.maxUsedPercent, let resetAt {
                    if let current = existing.earliestReset {
                        existing.earliestReset = min(current, resetAt)
                    } else {
                        existing.earliestReset = resetAt
                    }
                }
                grouped[bucketID] = existing
            } else {
                grouped[bucketID] = Aggregate(
                    id: bucketID,
                    title: title,
                    maxUsedPercent: usedPercent,
                    earliestReset: resetAt,
                    windowSeconds: seconds
                )
            }
        }

        return grouped.values.map {
            UsageWindow(
                id: $0.id,
                title: $0.title,
                usedPercent: min(100, max(0, $0.maxUsedPercent)),
                resetAt: $0.earliestReset,
                windowSeconds: $0.windowSeconds
            )
        }
    }

    private static func extractUsedPercent(from bucket: [String: Any], resetAt: Date?, capturedAt: Date) -> Double? {
        if let remainingFraction = JSONValues.number(bucket["remaining_fraction"] ?? bucket["remainingFraction"]) {
            let clamped = min(1, max(0, remainingFraction))
            return (1 - clamped) * 100
        }
        if let remainingPercent = JSONValues.number(bucket["remaining_percent"] ?? bucket["remainingPercent"]) {
            return min(100, max(0, 100 - remainingPercent))
        }
        if let usedPercent = JSONValues.number(bucket["used_percent"] ?? bucket["usedPercent"] ?? bucket["utilization"]) {
            return min(100, max(0, usedPercent))
        }
        if let usedFraction = JSONValues.number(bucket["used_fraction"] ?? bucket["usedFraction"]) {
            return min(100, max(0, usedFraction * 100))
        }
        // Proto3 JSON omits zero-valued numeric fields when a quota bucket is exhausted.
        if let exhausted = bucket["exhausted"] as? Bool, exhausted {
            return 100
        }
        if let resetAt, resetAt > capturedAt {
            return 100
        }
        return nil
    }

    private static func validResetDate(_ raw: Any?) -> Date? {
        guard let date = JSONValues.date(raw) else { return nil }
        guard date.timeIntervalSince1970 >= minValidResetTimestamp else { return nil }
        return date
    }

    private static func canonicalGroupBucketID(rawID: String?, groupName: String, windowKind: String?, displayName: String?) -> String {
        let idLower = (rawID ?? "").lowercased()
        let groupLower = groupName.lowercased()
        let windowLower = (windowKind ?? "").lowercased()
        let displayLower = (displayName ?? "").lowercased()

        let isFiveHour = idLower.contains("5h") || idLower.contains("five_hour")
            || windowLower == "5h" || windowLower.contains("5_hour") || windowLower.contains("five")
            || displayLower.contains("5 hour") || displayLower.contains("five hour")
        let isWeekly = idLower.contains("weekly") || idLower.contains("7d") || idLower.contains("week")
            || windowLower.contains("week") || windowLower == "7d"
            || displayLower.contains("weekly") || displayLower.contains("7 day")

        let isThirdParty = idLower.hasPrefix("3p") || idLower.contains("third") || idLower.contains("claude") || idLower.contains("gpt")
            || groupLower.contains("claude") || groupLower.contains("gpt") || groupLower.contains("third")
        let isGemini = idLower.hasPrefix("gemini") || groupLower.contains("gemini")

        if isThirdParty {
            if isFiveHour { return "3p-5h" }
            if isWeekly { return "3p-weekly" }
        }
        if isGemini {
            if isFiveHour { return "gemini-5h" }
            if isWeekly { return "gemini-weekly" }
        }
        if !idLower.isEmpty { return sanitizeID(idLower) }
        let combined = [groupLower, windowLower.isEmpty ? displayLower : windowLower]
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return sanitizeID(combined.isEmpty ? "quota" : combined)
    }

    private static func durationSeconds(windowKind: String?, bucketID: String, bucket: [String: Any]) -> TimeInterval? {
        if let seconds = JSONValues.number(bucket["window_seconds"] ?? bucket["windowSeconds"]), seconds > 0 {
            return seconds
        }
        if let minutes = JSONValues.number(bucket["window_minutes"] ?? bucket["windowMinutes"]), minutes > 0 {
            return minutes * 60
        }
        let combined = ((windowKind ?? "") + " " + bucketID).lowercased()
        if combined.contains("5h") || combined.contains("five") { return 18_000 }
        if combined.contains("week") || combined.contains("7d") { return 604_800 }
        if combined.contains("24h") || combined.contains("daily") || combined.contains("day") { return 86_400 }
        return nil
    }

    private static func fallbackTitle(bucketID: String, groupName: String, displayName: String?, windowKind: String?) -> String {
        switch bucketID {
        case "gemini-5h": return "Gemini 5h"
        case "gemini-weekly": return "Gemini 7d"
        case "3p-5h": return "Claude/GPT 5h"
        case "3p-weekly": return "Claude/GPT 7d"
        default:
            let parts = [groupName, displayName ?? windowKind ?? ""].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return parts.isEmpty ? bucketID : parts.joined(separator: " · ")
        }
    }

    private static func extractPlan(from payload: [String: Any]) -> String? {
        for key in ["plan", "plan_name", "planName", "tier", "tier_name", "tierName", "subscription_tier", "subscriptionTier"] {
            if let text = payload[key] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if let dict = payload[key] as? [String: Any] {
                for nested in ["display_name", "displayName", "name", "id", "tier"] {
                    if let text = dict[nested] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return text
                    }
                }
            }
        }
        return nil
    }

    private static func extractCredits(from payload: [String: Any]) -> String? {
        for key in ["credits_balance", "creditsBalance", "model_credits", "modelCredits", "available_credits", "availableCredits"] {
            if let formatted = formatCredits(payload[key]) { return formatted }
        }
        if let credits = payload["credits"] as? [String: Any] {
            for key in ["balance", "remaining", "available", "amount"] {
                if let formatted = formatCredits(credits[key]) { return formatted }
            }
        } else if let formatted = formatCredits(payload["credits"]) {
            return formatted
        }
        return nil
    }

    private static func formatCredits(_ raw: Any?) -> String? {
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let value = JSONValues.number(raw) {
            if value == value.rounded() {
                return String(Int(value))
            }
            return String(format: "%.2f", value)
        }
        return nil
    }

    private static func sanitizeID(_ raw: String) -> String {
        let scalars = raw.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let collapsed = String(scalars)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "quota" : collapsed
    }

    private static func ordered(_ windows: [UsageWindow]) -> [UsageWindow] {
        let order = ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly", "gemini-pro", "gemini-flash"]
        return windows.sorted { lhs, rhs in
            let l = order.firstIndex(of: lhs.id) ?? 99
            let r = order.firstIndex(of: rhs.id) ?? 99
            if l != r { return l < r }
            return lhs.id < rhs.id
        }
    }
}
