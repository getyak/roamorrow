import XCTest
import UserNotifications
@testable import SoloCompass

@MainActor
final class DailyBriefTests: XCTestCase {
    func testWalkRequestShowsOnlyChosenDestinationAndNeverInfersFromVisits() throws {
        func report(_ destination: String) throws -> DailyBriefReport {
            let data = Data("""
            {"id":"24644f13-5471-4c79-9746-cd579f7eb257","localDate":"2026-11-29","timeZone":"Asia/Shanghai",
             "destination":"\(destination)","createdAt":"2026-11-29T01:00:00Z","content":{
               "yesterday":{"date":"2026-11-28","coverage":"partial","visits":[{"city":"Private visit"}]},
               "suggestions":[{"text":"City","kind":"explore_destination"},{"text":"Stop","kind":"cafe_option"},
                 {"text":"  "},{"text":"A new idea","source":"Synthetic"}]}}
            """.utf8)
            return try JSONDecoder().decode(DailyBriefReport.self, from: data)
        }
        let city = try report("  100% Bay  ")
        XCTAssertEqual(city.walkRequest, String(format: dailyBriefText("walkAtDestination"), "100% Bay"))
        XCTAssertTrue(city.walkRequest.contains("100% Bay"))
        XCTAssertFalse(city.walkRequest.contains("Private visit"))
        XCTAssertEqual(city.additionalSuggestions.map(\.text), ["A new idea"])
        XCTAssertEqual(city.additionalSuggestions.first?.source, "Synthetic")
        let unspecified = try report("   ")
        XCTAssertEqual(unspecified.walkRequest, dailyBriefText("walkAnywhere"))
        XCTAssertNotEqual(unspecified.walkRequest, "dailyBrief.walkAnywhere")
        XCTAssertFalse(unspecified.walkRequest.contains("Private visit"))
        XCTAssertTrue(unspecified.content.cafes.isEmpty)
    }

