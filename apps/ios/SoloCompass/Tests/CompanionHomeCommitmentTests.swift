import XCTest
import UserNotifications
@testable import SoloCompass

@MainActor
final class CompanionHomeCommitmentTests: XCTestCase {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("commitment-tests-\(UUID())/v1.json")
    }

    private func request(_ values: [String: Any]) throws -> CompanionHomeFollowUpRequest {
        let data = try JSONSerialization.data(withJSONObject: values)
        return try CompanionHomeFollowUpRequest(argumentsJSON: String(decoding: data, as: UTF8.self))
    }

    func testCommitmentRoundTripAndLifecycleAreIndependentOfMessages() throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        let origin = UUID()
        let create = try request(["action": "create", "title": "核对明天的集合地点", "note": "等我确认", "dueAt": "2026-10-24T09:00:00Z"])
        let first = store.manageFollowUp(create, originEntryID: origin)
        XCTAssertTrue(first.success)
        let commitment = try XCTUnwrap(first.commitment)
        XCTAssertEqual(try JSONDecoder().decode(CompanionHomeCommitment.self, from: JSONEncoder().encode(commitment)), commitment)
        let duplicate = store.manageFollowUp(create, originEntryID: origin)
        XCTAssertEqual(duplicate.commitment?.id, commitment.id)
        XCTAssertEqual(store.activeCommitments.count, 1)
        XCTAssertTrue(store.entries.isEmpty)
        let restored = CompanionHomeStore(url: url)
        XCTAssertEqual(restored.activeCommitments, [commitment])
        XCTAssertTrue(restored.completeCommitment(id: commitment.id))
        XCTAssertTrue(restored.activeCommitments.isEmpty)
        XCTAssertEqual(CompanionHomeStore(url: url).commitments.first?.status, .done)
        XCTAssertFalse(restored.cancelCommitment(id: commitment.id))
    }

    func testReminderTapWaitsForCurrentStoreAndOpensPersistedCommitmentOnce() throws {
        let notifications = NotificationService.shared
        let url = location()
        let scope = AgentTranscriptScope(owner: UUID())
        var isCurrent = true
        let previous = CompanionHomeStore(url: url, transcriptScope: scope, isCurrentAccount: { isCurrent })
        let reminder = try createTapReminder(in: previous)
        isCurrent = false
        queueTap(for: reminder.id, generation: 7)

        XCTAssertNil(notifications.takeCompanionReminderID(for: previous, identityGeneration: 7))
        XCTAssertEqual(notifications.pendingCompanionReminder?.id, reminder.id)

        let restored = CompanionHomeStore(url: url, transcriptScope: scope)
        XCTAssertEqual(notifications.takeCompanionReminderID(for: restored, identityGeneration: 7), reminder.id)
        XCTAssertNil(notifications.takeCompanionReminderID(for: restored, identityGeneration: 7))
    }

    func testReminderTapRejectsChangedAccountMissingAndCompletedCommitments() throws {
        let notifications = NotificationService.shared
        let url = location()
        let store = CompanionHomeStore(url: url, transcriptScope: AgentTranscriptScope(owner: UUID()))
        let reminder = try createTapReminder(in: store)

        queueTap(for: reminder.id, generation: 7)
        XCTAssertNil(notifications.takeCompanionReminderID(for: store, identityGeneration: 8))
        XCTAssertNil(notifications.pendingCompanionReminder)

        let other = CompanionHomeStore(url: url, transcriptScope: AgentTranscriptScope(owner: UUID()))
        queueTap(for: reminder.id, generation: 8)
        XCTAssertNil(notifications.takeCompanionReminderID(for: other, identityGeneration: 8))
        XCTAssertNil(notifications.pendingCompanionReminder)

        XCTAssertTrue(store.completeCommitment(id: reminder.id))
        queueTap(for: reminder.id, generation: 7)
        XCTAssertNil(notifications.takeCompanionReminderID(for: store, identityGeneration: 7))
        XCTAssertNil(notifications.pendingCompanionReminder)
    }

    func testOnlyDefaultTapOnLocalCalendarReminderIsQueued() {
        let notifications = NotificationService.shared
        let id = NotificationService.companionReminderIdentifier(UUID())
        XCTAssertFalse(notifications.routeCompanionReminderTap(action: UNNotificationDismissActionIdentifier,
            identifier: id, isCalendarTrigger: true, identityGeneration: 7))
        XCTAssertFalse(notifications.routeCompanionReminderTap(action: UNNotificationDefaultActionIdentifier,
            identifier: id, isCalendarTrigger: false, identityGeneration: 7))
        XCTAssertFalse(notifications.routeCompanionReminderTap(action: UNNotificationDefaultActionIdentifier,
            identifier: "departure-\(UUID())", isCalendarTrigger: true, identityGeneration: 7))
        XCTAssertFalse(notifications.routeCompanionReminderTap(action: UNNotificationDefaultActionIdentifier,
            identifier: "companion-reminder-invalid", isCalendarTrigger: true, identityGeneration: 7))
        XCTAssertNil(notifications.pendingCompanionReminder)
    }

    func testPendingDailyBriefTakesPriorityOverReminderTap() throws {
        let notifications = NotificationService.shared
        let store = CompanionHomeStore(url: location())
        let reminder = try createTapReminder(in: store)
        let reportID = UUID()
        queueTap(for: reminder.id, generation: 7)
        notifications.handleRemotePayload(["type": "daily_travel_brief", "reportId": reportID.uuidString])

        XCTAssertNil(notifications.takeCompanionReminderID(for: store, identityGeneration: 7))
        XCTAssertEqual(notifications.pendingCompanionReminder?.id, reminder.id)
        XCTAssertEqual(notifications.takeDeepLink(whenReady: true), .dailyBrief(reportID: reportID))
        XCTAssertEqual(notifications.takeCompanionReminderID(for: store, identityGeneration: 7), reminder.id)
    }

    private func createTapReminder(in store: CompanionHomeStore) throws -> CompanionHomeCommitment {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T23:30:00+08:00"))
        let result = store.manageFollowUp(try request([
            "action": "create", "title": "看方案", "dueAt": "2026-12-03T08:00:00+08:00"
        ]), originEntryID: UUID(), reminderInstruction: "明天早上 8 点提醒我看方案", now: now)
        let reminder = try XCTUnwrap(result.commitment)
        XCTAssertEqual(reminder.reminderEnabled, true)
        return reminder
    }

    private func queueTap(for id: UUID, generation: UInt64) {
        XCTAssertTrue(NotificationService.shared.routeCompanionReminderTap(action: UNNotificationDefaultActionIdentifier,
            identifier: NotificationService.companionReminderIdentifier(id), isCalendarTrigger: true,
            identityGeneration: generation))
    }

    func testExplicitSingaporeReminderReusesPersistedIdentityAndReplacesTime() async throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T23:30:00+08:00"))
        let created = store.manageFollowUp(try request([
            "action": "create", "title": "看方案", "dueAt": "2026-12-03T08:00:00+08:00"
        ]), originEntryID: UUID(), reminderInstruction: "明天早上 8 点提醒我看方案", now: now)
        let item = try XCTUnwrap(created.commitment)
        XCTAssertEqual(item.reminderEnabled, true)
        XCTAssertEqual(item.reminderOffsetSeconds, 8 * 3600)
        let original = NotificationService.companionReminderTrigger(at: try XCTUnwrap(item.dueAt))
        XCTAssertEqual(original.dateComponents.hour, 0)

        let restored = CompanionHomeStore(url: url)
        // The model used a different day and device timezone. The host uses
        // only the requested clock time and the original Singapore date/offset.
        let update = try request(["action": "update", "id": item.id.uuidString, "dueAt": "2026-12-04T09:00:00-07:00"])
        XCTAssertFalse(restored.manageFollowUp(update, originEntryID: UUID(), reminderInstruction: "总结这篇文章", now: now).success)
        let edited = try XCTUnwrap(restored.manageFollowUp(update, originEntryID: UUID(),
            reminderInstruction: "改成 9 点", now: now).commitment)
        let replacement = NotificationService.companionReminderTrigger(at: try XCTUnwrap(edited.dueAt))
        XCTAssertEqual(replacement.dateComponents.hour, 1)
        XCTAssertEqual(original.dateComponents.day, replacement.dateComponents.day)
        XCTAssertEqual(NotificationService.companionReminderIdentifier(item.id), NotificationService.companionReminderIdentifier(edited.id))
        XCTAssertEqual(CompanionHomeStore(url: url).activeCommitments, [edited])
        let receipt = try await reminderReceipt(for: item, from: restored)
        XCTAssertEqual(receipt.commitment?.id, item.id)
        XCTAssertEqual(receipt.reminderLocalTime, "2026-12-03T09:00:00+08:00")
    }

    func testReminderEditAndCancellationWaitForInFlightWrite() async {
        let scheduler = CompanionReminderQueue()
        let id = UUID()
        var events: [String] = []
        let (hold, release) = AsyncStream<Void>.makeStream()
        let began = expectation(description: "initial OS write in flight")
        let initial = scheduler.enqueue(id) {
            began.fulfill()
            for await _ in hold {}
            events.append("add")
            return .superseded
        }
        await fulfillment(of: [began], timeout: 2)
        let edit = scheduler.enqueue(id) {
            events.append("replace")
            return .scheduled
        }
        let cancel = scheduler.enqueue(id) {
            events.append("remove")
            return .removed
        }
        let unrelated = scheduler.enqueue(UUID()) {
            events.append("another reminder")
            return .scheduled
        }
        _ = await unrelated.value
        XCTAssertEqual(events, ["another reminder"])
        release.finish()
        _ = await initial.value
        _ = await edit.value
        _ = await cancel.value
        XCTAssertEqual(events, ["another reminder", "add", "replace", "remove"])
    }

    func testLiveReminderDeliversOnlyAtReplacementTime() async throws {
        guard ProcessInfo.processInfo.environment["SOLO_REMINDER_LIVE_VERIFY"] == "1" else {
            throw XCTSkip("Opt in with SOLO_REMINDER_LIVE_VERIFY=1 on an isolated simulator test app")
        }
        guard Bundle.main.bundleIdentifier == "com.solocompass.reminder-qa" else {
            return XCTFail("Live reminder verification needs the isolated com.solocompass.reminder-qa app")
        }
        let center = UNUserNotificationCenter.current()
        let authorized = try await center.requestAuthorization(options: [.alert, .sound, .provisional])
        XCTAssertTrue(authorized)
        let previousDelegate = center.delegate
        let store = CompanionHomeStore(url: location())
        store.configure(aiService: AIService(), experienceService: ExperienceService())
        let now = Date()
        let firstTime = now.addingTimeInterval(10)
        let secondTime = now.addingTimeInterval(23)
        let dateFormat = ISO8601DateFormatter()
        dateFormat.timeZone = TimeZone(identifier: "Asia/Singapore")
        let created = store.manageFollowUp(try request([
            "action": "create", "title": "Reminder QA", "dueAt": dateFormat.string(from: firstTime)
        ]), originEntryID: UUID(), reminderInstruction: "明天早上 8 点提醒我看方案", now: now)
        let item = try XCTUnwrap(created.commitment)
        let id = NotificationService.companionReminderIdentifier(item.id)
        let probe = CompanionReminderDeliveryProbe(identifier: id)
        center.delegate = probe
        defer {
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
            center.delegate = previousDelegate
        }
        let firstReceipt = try await reminderReceipt(for: item, from: store)
        XCTAssertEqual(firstReceipt.notificationStatus, .scheduled)
        XCTAssertEqual(firstReceipt.reminderLocalTime, dateFormat.string(from: firstTime))
        let edited = try XCTUnwrap(store.manageFollowUp(try request([
            "action": "update", "id": item.id.uuidString, "dueAt": dateFormat.string(from: secondTime)
        ]), originEntryID: UUID(), reminderInstruction: "把提醒时间改到新时间", now: now).commitment)

        try await Task.sleep(for: .seconds(max(0, firstTime.addingTimeInterval(2).timeIntervalSinceNow)))
        let interim = await center.deliveredNotifications().filter { $0.request.identifier == id }
        XCTAssertTrue(interim.isEmpty)
        XCTAssertTrue(probe.dates.isEmpty)
        try await Task.sleep(for: .seconds(max(0, secondTime.addingTimeInterval(5).timeIntervalSinceNow)))
        let deliveries = await center.deliveredNotifications().filter { $0.request.identifier == id }
        XCTAssertEqual(deliveries.count, 1)
        XCTAssertEqual(probe.dates.count, 1)
        let delivered = try XCTUnwrap(deliveries.first?.date)
        let due = try XCTUnwrap(edited.dueAt)
        XCTAssertGreaterThanOrEqual(delivered, due)
        XCTAssertLessThan(delivered.timeIntervalSince(due), 5)
        let pending = await center.pendingNotificationRequests()
        XCTAssertFalse(pending.contains { $0.identifier == id })

        // A delayed assistant still receives the actual committed scheduling
        // result after delivery, without a second OS add against an expired date.
        let secondReceipt = try await reminderReceipt(for: edited, from: store)
        XCTAssertEqual(secondReceipt.notificationStatus, .scheduled)
        XCTAssertEqual(secondReceipt.commitment?.id, item.id)
        XCTAssertEqual(secondReceipt.reminderLocalTime, dateFormat.string(from: secondTime))

        let ownedID = UUID()
        let ownedRequestID = NotificationService.companionReminderIdentifier(ownedID)
        let otherFeatureID = "reminder-qa-other-feature-\(UUID())"
        let extraIDs = [ownedRequestID, otherFeatureID]
        defer { center.removePendingNotificationRequests(withIdentifiers: extraIDs) }
        for id in extraIDs {
            let content = UNMutableNotificationContent()
            content.title = "Reminder QA scope check"
            try await center.add(.init(identifier: id, content: content,
                                       trigger: UNTimeIntervalNotificationTrigger(timeInterval: 300, repeats: false)))
        }
        await NotificationService.shared.removeCompanionRemindersOutsideScope(contains: { $0 == ownedID }, isCurrent: { true })
        let afterSwitchDelivered = await center.deliveredNotifications()
        let afterSwitchPending = await center.pendingNotificationRequests()
        XCTAssertFalse(afterSwitchDelivered.contains { $0.request.identifier == id })
        XCTAssertTrue(Set(extraIDs).isSubset(of: Set(afterSwitchPending.map(\.identifier))))

        let evidence = XCTAttachment(string: """
        Reminder: \(id)
        Original local time: \(dateFormat.string(from: firstTime))
        Revised local time: \(dateFormat.string(from: secondTime))
        Revised UTC time: \(due.ISO8601Format())
        Observed UTC delivery: \(delivered.ISO8601Format())
        Delivery count after original time: \(interim.count)
        Delivery count after revised time: \(deliveries.count)
        System callback count: \(probe.dates.count)
        Previously delivered reminder after switching scope: \(afterSwitchDelivered.filter { $0.request.identifier == id }.count)
        """)
        evidence.name = "Reminder delivery readback"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    private func reminderReceipt(for item: CompanionHomeCommitment, from store: CompanionHomeStore) async throws -> CompanionHomeFollowUpResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let saved = CompanionHomeFollowUpResult(success: true, commitment: item)
        let raw = String(decoding: try encoder.encode(saved), as: UTF8.self)
        let result = await store.reminderToolResult(raw)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CompanionHomeFollowUpResult.self, from: Data(result.utf8))
    }

    func testLegacyV1WithoutCommitmentsLoadsWithoutRecovery() throws {
        let url = location()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy: [String: Any] = ["version": 1, "entries": [], "composerDraft": "原草稿", "people": [], "selectedPeopleIDs": [], "invites": []]
        let bytes = try JSONSerialization.data(withJSONObject: legacy)
        try bytes.write(to: url)
        let store = CompanionHomeStore(url: url)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.composerDraft, "原草稿")
        XCTAssertTrue(store.commitments.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testPersistenceFailureRollsBackCreateUpdateCompleteCancel() throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        let first = store.manageFollowUp(try request(["action": "create", "title": "已保存事项"]), originEntryID: UUID())
        let id = try XCTUnwrap(first.commitment?.id)
        let original = store.commitments
        let directory = url.deletingLastPathComponent()
        try FileManager.default.moveItem(at: directory, to: directory.appendingPathExtension("preserved"))
        try Data("blocker".utf8).write(to: directory)
        XCTAssertFalse(store.manageFollowUp(try request(["action": "create", "title": "不得假保存"]), originEntryID: UUID()).success)
        XCTAssertFalse(store.manageFollowUp(try request(["action": "update", "id": id.uuidString, "note": "新备注"]), originEntryID: UUID()).success)
        XCTAssertFalse(store.completeCommitment(id: id))
        XCTAssertFalse(store.cancelCommitment(id: id))
        XCTAssertEqual(store.commitments, original)
        XCTAssertNotNil(store.errorMessage)
    }

    func testUpdateClearDeadlineCancelAndRejectUnknownID() throws {
        let store = CompanionHomeStore(url: location())
        let first = store.manageFollowUp(try request(["action": "create", "title": "本地事项", "dueAt": "2026-10-24T09:00:00Z"]), originEntryID: UUID())
        let id = try XCTUnwrap(first.commitment?.id)
        XCTAssertTrue(store.manageFollowUp(try request(["action": "update", "id": id.uuidString, "dueAt": NSNull()]), originEntryID: UUID()).success)
        XCTAssertNil(store.commitments[0].dueAt)
        XCTAssertFalse(store.manageFollowUp(try request(["action": "update", "id": UUID().uuidString, "title": "未知ID"]), originEntryID: UUID()).success)
        XCTAssertTrue(store.cancelCommitment(id: id))
        XCTAssertTrue(store.activeCommitments.isEmpty)
        XCTAssertEqual(store.commitments.first?.status, .cancelled)
    }

    func testStrictToolValidationRejectsMalformedOrOversizedArguments() {
        let invalid: [[String: Any]] = [
            ["action": "create"], ["action": "create", "title": " "],
            ["action": "create", "title": String(repeating: "字", count: 161)],
            ["action": "create", "title": "合法标题", "note": String(repeating: "字", count: 2001)],
            ["action": "create", "title": "事项", "dueAt": "tomorrow"],
            ["action": "create", "title": "事项", "surprise": true],
            ["action": "complete", "id": "invalid"],
            ["action": "update", "id": UUID().uuidString],
            ["action": "cancel", "id": UUID().uuidString, "title": "不可暗改"],
            ["action": "create", "title": ["数组不是标题"]]
        ]
        for values in invalid { XCTAssertThrowsError(try request(values)) }
    }
}

@MainActor
private final class CompanionReminderDeliveryProbe: NSObject, UNUserNotificationCenterDelegate {
    private let identifier: String
    private(set) var dates: [Date] = []

    init(identifier: String) { self.identifier = identifier }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let received = notification.request.identifier
        let date = notification.date
        Task { @MainActor in
            if received == identifier { dates.append(date) }
        }
        completionHandler(.list)
    }
}
