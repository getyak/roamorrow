import CoreLocation
import Foundation
import Observation

struct CompanionWorkspacePlace: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let latitude: Double
    let longitude: Double

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    var isValid: Bool {
        !id.isEmpty && id.utf8.count <= 256 && !id.contains("\0") &&
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            name.utf8.count <= 512 && !name.contains("\0") && CLLocationCoordinate2DIsValid(coordinate)
    }
}

struct CompanionWorkspaceTurn: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let occurredAt: Date
    let userText: String
    let assistantText: String
    let places: [CompanionWorkspacePlace]

    static func snapshot(
        _ entries: [CompanionHomeEntry], placeForID: (String) -> CompanionWorkspacePlace?
    ) -> [Self] {
        let delivered = entries.filter { $0.status == .delivered && $0.importedFromAccount != true }
        let answers = Dictionary(delivered.compactMap { entry -> (UUID, CompanionHomeEntry)? in
            guard entry.role == .companion, entry.containsPrivateFootprints != true,
                  let parent = entry.replyToID else { return nil }
            return (parent, entry)
        }, uniquingKeysWith: { _, last in last })

        var result: [Self] = []
        var budget = 300 * 1_024
        let encoder = AgentRuntimeJSON.encoder()
        for input in delivered.reversed() where input.role == .user {
            guard let answer = answers[input.id], !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  input.text.utf8.count <= 8_192, answer.text.utf8.count <= 24_000,
                  !input.text.contains("\0"), !answer.text.contains("\0") else { continue }
            var seenPlaces: Set<String> = []
            let places = answer.mapPlaceIDs.filter { seenPlaces.insert($0).inserted }
                .compactMap(placeForID).filter(\.isValid).prefix(12)
            let turn = Self(id: input.id, occurredAt: AgentRuntimeJSON.storageDate(input.createdAt),
                userText: input.text, assistantText: answer.text, places: Array(places))
            guard let bytes = try? encoder.encode(turn), bytes.count + 1 <= budget else { break }
            result.append(turn)
            budget -= bytes.count + 1
            if result.count == 60 { break }
        }
        return result
    }
}

struct CompanionWorkspaceRequest: Encodable {
    let deviceID: UUID
    var generation: UUID?
    var clearTo: UUID?
    var turns: [CompanionWorkspaceTurn]?
}

struct CompanionWorkspaceResponse: Decodable {
    let generation: UUID
    let applied: Bool
    let turns: [CompanionWorkspaceTurn]
}

enum CompanionWorkspaceError: Error { case accountDeleting, invalidReceipt }

/// One view tree owns one account session. Every remote result is fenced at
/// that boundary, and a cloud erase revokes any previous upload consent.
@Observable @MainActor
final class CompanionWorkspace {
    enum Status: Equatable { case idle, loading, ready, unavailable, clearedElsewhere }

    private let account: EmailAccountService
    private let owner: EmailAccountService.Identity?
    private let accountGeneration: UInt64
    private let deviceID: UUID
    private let persistentDevice: Bool
    private let defaults: UserDefaults
    private let exchange: @MainActor (CompanionWorkspaceRequest) async throws -> CompanionWorkspaceResponse
    private var lastSent: [CompanionWorkspaceTurn]?
    private var generation: UUID?
    private struct PendingClear: Codable {
        let expected: UUID
        let replacement: UUID
    }

    private var pendingClear: PendingClear?
    private var storedTurns: [CompanionWorkspaceTurn] = []
    var turns: [CompanionWorkspaceTurn] { isCurrent ? storedTurns : [] }
    private(set) var status: Status = .idle
    private(set) var isWorking = false
    private(set) var uploadGeneration: UUID?

    var canUseAccount: Bool { owner != nil && isCurrent }
    private var isCurrent: Bool { account.identityGeneration == accountGeneration && account.identity == owner }
    var uploadEnabled: Bool { uploadGeneration != nil && isCurrent }
    var needsBackgroundSync: Bool { uploadEnabled || pendingClear != nil }
    var canEnableUpload: Bool { persistentDevice && generation != nil && canUseAccount && !isWorking }
    var canClearCloud: Bool {
        generation != nil && canUseAccount && !isWorking && (uploadEnabled || !turns.isEmpty || pendingClear != nil)
    }

    private static var activeSession: CompanionWorkspace?

    static func current() -> CompanionWorkspace {
        if let activeSession, activeSession.isCurrent { return activeSession }
        let next = CompanionWorkspace(account: .shared)
        activeSession = next
        return next
    }

