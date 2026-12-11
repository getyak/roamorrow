import Foundation

/// Thin client of the backend companion loop.
///
/// The device creates one run, polls it and answers the device tools the
/// backend asks for. Authentication, quota and failure mapping follow the
/// existing harness client so a signed-out account fails the same way.
@MainActor
final class CompanionRunClient {
    enum Failure: Error, LocalizedError {
        case unconfigured, unavailable, signInRequired, permissionRequired, rejected, network
        /// The run did not finish inside the polling budget.
        case timedOut
        /// The run ended without a reply payload.
        case noResult

        var errorDescription: String? {
            switch self {
            case .unconfigured, .unavailable: return "companion.run.unavailable"
            case .signInRequired: return "companion.run.signInRequired"
            case .permissionRequired: return "companion.run.permissionRequired"
            case .rejected: return "companion.run.rejected"
            case .network: return "companion.run.network"
            case .timedOut: return "companion.run.timedOut"
            case .noResult: return "companion.run.noResult"
            }
        }
    }

    private let baseURL: URL?
    private let transport: URLSession
    private let account: EmailAccountService

    init(baseURL: URL? = Secrets.resolvedHarnessBaseURL(), transport: URLSession = AccountHTTP.transport(),
         account: EmailAccountService = .shared) {
        self.baseURL = baseURL.flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }
        self.transport = transport
        self.account = account
    }

    /// Creates the run. Repeating the same run id is idempotent on the backend.
    func createRun(conversationID: UUID, runID: UUID, messageID: UUID,
                   text: String, context: CompanionRunContext) async throws -> CompanionRun {
        let request = CompanionRunCreateRequest(conversationID: Self.identifier(conversationID),
                                                runID: Self.identifier(runID),
                                                messageID: Self.identifier(messageID),
                                                text: text, context: context)
        let body = try JSONEncoder().encode(request)
        return try await call("companion-runs", method: "POST", body: body)
    }

    func run(conversationID: UUID, runID: UUID) async throws -> CompanionRun {
        try await call(Self.runPath(conversationID: conversationID, runID: runID))
    }

    func submitToolResult(conversationID: UUID, runID: UUID, callID: String, name: String,
                          result: [String: CompanionJSONValue]) async throws -> CompanionRun {
        let body = try JSONEncoder().encode(CompanionToolResultRequest(callID: callID, name: name, result: result))
        return try await call(Self.runPath(conversationID: conversationID, runID: runID) + "/tool-results",
                              method: "POST", body: body)
    }

    func cancelRun(conversationID: UUID, runID: UUID) async throws -> CompanionRun {
        try await call(Self.runPath(conversationID: conversationID, runID: runID), method: "DELETE")
    }

    func messages(conversationID: UUID) async throws -> [CompanionConversationMessage] {
        let history: CompanionConversationHistory = try await call(
            "companion-conversations/\(Self.identifier(conversationID))/messages")
        return history.messages
    }

    /// The backend only accepts lower case UUID identities.
    static func identifier(_ id: UUID) -> String { id.uuidString.lowercased() }

    static func runPath(conversationID: UUID, runID: UUID) -> String {
        "companion-runs/\(identifier(conversationID))/\(identifier(runID))"
    }

    private func call<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil,
                                   maxResponseBytes: Int = 512 * 1_024) async throws -> T {
        let data = try await request("v1/harness/" + path, method: method, body: body,
                                     maxResponseBytes: maxResponseBytes)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw Failure.rejected }
    }

    private func request(_ path: String, method: String, body: Data?, maxResponseBytes: Int) async throws -> Data {
        guard let baseURL else { throw Failure.unconfigured }
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try Task.checkCancellation()
        let expectedIdentity = account.identity
        let identityGeneration = account.identityGeneration
        let token: String
        do { token = try await account.accessToken() }
        catch {
            try Task.checkCancellation()
            switch error as? EmailAccountService.Failure {
            case .network: throw Failure.network
            case .unavailable, .storage: throw Failure.unavailable
            default: throw Failure.signInRequired
            }
        }
        try Task.checkCancellation()
        guard account.identity == expectedIdentity, account.identityGeneration == identityGeneration else {
            throw Failure.signInRequired
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let generation = account.generation
        let data: Data
        let response: URLResponse
        do { (data, response) = try await transport.data(for: request) }
        catch { if Task.isCancelled { throw CancellationError() }; throw Failure.network }
        try Task.checkCancellation()
        guard account.identity == expectedIdentity, account.generation == generation else { throw Failure.signInRequired }
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        switch http.statusCode {
        case 200..<300: break
        case 401: throw Failure.signInRequired
        case 403: throw Failure.permissionRequired
        case 404: throw Failure.rejected
        case 429, 503: throw Failure.unavailable
        default: throw Failure.rejected
        }
        guard data.count <= maxResponseBytes else { throw Failure.rejected }
        return data
    }
}

