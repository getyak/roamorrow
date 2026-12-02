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

    private func service(_ box: SessionBox = SessionBox()) -> EmailAccountService {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountTestURLProtocol.self]
        return EmailAccountService(transport: URLSession(configuration: config),
            config: { URL(string: "https://auth.example.test").map { ($0, "public-test-key") } },
            readSession: { box.session }, saveSession: { box.session = $0; return box.acceptsWrites },
            clearSession: { box.session = nil }, loadIdentity: { box.identity },
            saveIdentity: { box.identity = $0; return box.acceptsWrites })
    }

    private func authResponse(email: String = "traveler@example.test", confirmed: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["access_token": "synthetic-access", "refresh_token": "synthetic-refresh",
            "expires_in": 3600, "user": ["id": userID, "email": email, "is_anonymous": false,
            "email_confirmed_at": confirmed ? ("2026-10-24T00:00:00Z" as Any) : NSNull()]])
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
            do { try await auth.signIn(email: "traveler@example.test", password: "synthetic"); XCTFail("Accepted unverified identity") }
            catch { }
            XCTAssertNil(auth.identity)
            XCTAssertNil(box.session)
        }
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