    init(account: EmailAccountService, defaults: UserDefaults = .standard, deviceID: UUID? = nil,
         exchange: (@MainActor (CompanionWorkspaceRequest) async throws -> CompanionWorkspaceResponse)? = nil) {
        self.account = account
        self.defaults = defaults
        owner = account.identity
        accountGeneration = account.identityGeneration
        let stableDevice = deviceID ?? DeviceIdentityService.shared.persistentDeviceUUID
        self.deviceID = stableDevice ?? UUID()
        persistentDevice = stableDevice != nil
        let client = TravelerHarnessClient(account: account)
        self.exchange = exchange ?? client.syncCompanionWorkspace
        if let key = preferenceKey {
            uploadGeneration = defaults.string(forKey: key).flatMap(UUID.init(uuidString:))
            if let data = defaults.data(forKey: key + ".clear") {
                pendingClear = try? JSONDecoder().decode(PendingClear.self, from: data)
            }
        }
    }

    func setUpload(_ enabled: Bool) {
        guard canEnableUpload else { return }
        saveConsent(enabled ? generation : nil)
        lastSent = nil
        if enabled { status = .ready }
    }

    func refresh(localTurns: () -> [CompanionWorkspaceTurn]?) async {
        guard canUseAccount, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        if status == .idle { status = .loading }
        do {
            if let pendingClear {
                try await commitClear(pendingClear)
                return
            }
            let expected = uploadGeneration
            let local = expected == nil ? nil : localTurns()
            // Pull on every active refresh, but only send changed local records.
            let upload = local == lastSent ? nil : local
            let result = try await roundTrip(.init(deviceID: deviceID, generation: expected, turns: upload))
            accept(result)
            if expected != nil, expected != result.generation {
                revokeConsent()
            } else if result.applied {
                lastSent = local
            }
        } catch {
            handle(error)
        }
    }

    func clearCloud() async {
        guard canClearCloud, let generation else { return }
        isWorking = true
        defer { isWorking = false }
        let clear = pendingClear ?? PendingClear(expected: generation, replacement: UUID())
        savePendingClear(clear)
        do { try await commitClear(clear) }
        catch { handle(error) }
    }

    private func commitClear(_ clear: PendingClear) async throws {
        let result = try await roundTrip(.init(deviceID: deviceID, generation: clear.expected, clearTo: clear.replacement))
        accept(result)
        savePendingClear(nil)
        if result.applied {
            saveConsent(nil)
            lastSent = nil
        } else {
            revokeConsent()
        }
    }

    private func roundTrip(_ input: CompanionWorkspaceRequest) async throws -> CompanionWorkspaceResponse {
        try Task.checkCancellation()
        let result = try await exchange(input)
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        guard result.turns.count <= 360, Set(result.turns.map(\.id)).count == result.turns.count,
              result.turns.allSatisfy({ $0.places.count <= 12 && $0.places.allSatisfy(\.isValid) }) else {
            throw CompanionWorkspaceError.invalidReceipt
        }
        return result
    }

    private func accept(_ result: CompanionWorkspaceResponse) {
        generation = result.generation
        storedTurns = result.turns.sorted { lhs, rhs in
            lhs.occurredAt == rhs.occurredAt ? lhs.id.uuidString > rhs.id.uuidString : lhs.occurredAt > rhs.occurredAt
        }
        if status != .clearedElsewhere { status = .ready }
    }

    private func revokeConsent() {
        saveConsent(nil)
        lastSent = nil
        status = .clearedElsewhere
    }

    private func handle(_ error: Error) {
        guard !Task.isCancelled, isCurrent, !(error is CancellationError) else { return }
        if (error as? CompanionWorkspaceError) == .accountDeleting {
            saveConsent(nil)
            savePendingClear(nil)
            storedTurns = []
        }
        status = .unavailable
    }

    private var preferenceKey: String? {
        guard persistentDevice, let owner else { return nil }
        return "companionWorkspace.upload." + owner.userID.lowercased() + "." + deviceID.uuidString.lowercased()
    }

    private func saveConsent(_ generation: UUID?) {
        uploadGeneration = generation
        if let key = preferenceKey { defaults.set(generation?.uuidString, forKey: key) }
    }

    private func savePendingClear(_ clear: PendingClear?) {
        pendingClear = clear
        if let key = preferenceKey {
            let encoded = clear.flatMap { try? JSONEncoder().encode($0) }
            defaults.set(encoded, forKey: key + ".clear")
        }
    }
}
