import XCTest
@testable import SoloCompass

@MainActor
final class CompanionHomeJournalTests: XCTestCase {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("journal-tests-\(UUID())/v1.json")
    }
    private func create(_ id: String, title: String) throws -> CompanionHomeToolCheckpoint {
        let data = try JSONSerialization.data(withJSONObject: ["action": "create", "title": title])
        return .init(id: id, name: "manage_follow_up", argumentsJSON: String(decoding: data, as: UTF8.self))
    }
    private func agent(for store: CompanionHomeStore) -> CompanionHomeAgent {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        agent.journalStore = store
        store.configure(agent: agent)
        return agent
    }

    func testCheckpointWriteFailurePreventsEffectsAndAtomicResultFailureRollsBack() async throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        await store.send(text: "请记下待办")
        let entryID = try XCTUnwrap(store.entries.first?.id)
        let call = try create("create", title: "待办")
        let batch = CompanionHomeToolBatch(calls: [call])
        let directory = url.deletingLastPathComponent()
        let backup = directory.appendingPathExtension("preserved")
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocker".utf8).write(to: directory)
        XCTAssertFalse(store.checkpointToolPlan(entryID: entryID, batch: batch))
        XCTAssertNil(store.executeFollowUpCheckpoint(entryID: entryID, callID: call.id))
        XCTAssertTrue(store.commitments.isEmpty)
        XCTAssertTrue(store.toolJournal(for: entryID).isEmpty)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        XCTAssertTrue(store.checkpointToolPlan(entryID: entryID, batch: batch))
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocker".utf8).write(to: directory)
        XCTAssertNil(store.executeFollowUpCheckpoint(entryID: entryID, callID: call.id))
        XCTAssertTrue(store.commitments.isEmpty)
        XCTAssertNil(store.toolJournal(for: entryID).first?.calls.first?.resultJSON)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        let restored = CompanionHomeStore(url: url)
        XCTAssertNotNil(restored.executeFollowUpCheckpoint(entryID: entryID, callID: call.id))
        XCTAssertNotNil(restored.executeFollowUpCheckpoint(entryID: entryID, callID: call.id))
        XCTAssertEqual(restored.commitments.count, 1)
    }

    func testCancelledLateExecutorCannotOverwriteResumedReceipt() async throws {
        let store = CompanionHomeStore(url: location())
        await store.send(text: "记下事项")
        let entryID = try XCTUnwrap(store.entries.first?.id)
        let call = try create("stable-call", title: "只创建一次")
        XCTAssertTrue(store.checkpointToolPlan(entryID: entryID, batch: .init(calls: [call])))
        var resume: CheckedContinuation<Void, Never>?
        let cancelled = Task { () -> CompanionHomeToolCheckpoint? in
            await withCheckedContinuation { resume = $0 }
            return store.executeFollowUpCheckpoint(entryID: entryID, callID: call.id)
        }
        while resume == nil { await Task.yield() }
        cancelled.cancel()
        let completed = try XCTUnwrap(store.executeFollowUpCheckpoint(entryID: entryID, callID: call.id))
        resume?.resume()
        let late = await cancelled.value
        XCTAssertNil(late)
        XCTAssertEqual(store.commitments.count, 1)
        XCTAssertEqual(store.toolJournal(for: entryID).first?.calls.first, completed)
    }

    func testSearchReturnsActualBoundedRecordsAndDoesNotClaimGPS() throws {
        let experience = try XCTUnwrap(ExperienceService.hardcodedSeed.first)
        let planned = CompanionHomeToolCheckpoint(id: "search", name: "search_places", argumentsJSON: #"{"query":"coffee"}"#)
        let result = try CompanionHomeAgent.groundedResult(for: planned, raw: #"{"ok":true,"added_count":6,"origin_source":"map_viewport"}"#,
                                                         effect: .experiences(Array(repeating: experience, count: 6)))
        let data = Data(try XCTUnwrap(result.resultJSON).utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(json["actual_experience_records"] as? [[String: Any]])
        XCTAssertEqual(records.count, 5)
        XCTAssertTrue((records[0]["record"] as? String)?.contains(experience.shortName) == true)
        XCTAssertNotNil(records[0]["sources"])
        XCTAssertEqual(json["search_area_basis"] as? String, "map_viewport")
        XCTAssertLessThanOrEqual(data.count, 64_000)
    }
}
