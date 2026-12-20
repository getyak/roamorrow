import Foundation

/// Account-scoped wire contract: docs/architecture/deepseek-onboarding-harness.md.
@MainActor
final class TravelerHarnessClient {
    struct Capabilities: Decodable, Sendable {
        let email_auth: Bool
        let google: Bool
        let deepseek: Bool
        let database: Bool
    }
    struct GoogleConnection: Codable, Equatable, Sendable {
        var connected: Bool
        var email: String
        var scopes: [String]
    }
    struct Profile: Codable, Equatable, Sendable {
        let user_id: String
        let email: String
        var display_name: String
        var home_city: String
        var interests: [String]
        var ai_context_consent: Bool
        var google: GoogleConnection
    }
    struct ProfileUpdate: Encodable {
        let display_name: String
        let home_city: String
        let interests: [String]
        let ai_context_consent: Bool
    }
    struct Authorization: Decodable { let authorization_url: URL; let expires_at: String }
    struct Disconnection: Decodable { let disconnected: Bool; let provider_revocation_confirmed: Bool }
    private struct DeletionReceipt: Decodable { let status: String }
    struct ChatResponse: Decodable {
        struct ToolCall: Decodable, Equatable, Sendable { let name: String; let status: String }
        let reply: String
        let tool_calls: [ToolCall]
    }
    struct ChatRun: Decodable, Equatable, Identifiable, Sendable {
        enum Status: String, Decodable, Sendable {
            case queued, running, waiting, completed, partial, failed, cancelled

            var canCancel: Bool { self == .queued || self == .running || self == .waiting }
        }
        enum Phase: String, Decodable, Sendable {
            case queued, planning, reading, synthesizing, waiting, finished
        }
        struct Output: Decodable, Equatable, Sendable {
            let reply: String
            let tool_calls: [ChatResponse.ToolCall]
            let sources: [String]
        }
        let id: UUID
        let conversation_id: UUID
        let message: String
        let status: Status
        let phase: Phase
        let tool_calls: Int
        let error: String?
        let result: Output?
    }
    private struct ChatRunCapabilities: Decodable { let available: Bool }
    private struct ChatRunHistory: Decodable { let runs: [ChatRun] }
    private struct ChatRunInput: Encodable { let message: String }

    enum Failure: Error, LocalizedError {
        case unconfigured, unavailable, signInRequired, permissionRequired, rejected, network
        var errorDescription: String? { accountText("harness.error.\(self)") }
    }

    private let configuredOrigin: URL?
    private var baseURL: URL? {
        account === EmailAccountService.shared ? Secrets.resolvedHarnessBaseURL() : configuredOrigin
    }
    private let transport: URLSession
    private let account: EmailAccountService

    init(baseURL: URL? = Secrets.resolvedHarnessBaseURL(), transport: URLSession = AccountHTTP.transport(),
         account: EmailAccountService = .shared) {
        self.configuredOrigin = baseURL.flatMap { Self.validatedOrigin($0.absoluteString) }
        self.transport = transport
        self.account = account
    }

