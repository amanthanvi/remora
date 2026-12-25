import XCTest
@testable import Remora

@MainActor
final class ChatGPTOAuthTests: XCTestCase {
    func testAuthorizeURLUsesFixedLocalhostRedirect() throws {
        let url = try ChatGPTOAuth.buildAuthorizeURL(
            state: "state-123",
            codeChallenge: "challenge-456",
            redirectURI: "http://localhost:1455/auth/callback"
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "auth.openai.com")
        XCTAssertEqual(components.path, "/oauth/authorize")
        XCTAssertEqual(query["redirect_uri"], "http://localhost:1455/auth/callback")
        XCTAssertEqual(query["scope"], "openid profile email offline_access")
        XCTAssertEqual(query["codex_cli_simplified_flow"], "true")
    }

    func testAuthorizeURLLoggingRedactsStateAndCodeChallenge() throws {
        let state = "oauth-state-secret"
        let codeChallenge = "pkce-challenge-secret"
        let url = try ChatGPTOAuth.buildAuthorizeURL(
            state: state,
            codeChallenge: codeChallenge,
            redirectURI: "http://localhost:1455/auth/callback"
        )

        let sanitizedURL = try XCTUnwrap(
            URL(string: ChatGPTOAuth.sanitizedAuthorizeURLForLogging(url))
        )
        let components = try XCTUnwrap(
            URLComponents(url: sanitizedURL, resolvingAgainstBaseURL: false)
        )
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )

        XCTAssertEqual(query["state"], "<redacted>")
        XCTAssertEqual(query["code_challenge"], "<redacted>")
        XCTAssertFalse(sanitizedURL.absoluteString.contains(state))
        XCTAssertFalse(sanitizedURL.absoluteString.contains(codeChallenge))
    }

    func testValidateCallbackURLAcceptsLoopbackCallback() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:1455/auth/callback?code=abc&state=xyz"))

        let components = try ChatGPTOAuth.validateCallbackURL(url)

        XCTAssertEqual(components.path, "/auth/callback")
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })["code"],
            "abc"
        )
    }

    func testValidateCallbackURLRejectsCustomSchemeCallbacks() throws {
        let url = try XCTUnwrap(URL(string: "remoraauth://auth/callback?code=abc&state=xyz"))

        XCTAssertThrowsError(try ChatGPTOAuth.validateCallbackURL(url))
    }

    func testCallbackQueryItemsRejectDuplicateKeysInsteadOfTrapping() throws {
        let url = try XCTUnwrap(URL(string: "http://localhost:1455/auth/callback?code=first&code=second&state=xyz"))
        let components = try ChatGPTOAuth.validateCallbackURL(url)

        XCTAssertThrowsError(try ChatGPTOAuth.callbackQueryItems(from: components)) { error in
            guard case ChatGPTOAuthError.invalidCallbackURL = error else {
                return XCTFail("Expected invalidCallbackURL, got \(error)")
            }
        }
    }

    func testAuthorizationCodeChecksStateBeforeAnythingElse() throws {
        func authorizationCode(_ query: String) throws -> String {
            let url = try XCTUnwrap(URL(string: "http://localhost:1455/auth/callback?\(query)"))
            return try ChatGPTOAuth.authorizationCode(from: url, expectedState: "expected")
        }

        XCTAssertEqual(try authorizationCode("code=abc&state=expected"), "abc")
        for query in [
            "code=abc",
            "code=abc&state=other",
            "error=access_denied&error_description=Some%20text",
            "error=access_denied&error_description=Some%20text&state=other"
        ] {
            XCTAssertThrowsError(try authorizationCode(query)) { error in
                guard case ChatGPTOAuthError.stateMismatch = error else {
                    return XCTFail("\(query): expected stateMismatch, got \(error)")
                }
            }
        }
        XCTAssertThrowsError(
            try authorizationCode("error=access_denied&error_description=Denied&state=expected")
        ) { error in
            guard case ChatGPTOAuthError.oauthError("Denied") = error else {
                return XCTFail("Expected oauthError, got \(error)")
            }
        }
        XCTAssertThrowsError(try authorizationCode("state=expected")) { error in
            guard case ChatGPTOAuthError.missingAuthorizationCode = error else {
                return XCTFail("Expected missingAuthorizationCode, got \(error)")
            }
        }
    }

    func testTransientKeychainAvailabilityDetectionMatchesRelevantStatuses() {
        XCTAssertTrue(ChatGPTOAuthError.keychain(errSecInteractionNotAllowed).isTransientKeychainAvailabilityFailure)
        XCTAssertTrue(ChatGPTOAuthError.keychain(errSecNotAvailable).isTransientKeychainAvailabilityFailure)
        XCTAssertFalse(ChatGPTOAuthError.keychain(errSecItemNotFound).isTransientKeychainAvailabilityFailure)
        XCTAssertFalse(ChatGPTOAuthError.missingStoredTokens.isTransientKeychainAvailabilityFailure)
    }

    func testTokenBundlePreservesExistingRefreshTokenWhenRefreshResponseOmitsIt() throws {
        let idToken = jwt(claims: [
            "chatgpt_account_id": "acct_123",
            "chatgpt_plan_type": "plus"
        ])
        let accessToken = jwt(claims: [
            "chatgpt_account_id": "acct_123"
        ])

        let bundle = try ChatGPTOAuth.tokenBundle(
            from: [
                "access_token": accessToken,
                "id_token": idToken
            ],
            statusCode: 200,
            fallbackRefreshToken: "refresh_123"
        )

        XCTAssertEqual(bundle.refreshToken, "refresh_123")
        XCTAssertEqual(bundle.accountID, "acct_123")
        XCTAssertEqual(bundle.planType, "plus")
    }

    func testRefreshReplacesTheStoredLogin() async throws {
        let original = login(account: "acct_a", user: "user_1", refreshToken: "refresh_old")
        let refreshed = login(account: "acct_a", user: "user_1", refreshToken: "refresh_new")
        var stored: ChatGPTOAuthTokenBundle? = original

        let result = try await ChatGPTOAuth.loadStoredOrRefreshedTokens(
            load: { stored },
            exchange: { refreshToken in
                XCTAssertEqual(refreshToken, "refresh_old")
                return refreshed
            },
            save: { stored = $0 }
        )

        XCTAssertEqual(result, refreshed)
        XCTAssertEqual(stored, refreshed)
    }

    func testRefreshForAnotherAccountOrUserIsReportedAndNotSaved() async {
        let original = login(account: "acct_a", user: "user_1", refreshToken: "refresh_old")
        for response in [
            login(account: "acct_b", user: "user_1", refreshToken: "refresh_new"),
            login(account: "acct_a", user: "user_2", refreshToken: "refresh_new")
        ] {
            var stored: ChatGPTOAuthTokenBundle? = original
            do {
                _ = try await ChatGPTOAuth.loadStoredOrRefreshedTokens(
                    load: { stored },
                    exchange: { _ in response },
                    save: { stored = $0 }
                )
                XCTFail("Expected refreshAccountMismatch")
            } catch {
                guard case ChatGPTOAuthError.refreshAccountMismatch = error else {
                    return XCTFail("Expected refreshAccountMismatch, got \(error)")
                }
            }
            XCTAssertEqual(stored, original)
        }
    }

    func testLoginStoredDuringTheRefreshWins() async throws {
        let original = login(account: "acct_a", user: "user_1", refreshToken: "refresh_old")
        for newer in [
            login(account: "acct_b", user: "user_2", refreshToken: "refresh_b"),
            login(account: "acct_a", user: "user_2", refreshToken: "refresh_other_user"),
            login(account: "acct_a", user: "user_1", refreshToken: "refresh_newer")
        ] {
            var stored: ChatGPTOAuthTokenBundle? = original
            let result = try await ChatGPTOAuth.loadStoredOrRefreshedTokens(
                load: { stored },
                exchange: { _ in
                    stored = newer
                    return self.login(account: "acct_a", user: "user_1", refreshToken: "refresh_new")
                },
                save: { stored = $0 }
            )
            XCTAssertEqual(result, newer)
            XCTAssertEqual(stored, newer)
        }
    }

    func testSignOutDuringTheRefreshIsNotUndone() async {
        let original = login(account: "acct_a", user: "user_1", refreshToken: "refresh_old")
        var stored: ChatGPTOAuthTokenBundle? = original
        do {
            _ = try await ChatGPTOAuth.loadStoredOrRefreshedTokens(
                load: { stored },
                exchange: { _ in
                    stored = nil
                    return original
                },
                save: { stored = $0 }
            )
            XCTFail("Expected missingStoredTokens")
        } catch {
            guard case ChatGPTOAuthError.missingStoredTokens = error else {
                return XCTFail("Expected missingStoredTokens, got \(error)")
            }
        }
        XCTAssertNil(stored)
    }

    func testFailedRefreshFallsBackToTheStoredLogin() async throws {
        let original = login(account: "acct_a", user: "user_1", refreshToken: "refresh_old")
        let result = try await ChatGPTOAuth.loadStoredOrRefreshedTokens(
            load: { original },
            exchange: { _ in throw URLError(.notConnectedToInternet) },
            save: { _ in XCTFail("Nothing to save") }
        )
        XCTAssertEqual(result, original)
    }

    private func login(account: String, user: String, refreshToken: String) -> ChatGPTOAuthTokenBundle {
        ChatGPTOAuthTokenBundle(
            accessToken: "access",
            idToken: jwt(claims: ["chatgpt_account_id": account, "chatgpt_user_id": user]),
            refreshToken: refreshToken,
            accountID: account,
            planType: nil
        )
    }

    func testOAuthErrorBodyOmitsNonJSONTokenShapedResponse() {
        let leakedToken = "sk-proj-this-must-never-reach-diagnostics"

        let preview = ChatGPTOAuth.oauthErrorResponseMetadata("Bearer \(leakedToken)")

        XCTAssertEqual(preview, "<non-JSON response omitted>")
        XCTAssertFalse(preview.contains(leakedToken))
    }

    func testOAuthErrorBodyEmitsStructureWithoutAnyResponseValues() {
        let leakedRefreshToken = "refresh-token-this-must-never-reach-diagnostics"
        let leakedBearerToken = "sk-proj-this-must-also-be-redacted"
        let leakedBenignValue = "sk-proj-echoed-under-a-benign-key"
        let leakedNestedKey = "sk-proj-secret-used-as-a-json-key"
        let response = """
        {
          "error": "invalid_grant",
          "message": "\(leakedBenignValue)",
          "details": [
            {"refresh_token": "\(leakedRefreshToken)"},
            {"message": "Bearer \(leakedBearerToken)"},
            {"\(leakedNestedKey)": "invalid"}
          ]
        }
        """

        let preview = ChatGPTOAuth.oauthErrorResponseMetadata(response)

        XCTAssertTrue(preview.contains("JSON object response omitted"))
        XCTAssertFalse(preview.contains("invalid_grant"))
        XCTAssertFalse(preview.contains(leakedBenignValue))
        XCTAssertFalse(preview.contains(leakedRefreshToken))
        XCTAssertFalse(preview.contains(leakedBearerToken))
        XCTAssertFalse(preview.contains(leakedNestedKey))
    }

    func testOAuthResponseMetadataDoesNotExposeCredentialShapedTopLevelKeys() {
        let leakedKey = "sk-proj-secret-used-as-a-top-level-key"
        let response = "{\"error\":\"invalid_grant\",\"\(leakedKey)\":\"invalid\"}"
        let data = Data(response.utf8)

        let keys = ChatGPTOAuth.jsonObjectKeys(data)
        let preview = ChatGPTOAuth.oauthErrorResponseMetadata(response)

        XCTAssertEqual(keys, ["<other>", "error"])
        XCTAssertFalse(keys.joined().contains(leakedKey))
        XCTAssertFalse(preview.contains(leakedKey))
    }

    func testOAuthResponseMetadataRejectsJSONWithTrailingSecretMaterial() {
        let leakedToken = "sk-proj-trailing-material-must-be-omitted"
        let responses = [
            "{\"error\":\"invalid_grant\"} \(leakedToken)",
            "[{\"error\":\"invalid_grant\"}] \(leakedToken)",
            "\"invalid_grant\" \(leakedToken)"
        ]

        for response in responses {
            let preview = ChatGPTOAuth.oauthErrorResponseMetadata(response)

            XCTAssertEqual(preview, "<non-JSON response omitted>")
            XCTAssertFalse(preview.contains(leakedToken))
        }
    }

    func testOAuthResponseMetadataRejectsLenientJSONExtensions() {
        let responses = [
            "{error:\"invalid_grant\"}",
            "{\"error\":'invalid_grant'}",
            "{\"error\":\"invalid_grant\",}",
            "[1,]"
        ]

        for response in responses {
            XCTAssertEqual(
                ChatGPTOAuth.oauthErrorResponseMetadata(response),
                "<non-JSON response omitted>"
            )
        }
    }

    func testOAuthResponseMetadataRejectsCaseVariantLiteralsAndRawStringControls() {
        let responses = [
            "{\"error\":TRUE}",
            "[False]",
            "{\"nested\":{\"value\":NULL}}",
            "{\"error\":\"line one\nline two\"}",
            "{\"nested\":[\"before\u{0001}after\"]}"
        ]

        for response in responses {
            XCTAssertEqual(
                ChatGPTOAuth.oauthErrorResponseMetadata(response),
                "<non-JSON response omitted>"
            )
            XCTAssertTrue(ChatGPTOAuth.jsonObjectKeys(Data(response.utf8)).isEmpty)
        }
    }

    private func jwt(claims: [String: String]) -> String {
        let header = ["alg": "none", "typ": "JWT"]
        let encoder = JSONEncoder()
        let headerData = try! encoder.encode(header)
        let payloadData = try! encoder.encode(claims)
        return [
            headerData.base64URLEncodedString(),
            payloadData.base64URLEncodedString(),
            ""
        ].joined(separator: ".")
    }
}