    func testAgentBriefPreviewValidatesArgumentsAndDefaultsToNoSharing() throws {
        let draft = try XCTUnwrap(DailyBriefScheduleDraft(presentation: [
            "time": .string("15:30"), "zone": .string("Asia/Shanghai"), "notify": .bool(true)
        ]))
        XCTAssertEqual(draft.localTime, "15:30")
        XCTAssertEqual(draft.timeZone, "Asia/Shanghai")
        XCTAssertEqual(draft.expectedRevision, 0)
        XCTAssertTrue(draft.notify)
        XCTAssertFalse(draft.includeFootprints)
        XCTAssertNil(DailyBriefScheduleDraft(presentation: ["time": .string("24:00")]))
        XCTAssertNil(DailyBriefScheduleDraft(presentation: ["time": .string("12:00"), "zone": .string("Invalid")]))
        XCTAssertNil(DailyBriefScheduleDraft(presentation: [:]))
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
        let draft = DailyBriefScheduleDraft(localTime: "09:00", timeZone: "GMT")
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
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer rm_account_access_synthetic-daily-brief-token")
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
        let (newClient, _) = try makeClient(accessToken: "rm_account_access_synthetic-new-owner")
        do {
            _ = try await newClient.report(tappedID)
            XCTFail("The current account cannot read the previous account's report")
        } catch DailyBriefClient.Failure.notFound {
            XCTAssertEqual(AccountTestURLProtocol.requests.last?.value(forHTTPHeaderField: "Authorization"),
                           "Bearer rm_account_access_synthetic-new-owner")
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

    private func makeClient(accessToken: String = "rm_account_access_synthetic-daily-brief-token") throws -> (DailyBriefClient, EmailAccountService) {
        let session = SupabaseClient.Session(userId: UUID().uuidString, accessToken: accessToken,
            refreshToken: "synthetic-refresh", expiresAt: .distantFuture)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountTestURLProtocol.self]
        let transport = URLSession(configuration: configuration)
        let account = EmailAccountService(transport: transport, firstPartyAuth: true, config: { nil }, readSession: { session },
            saveSession: { _ in true }, clearSession: {},
            loadIdentity: { .init(userID: session.userId, email: "daily-brief@example.test") },
            saveIdentity: { _ in true })
        let origin = try XCTUnwrap(URL(string: "https://synthetic.example.test"))
        return (DailyBriefClient(account: account, baseURL: origin, transport: transport), account)
    }
}

extension DailyBriefTests {
    func testScheduledChatDeliveryIsDurableAndIdempotent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("chat.json")
        let store = CompanionHomeStore(url: url)
        let message = CompanionCheckMessage(id: UUID(), at: Date(), text: "Time to walk back", notify: false, checkId: nil, delivery: nil)
        store.composerDraft = "unfinished"
        XCTAssertTrue(store.acceptScheduledMessage(message))
        XCTAssertTrue(store.acceptScheduledMessage(message))
        XCTAssertEqual(store.entries.filter { $0.id == message.id }.count, 1)
        XCTAssertEqual(store.entries.last?.role, .companion)
        XCTAssertNil(store.entries.last?.replyToID)
        XCTAssertEqual(store.composerDraft, "unfinished")
        let recovered = CompanionHomeStore(url: url)
        XCTAssertEqual(recovered.entries.last?.id, message.id)
        XCTAssertEqual(recovered.entries.last?.text, message.text)
        XCTAssertFalse(recovered.readingState.hasUnread)
        let anchor = "message:\(message.id)"
        recovered.noteReadingPosition(anchorID: anchor, followsLatest: false, hasUnread: false)
        XCTAssertTrue(recovered.acceptScheduledMessage(message))
        XCTAssertFalse(recovered.readingState.hasUnread)
        let next = CompanionCheckMessage(id: UUID(), at: Date(), text: "Next", notify: false, checkId: nil, delivery: nil)
        XCTAssertTrue(recovered.acceptScheduledMessage(next))
        XCTAssertEqual(CompanionHomeStore(url: url).readingState, .init(anchorID: anchor, followsLatest: false, hasUnread: true))
        XCTAssertFalse(recovered.acceptScheduledMessage(.init(id: message.id, at: Date(), text: "Conflict", notify: true, checkId: nil, delivery: nil)))
    }

