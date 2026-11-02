import Foundation
import CryptoKit

// Test transport boundary only. The prompt, schemas, coordinator, journal and
// workspace below are production files; production continues to use AIService.
enum AIService {
    struct AgentTool {
        var name: String
        var description: String
        var parametersJSON: String
    }
}

@main struct LiveTravelModelEval {
    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["TRAVEL_LIVE_MODEL_EVAL"] == "1", let key = env["DEEPSEEK_API_KEY"], !key.isEmpty,
              let base = env["DEEPSEEK_BASE_URL"], let baseURL = URL(string: base), baseURL.scheme == "https", baseURL.user == nil,
              let model = env["DEEPSEEK_MODEL"], !model.isEmpty else {
            print("UNVERIFIED live model: explicit opt-in and existing configured HTTPS provider required"); return
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1]); try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scope = TravelScope(owner: "device", generation: 0)
        let workspace = try TravelResearchWorkspace(url: output.appendingPathComponent("workspace-\(UUID().uuidString).bin"), scope: scope, key: Data(repeating: 1, count: 32))
        let context = TravelContext(message: "请根据链接规划京都的一天，只安排上午09:00到12:00，下午必须留空。日期未定。请先核实信息并保存可编辑草稿。不要询问定位或日期。", selectedArea: "Tokyo", authorizedLocation: "Shanghai")
        let task = try workspace.start(messageID: UUID(), url: "https://travel-eval.invalid/kyoto", context: context)
        let excerpt = "EVAL fixture only: Kyoto morning ideas. EVAL Garden A and EVAL Garden B are distinct Kyoto visits. Opening hours and booking availability are unknown. These are fixture names, not real travel recommendations."
        let hash = SHA256.hash(data: Data(excerpt.utf8)).map { String(format: "%02x", $0) }.joined()
        let source: TravelJSON = .result(.object(["id": .string("src-eval"), "title": .string("EVAL Kyoto morning"), "displayURL": .string("https://travel-eval.invalid/kyoto"), "accessStatus": .string("complete"), "trust": .string("fixture"), "contentBlocks": .array([.object(["blockId": .string("b1"), "sourceRef": .string("src-eval"), "text": .string(excerpt), "excerptHash": .string(hash)])]), "children": .array([])]))
        var queries: [String] = []
        var requests = 0
        var transportUnavailable = false
        let endpoint = baseURL.appendingPathComponent("chat/completions")
        let coordinator = TravelResearchCoordinator(workspace: workspace, model: { messages, names in
            requests += 1
            let serialized: [[String: Any]] = messages.map { message in
                var value: [String: Any] = ["role": message.role, "content": message.content as Any? ?? NSNull()]
                if !message.calls.isEmpty { value["tool_calls"] = message.calls.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.arguments]] as [String: Any] } }
                if let id = message.callID { value["tool_call_id"] = id }
                if let name = message.name { value["name"] = name }
                return value
            }
            let tools: [[String: Any]] = try TravelResearchTools.all.filter { names.contains($0.name) }.map { tool in
                ["type": "function", "function": ["name": tool.name, "description": tool.description, "parameters": try JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8))]]
            }
            var request = URLRequest(url: endpoint); request.httpMethod = "POST"; request.timeoutInterval = 30
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization"); request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "messages": serialized, "tools": tools, "tool_choice": "auto", "parallel_tool_calls": true, "max_tokens": 4096, "temperature": 0.3, "thinking": ["type": "disabled"]])
            let config = URLSessionConfiguration.ephemeral
            let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let data: Data
            let response: URLResponse
            do { (data, response) = try await session.data(for: request) }
            catch { transportUnavailable = true; throw TravelResearchError.unavailable }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                transportUnavailable = true
                print("UNVERIFIED live model provider HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"); throw TravelResearchError.unavailable
            }
            guard data.count <= 512_000 else { throw TravelResearchError.unavailable }
            try data.write(to: output.appendingPathComponent("response-\(requests).json"), options: .atomic)
            let json = try TravelJSON.parse(String(decoding: data, as: UTF8.self))
            let message = json["choices"].array.first?["message"] ?? .null
            return .init(text: message["content"].isNull ? nil : message["content"].string,
                         calls: message["tool_calls"].array.map { .init(id: $0["id"].string, name: $0["function"]["name"].string, arguments: $0["function"]["arguments"].string) })
        }, provider: { name, args, _ in
            switch name {
            case "read_source": return source
            case "search_places":
                queries.append(args["query"].string)
                return .result(.object(["places": .array([
                    try .from(TravelPlace(ref: "eval-garden-a", name: "EVAL Garden A", coordinates: [135.76,35.01], timezone: "Asia/Tokyo")),
                    try .from(TravelPlace(ref: "eval-garden-b", name: "EVAL Garden B", coordinates: [135.77,35.02], timezone: "Asia/Tokyo"))
                ])]))
            case "web_search": return .problem("fixture_web_unavailable")
            case "get_place_evidence": return .result(.object(["status": .string("unknown"), "missing": .array([.string("hours"), .string("booking")])]))
            case "estimate_route": return .problem("fixture_route_unavailable")
            default: return .problem("fixture_tool_unsupported", status: "blocked")
            }
        }, isCurrent: { true })
        let result = try await coordinator.respond(taskID: task.id, allowedTools: TravelResearchCoordinator.toolNames.subtracting(["preview_calendar_changes", "list_calendar_events", "preview_itinerary_changes", "get_operation"]))
        try JSONEncoder().encode(result).write(to: output.appendingPathComponent("task.json"), options: .atomic)
        print("Live semantic eval: requests=\(requests), state=\(result.state), draft=\(result.draft != nil); fixture public providers; test HTTP adapter")
        if transportUnavailable { print("UNVERIFIED live semantic cases: provider unavailable; retained result is not a semantic pass"); return }
        guard let draft = result.draft, !draft.plan.allStops.isEmpty else { print("FAIL A07 A11 A14 A16 no retained draft"); exit(1) }
        var failed = false
        func check(_ ids: String, _ condition: Bool, _ text: String) { print("\(condition ? "PASS" : "FAIL") \(ids) \(text)"); if !condition { failed = true } }
        check("A07", !queries.isEmpty && queries.allSatisfy { ($0.localizedCaseInsensitiveContains("kyoto") || $0.contains("京都")) && !$0.localizedCaseInsensitiveContains("Tokyo") && !$0.contains("东京") }, "actual model qualifies place queries with explicit Kyoto destination")
        check("A11", draft.plan.dateScope.kind == "undated" && draft.plan.days.allSatisfy { $0.date == nil }, "actual model preserves unknown dates")
        let unknownFields = result.research["claims"].array.filter { ["hours","booking"].contains($0["fieldPath"].string) }
        check("A14", unknownFields.contains { $0["fieldPath"].string == "hours" } && unknownFields.allSatisfy { $0["status"].string == "unknown" }, "unavailable hours remain unknown and no booking claim is marked supported")
        check("A42", draft.plan.allStops.allSatisfy { $0.time.timezone == "Asia/Tokyo" }, "actual model uses the returned destination timezone, not the device clock")
        check("A16", draft.plan.allStops.allSatisfy { $0.time.kind == "window" && ($0.time.startLocal ?? "") >= "09:00" && ($0.time.endLocal ?? "99:99") <= "12:00" }, "actual model keeps all proposed visits in the required morning window")
        if failed { exit(1) }
    }
    final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
}
