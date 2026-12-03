import Foundation

@MainActor
final class CalendarCoordinationClient {
    struct Address: Decodable {
        let address: String
        let expiresAt: String
    }

    struct AgentConnection: Decodable {
        let cardURL: URL
        let token: String
        let expiresAt: String

        var expiration: Date? { TravelIdentity.instant(expiresAt) }
    }

    struct Draft: Codable, Equatable {
        let address: String
        let range: CalendarCoordinationRange
        let key: UUID
    }

    struct Approval: Identifiable, Equatable {
        let id: String
        let requestID: String
        let digest: String
        let slot: CalendarCoordinationStatus.Slot

        var confirmation: TravelJSON {
            .object([
                "proposalId": .string(id),
                "digest": .string(digest),
                "idempotencyKey": .string("confirm-" + id)
            ])
        }
    }

    private let account: EmailAccountService
    private let gateway: TravelGatewayClient
    private let owner: EmailAccountService.Identity?
    private let generation: UInt64
    private static let base = "calendar/coordination"

    init(account: EmailAccountService = .shared, gateway: TravelGatewayClient? = nil) {
        self.account = account
        self.gateway = gateway ?? TravelGatewayClient(account: account)
        owner = account.identity
        generation = account.identityGeneration
    }

    var isCurrent: Bool {
        owner != nil && owner == account.identity && generation == account.identityGeneration
    }

    private var historyKey: String? {
        owner.map { "calendar.coordination.history." + TravelIdentity.hash($0.userID) }
    }

    var lastRequestID: String? {
        guard isCurrent, let historyKey,
              let value = UserDefaults.standard.string(forKey: historyKey),
              CalendarCoordinationLink.isRequestID(value) else { return nil }
        return value
    }

    func address() async throws -> Address {
        let value = try await call("calendar/coordination-address").decoded(Address.self)
        guard CalendarCoordinationLink.isAddress(value.address),
              let expiry = TravelIdentity.instant(value.expiresAt), expiry > Date() else {
            throw TravelResearchError.unavailable
        }
        return value
    }

    var pendingDraft: Draft? {
        guard isCurrent, let key = pendingKey, let raw = KeychainStore.read(account: key) else { return nil }
        return try? JSONDecoder().decode(Draft.self, from: Data(raw.utf8))
    }

    func create(address: String, range: CalendarCoordinationRange) async throws -> CalendarCoordinationStatus {
        guard isCurrent, let pendingKey, CalendarCoordinationLink.isAddress(address), range.interval != nil else {
            throw TravelResearchError.invalidArguments
        }
        let draft: Draft
        if let saved = pendingDraft {
            guard saved.address == address, saved.range == range else {
                throw TravelGatewayClient.Failure(code: "operation_uncertain")
            }
            draft = saved
        } else {
            draft = Draft(address: address, range: range, key: UUID())
            let data = try JSONEncoder().encode(draft)
            guard KeychainStore.write(account: pendingKey, value: String(decoding: data, as: UTF8.self)) else {
                throw TravelResearchError.persistence
            }
        }
        let result: TravelJSON
        do {
            result = try await call(Self.base, method: "POST", body: .object([
                "peerAddress": .string(draft.address), "range": try .from(draft.range), "idempotencyKey": .string(draft.key.uuidString)
            ]))
        } catch {
            let code = (error as? TravelGatewayClient.Failure)?.code
            if isCurrent, pendingDraft == draft, let code,
               ["proposal_expired", "invalid_arguments", "not_found", "idempotency_conflict"].contains(code) {
                _ = KeychainStore.delete(account: pendingKey)
            }
            throw error
        }
        let status = try project(result)
        guard status.organizer else { throw TravelResearchError.unavailable }
        remember(status.id)
        if isCurrent, pendingDraft == draft { _ = KeychainStore.delete(account: pendingKey) }
        return status
    }

    private var pendingKey: String? {
        owner.map { "sc.calendar.coordination.pending." + TravelIdentity.hash($0.userID) }
    }

    func status(_ id: String) async throws -> CalendarCoordinationStatus {
        let result = try await call(path(id))
        let status = try project(result, expected: id)
        remember(status.id)
        return status
    }

    func share(_ id: String) async throws -> CalendarCoordinationStatus {
        try project(await call(path(id, "share"), method: "POST", body: .object(["shareBusy": .bool(true)])), expected: id)
    }

    func revoke(_ id: String) async throws -> CalendarCoordinationStatus {
        try project(await call(path(id), method: "DELETE"), expected: id)
    }

