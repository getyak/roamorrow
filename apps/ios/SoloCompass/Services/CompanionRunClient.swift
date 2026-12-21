import Foundation

/// Thin client of the backend companion loop.
///
/// The device creates one run, polls it and answers the device tools the
/// backend asks for. Authentication, quota and failure mapping follow the
/// existing harness client so a signed-out account fails the same way.
@MainActor
final class CompanionRunClient {
    enum Failure: Error, LocalizedError {
        case unconfigured, unavailable, busy, signInRequired, permissionRequired, rejected, network
        /// The run did not finish inside the polling budget.
        case timedOut
        /// The run ended without a reply payload.
        case noResult
        /// The server reported a status this build does not know.
        case unknownStatus

        var errorDescription: String? {
            switch self {
            case .busy:
                return Self.text("companion.run.busy", "Too many requests. Wait a moment and retry.")
            case .unconfigured, .unavailable:
                return Self.text("companion.run.unavailable", "The companion service is unavailable right now.")
            case .signInRequired:
                return Self.text("companion.run.signInRequired", "Sign in to continue this turn.")
            case .permissionRequired:
                return Self.text("companion.run.permissionRequired", "This turn needs an authorization you have not granted.")
            case .rejected:
                return Self.text("companion.run.rejected", "The service could not complete this turn. Please retry.")
            case .network:
                return Self.text("companion.run.network", "Cannot reach the companion service. Check your connection and retry.")
            case .timedOut:
                return Self.text("companion.run.timedOut", "The reply did not arrive in time. Your words are saved and ready to retry.")
            case .noResult:
                return Self.text("companion.run.noResult", "The reply came back empty. Your words are saved and ready to retry.")
            case .unknownStatus:
                return Self.text("companion.run.unknownStatus", "The service reported a state this version cannot read. Your words are saved and ready to retry.")
            }
        }

        /// The user-facing copy of a failure. The key exists in every
        /// localization, so the message never shows a raw key.
        private static func text(_ key: String, _ fallback: String) -> String {
            NSLocalizedString(key, value: fallback, comment: "Companion run failure")
        }
    }

    private let configuredOrigin: URL?
    private var baseURL: URL? {
        account === EmailAccountService.shared ? Secrets.resolvedHarnessBaseURL() : configuredOrigin
    }
    private let transport: URLSession
    private let account: EmailAccountService