    nonisolated static func validatedOrigin(_ raw: String) -> URL? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "https", let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, components.path.isEmpty || components.path == "/" else { return nil }
        return components.url
    }

    func personalSync(_ request: PersonalSyncRequest) async throws -> PersonalSyncReply {
        try await call("personal/sync", method: "POST", body: JSONEncoder().encode(request),
                       maxResponseBytes: 10 * 1_024 * 1_024)
    }

    func capabilities() async throws -> Capabilities { try await call("capabilities", authenticated: false) }
    func profile() async throws -> Profile { try await call("profile") }

    func requestAccountDeletion() async throws {
        let receipt: DeletionReceipt = try await call("account/deletion", method: "POST")
        guard receipt.status == "pending" else { throw Failure.rejected }
    }

    func save(_ profile: ProfileUpdate) async throws -> Profile {
        try await call("profile", method: "PUT", body: JSONEncoder().encode(profile))
    }

    func startGoogle(calendar: Bool, mail: Bool) async throws -> Authorization {
        let body = try JSONSerialization.data(withJSONObject: ["calendar": calendar, "mail": mail])
        return try await googleAuthorization("google/start", body: body)
    }

    func disconnectGoogle() async throws -> Disconnection { try await call("google", method: "DELETE") }

    struct VoiceOptions: Decodable {
        let doubao: Bool
        let languages: [String]
    }

    func voiceOptions() async throws -> VoiceOptions { try await call("voice") }

    func transcribeVoice(audio: Data, language: String?, owner: String) async throws -> String {
        struct Response: Decodable { let text: String; let provider: String }
        guard account.identity?.userID == owner else { throw Failure.signInRequired }
        let data = try await request("v1/harness/voice/transcribe", method: "POST", body: audio,
                                     authenticated: true, maxResponseBytes: 128 * 1024, voiceLanguage: language)
        let result = try JSONDecoder().decode(Response.self, from: data)
        guard result.provider == "doubao" else { throw Failure.rejected }
        return result.text
    }

    func ask(_ message: String) async throws -> ChatResponse {
        let body = try JSONSerialization.data(withJSONObject: ["message": message])
        return try await call("chat", method: "POST", body: body)
    }

    func syncAgentMemory(owner: UUID, request: AgentMemoryCloudRequest) async throws -> AgentMemoryCloudResponse {
        guard account.identity.flatMap({ UUID(uuidString: $0.userID) }) == owner else { throw Failure.signInRequired }
        let payload = try AgentRuntimeJSON.encoder().encode(request)
        return try await call("agent-memory/sync", method: "POST", body: payload,
                              maxResponseBytes: 3 * 1_024 * 1_024, decoder: AgentRuntimeJSON.decoder())
    }

    func syncCompanionWorkspace(_ input: CompanionWorkspaceRequest) async throws -> CompanionWorkspaceResponse {
        try await call("companion-workspace/sync", method: "POST", body: AgentRuntimeJSON.encoder().encode(input),
            maxResponseBytes: 3 * 1_024 * 1_024, decoder: AgentRuntimeJSON.decoder())
    }

    func chatRunsAvailable() async throws -> Bool {
        let response: ChatRunCapabilities = try await call("chat-runs/capabilities")
        return response.available
    }

    func chatRuns(in conversation: UUID) async throws -> [ChatRun] {
        let response: ChatRunHistory = try await call(chatRunPath(conversation))
        guard response.runs.allSatisfy({ $0.conversation_id == conversation }),
              Set(response.runs.map(\.id)).count == response.runs.count else { throw Failure.rejected }
        return response.runs
    }

    func startChatRun(in conversation: UUID, id: UUID, message: String) async throws -> ChatRun {
        let body = try JSONEncoder().encode(ChatRunInput(message: message))
        let run = try await requestChatRun(in: conversation, id: id, method: "PUT", body: body)
        guard run.message == message else { throw Failure.rejected }
        return run
    }

    func chatRun(in conversation: UUID, id: UUID) async throws -> ChatRun {
        try await requestChatRun(in: conversation, id: id, method: "GET")
    }

    func cancelChatRun(in conversation: UUID, id: UUID) async throws -> ChatRun {
        try await requestChatRun(in: conversation, id: id, method: "DELETE")
    }

    func reconnectChatRun(in conversation: UUID, id: UUID) async throws -> Authorization {
        try await googleAuthorization(chatRunPath(conversation, id: id) + "/reconnect")
    }

    private func requestChatRun(in conversation: UUID, id: UUID, method: String, body: Data? = nil) async throws -> ChatRun {
        let run: ChatRun = try await call(chatRunPath(conversation, id: id), method: method, body: body)
        guard run.conversation_id == conversation, run.id == id else { throw Failure.rejected }
        return run
    }

    private func chatRunPath(_ conversation: UUID, id: UUID? = nil) -> String {
        let base = "chat-runs/\(conversation.uuidString.lowercased())"
        guard let id else { return base }
        return "\(base)/\(id.uuidString.lowercased())"
    }

    private func googleAuthorization(_ path: String, body: Data? = nil) async throws -> Authorization {
        let result: Authorization = try await call(path, method: "POST", body: body)
        let url = result.authorization_url
        guard url.scheme == "https", url.host == "accounts.google.com", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { throw Failure.rejected }
        return result
    }

    private func call<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil,
                                   authenticated: Bool = true, maxResponseBytes: Int = 512 * 1_024,
                                   decoder: JSONDecoder = JSONDecoder()) async throws -> T {
        let expectedIdentity = account.identity
        let data = try await request("v1/harness/" + path, method: method, body: body,
                                     authenticated: authenticated, maxResponseBytes: maxResponseBytes)
        do {
            let value = try decoder.decode(T.self, from: data)
            if let profile = value as? Profile, profile.user_id != expectedIdentity?.userID { throw Failure.rejected }
            return value
        }
        catch { throw Failure.rejected }
    }

    #if targetEnvironment(macCatalyst)
    /// Relay only the account service's advertised tools, using the account
    /// transport here. The local Agent receives results and never the bearer.
    func localAgentMCP(method: String, arguments: [String: Any]) async throws -> [String: Any] {
        guard ["tools/list", "tools/call"].contains(method), let identity = account.identity else {
            throw Failure.signInRequired
        }
        let generation = account.identityGeneration
        guard try await profile().ai_context_consent, account.identity == identity,
              account.identityGeneration == generation else { throw Failure.permissionRequired }
        let id = UUID().uuidString
        let input = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "method": method, "params": arguments
        ])
        let data = try await request("mcp", method: "POST", body: input,
                                     authenticated: true, maxResponseBytes: 64_000)
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope["id"] as? String == id, let result = envelope["result"] as? [String: Any] else {
            throw Failure.rejected
        }
        if method == "tools/call" {
            guard try await profile().ai_context_consent else { throw Failure.permissionRequired }
        }
        try Task.checkCancellation()
        guard account.identity == identity, account.identityGeneration == generation else { throw Failure.signInRequired }
        return result
    }
    #endif

    private func request(_ path: String, method: String, body: Data?, authenticated: Bool,
                         maxResponseBytes: Int, voiceLanguage: String? = nil) async throws -> Data {
        guard let baseURL else { throw Failure.unconfigured }
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: ["v1/harness/chat", "v1/harness/personal/sync"].contains(path) ? 60 : 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if path == "v1/harness/voice/transcribe" {
            request.timeoutInterval = 75
            request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
            request.setValue(voiceLanguage, forHTTPHeaderField: "X-Voice-Language")
            request.cachePolicy = .reloadIgnoringLocalCacheData
        }
        if path == "mcp" { request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept") }
        try Task.checkCancellation()
        let expectedIdentity = account.identity
        let identityGeneration = account.identityGeneration
        if authenticated {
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
        }
        let generation = account.generation
        let data: Data
        let response: URLResponse
        do { (data, response) = try await PrivateRoute.data(request, via: transport) }
        catch { if Task.isCancelled { throw CancellationError() }; throw Failure.network }
        try Task.checkCancellation()
        guard !authenticated || (account.identity == expectedIdentity && account.generation == generation) else { throw Failure.signInRequired }
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        switch http.statusCode {
        case 200..<300: break
        case 401: throw Failure.signInRequired
        case 403: throw Failure.permissionRequired
        case 409 where path == "v1/harness/personal/sync": throw PersonalSyncFailure.serverBehind
        case 410 where path == "v1/harness/agent-memory/sync": throw AgentMemoryCloudFailure.accountDeleting
        case 410 where path == "v1/harness/companion-workspace/sync": throw CompanionWorkspaceError.accountDeleting
        case 429, 503: throw Failure.unavailable
        default: throw Failure.rejected
        }
        guard data.count <= maxResponseBytes else { throw Failure.rejected }
        return data
    }
}
