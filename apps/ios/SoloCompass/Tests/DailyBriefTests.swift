import XCTest
@testable import SoloCompass

@MainActor
final class DailyBriefTests: XCTestCase {
    func testDailyBriefRequestPrefillsConfirmationWithExplicitTimeZone() throws {
        let draft = try XCTUnwrap(DailyBriefChatIntent.schedule(
            "每天北京时间早上九点给我昨天的行程报告、今天的建议，提醒我去喝咖啡。",
            timeZone: .gmt
        ))

        XCTAssertEqual(draft.localTime, "09:00")
        XCTAssertEqual(draft.timeZone, "Asia/Shanghai")
        XCTAssertTrue(draft.includeFootprints)
        XCTAssertTrue(draft.notify)
        XCTAssertEqual(draft.expectedRevision, 0)
    }

    func testChatTimeSupportsHalfHoursAndPM() throws {
        let chinese = try XCTUnwrap(DailyBriefChatIntent.schedule("每天下午三点半给我旅行晨报"))
        let english = try XCTUnwrap(DailyBriefChatIntent.schedule("Schedule a daily travel brief at 8:15 pm."))

        XCTAssertEqual(chinese.localTime, "15:30")
        XCTAssertEqual(english.localTime, "20:15")
        XCTAssertFalse(english.includeFootprints)
        XCTAssertFalse(english.notify)
    }

    func testNaturalReportWordingOpensThePreview() {
        let draft = DailyBriefChatIntent.schedule("每天早上九点，给一个昨天行程的报告，以及今天的建议。")
        XCTAssertEqual(draft?.localTime, "09:00")
        XCTAssertEqual(draft?.includeFootprints, true)
    }

    func testOrdinaryQuestionsStayInChat() {
        XCTAssertNil(DailyBriefChatIntent.schedule("周边有什么好吃的？"))
        XCTAssertNil(DailyBriefChatIntent.schedule("昨天我去哪了？"))
        XCTAssertNil(DailyBriefChatIntent.schedule("不要每天给我旅行晨报"))
        XCTAssertNil(DailyBriefChatIntent.schedule("What is a daily brief?"))
    }