/// Drives one backend run.
///
/// `queued` and `running` poll every two seconds for at most ninety seconds.
/// `waiting` parks on the device: the pending tool runs on the device and its
/// result goes back before polling continues. Every terminal status stops the
/// loop.
@MainActor
final class CompanionRunSession {
    typealias ToolExecutor = @MainActor (CompanionRun.PendingTool) async -> [String: CompanionJSONValue]

    private let client: CompanionRunClient
    private let toolExecutor: ToolExecutor?
    private let pollInterval: Duration
    private let budget: Duration

    init(client: CompanionRunClient, toolExecutor: ToolExecutor? = nil,
         pollInterval: Duration = .seconds(2), budget: Duration = .seconds(90)) {
        self.client = client
        self.toolExecutor = toolExecutor
        self.pollInterval = pollInterval
        self.budget = budget
    }

    /// Creates the run and drives it to a terminal state.
    func execute(conversationID: UUID, messageID: UUID, text: String,
                 context: CompanionRunContext) async throws -> CompanionRun {
        let runID = UUID()
        let run = try await client.createRun(conversationID: conversationID, runID: runID,
                                             messageID: messageID, text: text, context: context)
        return try await drive(conversationID: conversationID, runID: runID, run: run)
    }

    func drive(conversationID: UUID, runID: UUID, run initial: CompanionRun) async throws -> CompanionRun {
        do {
            return try await loop(conversationID: conversationID, runID: runID, run: initial)
        } catch {
            // A device that gave up must not leave the backend running: a
            // cancelled turn and a turn that ran out of polling budget both end
            // the run on the server.
            if error is CancellationError || error is CompanionRunClient.Failure {
                _ = try? await client.cancelRun(conversationID: conversationID, runID: runID)
            }
            throw error
        }
    }

    private func loop(conversationID: UUID, runID: UUID, run initial: CompanionRun) async throws -> CompanionRun {
        var run = initial
        var answered: Set<String> = []
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: budget)
        while true {
            try Task.checkCancellation()
            if run.status.isTerminal { return run }
            if run.status == .waiting, let pending = run.pendingTool {
                guard !answered.contains(pending.callID) else {
                    // The backend repeated a call the device already answered.
                    guard clock.now < deadline else { throw CompanionRunClient.Failure.timedOut }
                    try await clock.sleep(for: pollInterval)
                    run = try await client.run(conversationID: conversationID, runID: runID)
                    continue
                }
                answered.insert(pending.callID)
                let payload: [String: CompanionJSONValue]
                if let toolExecutor {
                    payload = await toolExecutor(pending)
                } else {
                    payload = ["status": .string("error"), "error": .string("tool_unavailable")]
                }
                run = try await client.submitToolResult(conversationID: conversationID, runID: runID,
                                                       callID: pending.callID, name: pending.name, result: payload)
                continue
            }
            guard clock.now < deadline else { throw CompanionRunClient.Failure.timedOut }
            try await clock.sleep(for: pollInterval)
            run = try await client.run(conversationID: conversationID, runID: runID)
        }
    }
}
