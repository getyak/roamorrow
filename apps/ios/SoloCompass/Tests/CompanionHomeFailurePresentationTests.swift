import XCTest
@testable import SoloCompass

@MainActor
final class CompanionHomeFailurePresentationTests: XCTestCase {
    func testAgentWordingSurvivesRouteCardAndValidationDiagnostics() throws {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        let raw = #"{"name":"plan_route","status":"error","validation":{"field":"$.mode","rule":"enum"}}"#
        let call = try JSONDecoder().decode(CompanionRun.ToolCall.self, from: Data(raw.utf8))
        for original in ["web_search failed: authentication_required", "web_search 暂时没有完成。",
                         "Tickets are unavailable today. Try Thursday.", "Your tour was cancelled. Keep the hotel.",
                         "示例 https://example.com/web_search?q=quota_exceeded", "web_search: unauthorized\n已有两个候选。"] {
            let run = CompanionRun(id: "r", conversationID: "c", messageID: "m", status: .completed, phase: .finished,
                toolCalls: 1, error: nil, result: .init(reply: original, toolCalls: [call], sources: nil, cards: nil), pendingTool: nil)
            let result = try agent.reply(for: run)
            XCTAssertEqual(result.text, original)
            XCTAssertTrue(result.sourceTitles.contains { $0.contains("$.mode") && $0.contains("enum") })
            var card = CompanionNearbyCardState(id: UUID())
            card.addCandidates([.init(id: "a", name: "Cafe")])
            card.route = .init(meters: 200, seconds: 180, mode: "walk", approximate: false)
            let entry = CompanionHomeEntry(role: .companion, text: result.text, nearbyRouteCard: card)
            XCTAssertTrue(CompanionHomeAgent.messageContent(entry).hasPrefix(original))
            XCTAssertEqual(CompanionReplyLayout.parts(entry.text), [original])
        }
    }

    func testReplyFailureNoticeBelongsToTheTurnAndClearsWithTheError() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("reply-notice-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CompanionHomeStore(url: directory.appendingPathComponent("v1.json"))

        await store.send(text: "First message")
        let first = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(first.status, .failed)
        XCTAssertEqual(store.notice?.replyID, first.id)
        XCTAssertEqual(store.notice?.message, store.errorMessage)

        await store.send(text: "Second message")
        let second = try XCTUnwrap(store.entries.last)
        XCTAssertEqual(second.status, .failed)
        XCTAssertEqual(store.notice?.replyID, second.id)
        XCTAssertNotEqual(store.notice?.replyID, first.id)

        store.clearError()
        XCTAssertNil(store.notice)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.entries.map(\.status), [.failed, .failed])
    }

    func testNewResponseIsReadableWhileUserWordsAndJournalKeepOriginalEvidence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("failure-presentation-\(UUID())/v1.json")
        let store = CompanionHomeStore(url: url)
        let userWords = "原话中提到 authentication_required，请保留我的原话"
        await store.send(text: userWords)
        let entryID = try XCTUnwrap(store.entries.first?.id)
        let raw = #"{"success":false,"available":false,"errorCategory":"authentication_required"}"#
        var call = CompanionHomeToolCheckpoint(id: "search", name: "web_search", argumentsJSON: #"{"query":"地点"}"#)
        XCTAssertTrue(store.checkpointToolPlan(entryID: entryID, batch: .init(calls: [call])))
        call.resultJSON = raw
        XCTAssertTrue(store.checkpointToolResult(entryID: entryID, result: call))
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        agent.journalStore = store
        // The backend owns the failure wording. The device renders the reply it
        // was given and never rewrites it into a local fallback.
        agent.backendTurn = { _, _ in
            CompanionRun(id: "run-failure", conversationID: "conversation-1", messageID: "message-1",
                         status: .completed, phase: .finished, toolCalls: nil, error: nil,
                         result: .init(reply: "web_search: authentication_required", toolCalls: nil, sources: nil, cards: nil),
                         pendingTool: nil)
        }
        store.configure(agent: agent)
        await store.retry(id: entryID)
        XCTAssertEqual(store.entries.first?.text, userWords)
        XCTAssertEqual(store.entries.count, 2)
        let reply = try XCTUnwrap(store.entries.last?.text)
        XCTAssertEqual(reply, "web_search: authentication_required", "The device renders the backend reply as it is")
        XCTAssertEqual(CompanionReplyLayout.parts(reply), [reply])
        XCTAssertEqual(store.toolJournal(for: entryID).first?.calls.first?.resultJSON, raw)
        let restarted = CompanionHomeStore(url: url)
        XCTAssertEqual(restarted.toolJournal(for: entryID).first?.calls.first?.resultJSON, raw)
        XCTAssertEqual(restarted.entries.first?.text, userWords)
    }
}