final class LLogTests: XCTestCase {
    func testReleaseRenderingOnlyIncludesAllowlistedOperationalMetadata() {
        let rendered = LLog.render(
            message: "request failed",
            fields: [
                "operation": "send_message",
                "error_domain": "NSURLErrorDomain",
                "error_code": -1009,
                "status": 503,
                "server_id": "server-secret",
                "thread_id": "thread-secret",
                "cursor": "cursor-secret",
                "state": "oauth-state-secret",
                "error_description": "raw error secret"
            ],
            payloadJson: #"{"token":"payload-secret"}"#,
            policy: .release
        )

        XCTAssertEqual(
            rendered,
            #"request failed fields={"error_code":-1009,"error_domain":"NSURLErrorDomain","operation":"send_message","status":503}"#
        )
        XCTAssertFalse(rendered.contains("server-secret"))
        XCTAssertFalse(rendered.contains("thread-secret"))
        XCTAssertFalse(rendered.contains("cursor-secret"))
        XCTAssertFalse(rendered.contains("oauth-state-secret"))
        XCTAssertFalse(rendered.contains("raw error secret"))
        XCTAssertFalse(rendered.contains("payload-secret"))
    }

    func testReleaseRenderingRejectsUnstructuredValuesForStringMetadata() {
        let rendered = LLog.render(
            message: "request failed",
            fields: [
                "operation": "send message for account@example.com",
                "error_domain": "secret\nvalue",
                "error_code": 7
            ],
            payloadJson: nil,
            policy: .release
        )

        XCTAssertEqual(rendered, #"request failed fields={"error_code":7}"#)
    }

    func testDiagnosticRenderingPreservesFieldsAndPayload() {
        let rendered = LLog.render(
            message: "request failed",
            fields: [
                "thread_id": "thread-debug",
                "error_description": "debug description"
            ],
            payloadJson: #"{"detail":"debug payload"}"#,
            policy: .diagnostic
        )

        XCTAssertTrue(rendered.contains("thread-debug"))
        XCTAssertTrue(rendered.contains("debug description"))
        XCTAssertTrue(rendered.contains("debug payload"))
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
