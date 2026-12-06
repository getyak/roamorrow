#if targetEnvironment(macCatalyst) || os(macOS)
import Foundation
import Observation

enum LocalACPAgent: String, CaseIterable, Identifiable {
    case codex, pi

    var id: Self { self }
    var name: String { self == .codex ? "Codex" : "Pi" }
}

private final class LocalACPRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@MainActor
@Observable
final class LocalACPConversation {
    enum Phase: Equatable {
        case disconnected, connecting, ready, responding, stopping
    }

    struct Message: Identifiable {
        let id = UUID()
        let isReply: Bool
        var text: String
    }

    struct Tool: Identifiable {
        let id: String
        var title: String
        var status: String
    }

    struct Permission: Identifiable {
        struct Choice: Identifiable {
            let id: String
            let name: String
            let allows: Bool
        }

        let id = UUID()
        let rpcID: Any
        let title: String
        let details: String?
        let choices: [Choice]
    }

    private enum Call: String {
        case initialize
        case new = "session/new"
        case prompt = "session/prompt"
    }

    @MainActor
    private final class Connection {
        private static let origin = URL(string: "http://127.0.0.1:47321")!
        let agent: LocalACPAgent
        let session: URLSession
        let token: String
        let endpoint = origin.appending(path: "v1/connections/" + UUID().uuidString.lowercased())
        var stream: Task<Void, Never>?
        var write: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var pending: (id: Int, call: Call)?
        var sequence = 0
        var sessionID: String?

        init(agent: LocalACPAgent, token: String) {
            self.agent = agent
            self.token = token
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 40
            config.timeoutIntervalForResource = 12 * 60 * 60
            config.connectionProxyDictionary = [:]
            session = URLSession(configuration: config, delegate: LocalACPRedirectGuard(), delegateQueue: nil)
        }

        func request(_ method: String, url: URL? = nil, body: Data? = nil) -> URLRequest {
            var request = URLRequest(url: url ?? endpoint)
            request.httpMethod = method
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
            }
            return request
        }

