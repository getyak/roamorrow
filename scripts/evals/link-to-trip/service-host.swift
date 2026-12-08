import Foundation

@MainActor final class AccountBrowserAuthorization {
    func authorize(_ url: URL) async throws { preconditionFailure("host eval must never open OAuth") }
}

/// Production service/gateway with a non-routable, process-local HTTP boundary.
/// No credentials, account data, network, MapKit search or calendar writes.
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    final class Plan: @unchecked Sendable {
        private let lock = NSLock()
        private var saved: [URLRequest] = []
        private var fail = false
        func setFailure(_ value: Bool) { lock.lock(); defer { lock.unlock() }; fail = value }
        func append(_ request: URLRequest) -> (Int, Bool) { lock.lock(); defer { lock.unlock() }; saved.append(request); return (saved.count, fail) }
        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return saved }
    }
    static let plan = Plan()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "travel-service-eval.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable && bytes.count < 256_000 {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
            captured.httpBody = bytes
        }
        let (index, fail) = Self.plan.append(captured)
        if fail { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        let body: [String: Any] = url.path.hasSuffix("/capabilities") ? ["account_plans": true, "calendar_read": true, "calendar_write": true]
            : ["id": "proposal-\(index)", "kind": url.path.contains("calendar") ? "calendar" : "plan", "digest": "eval-digest", "contextRevision": 1, "draftVersion": 1, "expiresAt": "2026-11-02T00:00:00Z"]
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct TravelServiceHostEval {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]); try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let account = EmailAccountService.shared
        account.identity = .init(userID: "eval-account"); account.generation = 1
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [StubProtocol.self]
        let transport = URLSession(configuration: config); defer { transport.invalidateAndCancel() }
        let gateway = TravelGatewayClient(account: account, baseURL: URL(string: "https://travel-service-eval.invalid")!, transport: transport)
        let workspace = try TravelResearchWorkspace(url: root.appendingPathComponent(UUID().uuidString + ".sealed"), scope: .init(owner: "eval-account", generation: 1), key: Data(repeating: 2,count: 32))
        let task = try workspace.start(messageID: UUID(), url: "https://travel-eval.invalid/source", context: .init(message: "fixture research", selectedArea: "Kyoto", authorizedLocation: "Shanghai"))
        _ = try workspace.saveResearch(try .parse(#"{"sourceRefs":[],"claims":[],"candidates":[{"clientRef":"c1","title":"EVAL activity","action":"visit","claimRefs":[],"reason":"fixture"}],"decisionNotes":[],"openQuestions":[]}"#), taskID: task.id)
        _ = try workspace.saveDraft(try .parse(#"{"title":"EVAL draft","dateScope":{"kind":"undated"},"days":[{"clientDayRef":"d1","label":"EVAL day","stops":[{"clientStopRef":"s1","candidateRef":"c1","time":{"kind":"unscheduled"},"claimRefs":[]}]}],"constraintRefs":[],"assumptions":[]}"#), taskID: task.id)
        let service = TravelResearchService(workspace: workspace, gateway: gateway)
        let first = try await service.previewUserPlan(taskID: task.id)
        let fresh = try await service.previewUserPlan(taskID: task.id)
        let items: TravelJSON = .array([])
        _ = try await service.previewCalendar(taskID: task.id, items: items)
        _ = try await service.previewCalendar(taskID: task.id, items: items)
        let bodies = try StubProtocol.plan.requests.map { try JSONDecoder().decode(TravelJSON.self, from: $0.httpBody!) }
        precondition(bodies.count == 4 && bodies[0]["idempotencyKey"] != bodies[1]["idempotencyKey"] && bodies[2]["idempotencyKey"] != bodies[3]["idempotencyKey"])
        precondition(first["id"] != fresh["id"] && workspace.task(task.id)?.draft?.version == 1)
        print("PASS A27 fresh host preview obtains a new intent without changing the draft")
        StubProtocol.plan.setFailure(true)
        do { _ = try await service.confirm(taskID: task.id, displayed: fresh); preconditionFailure("offline confirm succeeded") }
        catch is URLError { }
        let retained = workspace.task(task.id)!
        precondition(retained.proposals[fresh["id"].string] == nil && retained.operations[fresh["id"].string]?["state"].string == "uncertain")
        let attempts = StubProtocol.plan.requests.count
        do { _ = try await service.confirm(taskID: task.id, displayed: fresh); preconditionFailure("old preview became actionable after failure") }
        catch TravelResearchError.versionConflict { }
        precondition(StubProtocol.plan.requests.count == attempts && workspace.devicePlans.isEmpty && workspace.cachedAccountPlans.isEmpty)
        print("PASS A21 A24 A49 failed confirmation retains an uncertain intent, disables the old preview and never falls back to local adoption")
        StubProtocol.plan.setFailure(false)
        _ = try await gateway.call("public-source", method: "POST", body: .object(["url": .string("https://example.com")]), publicSource: true)
        precondition(StubProtocol.plan.requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
        let beforeForbidden = StubProtocol.plan.requests.count
        do { _ = try await gateway.call("proposals/confirm", method: "POST", publicSource: true); preconditionFailure("public gateway admitted a mutation") }
        catch let error as TravelGatewayClient.Failure { precondition(error.code == "permission_required") }
        precondition(StubProtocol.plan.requests.count == beforeForbidden)
        print("PASS A10 A26 A41 public source requests carry no account bearer and cannot call account commands")
        service.configure(aiService: AIService())
        let reference = TravelResearchReference(taskID: task.id, scopeRef: workspace.scope.reference)
        let followUp = CompanionHomeEntry(id: UUID(), role: .user, text: "采用这份行程", researchReference: reference, quotedMessage: nil, replyToID: nil)
        service.setForeground(false)
        precondition(service.visibleTask(reference) != nil, "retained records must be readable outside the running chat")
        do { _ = try await service.respond(entries: [followUp], area: nil, progress: { _ in }); preconditionFailure("paused feature started a model run") }
        catch is CancellationError { }
        print("PASS A23 saved research is readable while execution is paused")
        service.setForeground(true)
        try workspace.cacheSource(.result(.object(["id": .string("fixture-source"), "contentBlocks": .array([])])), taskID: task.id)
        _ = try await service.respond(entries: [followUp], area: .init(name: "Tokyo", longitude: 139.7, latitude: 35.6), progress: { _ in })
        let continued = workspace.task(task.id)!
        precondition(continued.context.capabilities?["account_plans"] == true, "host capabilities did not refresh on continuation")
        precondition(continued.context.selectedArea == "Kyoto" && continued.context.authorizedLocation == "Shanghai", "capability refresh changed frozen geographic context")
        print("PASS A08 A09 host capability refresh preserves the original geographic snapshot")

        let pending = try workspace.start(messageID: UUID(), url: "https://travel-eval.invalid/availability", context: .init(message: "Find a free half hour"))
        try workspace.update(pending.id) { $0.usedCalendarContext = true }
        var didCheckDelivery = false
        let coordinator = TravelResearchCoordinator(workspace: workspace, model: { _, _ in
            .init(text: "This result lost its availability grant before publication.", calls: [])
        }, provider: { _, _, _ in preconditionFailure("a saved calendar-context attempt must not issue a new public read") },
        isCurrent: { true }, beforeDelivery: { _ in
            didCheckDelivery = true
            throw CancellationError()
        })
        do { _ = try await coordinator.respond(taskID: pending.id); preconditionFailure("revoked output was delivered") }
        catch is CancellationError { }
        precondition(didCheckDelivery && workspace.task(pending.id)?.answer.isEmpty == true && workspace.task(pending.id)?.state == "paused")
        print("PASS the final authorization check runs before an answer is stored or published")
    }
}
