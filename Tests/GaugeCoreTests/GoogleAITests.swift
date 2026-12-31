import XCTest
@testable import GaugeCore

final class GoogleAITests: XCTestCase {
    let moment = Date(timeIntervalSince1970: 1_790_000_000)
    func data(_ text: String) -> Data { Data(text.utf8) }

    func testParseAgyUsageJSONWithGroupsCreditsAndEpochReset() throws {
        let json = data("""
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "duration_seconds": 0.4,
          "num_turns": 0,
          "command": {
            "name": "usage",
            "data": {
              "plan": "google_ai_pro",
              "email": "dev@example.com",
              "credits": { "balance": 250 },
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0.70,
                      "reset_time": "2026-10-28T08:29:53Z"
                    },
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.43,
                      "reset_time": "2026-10-21T13:29:53Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-5h",
                      "window": "5h",
                      "remaining_fraction": 1.0,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """)
        let parsed = try XCTUnwrap(GoogleAIUsageParser.parseAgyJSON(json, capturedAt: moment))
        XCTAssertEqual(parsed.plan, "google_ai_pro")
        XCTAssertEqual(parsed.accountLabel, "dev@example.com")
        XCTAssertEqual(parsed.creditsBalance, "250")
        XCTAssertEqual(parsed.windows.map(\.id), ["gemini-5h", "gemini-weekly", "3p-5h"])
        XCTAssertEqual(parsed.windows[0].remainingPercent, 43, accuracy: 0.01)
        XCTAssertEqual(parsed.windows[0].windowSeconds, 18_000)
        XCTAssertNotNil(parsed.windows[0].resetAt)
        XCTAssertEqual(parsed.windows[1].remainingPercent, 70, accuracy: 0.01)
        XCTAssertEqual(parsed.windows[1].windowSeconds, 604_800)
        XCTAssertEqual(parsed.windows[2].remainingPercent, 100, accuracy: 0.01)
        XCTAssertNil(parsed.windows[2].resetAt)
    }

