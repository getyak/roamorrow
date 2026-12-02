import XCTest
import UserNotifications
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
        defer { _ = service.takeDeepLink(whenReady: true) }
        _ = service.takeDeepLink(whenReady: true)
        service.handleRemotePayload(["type": "daily_travel_brief", "reportId": "bad/id"])
        XCTAssertNil(service.pendingDeepLink)

        service.handleRemotePayload(["type": "daily_travel_brief", "reportId": id.uuidString.lowercased()])
        XCTAssertEqual(service.pendingDeepLink, .dailyBrief(reportID: id))
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .dailyBrief(reportID: id))
        XCTAssertNil(service.pendingDeepLink)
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

    func testEvalS05ConfirmedEditPauseResumeAndDeleteReadServerRevision() async throws {
        let draft = DailyBriefScheduleDraft(timeZone: "Asia/Shanghai", destination: "Synthetic Hangzhou")
        let id = draft.id.uuidString.lowercased()
        func receipt(_ time: String, enabled: Bool, revision: Int, due: String?) -> String {
            let next = due.map { "\"\($0)\"" } ?? "null"
            return """
            {"id":"\(id)","localTime":"\(time)","timeZone":"Asia/Shanghai","destination":"Synthetic Hangzhou",
             "includeFootprints":false,"notify":false,"enabled":\(enabled),"revision":\(revision),"nextRunAt":\(next)}
            """
        }
        let original = receipt("09:00", enabled: true, revision: 1, due: "2026-11-29T01:00:00Z")
        let edited = receipt("10:00", enabled: true, revision: 2, due: "2026-11-29T02:00:00Z")
        let paused = receipt("10:00", enabled: false, revision: 3, due: nil)
        let resumed = receipt("10:00", enabled: true, revision: 4, due: "2026-11-30T02:00:00Z")
        AccountTestURLProtocol.reset([original, edited, paused, resumed, "{\"schedules\":[\(resumed)]}"].map {
            (200, Data($0.utf8))
        } + [(204, Data()), (200, Data(#"{"schedules":[]}"#.utf8))])
        let (client, _) = try makeClient()
        var saved = try await client.save(draft)
        var edit = DailyBriefScheduleDraft(schedule: saved)
        edit.localTime = "10:00"
        saved = try await client.save(edit)
        XCTAssertEqual(saved.revision, 2)
        XCTAssertEqual(saved.nextRunAt, "2026-11-29T02:00:00Z")

        edit = .init(schedule: saved)
        edit.enabled = false
        saved = try await client.save(edit)
        XCTAssertFalse(saved.enabled)
        XCTAssertNil(saved.nextRunAt)

        edit = .init(schedule: saved)
        edit.enabled = true
        saved = try await client.save(edit)
        XCTAssertTrue(saved.enabled)
        XCTAssertEqual(saved.nextRunAt, "2026-11-30T02:00:00Z")
        let schedules = try await client.schedules()
        XCTAssertEqual(schedules, [saved])
        try await client.delete(.init(schedule: saved))
        let afterDelete = try await client.schedules()
        XCTAssertTrue(afterDelete.isEmpty)

        let requests = AccountTestURLProtocol.requests
        XCTAssertEqual(requests.compactMap(\.httpMethod), ["PUT", "PUT", "PUT", "PUT", "GET", "DELETE", "GET"])
        XCTAssertEqual(requests[5].url?.query, "expectedRevision=4")
        let writes = try requests.prefix(4).map { request in
            let body = try XCTUnwrap(request.httpBody)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
        XCTAssertEqual(writes.compactMap { $0["expectedRevision"] as? Int }, [0, 1, 2, 3])
        XCTAssertEqual(writes.compactMap { $0["localTime"] as? String }, ["09:00", "10:00", "10:00", "10:00"])
        XCTAssertEqual(writes.compactMap { $0["enabled"] as? Bool }, [true, true, false, true])
    }

    func testEvalP01SyntheticNotificationTapReadsTheSameCommittedReport() async throws {
        let service = NotificationService.shared
        _ = service.takeDeepLink(whenReady: true)
        defer { _ = service.takeDeepLink(whenReady: true) }
        let id = UUID()
        let payload = ["type": "daily_travel_brief", "reportId": id.uuidString.lowercased()]
        service.handleActionResponse(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: payload)
        XCTAssertNil(service.pendingDeepLink)
        service.handleActionResponse(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: payload)
        guard case .dailyBrief(let tappedID) = service.takeDeepLink(whenReady: true) else {
            return XCTFail("Expected the tapped Daily Brief report")
        }
        AccountTestURLProtocol.reset([(200, reportBody(id))])
        let (client, _) = try makeClient()
        let report = try await client.report(tappedID)
        XCTAssertEqual(report.id, id)
        XCTAssertEqual(AccountTestURLProtocol.requests.last?.url?.lastPathComponent, id.uuidString.lowercased())
        XCTAssertNil(service.takeDeepLink(whenReady: true))
    }

    func testEvalP02DisabledReminderLeavesReportReadable() async throws {
        let id = UUID()
        AccountTestURLProtocol.reset([(200, reportBody(id))])
        let (client, _) = try makeClient()
        let report = try await client.report(id)
        XCTAssertEqual(report.id, id)
        XCTAssertEqual(AccountTestURLProtocol.requests.compactMap(\.httpMethod), ["GET"])
    }

    func testEvalP03SharedDeviceTapUsesNewAccountAndCannotReadOldReport() async throws {
        let service = NotificationService.shared
        _ = service.takeDeepLink(whenReady: true)
        defer { _ = service.takeDeepLink(whenReady: true) }
        let oldReportID = UUID()
        let payload = ["type": "daily_travel_brief", "reportId": oldReportID.uuidString]
        service.handleActionResponse(actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: payload)
        guard case .dailyBrief(let tappedID) = service.takeDeepLink(whenReady: true) else {
            return XCTFail("Expected the tapped Daily Brief report")
        }
        AccountTestURLProtocol.reset([(404, Data())])
        let (newClient, _) = try makeClient(accessToken: "synthetic-new-owner")
        do {
            _ = try await newClient.report(tappedID)
            XCTFail("The current account cannot read the previous account's report")
        } catch DailyBriefClient.Failure.notFound {
            XCTAssertEqual(AccountTestURLProtocol.requests.last?.value(forHTTPHeaderField: "Authorization"),
                           "Bearer synthetic-new-owner")
        }
    }

    func testEvalB02FootprintSyncStatesRemainDistinctInReport() throws {
        func coverage(_ missing: [String], state: String = "unknown") throws -> [String] {
            let report = try JSONDecoder().decode(DailyBriefReport.self, from: reportBody(UUID(), coverage: state, missing: missing))
            return report.content.footprintCoverageKeys
        }
        XCTAssertEqual(try coverage(["footprints_no_server_evidence"]), ["coverageNoServerEvidence"])
        XCTAssertEqual(try coverage(["footprints_synced_empty"]), ["coverageSyncedEmpty"])
        XCTAssertEqual(try coverage(["footprints_sync_pending"]), ["coverageSyncPending"])
        XCTAssertEqual(try coverage(["footprints_opt_out", "footprints_sync_pending"]), ["coverageNotRequested"])
        XCTAssertEqual(try coverage(["footprints_coverage_partial", "footprints_sync_pending"], state: "partial"),
                       ["coveragePartial", "coverageSyncPending"])
    }

    private func reportBody(_ id: UUID, coverage: String = "unknown", missing: [String] = []) -> Data {
        let flags = missing.map { "\"\($0)\"" }.joined(separator: ",")
        return Data("""
        {"id":"\(id.uuidString.lowercased())","localDate":"2026-11-29","timeZone":"Asia/Shanghai",
         "destination":"Synthetic Hangzhou","createdAt":"2026-11-29T01:00:00Z","content":{
           "yesterday":{"date":"2026-11-28","coverage":"\(coverage)","visits":[]},"suggestions":[],"cafes":[],"missing":[\(flags)]}}
        """.utf8)
    }

    private func makeClient(accessToken: String = "synthetic-daily-brief-token") throws -> (DailyBriefClient, EmailAccountService) {
        let session = SupabaseClient.Session(userId: UUID().uuidString, accessToken: accessToken,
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
