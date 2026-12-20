import XCTest
@testable import SoloCompass

@MainActor
final class CompanionHomeSearchAreaTests: XCTestCase {
    private static func readMap(_ agent: CompanionHomeAgent, _ request: CompanionTurnRequest) async throws -> CompanionRunContext.Area? {
        XCTAssertNil(request.context.searchArea, "No unsolicited map upload")
        let response = try await agent.deviceContext(.init(callID: "map", name: "get_map_context", arguments: .object([:])),
            request: request, session: agent.journalStore?.agentSession ?? .init(id: "companion-home", scope: "global"))
        guard response?["status"] == .string("ok"), let name = response?["name"]?.stringValue,
              let lat = response?["latitude"]?.numberValue, let lon = response?["longitude"]?.numberValue else { return nil }
        return .init(name: name, latitude: lat, longitude: lon)
    }

    private static func backendRun(reply: String) -> CompanionRun {
        CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: "message-1",
                     status: .completed, phase: .finished, toolCalls: nil, error: nil,
                     result: .init(reply: reply, toolCalls: nil, sources: nil, cards: nil),
                     pendingTool: nil)
    }

    func testEachTurnReadsCurrentSelectedCityWithEitherConfigurationOrder() async throws {
        for registerBeforeAgent in [true, false] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("search-area-tests-\(UUID())/v1.json")
            let store = CompanionHomeStore(url: url)
            var selection: CompanionHomeSearchArea? = .init(name: "杭州", latitude: 30.2741, longitude: 120.1551)
            let provider = { selection }
            if registerBeforeAgent { store.configure(searchArea: provider) }
            let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
            var areas: [CompanionRunContext.Area?] = []
            var requests: [CompanionTurnRequest] = []
            agent.backendTurn = { request, _ in
                areas.append(try await Self.readMap(agent, request))
                requests.append(request)
                return Self.backendRun(reply: "可以按你选择的城市范围查找。")
            }
            store.configure(agent: agent)
            if !registerBeforeAgent { store.configure(searchArea: provider) }
            let firstQuestion = "按当前选中的城市找适合散步的地方。"
            let secondQuestion = "换城后按新选中的城市再看看。"
            await store.send(text: firstQuestion)
            selection = .init(name: "新加坡", latitude: 1.3521, longitude: 103.8198)
            await store.send(text: secondQuestion)
            XCTAssertEqual(requests.count, 2)
            let first = try XCTUnwrap(requests.first)
            let second = try XCTUnwrap(requests.dropFirst().first)
            XCTAssertEqual(first.text, firstQuestion)
            XCTAssertEqual(second.text, secondQuestion)
            let firstArea = try XCTUnwrap(areas.first ?? nil)
            XCTAssertEqual(firstArea.name, "杭州")
            XCTAssertEqual(firstArea.latitude, 30.2741)
            XCTAssertEqual(firstArea.longitude, 120.1551)
            XCTAssertFalse(firstArea.name.contains("新加坡"))
            let secondArea = try XCTUnwrap(areas.last ?? nil)
            XCTAssertEqual(secondArea.name, "新加坡")
            XCTAssertEqual(secondArea.latitude, 1.3521)
            XCTAssertEqual(secondArea.longitude, 103.8198)
            XCTAssertFalse(secondArea.name.contains("杭州"))
            XCTAssertEqual(store.entries.filter { $0.role == .user }.map(\.text),
                           [firstQuestion, secondQuestion])
        }
    }

    func testSerializedCurrentFactFollowsConflictingHistoryAndReadsProviderOnlyOnce() async throws {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        agent.conversationID = { UUID() }
        var reads = 0
        agent.searchArea = {
            reads += 1
            return .init(name: reads == 1 ? "清迈" : "不得读取第二次", latitude: 18.7883, longitude: 98.9853)
        }
        let entries: [CompanionHomeEntry] = [
            .init(role: .user, text: "之前的城市是什么？", status: .delivered),
            .init(role: .companion, text: "当前选中的是万象。", status: .delivered),
            .init(role: .user, text: "现在选的是哪里？")
        ]
        var sent: CompanionTurnRequest?
        var area: CompanionRunContext.Area?
        agent.backendTurn = { request, _ in
            area = try await Self.readMap(agent, request)
            sent = request
            return Self.backendRun(reply: "仅用于结束受控传输，不证明模型遵从。")
        }
        _ = try await agent.respond(to: entries)
        XCTAssertEqual(reads, 1)
        let request = try XCTUnwrap(sent)
        XCTAssertEqual(request.text, "现在选的是哪里？")
        XCTAssertEqual(area?.name, "清迈")
        XCTAssertEqual(area?.latitude, 18.7883)
        XCTAssertEqual(area?.longitude, 98.9853)
        XCTAssertFalse(request.text.contains("万象"), "A past assistant city claim never travels to the backend")
        XCTAssertEqual(entries[1].text, "当前选中的是万象。")
    }

    func testSerializedUnavailableFactDoesNotReuseOldCityClaims() async throws {
        for selection: CompanionHomeSearchArea? in [nil, .init(name: "非法中心", latitude: .nan, longitude: 1)] {
            let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
            agent.conversationID = { UUID() }
            agent.searchArea = { selection }
            var sent: CompanionTurnRequest?
            agent.backendTurn = { request, _ in
                let selection = try await Self.readMap(agent, request)
                XCTAssertNil(selection)
                sent = request
                return Self.backendRun(reply: "受控传输结束。")
            }
            _ = try await agent.respond(to: [.init(role: .companion, text: "当前是万象", status: .delivered),
                                             .init(role: .user, text: "目前范围是什么？")])
            let request = try XCTUnwrap(sent)
            XCTAssertEqual(request.text, "目前范围是什么？")
            XCTAssertNil(request.context.searchArea, "An unavailable area must not be reconstructed from history")
            XCTAssertFalse(request.text.contains("万象"))
        }
    }

    func testMissingOrInvalidAreaIsBoundedAndDoesNotInventLocation() {
        let invalid: [CompanionHomeSearchArea?] = [nil,
            .init(name: "", latitude: 1, longitude: 1),
            .init(name: String(repeating: "字", count: 121), latitude: 1, longitude: 1),
            .init(name: "城市", latitude: .nan, longitude: 1),
            .init(name: "城市", latitude: 91, longitude: 1),
            .init(name: "城市", latitude: 1, longitude: .infinity),
            .init(name: "城市", latitude: 1, longitude: -181)
        ]
        for area in invalid {
            let context = CompanionHomeAgent.searchAreaContext(area)
            XCTAssertFalse(context.contains("<selected_public_map_search_center>"))
            XCTAssertTrue(context.contains("Ask for the intended search area"))
            XCTAssertLessThan(context.count, 250)
        }
        let valid = CompanionHomeAgent.searchAreaContext(.init(name: "测试城市", latitude: 0, longitude: 0))
        XCTAssertTrue(valid.contains("测试城市"))
        XCTAssertTrue(valid.contains("<selected_public_map_search_center>"))
    }
}