    func testReportDecodingPreservesCoverageAndSafeMapLinks() throws {
        let payload = Data(#"""
        {"id":"24644f13-5471-4c79-9746-cd579f7eb257","localDate":"2026-11-29","timeZone":"Asia/Shanghai",
         "destination":"Hangzhou","createdAt":"2026-11-29T01:00:00Z","content":{
           "yesterday":{"date":"2026-11-28","coverage":"partial","visits":[{"city":"Hangzhou"}]},
           "suggestions":[{"text":"Visit the lake","source":"public"}],
           "cafes":[{"id":"cafe","name":"Cafe","mapsURL":"https://maps.apple.com/?q=Cafe","source":"apple_maps"}],
           "missing":["footprints_partial"]}}
        """#.utf8)
        let report = try JSONDecoder().decode(DailyBriefReport.self, from: payload)

        XCTAssertEqual(report.content.yesterday.coverage, "partial")
        XCTAssertEqual(report.content.yesterday.visits.first?.city, "Hangzhou")
        XCTAssertEqual(report.content.cafes.first?.safeMapsURL?.host, "maps.apple.com")
        XCTAssertNil(DailyBriefReport.Cafe.safeMapsURL("https://maps.apple.com@outside.example/"))
    }

    func testNotificationRoutesOnlyValidReportIDs() {
        let service = NotificationService.shared
        let id = UUID()
        defer { _ = service.takeDailyBriefReportID() }
        _ = service.takeDailyBriefReportID()
        service.handleRemotePayload(["type": "daily_travel_brief", "reportId": "bad/id"])
        XCTAssertNil(service.pendingDailyBriefReportID)

        service.handleRemotePayload(["type": "daily_travel_brief", "reportId": id.uuidString.lowercased()])
        XCTAssertEqual(service.pendingDailyBriefReportID, id)
        XCTAssertEqual(service.takeDailyBriefReportID(), id)
        XCTAssertNil(service.pendingDailyBriefReportID)
    }

    func testConfirmedScheduleUsesVerifiedTransportAndReadsBackServerTime() async throws {
        let draft = try XCTUnwrap(DailyBriefChatIntent.schedule("每天早上九点给我旅行晨报", timeZone: .gmt))
        let response = Data("""
        {"id":"\(draft.id.uuidString.lowercased())","localTime":"09:00","timeZone":"GMT","destination":"",
         "includeFootprints":false,"notify":false,"enabled":true,"revision":1,"nextRunAt":"2026-11-30T09:00:00Z"}
        """.utf8)
        AccountTestURLProtocol.reset([(200, response), (204, Data())])
        let (client, _) = try makeClient()
        XCTAssertTrue(AccountTestURLProtocol.requests.isEmpty, "Opening a preview must not create a schedule")

        let saved = try await client.save(draft)
        let put = try XCTUnwrap(AccountTestURLProtocol.requests.last)
        XCTAssertEqual(put.httpMethod, "PUT")
        XCTAssertEqual(put.url?.path, "/v1/agent/daily-brief/schedules/" + draft.id.uuidString.lowercased())
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-daily-brief-token")
        let body = try XCTUnwrap(put.httpBody)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(input["expectedRevision"] as? Int, 0)
        XCTAssertEqual(saved.nextRunAt, "2026-11-30T09:00:00Z")

        try await client.delete(.init(schedule: saved))
        let deletion = try XCTUnwrap(AccountTestURLProtocol.requests.last)
        XCTAssertEqual(deletion.httpMethod, "DELETE")
        XCTAssertEqual(deletion.url?.query, "expectedRevision=1")
    }

    func testReportResponseAfterSignOutCannotBecomeVisible() async throws {
        let id = UUID()
        let response = Data("""
        {"id":"\(id.uuidString.lowercased())","localDate":"2026-11-29","timeZone":"Asia/Shanghai",
         "destination":"Synthetic","createdAt":"2026-11-29T01:00:00Z","content":{
           "yesterday":{"date":"2026-11-28","coverage":"unknown","visits":[]},"suggestions":[],"cafes":[],"missing":[]}}
        """.utf8)
        AccountTestURLProtocol.reset([(200, response)])
        let (client, account) = try makeClient()
        let started = expectation(description: "Report request started")
        AccountTestURLProtocol.holdNext(started: started)
        let request = Task { try await client.report(id) }
        await fulfillment(of: [started], timeout: 3)
        await account.signOut()
        AccountTestURLProtocol.releaseHeld()

        do {
            _ = try await request.value
            XCTFail("A response from the previous account escaped")
        } catch is CancellationError {
            XCTAssertNil(account.identity)
        }
    }

    func testManualGenerationSendsCanonicalRequestID() async throws {
        let reportID = UUID()
        let requestID = try XCTUnwrap(UUID(uuidString: "ABCDEF12-3456-4789-ABCD-123456ABCDEF"))
        let response = Data("""
        {"id":"\(reportID.uuidString.lowercased())","localDate":"2026-11-29","timeZone":"Asia/Shanghai",
         "destination":"Synthetic","createdAt":"2026-11-29T01:00:00Z","content":{
           "yesterday":{"date":"2026-11-28","coverage":"unknown","visits":[]},"suggestions":[],"cafes":[],"missing":[]}}
        """.utf8)
        AccountTestURLProtocol.reset([(200, response)])
        let (client, _) = try makeClient()
        let report = try await client.generate(requestID: requestID, options: .init(timeZone: "Asia/Shanghai"))
        let request = try XCTUnwrap(AccountTestURLProtocol.requests.last)
        let body = try XCTUnwrap(request.httpBody)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(input["requestId"] as? String, "abcdef12-3456-4789-abcd-123456abcdef")
        XCTAssertEqual(report.id, reportID)
    }

    private func makeClient() throws -> (DailyBriefClient, EmailAccountService) {
        let session = SupabaseClient.Session(userId: UUID().uuidString, accessToken: "synthetic-daily-brief-token",
            refreshToken: "synthetic-refresh", expiresAt: .distantFuture)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountTestURLProtocol.self]
        let transport = URLSession(configuration: configuration)
        let account = EmailAccountService(transport: transport, config: { nil }, readSession: { session },
            saveSession: { _ in true }, clearSession: {},
            loadIdentity: { .init(userID: session.userId, email: "daily-brief@example.test") },
            saveIdentity: { _ in true })
        let origin = try XCTUnwrap(URL(string: "https://synthetic.example.test"))
        return (DailyBriefClient(account: account, baseURL: origin, transport: transport), account)
    }
}