        func close() {
            deadline?.cancel()
            write?.cancel()
            stream?.cancel()
            session.invalidateAndCancel()
        }
    }

    private enum Failure: LocalizedError {
        case bridge, token, adapter, protocolVersion, response, closed, timedOut, cancellationTimedOut
        case rpc(Int)

        var errorDescription: String? {
            switch self {
            case .bridge:
                return NSLocalizedString("acp.error.bridge", value: "Start the local ACP bridge and try again.", comment: "")
            case .token:
                return NSLocalizedString("acp.error.token", value: "Use the connection code from the running bridge.", comment: "")
            case .adapter:
                return NSLocalizedString("acp.error.adapter", value: "The selected adapter is unavailable. Check its installation and bridge settings.", comment: "")
            case .protocolVersion:
                return NSLocalizedString("acp.error.version", value: "This adapter did not negotiate ACP v1.", comment: "")
            case .response:
                return NSLocalizedString("acp.error.response", value: "The local adapter returned an invalid response.", comment: "")
            case .closed:
                return NSLocalizedString("acp.error.closed", value: "The local adapter disconnected. Reconnect to start a new session.", comment: "")
            case .timedOut:
                return NSLocalizedString("acp.error.timeout", value: "The adapter did not start in time. Check its login and configuration.", comment: "")
            case .cancellationTimedOut:
                return NSLocalizedString("acp.error.stop", value: "The adapter did not acknowledge Stop. The connection was closed.", comment: "")
            case .rpc(let code):
                let format = NSLocalizedString("acp.error.rpc", value: "The adapter could not complete the request (ACP %d). Check its login and model configuration.", comment: "")
                return String.localizedStringWithFormat(format, code)
            }
        }
    }

    private(set) var phase = Phase.disconnected
    private(set) var workspace: String?
    private(set) var transcriptAgent: LocalACPAgent?
    private(set) var messages: [Message] = []
    private(set) var tools: [Tool] = []
    private(set) var error: String?
    private(set) var stopReason: String?
    private(set) var permissions: [Permission] = []
    @ObservationIgnored private var connection: Connection?
    private var replyIndex: Int?

    static func validCode(_ code: String) -> Bool {
        code.utf8.count == 43 && code.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
        }
    }

    func connect(agent: LocalACPAgent, code: String) {
        let token = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .disconnected, Self.validCode(token) else { return }
        let link = Connection(agent: agent, token: token)
        connection = link
        phase = .connecting
        workspace = nil
        error = nil
        stopReason = nil
        armDeadline(link, seconds: 30, failure: .timedOut)
        link.stream = Task { [weak self, weak link] in
            guard let link else { return }
            do {
                let url = link.endpoint.appending(path: link.agent.rawValue)
                let (bytes, response) = try await link.session.bytes(for: link.request("POST", url: url))
                switch (response as? HTTPURLResponse)?.statusCode {
                case 200: break
                case 401: throw Failure.token
                case 404: throw Failure.adapter
                default: throw Failure.bridge
                }
                for try await line in bytes.lines {
                    try Task.checkCancellation()
                    if line.isEmpty { continue }
                    guard let self, self.connection === link else { return }
                    try self.receive(line, from: link)
                }
                throw Failure.closed
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(link, with: (error as? Failure) ?? .bridge)
            }
        }
    }

    func disconnect() {
        let link = connection
        connection = nil
        link?.close()
        phase = .disconnected
        permissions = []
        finishReply()
    }

    @discardableResult
    func send(_ text: String) -> Bool {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = connection, let sessionID = link.sessionID, phase == .ready,
              !prompt.isEmpty, prompt.utf8.count <= 32_768 else { return false }
        error = nil
        stopReason = nil
        tools = []
        messages.append(Message(isReply: false, text: prompt))
        replyIndex = messages.count
        messages.append(Message(isReply: true, text: ""))
        phase = .responding
        call(.prompt, params: ["sessionId": sessionID, "prompt": [["type": "text", "text": prompt]]], on: link)
        return true
    }

    func stop() {
        guard let link = connection, let sessionID = link.sessionID, phase == .responding else { return }
        phase = .stopping
        for permission in permissions { permissionResponse(permission.rpcID, option: nil, on: link) }
        permissions = []
        write(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": sessionID]], on: link)
        armDeadline(link, seconds: 6, failure: .cancellationTimedOut)
    }

    func decide(_ id: UUID, option: String?) {
        guard let link = connection, phase == .responding,
              let index = permissions.firstIndex(where: { $0.id == id }) else { return }
        if let option, !permissions[index].choices.contains(where: { $0.id == option }) { return }
        let permission = permissions.remove(at: index)
        if let option {
            permissionResponse(permission.rpcID, option: option, on: link)
        } else {
            permissionResponse(permission.rpcID, option: nil, on: link)
            stop()
        }
    }

    private func receive(_ line: String, from link: Connection) throws {
        guard let packet = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw Failure.response
        }
        if let bridgeError = packet["bridgeError"] as? String {
            switch bridgeError {
            case "adapterUnavailable": throw Failure.adapter
            case "invalidOutput": throw Failure.response
            default: throw Failure.closed
            }
        }
        if workspace == nil, phase == .connecting, let cwd = packet["workspace"] as? String, cwd.hasPrefix("/") {
            workspace = cwd
            call(.initialize, params: [
                "protocolVersion": 1, "clientCapabilities": [:],
                "clientInfo": ["name": "roamorrow", "title": "Roamorrow", "version": "1.0.0"],
            ], on: link)
            return
        }
        guard packet["jsonrpc"] as? String == "2.0" else { throw Failure.response }
        if let method = packet["method"] as? String {
            let params = packet["params"] as? [String: Any] ?? [:]
            if let id = packet["id"], id is Int || id is String {
                receiveRequest(method, id: id, params: params, on: link)
            } else {
                receiveNotification(method, params: params, on: link)
            }
            return
        }

        guard let pending = link.pending, packet["id"] as? Int == pending.id else { return }
        link.pending = nil
        if let rpcError = packet["error"] as? [String: Any] {
            let failure = Failure.rpc(rpcError["code"] as? Int ?? -32603)
            if pending.call != .prompt { throw failure }
            completeTurn(on: link)
            error = failure.localizedDescription
            return
        }
        guard let result = packet["result"] as? [String: Any] else { throw Failure.response }
        switch pending.call {
        case .initialize:
            guard result["protocolVersion"] as? Int == 1 else { throw Failure.protocolVersion }
            guard let workspace else { throw Failure.response }
            call(.new, params: ["cwd": workspace, "mcpServers": []], on: link)
        case .new:
            guard let id = result["sessionId"] as? String, !id.isEmpty else { throw Failure.response }
            link.sessionID = id
            link.deadline?.cancel()
            transcriptAgent = link.agent
            messages = []
            tools = []
            phase = .ready
        case .prompt:
            guard let reason = result["stopReason"] as? String else { throw Failure.response }
            stopReason = reason
            completeTurn(on: link)
        }
    }

    private func receiveRequest(_ method: String, id: Any, params: [String: Any], on link: Connection) {
        guard method == "session/request_permission" else {
            write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not supported"]], on: link)
            return
        }
        guard phase == .responding, let sessionID = link.sessionID,
              params["sessionId"] as? String == sessionID, permissions.count < 8 else {
            permissionResponse(id, option: nil, on: link)
            return
        }
        let options = params["options"] as? [[String: Any]] ?? []
        let tool = params["toolCall"] as? [String: Any]
        let toolID = tool?["toolCallId"] as? String
        let title = tool?["title"] as? String ?? tools.first(where: { $0.id == toolID })?.title ?? ""
        let details = tool.flatMap(Self.permissionDetails)
        let choices: [Permission.Choice] = options.prefix(12).compactMap { choice in
            guard let kind = choice["kind"] as? String, let id = choice["optionId"] as? String,
                  let name = choice["name"] as? String, !name.isEmpty else { return nil }
            if kind == "reject_once" { return .init(id: id, name: String(name.prefix(180)), allows: false) }
            guard kind == "allow_once", details != nil else { return nil }
            return .init(id: id, name: String(name.prefix(180)), allows: true)
        }
        let names = Dictionary(grouping: choices, by: \.name)
        let ids = Dictionary(grouping: choices, by: \.id)
        permissions.append(Permission(rpcID: id, title: String(title.prefix(300)), details: details,
            choices: choices.filter { names[$0.name]?.count == 1 && ids[$0.id]?.count == 1 }))
    }

    private static func permissionDetails(_ tool: [String: Any]) -> String? {
        let input = tool["rawInput"]
        let locations = tool["locations"] as? [[String: Any]] ?? []
        let paths = locations.compactMap { $0["path"] as? String }.filter { !$0.isEmpty }
        let content = tool["content"] as? [[String: Any]] ?? []
        let hasInput = input != nil && !(input is NSNull) &&
            (input as? [String: Any])?.isEmpty != true &&
            (input as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != true
        let hasPaths = !paths.isEmpty && paths.count == locations.count
        let hasDiff = content.contains { $0["type"] as? String == "diff" &&
            ($0["path"] as? String)?.isEmpty == false && ($0["newText"] is String || $0["oldText"] is String) }
        let filesystemChange = ["edit", "delete", "move"].contains(tool["kind"] as? String ?? "")
        guard filesystemChange ? (hasPaths || hasDiff) : (hasInput || hasPaths || hasDiff),
              let data = try? JSONSerialization.data(withJSONObject: tool, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              data.count <= 6000 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func receiveNotification(_ method: String, params: [String: Any], on link: Connection) {
        if method == "$/cancel_request", let id = params["requestId"] as? NSObject,
           let index = permissions.firstIndex(where: { id.isEqual($0.rpcID) }) {
            permissionResponse(permissions.remove(at: index).rpcID, option: nil, on: link)
            return
        }
        guard method == "session/update", phase == .responding || phase == .stopping,
              let sessionID = link.sessionID, params["sessionId"] as? String == sessionID,
              let update = params["update"] as? [String: Any], let kind = update["sessionUpdate"] as? String else { return }
        switch kind {
        case "agent_message_chunk":
            guard let index = replyIndex, let content = update["content"] as? [String: Any],
                  content["type"] as? String == "text", let text = content["text"] as? String else { return }
            messages[index].text += String(text.prefix(max(0, 80_000 - messages[index].text.utf16.count)))
        case "tool_call", "tool_call_update":
            guard let id = update["toolCallId"] as? String else { return }
            let title = (update["title"] as? String).map { String($0.prefix(300)) }
            let status = update["status"] as? String
            if let index = tools.firstIndex(where: { $0.id == id }) {
                if let title { tools[index].title = title }
                if let status { tools[index].status = status }
            } else if tools.count < 100, let title {
                tools.append(Tool(id: id, title: title, status: status ?? "pending"))
            }
        default: break
        }
    }

    private func completeTurn(on link: Connection) {
        for permission in permissions { permissionResponse(permission.rpcID, option: nil, on: link) }
        permissions = []
        link.deadline?.cancel()
        phase = .ready
        finishReply()
    }

    private func finishReply() {
        if let replyIndex, messages[replyIndex].text.isEmpty { messages.remove(at: replyIndex) }
        replyIndex = nil
    }

    private func permissionResponse(_ id: Any, option: String?, on link: Connection) {
        let outcome = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
        write(["jsonrpc": "2.0", "id": id, "result": ["outcome": outcome]], on: link)
    }

    private func call(_ call: Call, params: [String: Any], on link: Connection) {
        link.sequence += 1
        link.pending = (link.sequence, call)
        write(["jsonrpc": "2.0", "id": link.sequence, "method": call.rawValue, "params": params], on: link)
    }

    private func write(_ packet: [String: Any], on link: Connection) {
        guard let data = try? JSONSerialization.data(withJSONObject: packet) else {
            fail(link, with: .response)
            return
        }
        let prior = link.write
        link.write = Task { [weak self, weak link] in
            await prior?.value
            guard !Task.isCancelled, let self, let link, self.connection === link else { return }
            do {
                let (_, response) = try await link.session.data(for: link.request("POST", body: data))
                guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw Failure.closed }
            } catch {
                self.fail(link, with: .closed)
            }
        }
    }

    private func armDeadline(_ link: Connection, seconds: Int, failure: Failure) {
        link.deadline?.cancel()
        link.deadline = Task { [weak self, weak link] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            if let link { self?.fail(link, with: failure) }
        }
    }

    private func fail(_ link: Connection, with failure: Failure) {
        guard connection === link else { return }
        disconnect()
        error = failure.localizedDescription
    }
}
#endif