    func testCompanionChecksUseScopedTransportAndServerTime() async throws {
        let rule = CompanionCheckRule(conversation: UUID().uuidString.lowercased(), goal: "Look at my plans")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: CompanionCheckFeed.encode(rule)) as? [String: Any])
        fields["next"] = "2026-12-21T15:10:00.123456+08:00"
        fields["revision"] = 2
        let response = try JSONSerialization.data(withJSONObject: ["items": [fields], "messages": []])
        AccountTestURLProtocol.reset([(200, response), (409, Data())])
        let (client, _) = try makeClient()
        let data = try await client.checkRequest([], query: [.init(name: "conversation", value: rule.conversation)])
        let feed: CompanionCheckFeed = try CompanionCheckFeed.decode(data)
        let item = try XCTUnwrap(feed.items.first)
        XCTAssertEqual(item.rule.revision, 2)
        XCTAssertFalse(item.rule.calendar)
        XCTAssertFalse(item.rule.notify)
        XCTAssertEqual(ISO8601DateFormatter().string(from: try XCTUnwrap(item.next)), "2026-12-21T07:10:00Z")
        let request = try XCTUnwrap(AccountTestURLProtocol.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/harness/companion-checks")
        XCTAssertEqual(request.url?.query, "conversation=" + rule.conversation)
        do {
            _ = try await client.checkRequest([], method: "PUT", body: CompanionCheckFeed.encode(rule))
            XCTFail("Revision conflict should be visible")
        } catch DailyBriefClient.Failure.conflict {}
    }

    func testMutedCheckCarriesWhenTheMuteEnds() throws {
        let rule = CompanionCheckRule(conversation: UUID().uuidString.lowercased(), goal: "Bag")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: CompanionCheckFeed.encode(rule)) as? [String: Any])
        fields["mutedUntil"] = "2026-12-21T23:59:59+08:00"
        let feed: CompanionCheckFeed = try CompanionCheckFeed.decode(JSONSerialization.data(withJSONObject: ["items": [fields], "messages": []]))
        let until = try XCTUnwrap(feed.items.first?.mutedUntil)
        XCTAssertEqual(ISO8601DateFormatter().string(from: until), "2026-12-21T15:59:59Z")
    }

    func testCheckAlertOpensTheTaskThatProducedIt() {
        let service = NotificationService.shared
        _ = service.takeDeepLink(whenReady: true)
        XCTAssertTrue(service.handleURL(URL(string: "solocompass://companion/checks")!))
        XCTAssertNil(service.takeDeepLink(whenReady: false))
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .companionChecks)
        // An older payload without a task id still opens the list.
        service.handleRemotePayload(["type": "companion_check"])
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .companionChecks)
        // A payload that names the task opens exactly that task, so the
        // traveler can change its time or drop it.
        let message = "6a0d0f1c-6f3e-4a3a-9f0e-2b7d5c1a9e44"
        let check = "3f1c9a52-6c1d-4a2f-9a63-0f4b6f2f7c11"
        service.handleRemotePayload(["type": "companion_check", "messageId": message, "checkId": check])
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .companionCheck(checkId: check, messageId: message))
        XCTAssertFalse(service.handleURL(URL(string: "solocompass://companion/checks/delete")!))
    }

    func testCheckTimeZoneAndPrivacyDefaults() throws {
        var rule = CompanionCheckRule(conversation: UUID().uuidString, zone: "Asia/Tokyo")
        rule.clockDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-21T12:00:00Z"))
        XCTAssertEqual(rule.clock, "21:00")
        XCTAssertFalse(rule.calendar || rule.notify || rule.reminder)
        XCTAssertFalse(checkText("islandCheck").hasPrefix("companion.check."))
    }
}

