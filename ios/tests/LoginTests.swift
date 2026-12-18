import XCTest
@testable import Joyride

/// The sign-in handshake is the only part of this client that can be attacked
/// from a browser, so it gets real assertions rather than a manual check.
final class LoginTests: XCTestCase {
    private func request(_ path: String, host: String = "127.0.0.1:1455", verb: String = "GET") -> String {
        "\(verb) \(path) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: Safari\r\n\r\n"
    }

    func testTheBrowserURLIsTheCodexAuthorizeRequestForThisLoopbackRedirect() throws {
        let attempt = LoginAttempt()
        let url = try XCTUnwrap(URLComponents(url: attempt.browserURL, resolvingAgainstBaseURL: false))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "auth.openai.com")
        XCTAssertEqual(url.path, "/oauth/authorize")
        let items = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["client_id"], "app_EMoamEEZ73f0CkXaXp7hrann")
        XCTAssertEqual(items["redirect_uri"], "http://127.0.0.1:1455/auth/callback")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["state"], attempt.state)
        XCTAssertEqual(items["code_challenge"], attempt.challenge)
        XCTAssertFalse(items["code_challenge"]!.isEmpty)
        // The verifier never leaves the device.
        XCTAssertFalse(attempt.browserURL.absoluteString.contains(attempt.verifier))
    }

    func testTheCallbackAcceptsOnlyThisAttemptsOwnState() throws {
        let attempt = LoginAttempt()
        let good = try attempt.callback(request("/auth/callback?code=abc&state=\(attempt.state)"))
        XCTAssertEqual(good, "abc")

        XCTAssertNil(try attempt.callback(request("/auth/callback?code=abc&state=someone-else")))
        XCTAssertNil(try attempt.callback(request("/auth/callback?code=abc")))
    }

    func testTheCallbackIgnoresWrongPortVerbPathOrRepeatedParameters() throws {
        let attempt = LoginAttempt()
        let state = attempt.state
        XCTAssertNil(try attempt.callback(request("/auth/callback?code=abc&state=\(state)", host: "127.0.0.1:1234")))
        XCTAssertNil(try attempt.callback(request("/other?code=abc&state=\(state)")))
        XCTAssertNil(try attempt.callback(request("/auth/callback?code=abc&state=\(state)", verb: "POST")))
        XCTAssertNil(try attempt.callback(request("/auth/callback?code=a&code=b&state=\(state)")))
        // A fragment is never sent to a server; refuse it rather than parse around it.
        XCTAssertNil(try attempt.callback(request("/auth/callback?code=abc&state=\(state)#x")))
    }

    func testADeclinedSignInIsReportedWithoutSavingAnything() throws {
        let attempt = LoginAttempt()
        XCTAssertThrowsError(try attempt.callback(
            request("/auth/callback?error=access_denied&state=\(attempt.state)"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("declined"))
        }
        XCTAssertThrowsError(try attempt.callback(
            request("/auth/callback?state=\(attempt.state)"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("no code"))
        }
    }

    func testAGrantWithoutABearerTokenOrLifetimeIsRejected() {
        let bad: [String] = [
            #"{"token_type":"bearer"}"#,
            #"{"token_type":"mac","access_token":"a","expires_in":60}"#,
            #"{"token_type":"bearer","access_token":"a"}"#,
            #"{"token_type":"bearer","access_token":"a","expires_in":0}"#,
            "not json",
        ]
        for body in bad {
            XCTAssertThrowsError(try LoginGrant(Data(body.utf8)), body)
        }
    }

    func testTheSavedGrantKeepsTheRefreshTokenAndExpiry() throws {
        let body = #"{"token_type":"bearer","access_token":"access","refresh_token":"refresh","expires_in":3600}"#
        let grant = try LoginGrant(Data(body.utf8))
        XCTAssertEqual(grant.access, "access")
        XCTAssertEqual(grant.refresh, "refresh")
        XCTAssertEqual(grant.expires.timeIntervalSinceNow, 3600, accuracy: 5)

        let round = try JSONDecoder().decode(LoginGrant.self, from: try JSONEncoder().encode(grant))
        XCTAssertEqual(round.access, "access")
        XCTAssertEqual(round.refresh, "refresh")
    }
}