    func testParseAgyProto3OmittedZeroFractionOnExhaustedBucket() throws {
        let futureReset = ISO8601DateFormatter().string(from: moment.addingTimeInterval(3600))
        let json = data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "reset_time": "\(futureReset)"
                    }
                  ]
                }
              ]
            }
          }
        }
        """)
        let parsed = try XCTUnwrap(GoogleAIUsageParser.parseAgyJSON(json, capturedAt: moment))
        XCTAssertEqual(parsed.windows.first?.id, "gemini-5h")
        XCTAssertEqual(parsed.windows.first?.remainingPercent ?? -1, 0, accuracy: 0.01)
    }

    func testParseGeminiCLIRetrieveUserQuotaAggregatesProAndFlash() throws {
        let json = data("""
        {
          "buckets": [
            {"modelId": "gemini-2.5-pro", "remainingFraction": 0.65, "resetTime": "2026-10-22T00:00:00Z"},
            {"modelId": "gemini-3-pro-preview", "remainingFraction": 0.40, "resetTime": "2026-10-22T01:00:00Z"},
            {"modelId": "gemini-2.5-flash", "remainingFraction": 0.90, "resetTime": "2026-10-22T02:00:00Z"},
            {"modelId": "gemini-2.5-flash-lite", "remainingFraction": 0.85, "resetTime": "2026-10-22T03:00:00Z"}
          ]
        }
        """)
        let parsed = try XCTUnwrap(GoogleAIUsageParser.parseQuotaAPI(json, capturedAt: moment))
        XCTAssertEqual(parsed.windows.map(\.id), ["gemini-pro", "gemini-flash"])
        XCTAssertEqual(parsed.windows[0].remainingPercent, 40, accuracy: 0.01)
        XCTAssertEqual(parsed.windows[1].remainingPercent, 85, accuracy: 0.01)
        XCTAssertEqual(parsed.windows[0].windowSeconds, 86_400)
    }

    func testOAuthReaderParsesReadyExpiredAndAPIKey() {
        let payload = Data(#"{"sub":"12345","email":"user@example.com"}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let jwt = "eyJhbGciOiJSUzI1NiJ9.\(payload).sig"
        let futureMs = Int64((moment.timeIntervalSince1970 + 3600) * 1000)
        let pastMs = Int64((moment.timeIntervalSince1970 - 600) * 1000)

        let ready = GoogleAIOAuthReader.parseCredentials(
            data(#"{"access_token":"ya29.test","id_token":"\#(jwt)","expiry_date":\#(futureMs)}"#),
            now: moment
        )
        guard case .ready(let session) = ready else { return XCTFail("Expected ready session") }
        XCTAssertEqual(session.accessToken, "ya29.test")
        XCTAssertEqual(session.email, "user@example.com")
        XCTAssertEqual(session.subject, "12345")

        let expired = GoogleAIOAuthReader.parseCredentials(
            data(#"{"access_token":"ya29.old","id_token":"\#(jwt)","expiry_date":\#(pastMs)}"#),
            now: moment
        )
        guard case .expired = expired else { return XCTFail("Expected expired session") }

        let apiKeySettings = data(#"{"selectedAuthType":"gemini-api-key"}"#)
        XCTAssertTrue(GoogleAIOAuthReader.usesAPIKey(apiKeySettings))
        XCTAssertEqual(GoogleAIOAuthReader.parseCredentials(data("{}"), settingsData: apiKeySettings, now: moment), .apiKeyOnly)
    }

    func testLoaderPrefersAgyAndFallsBackToGeminiCLI() async {
        let agyParsed = GoogleAIParsed(
            plan: "google_ai_pro",
            accountLabel: "agy@example.com",
            accountIdentity: AccountIdentity.fingerprint("google:agy@example.com"),
            windows: [UsageWindow(id: "gemini-5h", title: "Gemini 5h", usedPercent: 25, resetAt: moment.addingTimeInterval(3600), windowSeconds: 18_000)],
            creditsBalance: "100",
            note: nil,
            capturedAt: moment
        )
        let agyAccount = await GoogleAIAccountLoader.load(dependencies: .init(
            findAgy: { URL(fileURLWithPath: "/Applications/Gemini.app/Contents/Helpers/agy") },
            runAgy: { _ in .success(agyParsed) },
            loadOAuth: { .missing },
            fetchQuota: { _ in XCTFail("Should not call OAuth when agy succeeds"); throw UsageClientError.unrecognized }
        ))
        XCTAssertEqual(agyAccount.id, "google")
        XCTAssertEqual(agyAccount.name, "Google AI")
        XCTAssertEqual(agyAccount.menuTitle, "Gemini")
        XCTAssertEqual(agyAccount.plan, "Pro")
        XCTAssertEqual(agyAccount.state, .current)
        XCTAssertEqual(agyAccount.windows.first?.remainingPercent, 75)

        let cliParsed = GoogleAIParsed(
            plan: "free-tier",
            accountLabel: "cli@example.com",
            accountIdentity: nil,
            windows: [UsageWindow(id: "gemini-pro", title: "Gemini Pro", usedPercent: 10, resetAt: moment.addingTimeInterval(7200), windowSeconds: 86_400)],
            creditsBalance: nil,
            note: nil,
            capturedAt: moment
        )
        let fallbackAccount = await GoogleAIAccountLoader.load(dependencies: .init(
            findAgy: { URL(fileURLWithPath: "/Applications/Gemini.app/Contents/Helpers/agy") },
            runAgy: { _ in .failure(.notSignedIn) },
            loadOAuth: { .ready(.init(accessToken: "ya29.cli", email: "cli@example.com", subject: "sub-1", projectID: nil)) },
            fetchQuota: { _ in cliParsed }
        ))
        XCTAssertEqual(fallbackAccount.state, .current)
        XCTAssertEqual(fallbackAccount.plan, "Free")
        XCTAssertEqual(fallbackAccount.windows.first?.id, "gemini-pro")

        let needsSignIn = await GoogleAIAccountLoader.load(dependencies: .init(
            findAgy: { URL(fileURLWithPath: "/Applications/Gemini.app/Contents/Helpers/agy") },
            runAgy: { _ in .failure(.notSignedIn) },
            loadOAuth: { .missing },
            fetchQuota: { _ in throw UsageClientError.unrecognized }
        ))
        XCTAssertEqual(needsSignIn.state, .failed)
        XCTAssertEqual(needsSignIn.status, L10n.s(.googleSignInRequired))
    }

    func testAgyErrorClassificationAndRefreshPolicyGating() {
        XCTAssertEqual(
            GoogleAIAgyClient.classifyError(stdout: Data(), stderr: Data("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.".utf8)),
            .notSignedIn
        )
        XCTAssertEqual(
            GoogleAIAgyClient.classifyError(stdout: Data("Not available when using a Gemini API key. Check aistudio.google.com".utf8), stderr: Data()),
            .apiKeyOnly
        )

        let reset = moment.addingTimeInterval(3600)
        let exhausted = ProviderAccount(
            id: "google", name: "Google AI", menuTitle: "Gemini", plan: "Pro", accountLabel: nil,
            windows: [UsageWindow(id: "gemini-5h", title: "Gemini 5h", usedPercent: 100, resetAt: reset, windowSeconds: 18_000)],
            status: "official", capturedAt: moment, creditsBalance: nil, note: nil
        )
        XCTAssertEqual(RefreshPolicy.resumeAt(exhausted, now: moment), reset.addingTimeInterval(20))

        let partiallyAvailable = ProviderAccount(
            id: "google", name: "Google AI", menuTitle: "Gemini", plan: "Pro", accountLabel: nil,
            windows: [
                UsageWindow(id: "gemini-5h", title: "Gemini 5h", usedPercent: 100, resetAt: reset, windowSeconds: 18_000),
                UsageWindow(id: "3p-5h", title: "Claude/GPT 5h", usedPercent: 20, resetAt: reset, windowSeconds: 18_000)
            ],
            status: "official", capturedAt: moment, creditsBalance: nil, note: nil
        )
        XCTAssertNil(RefreshPolicy.resumeAt(partiallyAvailable, now: moment))
    }

    func testGoogleAIFindExecutableSearchesStandardPaths() {
        let found = GoogleAIAgyClient.findExecutable(
            environment: ["PATH": "/usr/bin:/bin"],
            home: URL(fileURLWithPath: "/Users/test"),
            isExecutable: { $0 == "/Applications/Gemini.app/Contents/Helpers/agy" }
        )
        XCTAssertEqual(found?.path, "/Applications/Gemini.app/Contents/Helpers/agy")
    }
}
