import XCTest
@testable import SoloCompass

@MainActor
final class CompanionHomeInviteTimelineTests: XCTestCase {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("invite-time-tests-\(UUID())/v1.json")
    }
    private func invite() -> CompanionHomeInvite {
        .init(placeID: "place", placeName: "地点", date: Date().addingTimeInterval(86_400 * 30),
              durationMinutes: 60, people: [], note: "未发送")
    }

    func testCreationTimeIsSaveTimeNotFutureMeetingTimeAndSurvivesEditing() async throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        var draft = invite()
        draft.createdAt = Date(timeIntervalSince1970: 1)
        let before = Date()
        let saved = await store.saveInvite(draft)
        XCTAssertTrue(saved)
        let createdAt = try XCTUnwrap(store.invites.first?.createdAt)
        XCTAssertGreaterThanOrEqual(createdAt, before)
        XCTAssertLessThanOrEqual(createdAt, Date())
        XCTAssertLessThan(createdAt, draft.date)
        draft.createdAt = draft.date
        draft.note = "修改备注"
        let edited = await store.saveInvite(draft)
        XCTAssertTrue(edited)
        XCTAssertEqual(store.invites.first?.createdAt, createdAt)
        XCTAssertEqual(CompanionHomeStore(url: url).invites.first?.createdAt, createdAt)
    }

    func testLegacyMissingCreationTimeRemainsNilWhenEdited() async throws {
        let url = location()
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var oldInvite = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(invite())) as? [String: Any])
        oldInvite.removeValue(forKey: "createdAt")
        let snapshot: [String: Any] = ["version": 1, "entries": [], "composerDraft": "", "people": [], "selectedPeopleIDs": [], "invites": [oldInvite]]
        try JSONSerialization.data(withJSONObject: snapshot).write(to: url)
        let store = CompanionHomeStore(url: url)
        XCTAssertNil(store.errorMessage)
        var restored = try XCTUnwrap(store.invites.first)
        XCTAssertNil(restored.createdAt)
        restored.createdAt = Date()
        restored.note = "编辑旧记录"
        let success = await store.saveInvite(restored, replacing: try XCTUnwrap(store.invites.first))
        XCTAssertTrue(success)
        XCTAssertNil(store.invites.first?.createdAt)
        XCTAssertNil(CompanionHomeStore(url: url).invites.first?.createdAt)
    }

    func testFailedSaveRollsBackCreationTimeAndContents() async throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        let first = await store.saveInvite(invite())
        XCTAssertTrue(first)
        let original = store.invites
        let directory = url.deletingLastPathComponent()
        try FileManager.default.moveItem(at: directory, to: directory.appendingPathExtension("preserved"))
        try Data("blocked".utf8).write(to: directory)
        var edited = original[0]
        edited.note = "不得保存"
        edited.createdAt = Date(timeIntervalSince1970: 1)
        let failed = await store.saveInvite(edited, replacing: original[0])
        XCTAssertFalse(failed)
        XCTAssertEqual(store.invites, original)
        let failedNew = await store.saveInvite(invite())
        XCTAssertFalse(failedNew)
        XCTAssertEqual(store.invites, original)
    }

    func testEditingAnInvitationUpdatesJustThatDraftAndPreservesItsPlaceInHistory() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = CompanionHomeStore(url: url)
        let friend = CompanionHomePerson(id: "guest-only", name: "同行人甲")
        var first = invite()
        first.durationMinutes = 45
        first.people = [friend]
        let storedFirst = await store.saveInvite(first)
        let storedSecond = await store.saveInvite(invite())
        XCTAssertTrue(storedFirst && storedSecond)
        let original = try XCTUnwrap(store.invites.first)
        let other = try XCTUnwrap(store.invites.last)
        let before = store.timelineProjection.rowIDs
        var draft = original
        draft.date = draft.date.addingTimeInterval(600)
        draft.note = "沿河散步"
        let updated = await store.saveInvite(draft, replacing: original)
        XCTAssertTrue(updated)
        XCTAssertEqual(CompanionInviteFields.durations(including: draft.durationMinutes), [30, 45, 60, 90, 120])
        XCTAssertEqual(store.invites, [draft, other])
        XCTAssertEqual(store.timelineProjection.rowIDs, before)
        XCTAssertEqual(CompanionHomeStore(url: url).invites, [draft, other])
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(store.selectedPeopleIDs.isEmpty)
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let shared = draft.shareText(timeZone: zone, locale: Locale(identifier: "zh_CN"))
        for text in [draft.note, draft.placeName, zone.identifier, "45"] { XCTAssertTrue(shared.contains(text)) }
        for text in [friend.id, friend.name, draft.id.uuidString, draft.placeID] { XCTAssertFalse(shared.contains(text)) }
    }

    func testOldEditorsCannotReplaceNewerDraftsOrWriteToAnotherAccount() async throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        @MainActor final class Account { var current = true }
        let account = Account()
        let store = CompanionHomeStore(url: url, isCurrentAccount: { account.current })
        let first = await store.saveInvite(invite())
        XCTAssertTrue(first)
        let original = try XCTUnwrap(store.invites.first)
        var revision = original
        revision.note = "更新"
        let saved = await store.saveInvite(revision, replacing: original)
        XCTAssertTrue(saved)
        let stale = await store.saveInvite(original, replacing: original)
        XCTAssertFalse(stale)
        var wrong = revision
        wrong.placeID = "different"
        let moved = await store.saveInvite(wrong, replacing: revision)
        XCTAssertFalse(moved)
        wrong = revision
        wrong.date = .distantPast
        let past = await store.saveInvite(wrong, replacing: revision)
        XCTAssertFalse(past)
        wrong = revision
        wrong.id = UUID()
        let forked = await store.saveInvite(wrong, replacing: revision)
        XCTAssertFalse(forked)
        let missing = await store.saveInvite(wrong, replacing: wrong)
        XCTAssertFalse(missing)
        var confirmed = revision
        confirmed.status = .confirmed
        let changedStatus = await store.saveInvite(confirmed, replacing: revision)
        XCTAssertFalse(changedStatus)
        account.current = false
        let switched = await store.saveInvite(original, replacing: revision)
        XCTAssertFalse(switched)
        XCTAssertEqual(store.invites, [revision])
        XCTAssertEqual(CompanionHomeStore(url: url).invites, [revision])
    }
}
