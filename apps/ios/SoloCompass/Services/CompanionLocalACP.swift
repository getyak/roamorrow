#if targetEnvironment(macCatalyst)
import Foundation
import Observation

struct LocalACPChatApproval: Identifiable {
    struct Choice: Identifiable {
        let id: String
        let name: String
    }

    let id: UUID
    let title: String
    let details: String?
    let choices: [Choice]
}

/// Connects a persisted Companion turn to one local Agent. Keep provider
/// sessions separate and tear them down with the Companion conversation.
@MainActor
@Observable
final class CompanionLocalACP {
    enum Failure: LocalizedError {
        case bridge, adapter(String), timeout, empty

        var errorDescription: String? {
            switch self {
            case .bridge:
                return NSLocalizedString("acp.chat.bridge_missing", value: "Roamorrow couldn't find the local Agent bridge.", comment: "")
            case .adapter(let message): return message
            case .timeout:
                return NSLocalizedString("acp.chat.timeout", value: "The local Agent didn't finish in time.", comment: "")
            case .empty:
                return NSLocalizedString("acp.chat.empty", value: "The local Agent returned an empty reply.", comment: "")
            }
        }
    }

    private struct Session {
        let bridge: LocalACPBridgeConfiguration
        let catalog: Data
        let memoryEpoch: Date?
        let conversation: LocalACPConversation
    }

    private(set) var available: [LocalACPAgent] = []
    private(set) var activeAgent: LocalACPAgent?
    private(set) var liveText = ""
    private(set) var toolName: String?
    private(set) var nativeApproval: LocalACPChatApproval?
    @ObservationIgnored private var sessions: [LocalACPAgent: Session] = [:]
    @ObservationIgnored private var activeTurn: UUID?
    @ObservationIgnored private var usedPrivateTool = false
    @ObservationIgnored private var decision: CheckedContinuation<Bool, Never>?

    var approval: LocalACPChatApproval? {
        if let nativeApproval { return nativeApproval }
        guard let activeAgent, let request = sessions[activeAgent]?.conversation.permissions.first else { return nil }
        return .init(id: request.id, title: request.title, details: request.details,
                     choices: request.choices.map { .init(id: $0.id, name: $0.name) })
    }

    func refresh() async {
        let observed = LocalACPBridgeConfiguration.load()
        let agents = await observed?.availableAgents() ?? []
        guard !Task.isCancelled, observed == LocalACPBridgeConfiguration.load() else { return }
        available = agents
    }

    func decide(_ option: String?) {
        if nativeApproval != nil {
            resolveDecision(option == "allow")
            return
        }
        guard let activeAgent, let conversation = sessions[activeAgent]?.conversation,
              let request = conversation.permissions.first else { return }
        conversation.decide(request.id, option: option)
    }

    func authorize(name: String, arguments: String, turn: UUID) async -> Bool {
        guard activeTurn == turn, decision == nil else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard activeTurn == turn, !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                decision = continuation
                nativeApproval = .init(id: UUID(), title: name, details: arguments,
                    choices: [
                        .init(id: "deny", name: NSLocalizedString("acp.chat.deny", value: "Deny", comment: "")),
                        .init(id: "allow", name: NSLocalizedString("acp.chat.allow", value: "Allow once", comment: ""))
                    ])
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard self?.activeTurn == turn else { return }
                self?.resolveDecision(false)
            }
        }
    }

    func markPrivateTool(turn: UUID) {
        if activeTurn == turn { usedPrivateTool = true }
    }

    private func resolveDecision(_ allow: Bool) {
        let pending = decision
        decision = nil
        nativeApproval = nil
        pending?.resume(returning: allow)
    }

    func stop() {
        if let activeAgent, let session = sessions.removeValue(forKey: activeAgent) {
            session.conversation.stop()
            session.conversation.disconnect()
        }
        activeTurn = nil
        usedPrivateTool = false
        activeAgent = nil
        liveText = ""
        toolName = nil
        resolveDecision(false)
    }

    func reset() {
        stop()
        for session in sessions.values { session.conversation.disconnect() }
        sessions.removeAll()
    }

    func respond(
        agent: LocalACPAgent, turn: UUID, prompt: String, tools: [[String: Any]],
        memoryEpoch: Date?, isHistoricalRetry: Bool,
        execute: @escaping (LocalACPConversation.MCPCall) async -> (text: String, isError: Bool)
    ) async throws -> String {
        guard let bridge = LocalACPBridgeConfiguration.load(), bridge.agents.contains(agent) else { throw Failure.bridge }
        try Task.checkCancellation()
        let sortedTools = tools.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        let catalog = try JSONSerialization.data(withJSONObject: sortedTools, options: [.sortedKeys])
        let conversation: LocalACPConversation
        if !isHistoricalRetry, let existing = sessions[agent], existing.bridge == bridge,
           existing.catalog == catalog, existing.memoryEpoch == memoryEpoch, existing.conversation.phase == .ready {
            conversation = existing.conversation
        } else {
            sessions.removeValue(forKey: agent)?.conversation.disconnect()
            conversation = LocalACPConversation()
            sessions[agent] = Session(bridge: bridge, catalog: catalog, memoryEpoch: memoryEpoch, conversation: conversation)
            conversation.connect(agent: agent, bridge: bridge, tools: sortedTools)
        }
        activeAgent = agent
        activeTurn = turn
        usedPrivateTool = false
        liveText = ""
        toolName = nil
        var completed = false
        defer {
            if activeTurn == turn {
                if completed {
                    conversation.executeMCP = nil
                    if usedPrivateTool || isHistoricalRetry {
                        sessions.removeValue(forKey: agent)?.conversation.disconnect()
                    }
                    usedPrivateTool = false
                    activeTurn = nil
                    activeAgent = nil
                    liveText = ""
                    toolName = nil
                    resolveDecision(false)
                } else { stop() }
            }
        }
        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(35))
        while conversation.phase == .connecting {
            try await Task.sleep(for: .milliseconds(60))
            guard activeTurn == turn else { throw CancellationError() }
            guard ContinuousClock.now < startupDeadline else { throw Failure.timeout }
        }
        if let error = conversation.error { throw Failure.adapter(error) }
        guard conversation.phase == .ready else { throw Failure.bridge }
        let messageCount = conversation.messages.count
        conversation.executeMCP = { [weak self] call in
            guard let self, self.activeTurn == turn else { return ("The conversation changed.", true) }
            self.toolName = call.name
            defer { if self.activeTurn == turn { self.toolName = nil } }
            return await execute(call)
        }
        guard conversation.send(prompt) else { throw Failure.empty }

        let deadline = ContinuousClock.now.advanced(by: .seconds(240))
        while conversation.phase == .responding || conversation.phase == .stopping {
            if activeTurn == turn, let last = conversation.messages.last, last.isReply { liveText = last.text }
            try await Task.sleep(for: .milliseconds(65))
            guard activeTurn == turn else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
        }
        if let error = conversation.error { throw Failure.adapter(error) }
        guard conversation.phase == .ready, conversation.stopReason != "cancelled" else { throw CancellationError() }
        let reply = conversation.messages.count > messageCount + 1
            ? conversation.messages.last.flatMap { $0.isReply ? $0.text : nil } ?? "" : ""
        completed = true
        return reply
    }
}
#endif
