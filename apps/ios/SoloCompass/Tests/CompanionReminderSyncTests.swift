import XCTest
@testable import SoloCompass

/// A fixed reminder is delivered by a local notification this device schedules
/// itself; the server never sends one. Saving a rule schedules it once, so
/// every later refresh has to keep the device's pending requests equal to what
/// the server says the traveler's reminders are.
@MainActor
final class CompanionReminderSyncTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let due = Date(timeIntervalSince1970: 1_800_003_600)
    private let ruleID = "3f0f2b1a-0c1d-4a2b-8c3d-4e5f6a7b8c9d"
    private var identifier: String { NotificationService.checkReminderPrefix + ruleID }

    private func item(_ id: String, next: Date?, enabled: Bool = true,
                      reminder: Bool = true, notify: Bool = true) throws -> CompanionCheckItem {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let nextJSON = next.map { "\"\(iso.string(from: $0))\"" } ?? "null"
        let json = """
        {"id":"\(id)","conversation":"0201b739-c562-4114-9eb8-6c0075d8e676","revision":3,\
        "goal":"18:00 去酒店前台取寄存行李","mode":"once","zone":"Asia/Shanghai","clock":"09:00",\
        "minutes":60,"at":null,"enabled":\(enabled),"notify":\(notify),"routes":false,"nearby":false,\
        "regions":false,"calendar":false,"web":false,"reminder":\(reminder),"locale":"zh-Hans",\
        "granted":"2026-12-21T00:00:00Z","referenceTime":"2026-12-21T00:00:00Z","next":\(nextJSON)}
        """
        return try CompanionCheckFeed.decode(Data(json.utf8))
    }

    private func plan(_ items: [CompanionCheckItem], _ pending: [String: Date?]) -> CompanionReminderSync {
        CompanionChecks.reminderSync(items: items, pending: pending, now: now)
    }

    func testADeviceThatLostItsRequestsSchedulesTheReminderAgain() throws {
        let result = plan([try item(ruleID, next: due)], [:])
        XCTAssertEqual(result.schedule, [.init(id: ruleID, due: due)], "a reminder the traveler set must ring after a sign-out or a reinstall")
        XCTAssertTrue(result.cancel.isEmpty)
    }

    func testAPendingRequestAtTheRightMomentIsLeftAlone() throws {
        let result = plan([try item(ruleID, next: due)], [identifier: due])
        XCTAssertTrue(result.schedule.isEmpty, "a request already waiting for the right moment must not be replaced")
        XCTAssertTrue(result.cancel.isEmpty)
    }

    func testAReminderMovedToAnotherTimeIsRescheduled() throws {
        let result = plan([try item(ruleID, next: due)], [identifier: due.addingTimeInterval(-600)])
        XCTAssertEqual(result.schedule, [.init(id: ruleID, due: due)], "a request left at the old time would ring at the wrong moment")
    }

    func testARequestWhoseFireTimeCannotBeReadIsReplaced() throws {
        let pending: [String: Date?] = [identifier: nil]
        let result = plan([try item(ruleID, next: due)], pending)
        XCTAssertEqual(result.schedule, [.init(id: ruleID, due: due)], "an unreadable fire time proves nothing about the request")
    }

    func testAReminderWhoseMomentPassedIsNotRungTwice() throws {
        let result = plan([try item(ruleID, next: now.addingTimeInterval(-60))], [:])
        XCTAssertTrue(result.schedule.isEmpty, "the local notification already had its moment; the server owns what happens next")
        XCTAssertTrue(result.cancel.isEmpty)
    }

    func testAReminderThatAlreadyPassedKeepsARequestThatHasNotFiredYet() throws {
        let result = plan([try item(ruleID, next: now.addingTimeInterval(-60))], [identifier: now.addingTimeInterval(30)])
        XCTAssertTrue(result.schedule.isEmpty)
        XCTAssertTrue(result.cancel.isEmpty, "a device clock behind the server must not silence a reminder that is still to come")
    }

    func testAReminderTheServerNoLongerWantsIsCancelled() throws {
        for item in [try item(ruleID, next: due, enabled: false), try item(ruleID, next: due, notify: false)] {
            let result = plan([item], [identifier: due])
            XCTAssertEqual(result.cancel, [identifier], "a reminder switched off elsewhere must not keep ringing here")
            XCTAssertTrue(result.schedule.isEmpty)
        }
    }

    func testAReminderTheServerNoLongerHasIsCancelled() throws {
        let result = plan([], [identifier: due])
        XCTAssertEqual(result.cancel, [identifier], "a task deleted on another device must stop ringing here")
        XCTAssertTrue(result.schedule.isEmpty)
    }

    func testATaskThatIsNotAReminderNeverSchedules() throws {
        let result = plan([try item(ruleID, next: due, reminder: false)], [:])
        XCTAssertTrue(result.schedule.isEmpty, "a discretionary check is alerted by the server, never by a local request")
    }

    func testABannerForACheckMessageIsNeverTouched() throws {
        let banner = NotificationService.checkMessagePrefix + "6b1f0a2c-9d3e-4f5a-8b7c-1d2e3f4a5b6c"
        let pending: [String: Date?] = [banner: nil, identifier: due]
        let result = plan([try item(ruleID, next: due)], pending)
        XCTAssertTrue(result.cancel.isEmpty, "a banner that is about to appear must never be mistaken for a reminder")
        XCTAssertTrue(result.schedule.isEmpty)
    }

    func testLegacyCheckDoesNotExpandProviderConsentOrBreakStrictWrites() throws {
        let json = """
        {"id":"\(ruleID)","conversation":"0201b739-c562-4114-9eb8-6c0075d8e676","revision":3,
         "goal":"Visit museum","mode":"daily","zone":"Asia/Shanghai","clock":"09:00",
         "minutes":60,"enabled":true,"notify":false,"routes":true,"nearby":false,
         "regions":false,"calendar":false,"reminder":false,"locale":"en"}
        """
        let legacy: CompanionCheckItem = try CompanionCheckFeed.decode(Data(json.utf8))
        var rule = legacy.rule
        XCTAssertTrue(rule.routes)
        XCTAssertNil(rule.web)
        XCTAssertNil(rule.travelTime)
        let encoded = try CompanionCheckFeed.encode(rule)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(body["web"])
        XCTAssertNil(body["travelTime"])
        rule.travelTime = true
        rule.web = true
        let updated: CompanionCheckRule = try CompanionCheckFeed.decode(CompanionCheckFeed.encode(rule))
        XCTAssertEqual(updated, rule)
    }

    func testRefreshOnlyOwnsThisConversationsRequests() {
        func owns(_ scope: String?, known: Set<String> = []) -> Bool {
            CompanionChecks.belongsToFeed(identifier: identifier, scope: scope, conversation: "abc", known: known)
        }
        XCTAssertTrue(owns("ABC"))
        XCTAssertFalse(owns("def"))
        XCTAssertFalse(owns(nil))
        XCTAssertTrue(owns(nil, known: [ruleID]))
    }
}