    init(baseURL: URL? = Secrets.resolvedHarnessBaseURL(), transport: URLSession = AccountHTTP.transport(),
         account: EmailAccountService = .shared) {
        self.configuredOrigin = baseURL.flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }
        self.transport = transport
        self.account = account
    }

    /// Creates the run. Repeating the same run id is idempotent on the backend.
    func createRun(conversationID: UUID, runID: UUID, messageID: UUID,
                   text: String, context: CompanionRunContext) async throws -> CompanionRun {
        // Freeze the actual inventory, independent of message wording. Older peers
        // understand only the v1 body and feature headers.
        var context = context
        let selectedTrip = context.selectedTrip
        // The original v2 header is strict on older servers.
        let dining = context.deviceTools.contains("search_device_dining")
        let inventory = context.deviceTools.filter { $0 != "search_device_dining" }.joined(separator: ",")
        let trips = context.deviceTools.contains("draft_chat_trip")
        let visits = context.deviceTools.contains("check_visit_history")
        let offerRecall = context.deviceTools.contains("recall_memory")
        let v1: Set<String> = ["plan_route", "present_place", "save_place", "manage_follow_up"]
        context.deviceTools.removeAll { !v1.contains($0) }
        let request = CompanionRunCreateRequest(conversationID: Self.identifier(conversationID),
                                                runID: Self.identifier(runID),
                                                messageID: Self.identifier(messageID),
                                                text: text, context: context)
        let body = try JSONEncoder().encode(request)
        return try await call("companion-runs", method: "POST", body: body, offerRecall: offerRecall, visits: visits, trips: trips, inventory: inventory, selectedTrip: selectedTrip, dining: dining)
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

    func accountPage(after cursor: Int64) async throws -> CompanionAccountPage {
        let generation = account.identityGeneration
        let bytes = try await request("v1/harness/companion-conversations/sync", method: "POST",
            body: JSONEncoder().encode(["cursor": cursor]), maxResponseBytes: 2 * 1024 * 1024,
            offerRecall: false, visits: false, trips: false, inventory: "", selectedTrip: false, dining: false)
        guard generation == account.identityGeneration else { throw Failure.signInRequired }
        return try CompanionCheckFeed.decode(bytes)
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
                                   maxResponseBytes: Int = 512 * 1_024, offerRecall: Bool = false, visits: Bool = false, trips: Bool = false, inventory: String = "", selectedTrip: Bool = false, dining: Bool = false) async throws -> T {
        let endpoint = "v1/harness/" + path
        let owner = account.identityGeneration
        let data: Data
        do {
            data = try await request(endpoint, method: method, body: body, maxResponseBytes: maxResponseBytes, offerRecall: offerRecall, visits: visits, trips: trips, inventory: inventory, selectedTrip: selectedTrip, dining: dining)
        } catch Failure.network {
            // Retry only a status read or an idempotent create with the exact same run ID.
            // Never replay a device tool receipt or switch accounts during the delay.
            guard (method == "GET" && path.hasPrefix("companion-runs/")) ||
                    (method == "POST" && path == "companion-runs") else { throw Failure.network }
            try await Task.sleep(for: .milliseconds(650))
            try Task.checkCancellation()
            guard account.identityGeneration == owner else { throw Failure.signInRequired }
            data = try await request(endpoint, method: method, body: body, maxResponseBytes: maxResponseBytes, offerRecall: offerRecall, visits: visits, trips: trips, inventory: inventory, selectedTrip: selectedTrip, dining: dining)
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw Failure.rejected }
    }

    private func request(_ path: String, method: String, body: Data?, maxResponseBytes: Int, offerRecall: Bool, visits: Bool, trips: Bool, inventory: String, selectedTrip: Bool, dining: Bool) async throws -> Data {
        guard let baseURL else { throw Failure.unconfigured }
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        if path == "v1/harness/companion-runs", method == "POST" {
            request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Checks")
            if dining { request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Device-Dining") }
            if selectedTrip { request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Selected-Trip") }
            if !inventory.isEmpty { request.setValue(inventory, forHTTPHeaderField: "X-Roamorrow-Device-Tools") }
            request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Presentations")
            request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Multistop")
            if trips { request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Trips") }
            if visits { request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Visits") }
            if offerRecall { request.setValue("1", forHTTPHeaderField: "X-Roamorrow-Recall") }
        }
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
        do { (data, response) = try await PrivateRoute.data(request, via: transport) }
        catch { if Task.isCancelled { throw CancellationError() }; throw Failure.network }
        try Task.checkCancellation()
        guard account.identity == expectedIdentity, account.generation == generation else { throw Failure.signInRequired }
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        switch http.statusCode {
        case 200..<300: break
        case 401: throw Failure.signInRequired
        case 403: throw Failure.permissionRequired
        case 404: throw Failure.rejected
        case 502, 504: throw Failure.network
        case 429: throw Failure.busy
        case 503: throw Failure.unavailable
        default: throw Failure.rejected
        }
        guard data.count <= maxResponseBytes else { throw Failure.rejected }
        return data
    }
}

@MainActor
protocol CompanionRunTransport: AnyObject {
    func createRun(conversationID: UUID, runID: UUID, messageID: UUID, text: String,
                   context: CompanionRunContext) async throws -> CompanionRun
    func run(conversationID: UUID, runID: UUID) async throws -> CompanionRun
    func submitToolResult(conversationID: UUID, runID: UUID, callID: String, name: String,
                          result: [String: CompanionJSONValue]) async throws -> CompanionRun
}

extension CompanionRunClient: CompanionRunTransport {}

/// Drives one backend run.
///
/// `queued` and `running` poll every two seconds until the server finishes or the user cancels.
/// `waiting` parks on the device: the pending tool runs on the device and its
/// result goes back before polling continues. Every terminal status stops the
/// loop.
@MainActor
final class CompanionRunSession {
    typealias ToolExecutor = @MainActor (CompanionRun.PendingTool) async throws -> [String: CompanionJSONValue]

    /// How many times a status this build does not know may be seen before
    /// the turn is reported as unreadable. One answer is enough to rule out a
    /// slow server; the whole polling budget is not.
    static let unknownStatusTolerance = 1

    private let client: any CompanionRunTransport
    private let toolExecutor: ToolExecutor?
    private let onProgress: (@MainActor (Int, String?) -> Void)?
    private let identities: CompanionRunIdentityStore
    private let pollInterval: Duration
    private let budget: Duration?

    init(client: any CompanionRunTransport, toolExecutor: ToolExecutor? = nil,
         onProgress: (@MainActor (Int, String?) -> Void)? = nil,
         identities: CompanionRunIdentityStore = .shared,
         pollInterval: Duration = .seconds(2), budget: Duration? = nil) {
        self.client = client
        self.toolExecutor = toolExecutor
        self.onProgress = onProgress
        self.identities = identities
        self.pollInterval = pollInterval
        self.budget = budget
    }

    /// Creates the run and drives it to a terminal state.
    ///
    /// The run id is remembered with the turn, so a turn that was interrupted
    /// — the app was killed while the reply was still being composed — is
    /// replayed against the same run instead of starting a second one.
    func execute(conversationID: UUID, messageID: UUID, text: String,
                 context: CompanionRunContext, resume: Bool = false) async throws -> CompanionRun {
        let resuming = resume && identities.existingRunID(for: messageID) != nil
        let runID = identities.runID(for: messageID)
        do {
            let run: CompanionRun
            if resuming {
                run = try await client.run(conversationID: conversationID, runID: runID)
            } else {
                run = try await client.createRun(conversationID: conversationID, runID: runID,
                                                 messageID: messageID, text: text, context: context)
            }
            guard UUID(uuidString: run.messageID) == messageID, UUID(uuidString: run.id) == runID,
                  UUID(uuidString: run.conversationID) == conversationID else { throw CompanionRunClient.Failure.rejected }
            let finished = try await loop(conversationID: conversationID, runID: runID, run: run)
            identities.finish(messageID: messageID)
            return finished
        } catch let failure as CompanionRunClient.Failure {
            switch failure {
            case .network, .timedOut, .unavailable, .busy:
                // The server may already have accepted the turn or its tool receipt.
                // Retry the same identity so a delayed response cannot duplicate work.
                break
            default:
                identities.finish(messageID: messageID)
            }
            throw failure
        }
    }

    private func loop(conversationID: UUID, runID: UUID, run initial: CompanionRun) async throws -> CompanionRun {
        var run = initial
        var answered: Set<String> = []
        var lastProgress: CompanionRun.Progress?
        var watch = CompanionRunStatusWatch(tolerance: Self.unknownStatusTolerance)
        let clock = ContinuousClock()
        let deadline = budget.map { clock.now.advanced(by: $0) }
        while true {
            try Task.checkCancellation()
            guard UUID(uuidString: run.messageID) == UUID(uuidString: initial.messageID),
                  UUID(uuidString: run.id) == runID,
                  UUID(uuidString: run.conversationID) == conversationID else { throw CompanionRunClient.Failure.rejected }
            if run.status.isTerminal { return run }
            if let progress = run.progress, progress != lastProgress {
                lastProgress = progress
                onProgress?(progress.calls, progress.pendingName)
            }
            // A status this build does not know must not cost the whole
            // polling budget: the server gets one more answer and the turn is
            // then reported as unreadable.
            guard watch.observe(run.status) else {
                throw CompanionRunClient.Failure.unknownStatus
            }
            if run.status == .waiting, let pending = run.pendingTool {
                guard !answered.contains(pending.callID) else {
                    // The backend repeated a call the device already answered.
                    if let deadline, clock.now >= deadline { throw CompanionRunClient.Failure.timedOut }
                    try await clock.sleep(for: pollInterval)
                    run = try await client.run(conversationID: conversationID, runID: runID)
                    continue
                }
                answered.insert(pending.callID)
                let payload: [String: CompanionJSONValue]
                if let toolExecutor {
                    payload = try await toolExecutor(pending)
                    try Task.checkCancellation()
                } else {
                    payload = ["status": .string("error"), "error": .string("tool_unavailable")]
                }
                run = try await client.submitToolResult(conversationID: conversationID, runID: runID,
                                                       callID: pending.callID, name: pending.name, result: payload)
                continue
            }
            if let deadline, clock.now >= deadline { throw CompanionRunClient.Failure.timedOut }
            try await clock.sleep(for: pollInterval)
            run = try await client.run(conversationID: conversationID, runID: runID)
        }
    }
}

/// Remembers the run id of a turn that has not finished yet.
///
/// The backend treats a repeated run id as the same run, so a turn that was
/// interrupted — the app was killed while the reply was still being composed
/// — is replayed against the same run instead of starting a second one for
/// the same message.
@MainActor
final class CompanionRunIdentityStore {
    static let shared = CompanionRunIdentityStore()

    private static let key = "com.solocompass.companionRuns.pending.v1"
    /// How many unfinished turns are remembered. A turn that never finishes
    /// must not grow the store without bound.
    static let historyLimit = 32

    private struct Entry: Codable {
        let messageID: String
        let runID: String
    }

    private let defaults: UserDefaults
    /// The unfinished turns, oldest first.
    private var entries: [Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let restored = try? JSONDecoder().decode([Entry].self, from: data) {
            self.entries = restored
        } else {
            self.entries = []
        }
    }

    func existingRunID(for messageID: UUID) -> UUID? {
        entries.first { $0.messageID == Self.identifier(messageID) }.flatMap { UUID(uuidString: $0.runID) }
    }

    /// The run id of a turn. A turn that already has one keeps it, so the
    /// backend sees a replay instead of a second run.
    func runID(for messageID: UUID) -> UUID {
        let key = Self.identifier(messageID)
        if let stored = entries.first(where: { $0.messageID == key })?.runID,
           let id = UUID(uuidString: stored) {
            return id
        }
        let id = UUID()
        remember(id, for: messageID)
        return id
    }

    /// Keeps the run id of a turn that is still in flight.
    func remember(_ runID: UUID, for messageID: UUID) {
        let key = Self.identifier(messageID)
        entries.removeAll { $0.messageID == key }
        entries.append(.init(messageID: key, runID: Self.identifier(runID)))
        if entries.count > Self.historyLimit {
            entries.removeFirst(entries.count - Self.historyLimit)
        }
        persist()
    }

    /// The turn is over: its run id must never be replayed.
    func finish(messageID: UUID) {
        let key = Self.identifier(messageID)
        guard entries.contains(where: { $0.messageID == key }) else { return }
        entries.removeAll { $0.messageID == key }
        persist()
    }

    /// The run ids the device still remembers, for tests and diagnostics.
    var pendingMessageIDs: [String] { entries.map(\.messageID) }

    private static func identifier(_ id: UUID) -> String { id.uuidString.lowercased() }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else {
            defaults.removeObject(forKey: Self.key)
            return
        }
        defaults.set(data, forKey: Self.key)
    }
}
