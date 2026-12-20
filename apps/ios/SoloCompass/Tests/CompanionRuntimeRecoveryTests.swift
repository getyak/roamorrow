import XCTest
@testable import SoloCompass

@MainActor
final class CompanionRuntimeRecoveryTests: XCTestCase {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("companion-runtime-\(UUID())/v1.json")
    }

    private func agent(for store: CompanionHomeStore) -> CompanionHomeAgent {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        store.configure(agent: agent)
        return agent
    }

    /// A finished backend run the device renders as it is.
    private static func backendRun(reply: String) -> CompanionRun {
        CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: "message-1",
                     status: .completed, phase: .finished, toolCalls: nil, error: nil,
                     result: .init(reply: reply, toolCalls: nil, sources: nil, cards: nil),
                     pendingTool: nil)
    }

    func testCanonicalRepeatedCallReusesReceiptAndChangedPayloadIsRejected() async throws {
        let store = CompanionHomeStore(url: location())
        await store.send(text: "记下待办")
        let id = try XCTUnwrap(store.entries.first?.id)
        let turn = AgentTurnIdentity(session: store.agentSession, turnID: id)
        let call = AgentToolCheckpoint(id: "stable", name: "manage_follow_up", argumentsJSON: #"{"title":"确认地点","action":"create"}"#)
        XCTAssertTrue(store.savePlan(.init(calls: [call]), for: turn))
        let receipt = try XCTUnwrap(store.executeFollowUpCheckpoint(entryID: id, callID: call.id))
        XCTAssertFalse(store.saveStarted(callID: call.id, for: turn))
        let reordered = AgentToolCheckpoint(id: call.id, name: call.name, argumentsJSON: #"{ "action": "create", "title": "确认地点" }"#)
        XCTAssertTrue(store.savePlan(.init(calls: [reordered]), for: turn))
        XCTAssertEqual(store.toolBatches(for: turn).last?.calls.first, receipt)
        let changed = AgentToolCheckpoint(id: call.id, name: call.name, argumentsJSON: #"{"action":"create","title":"其他地点"}"#)
        XCTAssertFalse(store.savePlan(.init(calls: [changed]), for: turn))
        XCTAssertEqual(store.commitments.count, 1)
    }

    func testDisablingSyncPreventsProviderFromReplayingAdmittedCheckpoint() async throws {
        let url = location()
        let owner = UUID()
        var syncEnabled = true
        let memory = AccountAgentMemoryStore(directory: url.deletingLastPathComponent())
        memory.configure(owner: { owner }, isEnabled: { _ in syncEnabled }) { _, _ in throw CancellationError() }
        let store = CompanionHomeStore(url: url, memory: memory, transcriptScope: .init(owner: owner))
        await store.send(text: "Find my earlier trip details")
        let input = try XCTUnwrap(store.entries.first)
        let turn = AgentTurnIdentity(session: store.agentSession, turnID: input.id)
        var checkpoint = AgentToolCheckpoint(id: "past-read", name: "web_search", argumentsJSON: #"{"query":"A prior private preference"}"#)
        XCTAssertTrue(store.savePlan(.init(calls: [checkpoint], context: .init(
            capturedAt: input.createdAt, scope: turn.session.scope, facts: "Old memory context", memoryEpoch: input.memoryEpoch)), for: turn))
        XCTAssertTrue(store.saveStarted(callID: checkpoint.id, for: turn))
        checkpoint.state = .completed
        checkpoint.resultJSON = #"{"reply":"Old cloud evidence"}"#
        XCTAssertTrue(store.saveResult(checkpoint, for: turn))
        XCTAssertTrue(memory.setSyncEnabled(false, for: owner, writePreference: { enabled, _ in syncEnabled = enabled }))
        let agent = agent(for: store)
        agent.backendTurn = { _, _ in
            XCTFail("The original checkpoint must never be sent after opt-out")
            throw CancellationError()
        }
        await store.retry(id: input.id)
        XCTAssertEqual(store.entries.first?.text, input.text)
        XCTAssertEqual(store.toolBatches(for: turn).count, 1)
        XCTAssertFalse(store.entries.contains { $0.role == .companion && $0.text.contains("Old cloud evidence") })
    }

    func testLargeContextKeepsFollowUpIDsAndStandingPreferencesWithoutPrivateDialogue() async throws {
        let seed = try XCTUnwrap(ExperienceService.hardcodedSeed.first)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(seed)) as? [String: Any])
        object["title"] = String(repeating: "large-record-", count: 500)
        object["whyItMatters"] = String(repeating: "long descriptive evidence ", count: 500)
        let large = try JSONDecoder().decode(Experience.self, from: JSONSerialization.data(withJSONObject: object))
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: Array(repeating: large, count: 20)))
        let memoryURL = location()
        defer { try? FileManager.default.removeItem(at: memoryURL.deletingLastPathComponent()) }
        let memory = DeviceAgentMemoryStore(fileURL: memoryURL)
        let session = AgentSessionDescriptor(id: UUID().uuidString, scope: "global")
        XCTAssertTrue(memory.recordCompletedTurn(.init(identity: .init(session: session, turnID: UUID()),
                                                       userText: "memory-evidence-marker " + String(repeating: "past ", count: 500),
                                                       assistantText: String(repeating: "past reply ", count: 500))))
        let saved = memory.context(for: session)
        XCTAssertTrue(saved.records.contains { $0.userText.contains("memory-evidence-marker") })
        XCTAssertEqual(memory.apply(.setDiningBudgetCNY(50), turn: .init(session: session, turnID: UUID()),
                                    admittedAt: Date(), epoch: saved.epoch), .saved)
        agent.memory = memory
        agent.searchArea = { .init(name: "杭州", latitude: 30.2741, longitude: 120.1551) }
        let active = (0..<50).map { index in
            CompanionHomeCommitment(title: "follow-up-\(index)-" + String(repeating: "a", count: 130),
                                    note: String(repeating: "detail ", count: 400))
        }
        agent.activeCommitments = { active }
        let context = await agent.snapshot(for: session)
        let rendered = context.renderForPrompt()
        XCTAssertLessThan(context.facts.count, 12_000)
        XCTAssertTrue(rendered.contains("<standing_preferences>Explicit standing dining budget: 50 CNY per person."))
        XCTAssertFalse(rendered.contains("memory-evidence-marker"))
        XCTAssertFalse(rendered.contains("<past_device_dialogue>"))
        XCTAssertTrue(rendered.contains("omittedDetailCount"))
        XCTAssertTrue(rendered.contains("Additional local experience records omitted: 15"))
        for item in active { XCTAssertTrue(rendered.contains(item.id.uuidString)) }
        for tag in ["local_experience_records", "active_local_follow_ups", "standing_preferences"] {
            XCTAssertTrue(rendered.contains("<" + tag + ">"))
            XCTAssertTrue(rendered.contains("</" + tag + ">"))
        }
        XCTAssertTrue(context.selectedAreaFact?.contains("杭州") == true)
        XCTAssertFalse(context.selectedAreaFact?.contains("memory-evidence-marker") == true)
    }

    func testTrustedImplicitOriginSurvivesReopenAndCannotBeRelabelledByReceipt() async throws {
        let url = location()
        let store = CompanionHomeStore(url: url)
        await store.send(text: "当前地图附近")
        let id = try XCTUnwrap(store.entries.first?.id)
        let turn = AgentTurnIdentity(session: store.agentSession, turnID: id)
        let origin = AgentToolOriginSnapshot(source: "map_viewport", latitude: 35.7, longitude: 139.7, selectedCity: "TYO")
        let call = AgentToolCheckpoint(id: "implicit-origin", name: "search_places", argumentsJSON: #"{"query":"books"}"#,
                                       resolvedArgumentsJSON: #"{"query":"books","latitude":35.7,"longitude":139.7}"#, resolvedOrigin: origin)
        XCTAssertTrue(store.savePlan(.init(calls: [call]), for: turn))
        XCTAssertTrue(store.saveStarted(callID: call.id, for: turn))
        var receipt = call
        receipt.state = .completed
        receipt.resultJSON = #"{"success":true}"#
        receipt.resolvedOrigin = nil
        XCTAssertFalse(store.saveResult(receipt, for: turn))
        receipt.resolvedOrigin = .init(source: "explicit_coordinates", latitude: 35.7, longitude: 139.7, selectedCity: "TYO")
        XCTAssertFalse(store.saveResult(receipt, for: turn))
        receipt.resolvedOrigin = origin
        XCTAssertTrue(store.saveResult(receipt, for: turn))
        XCTAssertEqual(CompanionHomeStore(url: url).toolBatches(for: turn).first?.calls.first?.resolvedOrigin, origin)
    }

    func testReceivedReplyDoesNotEnterMemoryUntilFinalSaveSucceeds() async throws {
        let url = location()
        let memory = DeviceAgentMemoryStore(fileURL: location())
        let store = CompanionHomeStore(url: url, memory: memory)
        let agent = agent(for: store)
        let directory = url.deletingLastPathComponent()
        let backup = directory.appendingPathExtension("preserved")
        var requests = 0
        agent.backendTurn = { _, _ in
            requests += 1
            try FileManager.default.moveItem(at: directory, to: backup)
            try Data("storage-blocker".utf8).write(to: directory)
            return Self.backendRun(reply: "我会按你给出的节奏聊。")
        }
        await store.send(text: "今天想走慢一点")
        let id = try XCTUnwrap(store.entries.first?.id)
        XCTAssertEqual(store.entries.first?.status, .failed)
        XCTAssertTrue(memory.context(for: store.agentSession).records.isEmpty)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        await store.retry(id: id)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(store.entries.first?.status, .delivered)
        XCTAssertEqual(memory.context(for: store.agentSession).records.count, 1)
    }

    func testForgetRejectsSavedOldReplyButNewInputLearnsInSameSession() async throws {
        let url = location()
        let memory = DeviceAgentMemoryStore(fileURL: location())
        let store = CompanionHomeStore(url: url, memory: memory)
        let agent = agent(for: store)
        let directory = url.deletingLastPathComponent()
        let backup = directory.appendingPathExtension("preserved")
        var requests = 0
        agent.backendTurn = { _, _ in
            requests += 1
            if requests == 1 {
                try FileManager.default.moveItem(at: directory, to: backup)
                try Data("storage-blocker".utf8).write(to: directory)
            }
            return Self.backendRun(reply: "可以按自己的节奏出发。")
        }
        await store.send(text: "这段话随后会被遗忘")
        let oldEntry = try XCTUnwrap(store.entries.first)
        let session = store.agentSession
        XCTAssertNotNil(oldEntry.memoryEpoch)
        XCTAssertTrue(memory.forgetAll())
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        await store.retry(id: oldEntry.id)
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(memory.context(for: session).records.isEmpty)
        await store.send(text: "这是遗忘之后的新对话")
        let newEntry = try XCTUnwrap(store.entries.last(where: { $0.role == .user }))
        XCTAssertEqual(store.agentSession, session)
        XCTAssertNotEqual(newEntry.memoryEpoch, oldEntry.memoryEpoch)
        XCTAssertEqual(memory.context(for: session).records.map(\.identity.turnID), [newEntry.id])
        let restored = CompanionHomeStore(url: url, memory: memory)
        XCTAssertEqual(restored.entries.first?.memoryEpoch, oldEntry.memoryEpoch)
        XCTAssertEqual(restored.entries.last(where: { $0.role == .user })?.memoryEpoch, newEntry.memoryEpoch)
    }

    func testMemoryIsWrittenOnlyAfterFinalPersistenceAndClearInvalidatesOldSession() async throws {
        let url = location()
        let memory = DeviceAgentMemoryStore(fileURL: url.appendingPathExtension("test-memory"))
        let store = CompanionHomeStore(url: url, memory: memory)
        let agent = agent(for: store)
        agent.backendTurn = { _, _ in throw URLError(.networkConnectionLost) }
        await store.send(text: "我想安静散步")
        let id = try XCTUnwrap(store.entries.first?.id)
        let session = store.agentSession
        XCTAssertTrue(memory.context(for: session).records.isEmpty)
        agent.backendTurn = { _, _ in Self.backendRun(reply: "可以先找一段安静的小路。") }
        await store.retry(id: id)
        XCTAssertEqual(memory.context(for: session).records.count, 1)
        XCTAssertEqual(memory.context(for: session).records.first?.identity.turnID, id)
        XCTAssertTrue(store.clearLocalData())
        XCTAssertTrue(memory.context(for: session).records.isEmpty)
        XCTAssertNotEqual(store.agentSession, session)
        XCTAssertEqual(CompanionHomeStore(url: url).agentSession, store.agentSession)
        let stale = AgentTurnIdentity(session: session, turnID: id)
        XCTAssertFalse(store.savePlan(.init(calls: [.init(id: "late", name: "web_search", argumentsJSON: "{}")]), for: stale))
    }
}