extension DailyBriefTests {
    func testTravelSignalsRespectScopeAndDistinguishTransitions() throws {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let china = CheckRegion(city: "上海", country: "CN", zone: "Asia/Shanghai")
        let japan = CheckRegion(city: "東京", country: "JP", zone: "Asia/Tokyo")
        func item(enabled: Bool = true, regions: Bool = true, last: String = "quiet") throws -> CompanionCheckItem {
            var rule = CompanionCheckRule(conversation: UUID().uuidString, goal: "On arrival", mode: "journey")
            rule.regions = regions
            rule.enabled = enabled
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: CompanionCheckFeed.encode(rule)) as? [String: Any])
            let sample = CompanionChecks.Sample(revision: 1, stage: "flight", start: time, observed: time,
                                                suggestions: [], region: china, source: "activity")
            fields["observation"] = try JSONSerialization.jsonObject(with: CompanionCheckFeed.encode(sample))
            fields["granted"] = ISO8601DateFormatter().string(from: time)
            fields["last"] = last
            return try CompanionCheckFeed.decode(JSONSerialization.data(withJSONObject: fields))
        }
        func submit(_ item: CompanionCheckItem, _ region: CheckRegion, stage: String = "flight", delay: Double = 10) -> Bool {
            CompanionTravelSignals.shouldSubmit(item, stage: stage, start: time,
                at: time.addingTimeInterval(delay), region: region)
        }
        XCTAssertFalse(try submit(item(), china))
        XCTAssertTrue(try submit(item(last: "waiting"), china))
        XCTAssertTrue(try submit(item(), japan))
        XCTAssertTrue(try submit(item(), china, stage: "walking"))
        XCTAssertTrue(try submit(item(), CheckRegion(city: nil, country: nil, zone: "Asia/Tokyo")))
        XCTAssertFalse(try submit(item(), japan, delay: -1))
        XCTAssertFalse(try submit(item(regions: false), japan))
        XCTAssertFalse(try submit(item(enabled: false), japan))
    }

    func testClosingChecksAndCompletingATaskHaveDistinctLabels() {
        for key in ["close", "done"] {
            XCTAssertFalse(checkText(key).hasPrefix("companion.check."))
        }
        XCTAssertNotEqual(checkText("close"), checkText("done"))
    }

    func testCheckActionRequiresMatchingMessageAndType() throws {
        let id = UUID()
        let payload = ["type": "companion_check", "messageId": id.uuidString]
        for choice in ["helpful", "bad_time", "less"] {
            let action = try XCTUnwrap(CompanionChecks.notificationReaction(action: "sc.check." + choice, payload: payload))
            XCTAssertEqual(action.0, id)
            XCTAssertEqual(action.1.choice, choice)
            XCTAssertFalse(checkText(choice).hasPrefix("companion.check."))
        }
        XCTAssertNil(CompanionChecks.notificationReaction(action: "sc.check.clear", payload: payload))
        XCTAssertNil(CompanionChecks.notificationReaction(action: "sc.check.less", payload: ["type": "companion_check"]))
        XCTAssertNil(CompanionChecks.notificationReaction(action: "sc.check.less", payload: ["type": "other", "messageId": id.uuidString]))
    }

    func testCheckDeviceAndFeedbackRequestsAreSeparateFromBriefs() async throws {
        let id = UUID()
        AccountTestURLProtocol.reset(Array(repeating: (204, Data()), count: 4))
        let (client, _) = try makeClient()
        try await client.setCheckDevice(id: id, token: "beef", environment: "development", enabled: true)
        try await client.reactToCheck(id, feedback: CheckFeedback(choice: "less", note: "After landing"))
        try await client.reactToCheck(id, feedback: CheckFeedback(choice: "clear"))
        try await client.setCheckDevice(id: id, token: "", environment: "", enabled: false, departingToken: "rm_account_access_departing")
        let requests = AccountTestURLProtocol.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }, ["devices", "feedback", "feedback", "devices"].map {
            "/v1/harness/companion-checks/" + $0 + "/" + id.uuidString.lowercased()
        })
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "PUT" && $0.url?.query == nil })
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer rm_account_access_departing")
    }
}

extension DailyBriefTests {
    func testRegisteredCheckActionsRequireUnlockAndPreserveTravelActions() async throws {
        let center = UNUserNotificationCenter.current()
        SCNotificationCategory.registerAll(on: center)
        let categories = await center.notificationCategories()
        let check = try XCTUnwrap(categories.first { $0.identifier == SCNotificationCategory.companionCheck })
        XCTAssertEqual(check.actions.map(\.identifier), ["sc.check.helpful", "sc.check.bad_time", "sc.check.less"])
        XCTAssertTrue(check.actions.allSatisfy { $0.options.contains(.authenticationRequired) })
        XCTAssertTrue(categories.contains { $0.identifier == SCNotificationCategory.departure })
        XCTAssertTrue(categories.contains { $0.identifier == SCNotificationCategory.joinRequest })
        XCTAssertTrue(categories.contains { $0.identifier == SCNotificationCategory.companionEvent })
    }

    func testPreviouslyReadCheckCanBeRatedWithoutReplayingAnAlert() throws {
        let data = Data("""
        {"items":[],"messages":[],"history":[
         {"id":"010e7fff-75b7-410d-8c8c-14c7884b42af","text":"Check the station exit",
          "at":"2026-12-21T19:00:00.123456+09:00","feedback":{"choice":"bad_time","note":"Wait an hour"}},
         {"id":"0c52afff-9ff1-4464-8f24-a73250eebb43","text":"Time to leave",
          "at":"2026-12-20T07:00:00Z"}]}
        """.utf8)
        let feed: CompanionCheckFeed = try CompanionCheckFeed.decode(data)
        let history = try XCTUnwrap(feed.history)
        XCTAssertTrue(feed.messages.isEmpty)
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.first?.feedback, CheckFeedback(choice: "bad_time", note: "Wait an hour"))
        XCTAssertNil(history.last?.feedback)
    }
}