    func preview(_ status: CalendarCoordinationStatus) async throws -> Approval {
        guard status.valid, let slot = status.slot, let interval = slot.interval else { throw TravelResearchError.expired }
        let result = try await call(path(status.id, "preview-booking"), method: "POST", body: .object([:]))
        let id = result["id"].string
        let digest = result["digest"].string
        let calendar = result["calendar"]
        guard let item = calendar["items"].array.first, calendar["items"].array.count == 1,
              Self.isRecordID(id, prefix: "proposal_"), digest.utf8.count == 64,
              calendar["sourceKind"].string == "coordination", calendar["sourceId"].string == status.id,
              calendar["calendarRef"].string == "primary",
              TravelIdentity.instant(item["after"]["start"].string) == interval.start,
              TravelIdentity.instant(item["after"]["end"].string) == interval.end else {
            throw TravelResearchError.unavailable
        }
        return Approval(id: id, requestID: status.id, digest: digest, slot: slot)
    }

    func confirm(_ approval: Approval) async throws {
        let result = try await call(path(approval.requestID, "confirm-booking"), method: "POST", body: approval.confirmation)
        guard result["proposalId"].string == approval.id, result["digest"].string == approval.digest else {
            throw TravelResearchError.unavailable
        }
    }

    func reconcile(_ status: CalendarCoordinationStatus) async throws {
        guard let id = status.yourOperationId, Self.isRecordID(id, prefix: "operation_") else {
            throw TravelResearchError.notFound
        }
        let result = try await call("operations/\(id)/reconcile", method: "POST", body: .object([:]))
        guard result["id"].string == id else { throw TravelResearchError.unavailable }
    }

    func capabilities() async throws -> (read: Bool, write: Bool, agent: Bool) {
        let result = try await call("capabilities")
        return (result["calendar_read"] == .bool(true), result["calendar_write"] == .bool(true),
                result["calendar_coordination_agent"] == .bool(true))
    }

    func issueAgentConnection(_ id: String) async throws -> AgentConnection {
        let result = try await call(path(id, "agent-connection"), method: "POST", body: .object(["allowStatus": .bool(true)]))
        let connection = try result.decoded(AgentConnection.self)
        let url = connection.cardURL
        guard url.scheme == "https", url.host?.isEmpty == false, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.path == "/a2a/calendar-coordination/.well-known/agent-card.json",
              let expiration = connection.expiration, expiration > Date(), connection.token.hasPrefix("car1_"),
              connection.token.utf8.count <= 517 else { throw TravelResearchError.unavailable }
        return connection
    }

    func revokeAgentConnection(_ id: String) async throws {
        let result = try await call(path(id, "agent-connection"), method: "DELETE")
        guard result["revoked"] == .bool(true) else { throw TravelResearchError.unavailable }
    }

    func connectGoogle(write: Bool) async throws {
        let result = try await call("calendar/coordination-connect", method: "POST",
                                    body: .object(["write": .bool(write)]))
        guard isCurrent, let url = URL(string: result["authorization_url"].string),
              url.scheme == "https", url.host == "accounts.google.com", url.user == nil, url.password == nil else {
            throw TravelResearchError.unavailable
        }
        try await AccountBrowserAuthorization().authorize(url)
    }

    private func call(_ path: String, method: String = "GET", body: TravelJSON? = nil) async throws -> TravelJSON {
        guard isCurrent else { throw TravelResearchError.scopeChanged }
        return try await gateway.call(path, method: method, body: body, isAdmitted: { self.isCurrent })
    }

    private func path(_ id: String, _ action: String? = nil) throws -> String {
        guard CalendarCoordinationLink.isRequestID(id) else { throw TravelResearchError.invalidArguments }
        return Self.base + "/" + id + (action.map { "/" + $0 } ?? "")
    }

    private func project(_ raw: TravelJSON, expected: String? = nil) throws -> CalendarCoordinationStatus {
        let status = try raw.decoded(CalendarCoordinationStatus.self)
        guard status.valid, expected == nil || status.id == expected else { throw TravelResearchError.unavailable }
        return status
    }

    private func remember(_ id: String) {
        if isCurrent, let historyKey { UserDefaults.standard.set(id, forKey: historyKey) }
    }

    private static func isRecordID(_ value: String, prefix: String) -> Bool {
        value.hasPrefix(prefix) && value.utf8.count == prefix.count + 32 &&
            value.utf8.dropFirst(prefix.count).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
