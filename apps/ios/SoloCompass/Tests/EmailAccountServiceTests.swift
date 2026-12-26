import CoreFoundation
import CryptoKit
import XCTest
@testable import SoloCompass

@MainActor
final class EmailAccountServiceTests: XCTestCase {
    private let userID = "11111111-2222-4333-8444-555555555555"

    private final class SessionBox {
        var session: SupabaseClient.Session?
        var identity: EmailAccountService.Identity?
        var acceptsWrites = true
    }

    private func testTransport() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func service(_ box: SessionBox = SessionBox(), firstParty: Bool = false) -> EmailAccountService {
        EmailAccountService(transport: testTransport(), firstPartyAuth: firstParty,
            config: { URL(string: "https://auth.example.test").map { ($0, "public-test-key") } },
            readSession: { box.session }, saveSession: { box.session = $0; return box.acceptsWrites },
            clearSession: { box.session = nil }, loadIdentity: { box.identity },
            saveIdentity: { box.identity = $0; return box.acceptsWrites })
    }

    private func authResponse(email: String = "traveler@example.test", confirmed: Bool = true, id: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["access_token": "synthetic-access", "refresh_token": "synthetic-refresh",
            "expires_in": 3600, "user": ["id": id ?? userID, "email": email, "is_anonymous": false,
            "email_confirmed_at": confirmed ? ("2026-10-24T00:00:00Z" as Any) : NSNull()]])
    }

    private func footprintCloudKey(for owner: String) -> String {
        let scope = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        return "footprints.v1.\(scope).cloud"
    }

    func testPrivatePairingDoesNotReplayRejectedTicketOrSendPassword() async throws {
        let account = service(firstParty: true)
        let origin = try XCTUnwrap(URL(string: "https://pair-test.ts.net:19487"))
        let ticket = String(repeating: "a", count: 43)
        let settings = Data(#"{"account_provider":"roamorrow","private_server":true,"protocol":1}"#.utf8)
        AccountTestURLProtocol.reset([(200, settings), (401, Data())])
        do {
            try await account.connectPrivate(origin, password: "unused", ticket: ticket)
            XCTFail("An expired ticket must not sign in")
        } catch EmailAccountService.Failure.rejected {}
        let requests = AccountTestURLProtocol.requests
        XCTAssertEqual(requests.compactMap(\.httpMethod), ["GET", "POST"])
        XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/auth/v1/settings", "/auth/v1/token"])
        let body = try XCTUnwrap(requests.last?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["ticket": ticket])
        XCTAssertNil(account.identity)
        XCTAssertFalse(account.isWorking)
    }

    func testPrivatePairingChecksServerBeforeSendingCredentials() async throws {
        let account = service(firstParty: true)
        let origin = try XCTUnwrap(URL(string: "https://pair-test.ts.net:19487"))
        let settings = Data(#"{"account_provider":"roamorrow","private_server":false,"protocol":1}"#.utf8)
        AccountTestURLProtocol.reset([(200, settings)])
        do {
            try await account.connectPrivate(origin, password: "unused", ticket: nil)
            XCTFail("Managed servers cannot accept a private login")
        } catch EmailAccountService.Failure.unavailable {}
        XCTAssertEqual(AccountTestURLProtocol.requests.compactMap(\.httpMethod), ["GET"])
        XCTAssertNil(account.identity)
        XCTAssertFalse(account.isWorking)
    }

    func testCheckIslandUnregisterUsesOnlyDepartingOriginAndToken() async throws {
        let origin = try XCTUnwrap(URL(string: "https://departing.example.test"))
        let client = DailyBriefClient(account: service(firstParty: true), baseURL: origin,
                                      fixed: true, transport: testTransport())
        AccountTestURLProtocol.reset([(204, Data())])
        try await client.dropCheckActivity(activityID: UUID().uuidString, departingToken: "synthetic-departing")
        XCTAssertEqual(AccountTestURLProtocol.requests.count, 1)
        let request = try XCTUnwrap(AccountTestURLProtocol.requests.first)
        XCTAssertEqual(request.url?.host, origin.host)
        XCTAssertEqual(request.url?.path, "/v1/harness/companion-checks/activity/unregister")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-departing")
    }

    func testFirstPartySignOutKeepsLegacyBearerLocal() async {
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "legacy-bearer", refreshToken: "legacy-refresh",
                            expiresAt: Date().addingTimeInterval(3_600))
        let account = service(box, firstParty: true)
        AccountTestURLProtocol.reset([])

        // A legacy bearer cannot restore a first-party identity, even if
        // its local expiration is still in the future.
        XCTAssertNil(account.identity)
        do {
            _ = try await account.accessToken()
            XCTFail("A legacy bearer must never authorize first-party requests")
        } catch EmailAccountService.Failure.reauthenticationRequired {
        } catch { XCTFail("Unexpected legacy credential error: \(error)") }
        await account.signOut()

        XCTAssertNil(account.identity)
        XCTAssertNil(box.session)
        XCTAssertTrue(AccountTestURLProtocol.requests.isEmpty)
    }

    private func firstPartySession(expired: Bool = false) -> SessionBox {
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "rm_account_access_previous",
                            refreshToken: "rm_account_refresh_previous", expiresAt: expired ? .distantPast : .distantFuture)
        return box
    }

    private func renewalResponse() throws -> Data {
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: authResponse()) as? [String: Any])
        var firstParty = payload
        firstParty["access_token"] = "rm_account_access_renewed"
        firstParty["refresh_token"] = "rm_account_refresh_renewed"
        return try JSONSerialization.data(withJSONObject: firstParty)
    }

    private func relay(using account: EmailAccountService) throws -> AIService {
        let origin = try XCTUnwrap(URL(string: "https://roamorrow.example.test"))
        return AIService(session: testTransport(), relay: .init(origin: origin, account: { account }))
    }

    func testRejectedFirstPartyRefreshPreservesOwnerAndOffersSameAccountSignIn() async throws {
        let box = firstPartySession(expired: true)
        let account = service(box, firstParty: true)
        AccountTestURLProtocol.reset([(401, Data()), (200, try renewalResponse())])
        let identityGeneration = account.identityGeneration

        for _ in 0..<2 {
            do { _ = try await account.accessToken(); XCTFail("The rejected session returned a bearer") }
            catch EmailAccountService.Failure.reauthenticationRequired { }
        }

        XCTAssertTrue(account.needsFirstPartyReauthentication)
        XCTAssertEqual(account.identity?.userID, userID)
        XCTAssertEqual(box.session?.userId, userID)
        XCTAssertEqual(account.identityGeneration, identityGeneration)
        XCTAssertEqual(AccountTestURLProtocol.requests.count, 1)

        try await account.signIn(email: "traveler@example.test", password: "synthetic", reauthenticate: true)
        XCTAssertFalse(account.needsFirstPartyReauthentication)
        XCTAssertEqual(account.identity?.userID, userID)
        let token = try await account.accessToken()
        XCTAssertEqual(token, "rm_account_access_renewed")
    }

    func testFirstPartyRefreshTemporaryFailureKeepsTheSessionEligibleForRetry() async throws {
        let account = service(firstPartySession(expired: true), firstParty: true)
        AccountTestURLProtocol.reset([(429, Data()), (503, Data()), (200, try renewalResponse())])

        for _ in 0..<2 {
            do { _ = try await account.accessToken(); XCTFail("Expected temporary refresh failure") }
            catch EmailAccountService.Failure.unavailable { }
            XCTAssertFalse(account.needsFirstPartyReauthentication)
        }

        let token = try await account.accessToken()
        XCTAssertEqual(token, "rm_account_access_renewed")
        XCTAssertEqual(AccountTestURLProtocol.requests.count, 3)
    }

    func testCurrentFirstPartyModel401OffersSignInForBothTransports() async throws {
        for streaming in [false, true] {
            let account = service(firstPartySession(), firstParty: true)
            let service = try relay(using: account)
            AccountTestURLProtocol.reset([(401, Data())])
            let messages: [VoiceAgentSession.Message] = [.init(role: .user, content: "Hello")]

            do {
                if streaming {
                    for try await _ in service.sendAgentMessageStreaming(messages: messages, tools: []) {
                        XCTFail("An unauthorized stream produced a reply")
                    }
                } else { _ = try await service.sendAgentMessage(messages: messages, tools: []) }
                XCTFail("An unauthorized reply did not trigger sign-in")
            } catch AIService.AIError.authenticationRequired { }
            XCTAssertTrue(account.needsFirstPartyReauthentication)
            XCTAssertEqual(account.identity?.userID, userID)
            let request = try XCTUnwrap(AccountTestURLProtocol.requests.first)
            XCTAssertEqual(request.url?.path, "/v1/harness/model/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer rm_account_access_previous")
        }
    }

    func testLateModel401DoesNotRejectAReplacementSession() async throws {
        let account = service(firstPartySession(), firstParty: true)
        let service = try relay(using: account)
        AccountTestURLProtocol.reset([(401, Data()), (200, try renewalResponse())])
        let started = expectation(description: "Old relay request started")
        AccountTestURLProtocol.holdNext(started: started)
        let pending = Task { try await service.sendAgentMessage(messages: [.init(role: .user, content: "Hello")], tools: []) }
        await fulfillment(of: [started], timeout: 3)

        do { try await account.signIn(email: "traveler@example.test", password: "synthetic", reauthenticate: true) }
        catch { AccountTestURLProtocol.releaseHeld(); throw error }
        AccountTestURLProtocol.releaseHeld()

        do { _ = try await pending.value; XCTFail("The old reply survived reauthentication") }
        catch is CancellationError { }
        XCTAssertFalse(account.needsFirstPartyReauthentication)
        let token = try await account.accessToken()
        XCTAssertEqual(token, "rm_account_access_renewed")
    }

    func testFirstPartyRelayDropsOversizedHistoryAsWholeTurns() async throws {
        let model = try relay(using: service(firstPartySession(), firstParty: true))
        AccountTestURLProtocol.reset([(200, Data(#"{"choices":[{"message":{"content":"A reply"}}]}"#.utf8))])
        let messages: [VoiceAgentSession.Message] = [
            .init(role: .system, content: "Instructions"),
            .init(role: .user, content: String(repeating: "旅", count: 70_000)),
            .init(role: .assistant, toolCalls: [.init(id: "old", name: "search_places", argumentsJSON: "{}")]),
            .init(role: .tool, content: "old receipt", toolCallId: "old"),
            .init(role: .assistant, content: "old answer"),
            .init(role: .user, content: "Recent question"),
            .init(role: .assistant, content: "Recent answer"),
            .init(role: .system, content: "Current geographic scope"),
            .init(role: .user, content: "Current question"),
            .init(role: .assistant, toolCalls: [.init(id: "current", name: "search_places", argumentsJSON: "{}")]),
            .init(role: .tool, content: "Current receipt", toolCallId: "current"),
        ]

        _ = try await model.sendAgentMessage(messages: messages, tools: [])

        let data = try XCTUnwrap(AccountTestURLProtocol.requests.first?.httpBody)
        XCTAssertLessThanOrEqual(data.count, 192 * 1024)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["role"] as? String }, ["system", "user", "assistant", "system", "user", "assistant", "tool"])
        XCTAssertEqual(rows[0]["content"] as? String, "Instructions")
        XCTAssertTrue((rows[1]["content"] as? String)?.contains("Recent question") == true)
        XCTAssertEqual(rows[3]["content"] as? String, "Current geographic scope")
        XCTAssertTrue((rows[4]["content"] as? String)?.contains("Current question") == true)
        let calls = try XCTUnwrap(rows[5]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.first?["id"] as? String, "current")
        XCTAssertEqual(rows[6]["tool_call_id"] as? String, "current")
    }

    func testFirstPartyRelayAppliesMessageCountLimitToCompleteTurns() async throws {
        let model = try relay(using: service(firstPartySession(), firstParty: true))
        AccountTestURLProtocol.reset([(200, Data(#"{"choices":[{"message":{"content":"A reply"}}]}"#.utf8))])
        var messages: [VoiceAgentSession.Message] = [.init(role: .system, content: "Instructions")]
        for index in 0..<49 {
            messages.append(.init(role: .user, content: "Earlier question \(index)"))
            messages.append(.init(role: .assistant, content: "Earlier answer \(index)"))
        }
        messages.append(.init(role: .user, content: "Current question"))

        _ = try await model.sendAgentMessage(messages: messages, tools: [])

        let data = try XCTUnwrap(AccountTestURLProtocol.requests.first?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 96)
        XCTAssertTrue((rows[1]["content"] as? String)?.contains("Earlier question 2") == true)
        XCTAssertEqual(rows[2]["content"] as? String, "Earlier answer 2")
        XCTAssertTrue((rows.last?["content"] as? String)?.contains("Current question") == true)
    }

    func testFirstPartyRelayRejectsAnOversizedCurrentMessageWithoutCallingServer() async throws {
        let model = try relay(using: service(firstPartySession(), firstParty: true))
        AccountTestURLProtocol.reset([])
        let messages: [VoiceAgentSession.Message] = [
            .init(role: .user, content: "Old context"),
            .init(role: .user, content: String(repeating: "旅", count: 70_000)),
        ]

        for streaming in [false, true] {
            do {
                if streaming {
                    for try await _ in model.sendAgentMessageStreaming(messages: messages, tools: []) {
                        XCTFail("The oversized stream produced a reply")
                    }
                } else { _ = try await model.sendAgentMessage(messages: messages, tools: []) }
                XCTFail("The current input was accepted after exceeding the relay limit")
            } catch AIService.AIError.inputTooLarge { }
        }
        XCTAssertTrue(AccountTestURLProtocol.requests.isEmpty)
    }

    func testUncheckedReloginDisablesPreviouslyEnabledFootprintSyncBeforeAdmission() async throws {
        let suite = "footprint-sign-in-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = footprintCloudKey(for: userID)
        defaults.set(true, forKey: key)
        let box = SessionBox()
        let account = service(box)
        AccountTestURLProtocol.reset([(200, try authResponse())])

        try await account.signIn(email: "traveler@example.test", password: "synthetic", prepareNewAccount: { owner in
            XCTAssertNil(account.identity)
            XCTAssertNil(box.session)
            XCTAssertNil(box.identity)
            XCTAssertEqual(owner, self.userID)
            try FootprintRecorder.saveSignInCloudPreference(false, owner: owner, applicationID: suite as CFString)
        })

        XCTAssertEqual(account.identity?.userID, userID)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
    }

    func testFailedAccountPreparationPreventsPersistentAdmission() async throws {
        let box = SessionBox()
        let account = service(box)
        AccountTestURLProtocol.reset([(200, try authResponse())])

        do {
            try await account.signIn(email: "traveler@example.test", password: "synthetic", prepareNewAccount: { _ in
                throw EmailAccountService.Failure.storage
            })
            XCTFail("Sign-in succeeded after the owner's preference failed to persist")
        } catch EmailAccountService.Failure.storage {
            XCTAssertNil(account.identity)
            XCTAssertNil(box.session)
            XCTAssertNil(box.identity)
        }
    }

    func testCheckedSocialSignInEnablesFootprintSyncOnlyForTheVerifiedAccount() async throws {
        let suite = "footprint-sign-in-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let nextOwner = "A1111111-2222-4333-8444-555555555555"
        let originalKey = footprintCloudKey(for: userID)
        let nextKey = footprintCloudKey(for: nextOwner)
        defaults.set(false, forKey: originalKey)
        let account = service()
        AccountTestURLProtocol.reset([(200, try authResponse()), (200, Data())])
        try await account.signIn(email: "traveler@example.test", password: "synthetic")
        await account.signOut()
        let callback = try XCTUnwrap(URL(string: "solocompass://account-sign-in?code=synthetic"))
        let settings = Data(#"{"external":{"google":true}}"#.utf8)
        AccountTestURLProtocol.reset([(200, settings), (200, try authResponse(email: "other@example.test", id: nextOwner))])

        try await account.signIn(provider: .google, prepareNewAccount: { owner in
            XCTAssertNil(account.identity)
            XCTAssertEqual(owner, nextOwner)
            try FootprintRecorder.saveSignInCloudPreference(true, owner: owner, applicationID: suite as CFString)
        }) { _ in callback }

        XCTAssertEqual(account.identity?.userID, nextOwner)
        XCTAssertEqual(defaults.object(forKey: nextKey) as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: originalKey) as? Bool, false)
    }

    func testSocialSignInExchangesBoundPKCECodeAndStoresVerifiedIdentity() async throws {
        for provider in [EmailAccountService.Provider.google, .apple] {
            AccountTestURLProtocol.reset([(200, Data(#"{"external":{"google":true,"apple":true}}"#.utf8)), (200, try authResponse())])
            let box = SessionBox()
            let account = service(box)
            var challenge: String?
            try await account.signIn(provider: provider) { url in
                let request = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                XCTAssertEqual(request.host, "auth.example.test")
                XCTAssertEqual(request.path, "/auth/v1/authorize")
                let queryItems = try XCTUnwrap(request.queryItems)
                let params = Dictionary(uniqueKeysWithValues: queryItems.map { ($0.name, $0.value ?? "") })
                XCTAssertEqual(params["provider"], provider.rawValue)
                XCTAssertEqual(params["redirect_to"], "solocompass://account-sign-in")
                XCTAssertEqual(params["code_challenge_method"], "s256")
                challenge = params["code_challenge"]
                return try XCTUnwrap(URL(string: "solocompass://account-sign-in?code=synthetic-auth-code"))
            }

            let requests = AccountTestURLProtocol.requests
            XCTAssertEqual(requests.map { $0.url?.path }, ["/auth/v1/settings", "/auth/v1/token"])
            XCTAssertEqual(requests.last?.url?.query, "grant_type=pkce")
            let body = try XCTUnwrap(requests.last?.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
            XCTAssertEqual(json["auth_code"], "synthetic-auth-code")
            let verifier = try XCTUnwrap(json["code_verifier"])
            XCTAssertEqual(verifier.count, 43)
            let computedChallenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            XCTAssertEqual(computedChallenge, challenge)
            XCTAssertEqual(account.identity?.email, "traveler@example.test")
            XCTAssertEqual(box.session?.userId, userID)
        }
    }

    func testSocialSignInSkipsBrowserWhenProviderIsDisabled() async {
        AccountTestURLProtocol.reset([(200, Data(#"{"external":{"apple":false,"google":true}}"#.utf8))])
        let account = service()
        do {
            try await account.signIn(provider: .apple) { url in
                XCTFail("Disabled provider opened its sign-in page")
                return url
            }
            XCTFail("Disabled provider signed in")
        } catch { }
        XCTAssertEqual(AccountTestURLProtocol.requests.count, 1)
        XCTAssertNil(account.identity)
    }

    func testSocialSignInRejectsUnexpectedOrAmbiguousCallbackBeforeExchange() async throws {
        let callbacks = ["solocompass://google-connected?code=synthetic", "solocompass://account-sign-in?code=one&code=two",
                         "solocompass://account-sign-in?code=synthetic#error=access_denied"]
        for callback in callbacks {
            let callbackURL = try XCTUnwrap(URL(string: callback))
            AccountTestURLProtocol.reset([(200, Data(#"{"external":{"google":true}}"#.utf8))])
            let account = service()
            do {
                try await account.signIn(provider: .google) { _ in callbackURL }
                XCTFail("Accepted an unexpected callback")
            } catch { }
            XCTAssertEqual(AccountTestURLProtocol.requests.count, 1)
            XCTAssertNil(account.identity)
        }
    }

    func testSocialSignInCannotRestoreIdentityAfterSignOutDuringBrowserFlow() async throws {
        let callback = try XCTUnwrap(URL(string: "solocompass://account-sign-in?code=synthetic"))
        AccountTestURLProtocol.reset([(200, Data(#"{"external":{"google":true}}"#.utf8))])
        let account = service()
        do {
            try await account.signIn(provider: .google) { _ in
                await account.signOut()
                return callback
            }
            XCTFail("A browser from an earlier session restored identity")
        } catch { }
        XCTAssertEqual(AccountTestURLProtocol.requests.count, 1)
        XCTAssertNil(account.identity)
    }

    func testSocialReauthenticationKeepsTheExistingAccountOnAccountMismatch() async throws {
        let box = SessionBox()
        let account = service(box)
        AccountTestURLProtocol.reset([(200, try authResponse())])
        try await account.signIn(email: "traveler@example.test", password: "synthetic-password")
        let identity = account.identity
        let identityGeneration = account.identityGeneration
        let session = try XCTUnwrap(box.session)
        let attempt = try XCTUnwrap(URL(string: "solocompass://account-sign-in?code=synthetic"))
        let settings = Data(#"{"external":{"apple":true}}"#.utf8)

        AccountTestURLProtocol.reset([(200, settings), (200, try authResponse(id: "A1111111-2222-4333-8444-555555555555"))])
        do {
            try await account.signIn(provider: .apple, reauthenticate: true) { _ in attempt }
            XCTFail("A different provider account replaced the existing session")
        } catch EmailAccountService.Failure.unverified { }
        XCTAssertEqual(account.identity, identity)
        XCTAssertEqual(box.session?.expiresAt, session.expiresAt)
        XCTAssertEqual(account.identityGeneration, identityGeneration)

        AccountTestURLProtocol.reset([(200, settings), (200, try authResponse())])
        try await account.signIn(provider: .apple, reauthenticate: true, prepareNewAccount: { _ in
            XCTFail("Reauthentication reapplied new-account settings")
        }) { _ in attempt }
        XCTAssertEqual(account.identity, identity)
        XCTAssertEqual(box.session?.userId, session.userId)
        XCTAssertEqual(account.identityGeneration, identityGeneration + 1)
    }

    func testAddressDoesNotAuthenticateBeforeVerification() async throws {
        AccountTestURLProtocol.reset([(200, Data("{}".utf8))])
        let box = SessionBox()
        let auth = service(box)
        try await auth.requestCode(email: "  Traveler@Example.Test ")
        XCTAssertEqual(auth.codeSentTo, "traveler@example.test")
        XCTAssertNil(auth.identity)
        XCTAssertNil(box.session)
        XCTAssertEqual(AccountTestURLProtocol.requests.last?.url?.path, "/auth/v1/otp")
    }

    func testInvalidEmailNeverStartsARequest() async {
        AccountTestURLProtocol.reset([])
        let auth = service()
        for email in ["plain", "one@@example.test", "a b@example.test", "a@example", "@example.test"] {
            do { try await auth.requestCode(email: email); XCTFail("Accepted invalid email") }
            catch { }
        }
        XCTAssertTrue(AccountTestURLProtocol.requests.isEmpty)
    }

    func testVerifiedCodeStoresTheProviderUserAndEmailSession() async throws {
        AccountTestURLProtocol.reset([(200, Data("{}".utf8)), (200, try authResponse())])
        let box = SessionBox()
        let auth = service(box)
        try await auth.requestCode(email: "traveler@example.test")
        try await auth.verifyCode("123456")
        XCTAssertEqual(auth.identity?.userID, userID)
        XCTAssertEqual(box.session?.userId, userID)
        XCTAssertNil(auth.codeSentTo)
        let body = try XCTUnwrap(AccountTestURLProtocol.requests.last?.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(object["type"], "email")
    }

    func testUnverifiedOrDifferentEmailCannotBecomeSignedIn() async throws {
        for response in [try authResponse(confirmed: false), try authResponse(email: "another@example.test")] {
            AccountTestURLProtocol.reset([(200, response)])
            let box = SessionBox()
            let auth = service(box)
            do {
                try await auth.signIn(email: "traveler@example.test", password: "synthetic", prepareNewAccount: { _ in
                    XCTFail("Prepared an unverified owner")
                })
                XCTFail("Accepted unverified identity")
            } catch EmailAccountService.Failure.unverified { }
            XCTAssertNil(auth.identity)
            XCTAssertNil(box.session)
        }
    }

    func testEmailReauthenticationCannotReplaceAnAccountWithTheSameEmail() async throws {
        let box = SessionBox()
        let switchedID = UUID().uuidString
        let replacedAccount = try JSONSerialization.data(withJSONObject: [
            "access_token": "other-access", "refresh_token": "other-refresh", "expires_in": 3600,
            "user": ["id": switchedID, "email": "traveler@example.test",
                     "is_anonymous": false, "email_confirmed_at": "2026-10-24T00:00:00Z"]
        ])
        AccountTestURLProtocol.reset([(200, try authResponse()), (200, replacedAccount),
                                      (200, Data("{}".utf8)), (200, replacedAccount)])
        let auth = service(box)
        try await auth.signIn(email: "traveler@example.test", password: "synthetic")
        do {
            try await auth.signIn(email: "traveler@example.test", password: "synthetic", reauthenticate: true)
            XCTFail("Password reauthentication replaced the account")
        } catch EmailAccountService.Failure.unverified { }
        try await auth.requestCode(email: "traveler@example.test")
        do {
            try await auth.verifyCode("123456", reauthenticate: true)
            XCTFail("Code reauthentication replaced the account")
        } catch EmailAccountService.Failure.unverified { }
        XCTAssertEqual(auth.identity?.userID, userID)
        XCTAssertEqual(box.session?.userId, userID)
    }

    func testStorageFailureRollsBackIdentityAndSession() async throws {
        AccountTestURLProtocol.reset([(200, try authResponse())])
        let box = SessionBox(); box.acceptsWrites = false
        let auth = service(box)
        do { try await auth.signIn(email: "traveler@example.test", password: "synthetic"); XCTFail("Accepted failed persistence") }
        catch { }
        XCTAssertNil(auth.identity)
        XCTAssertNil(box.session)
    }

    func testSavedIdentityCannotAttachToAnotherAccount() {
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: UUID().uuidString, accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture)
        XCTAssertNil(service(box).identity)
    }

    func testSavedVerifiedSessionRestoresWithoutAnUnnecessaryLogin() async throws {
        AccountTestURLProtocol.reset([])
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture)
        let auth = service(box)
        XCTAssertEqual(auth.identity, box.identity)
        let token = try await auth.accessToken()
        XCTAssertEqual(token, "synthetic")
        XCTAssertTrue(AccountTestURLProtocol.requests.isEmpty)
    }

    func testRefreshPreservesIdentityGenerationUntilTheAccountSessionEnds() async throws {
        AccountTestURLProtocol.reset([(200, try authResponse()), (200, Data("{}".utf8))])
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "expired", refreshToken: "synthetic", expiresAt: .distantPast)
        let auth = service(box)
        let initial = auth.identityGeneration

        let token = try await auth.accessToken()
        XCTAssertEqual(token, "synthetic-access")
        XCTAssertEqual(auth.identityGeneration, initial)
        await auth.signOut()
        XCTAssertNotEqual(auth.identityGeneration, initial)
    }

    func testConcurrentAccountReadersShareTheSameRefresh() async throws {
        AccountTestURLProtocol.reset([(200, try authResponse())])
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "expired", refreshToken: "synthetic", expiresAt: .distantPast)
        let auth = service(box)
        let started = expectation(description: "Refresh request started")
        AccountTestURLProtocol.holdNext(started: started)

        let first = Task { try await auth.accessToken() }
        await fulfillment(of: [started], timeout: 3)
        let secondStarted = expectation(description: "Second account reader joined")
        let second = Task {
            secondStarted.fulfill()
            return try await auth.accessToken()
        }
        await fulfillment(of: [secondStarted], timeout: 3)
        AccountTestURLProtocol.releaseHeld()
        let firstToken = try await first.value
        let secondToken = try await second.value

        XCTAssertEqual(firstToken, "synthetic-access")
        XCTAssertEqual(secondToken, firstToken)
        XCTAssertEqual(AccountTestURLProtocol.requests.count, 1)
    }

    func testWorkspaceReadsAccountHistoryWithoutUploadingUntilOptIn() async throws {
        let (account, defaults, suite) = try workspaceAccount()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloudGeneration = UUID()
        let turn = CompanionWorkspaceTurn(id: UUID(), occurredAt: .now, userText: "Walk near Kyoto",
            assistantText: "Try a park.", places: [])
        var requests: [CompanionWorkspaceRequest] = []
        let workspace = CompanionWorkspace(account: account, defaults: defaults, deviceID: UUID()) { input in
            requests.append(input)
            return .init(generation: cloudGeneration, applied: input.turns != nil, turns: [turn])
        }

        await workspace.refresh { XCTFail("Read-only sync inspected local messages"); return [] }
        XCTAssertNil(requests.first?.turns)
        XCTAssertEqual(workspace.turns, [turn])
        workspace.setUpload(true)
        await workspace.refresh { nil }
        XCTAssertNil(requests.last?.turns)
        XCTAssertEqual(workspace.turns, [turn])

        await workspace.refresh { [turn] }
        XCTAssertEqual(requests.last?.generation, cloudGeneration)
        XCTAssertEqual(requests.last?.turns, [turn])

        AccountTestURLProtocol.reset([(200, Data())])
        await account.signOut()
        XCTAssertTrue(workspace.turns.isEmpty)
        await workspace.refresh { XCTFail("Signed-out workspace inspected local messages"); return [] }
        XCTAssertEqual(requests.count, 3)
    }

    func testWorkspaceRemoteEraseRevokesStoredUploadConsent() async throws {
        let (account, defaults, suite) = try workspaceAccount()
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = UUID()
        let erased = UUID()
        var serverGeneration = original
        var uploads = 0
        let device = UUID()
        let workspace = CompanionWorkspace(account: account, defaults: defaults, deviceID: device) { input in
            if input.turns != nil { uploads += 1 }
            return .init(generation: serverGeneration, applied: false, turns: [])
        }
        await workspace.refresh { [] }
        workspace.setUpload(true)
        XCTAssertFalse(CompanionWorkspace(account: account, defaults: defaults, deviceID: UUID()).uploadEnabled)
        serverGeneration = erased
        await workspace.refresh { [] }
        XCTAssertFalse(workspace.uploadEnabled)
        XCTAssertEqual(workspace.status, .clearedElsewhere)
        await workspace.refresh { XCTFail("Erased account resumed uploads"); return [] }
        XCTAssertEqual(uploads, 1)
        XCTAssertFalse(CompanionWorkspace(account: account, defaults: defaults, deviceID: device).uploadEnabled)
    }

    private func workspaceAccount() throws -> (EmailAccountService, UserDefaults, String) {
        let suite = "workspace-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture)
        return (service(box), defaults, suite)
    }

    func testRejectedCodeCanChangeEmailAndRequestAgain() async throws {
        AccountTestURLProtocol.reset([(200, Data("{}".utf8)), (400, Data()), (200, Data("{}".utf8))])
        let auth = service()
        try await auth.requestCode(email: "traveler@example.test")
        do { try await auth.verifyCode("123456"); XCTFail("Invalid provider code succeeded") } catch { }
        XCTAssertNil(auth.identity)
        auth.resetCode()
        XCTAssertNil(auth.codeSentTo)
        try await auth.requestCode(email: "corrected@example.test")
        XCTAssertEqual(auth.codeSentTo, "corrected@example.test")
        XCTAssertNil(auth.identity)
    }

    func testPendingCodeRequestCannotReappearAfterSignOut() async {
        AccountTestURLProtocol.reset([(200, Data("{}".utf8))])
        let auth = service()
        let started = expectation(description: "Code request started")
        AccountTestURLProtocol.holdNext(started: started)
        let pending = Task { try await auth.requestCode(email: "traveler@example.test") }
        await fulfillment(of: [started], timeout: 3)

        await auth.signOut()
        AccountTestURLProtocol.releaseHeld()
        do {
            try await pending.value
            XCTFail("The previous account request completed after sign-out")
        } catch { }
        XCTAssertNil(auth.codeSentTo)
        XCTAssertNil(auth.identity)
    }

    func testExpiredRefreshCannotRestoreAnAccountAfterSignOut() async throws {
        AccountTestURLProtocol.reset([(200, try authResponse()), (503, Data())])
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantPast)
        let auth = service(box)
        let started = expectation(description: "Refresh request started")
        AccountTestURLProtocol.holdNext(started: started)
        let pending = Task { try await auth.accessToken() }
        await fulfillment(of: [started], timeout: 3)
        await auth.signOut()
        AccountTestURLProtocol.releaseHeld()
        do { _ = try await pending.value; XCTFail("Old refresh restored a signed-out account") } catch { }
        XCTAssertNil(auth.identity)
        XCTAssertNil(box.session)
    }

    func testProfileResponseForSignedOutAccountIsDiscarded() async throws {
        let profile = try JSONSerialization.data(withJSONObject: ["user_id": userID, "email": "traveler@example.test",
            "display_name": "Synthetic traveler", "home_city": "", "interests": [], "ai_context_consent": true,
            "google": ["connected": false, "email": "", "scopes": []]])
        AccountTestURLProtocol.reset([(200, profile), (503, Data())])
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture)
        let auth = service(box)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountTestURLProtocol.self]
        let client = TravelerHarnessClient(baseURL: URL(string: "https://harness.example.test"),
            transport: URLSession(configuration: configuration), account: auth)
        let started = expectation(description: "Profile request started")
        AccountTestURLProtocol.holdNext(started: started)
        let pending = Task { try await client.profile() }
        await fulfillment(of: [started], timeout: 3)
        await auth.signOut()
        AccountTestURLProtocol.releaseHeld()
        do { _ = try await pending.value; XCTFail("Old account profile escaped the generation boundary") } catch { }
    }

    func testSignOutIsLocalAndClearsIdentityEvenIfProviderFails() async throws {
        AccountTestURLProtocol.reset([(200, try authResponse()), (503, Data())])
        let box = SessionBox()
        let auth = service(box)
        try await auth.signIn(email: "traveler@example.test", password: "synthetic")
        await auth.signOut()
        XCTAssertNil(auth.identity)
        XCTAssertNil(box.session)
        let url = try XCTUnwrap(AccountTestURLProtocol.requests.last?.url)
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "local")
    }

    func testAccountDeletionUsesSignedInAccountAndRequiresPendingReceipt() async throws {
        AccountTestURLProtocol.reset([
            (200, try authResponse()),
            (202, Data(#"{"status":"pending"}"#.utf8)),
            (200, Data(#"{"status":"unexpected"}"#.utf8))
        ])
        let auth = service()
        try await auth.signIn(email: "traveler@example.test", password: "synthetic")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountTestURLProtocol.self]
        let client = TravelerHarnessClient(baseURL: URL(string: "https://harness.example.test"),
            transport: URLSession(configuration: configuration), account: auth)

        try await client.requestAccountDeletion()
        let request = try XCTUnwrap(AccountTestURLProtocol.requests.last)
        XCTAssertEqual(request.url?.path, "/v1/harness/account/deletion")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-access")
        XCTAssertTrue(request.httpBody?.isEmpty ?? true)

        do {
            try await client.requestAccountDeletion()
            XCTFail("An unexpected receipt must not confirm a request")
        } catch TravelerHarnessClient.Failure.rejected {
            // Expected.
        }
    }

    func testHarnessOriginRejectsCredentialsAndNonOriginComponents() {
        for raw in ["http://localhost:4437", "https://user:secret@example.test", "https://example.test/api",
                    "https://example.test?token=x", "https://example.test#fragment", "file:///tmp"] {
            XCTAssertNil(TravelerHarnessClient.validatedOrigin(raw))
        }
        XCTAssertEqual(TravelerHarnessClient.validatedOrigin("https://example.test:18443/")?.port, 18443)
    }

    func testChatRunUsesTheSameScopedRunForRetryStatusReconnectAndCancellation() async throws {
        let conversation = try XCTUnwrap(UUID(uuidString: "B6F825F1-5955-4826-9B6B-3626D3836DD3"))
        let id = try XCTUnwrap(UUID(uuidString: "6EF57248-7BDB-41D9-9B22-F2B6434FCC40"))
        let question = "What travel is on my calendar?"
        let waiting: [String: Any] = [
            "id": id.uuidString.lowercased(), "conversation_id": conversation.uuidString.lowercased(),
            "message": question, "status": "waiting", "phase": "waiting", "tool_calls": 1,
            "error": "reauthorization_required"
        ]
        var cancelled = waiting
        cancelled["status"] = "cancelled"
        cancelled["phase"] = "finished"
        cancelled.removeValue(forKey: "error")
        let waitingReceipt = try JSONSerialization.data(withJSONObject: waiting)
        AccountTestURLProtocol.reset([
            (200, Data(#"{"available":true}"#.utf8)), (503, Data()), (200, waitingReceipt),
            (200, try JSONSerialization.data(withJSONObject: ["runs": [waiting]])), (200, waitingReceipt),
            (200, Data(#"{"authorization_url":"https://accounts.google.com/o/oauth2/v2/auth","expires_at":"2026-12-02T00:00:00Z"}"#.utf8)),
            (200, try JSONSerialization.data(withJSONObject: cancelled))
        ])
        let (client, _) = authenticatedHarness()

        let available = try await client.chatRunsAvailable()
        XCTAssertTrue(available)
        do {
            _ = try await client.startChatRun(in: conversation, id: id, message: question)
            XCTFail("The first receipt was unavailable")
        } catch TravelerHarnessClient.Failure.unavailable { }
        let run = try await client.startChatRun(in: conversation, id: id, message: question)
        XCTAssertEqual(run.status, .waiting)
        XCTAssertEqual(run.error, "reauthorization_required")
        let history = try await client.chatRuns(in: conversation)
        XCTAssertEqual(history, [run])
        let readback = try await client.chatRun(in: conversation, id: id)
        XCTAssertEqual(readback, run)
        let reconnect = try await client.reconnectChatRun(in: conversation, id: id)
        XCTAssertEqual(reconnect.authorization_url.host, "accounts.google.com")
        let cancellation = try await client.cancelChatRun(in: conversation, id: id)
        XCTAssertEqual(cancellation.status, .cancelled)

        let requests = AccountTestURLProtocol.requests
        let base = "/v1/harness/chat-runs"
        let scope = "\(base)/\(conversation.uuidString.lowercased())"
        let runPath = "\(scope)/\(id.uuidString.lowercased())"
        XCTAssertEqual(requests.map { $0.url?.path }, [base + "/capabilities", runPath, runPath, scope,
                                                    runPath, runPath + "/reconnect", runPath])
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PUT", "PUT", "GET", "GET", "POST", "DELETE"])
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" })
        let submissions = requests.filter { $0.httpMethod == "PUT" }
        let firstBody = try XCTUnwrap(submissions.first?.httpBody)
        XCTAssertEqual(firstBody, submissions.last?.httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: firstBody) as? [String: String], ["message": question])
    }

    func testChatRunHistoryRejectsOtherConversationsAndDiscardedAccountSessions() async throws {
        let conversation = UUID()
        func history(in scope: UUID) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["runs": [
                ["id": UUID().uuidString.lowercased(), "conversation_id": scope.uuidString.lowercased(),
                 "message": "Synthetic calendar question", "status": "completed", "phase": "finished", "tool_calls": 1,
                 "result": ["reply": "Synthetic calendar result", "tool_calls": [["name": "list_calendar_events", "status": "ok"]],
                            "sources": ["google_calendar"]]]
            ]])
        }
        let receipt = try history(in: conversation)
        AccountTestURLProtocol.reset([(200, try history(in: UUID())), (200, receipt), (200, receipt), (503, Data())])
        let (client, auth) = authenticatedHarness()
        do {
            _ = try await client.chatRuns(in: conversation)
            XCTFail("History included a different conversation")
        } catch TravelerHarnessClient.Failure.rejected { }

        let restored = try await client.chatRuns(in: conversation)
        XCTAssertEqual(restored.first?.status, .completed)
        XCTAssertEqual(restored.first?.result?.sources, ["google_calendar"])
        XCTAssertEqual(restored.first?.result?.reply, "Synthetic calendar result")

        let started = expectation(description: "Chat history request started")
        AccountTestURLProtocol.holdNext(started: started)
        let pending = Task { try await client.chatRuns(in: conversation) }
        await fulfillment(of: [started], timeout: 3)
        await auth.signOut()
        AccountTestURLProtocol.releaseHeld()
        do {
            _ = try await pending.value
            XCTFail("Chat history escaped its account session")
        } catch TravelerHarnessClient.Failure.signInRequired { }
    }

    func testAccountSourceConversationIsStableAndAccountScoped() {
        let conversation = AccountSourceChatSession.conversationID(for: userID)
        XCTAssertEqual(conversation, AccountSourceChatSession.conversationID(for: userID.uppercased()))
        XCTAssertNotEqual(conversation, UUID(uuidString: userID))
        XCTAssertNotEqual(conversation, AccountSourceChatSession.conversationID(for: "33333333-3333-4333-8333-333333333333"))
    }

    private func authenticatedHarness() -> (TravelerHarnessClient, EmailAccountService) {
        let box = SessionBox()
        box.identity = .init(userID: userID, email: "traveler@example.test")
        box.session = .init(userId: userID, accessToken: "synthetic", refreshToken: "synthetic", expiresAt: .distantFuture)
        let auth = service(box)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountTestURLProtocol.self]
        let client = TravelerHarnessClient(baseURL: URL(string: "https://harness.example.test"),
                                           transport: URLSession(configuration: configuration), account: auth)
        return (client, auth)
    }
}

/// In-memory synthetic transport. A lock protects URLSession's background callbacks.
final class AccountTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [(Int, Data)] = []
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    nonisolated(unsafe) private static var holdExpectation: XCTestExpectation?
    nonisolated(unsafe) private static var held: [AccountTestURLProtocol] = []
    private var queuedReply: (Int, Data)?
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    static func reset(_ replies: [(Int, Data)]) {
        lock.lock(); defer { lock.unlock() }
        self.replies = replies; recorded = []; holdExpectation = nil; held = []
    }
    static func holdNext(started: XCTestExpectation) { lock.lock(); defer { lock.unlock() }; holdExpectation = started }
    static func releaseHeld() {
        lock.lock(); let pending = held; held = []; lock.unlock()
        for item in pending { item.deliver() }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        var recordedRequest = request
        if recordedRequest.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            recordedRequest.httpBody = data
        }
        Self.recorded.append(recordedRequest)
        let reply = Self.replies.isEmpty ? (500, Data()) : Self.replies.removeFirst()
        queuedReply = reply
        let expectation = Self.holdExpectation
        if expectation != nil { Self.holdExpectation = nil; Self.held.append(self) }
        Self.lock.unlock()
        if let expectation { expectation.fulfill(); return }
        deliver()
    }
    private func deliver() {
        guard let reply = queuedReply else { return }
        queuedReply = nil
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: reply.0,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}
