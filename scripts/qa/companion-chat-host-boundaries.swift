import Foundation
import CoreLocation
import CryptoKit

// Only platform/model transport boundaries are replaced. The complete production
// store, timeline, runtime records and file persistence execute in this host.
struct TravelScope: Equatable, Sendable {
    var owner: String
    var generation: UInt64
    var reference: String { SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined() }
    var isAccount: Bool { owner != "device" }
}

struct Experience {
    struct Location { var cityCode = "fixture" }
    struct Coordinate { var latitude: Double; var longitude: Double }
    var id: String
    var shortName: String
    var location = Location()
    var coordinate: Coordinate?
}
@MainActor final class AIService {
    enum AIError: Error {
        case missingAPIKey
        case authenticationRequired
        case inputTooLarge
        case requestFailed(status: Int, body: String)
    }
    struct AgentTool {
        let name: String
        let description: String
        let parametersJSON: String
    }
}
@MainActor final class ExperienceService {}
@MainActor final class VoiceAgentToolRouter {}
@MainActor final class LocationService {
    static let shared = LocationService()
    var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    func cancelChatForegroundFix() {}
}
@MainActor final class MapKitCoordinateSpace {
    static let shared = MapKitCoordinateSpace()
    func prepare(near coordinate: CLLocationCoordinate2D) async throws {}
    func searchCoordinate(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D? { nil }
}
/// The device-to-backend turn contract. The wire model itself is the production
/// CompanionRun.swift; only the transport is replaced here, so the store still
/// executes its real hosted-turn path in this host.
struct CompanionTurnRequest: Sendable {
    let messageID: UUID
    let text: String
    let context: CompanionRunContext
}
enum CompanionTurnPreparation: Sendable {
    case ready(CompanionTurnRequest)
    case local(CompanionHomeAgentResult)
}
struct CompanionCheckMessage {
    let id: UUID
    let at: Date
    let text: String
}

// The offline host never starts or parks a remote run.
@MainActor final class CompanionRunIdentityStore {
    static let shared = CompanionRunIdentityStore()
    var pending: [UUID: UUID] = [:]
    func existingRunID(for messageID: UUID) -> UUID? { pending[messageID] }
    func finish(messageID: UUID) {}
}

@MainActor final class CompanionRunClient {
    func cancelRun(conversationID: UUID, runID: UUID) async throws -> CompanionRun {
        throw Failure.unconfigured
    }
    func supportsLocationPresentation() async -> Bool { false }
    /// The production copy lives in CompanionRunClient.swift; the host only
    /// needs the shape the store switches on, and the same nil description the
    /// store already falls back from.
    enum Failure: Error, LocalizedError {
        case unconfigured, unavailable, signInRequired, permissionRequired, rejected, network
        case timedOut, noResult, unknownStatus

        var errorDescription: String? { nil }
    }
}
@MainActor protocol CompanionHomeResponding {
    func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult
}
// This host persists and redacts the replay payload without opening a journal.
enum CompanionFootprintDay {
    struct Query: Codable, Equatable, Sendable {
        let window: DateInterval
        let timeZoneID: String
        var recent: Bool? = nil
    }
}
enum CompanionPreview: Equatable, Sendable { case calendar(String) }
struct CompanionHomeAgentResult: Sendable {
    var preview: CompanionPreview? = nil
    var researchReference: TravelResearchReference? = nil
    var text: String
    var sourceTitles: [String] = []
    var containsPrivateFootprints: Bool? = nil
    var footprintReplay: CompanionFootprintDay.Query? = nil
    var privateFootprintAccessIsCurrent: (@MainActor @Sendable () -> Bool)? = nil
    var placeID: String?
    var placeIDs: [String] = []
    var mapPlaces: [CompanionMapPlace]? = nil
    var requestsSearchArea = false
    var locationProblem: CompanionLocationProblem?
    var deviceJournalText: String?
    var positionReply: CompanionNearbySearch.PositionReply?
    var nearbyRequestState: CompanionNearbySearch.Request.State?
}
@MainActor final class CompanionHomeAgent: CompanionHomeResponding {
    var locationAccess = CompanionLocationAccess()
    var nearbyLocationAuthorized: @MainActor () -> Bool = { false }
    var locationTurnID: UUID?
    var locationCatalog: (@MainActor () async -> Bool)?
    var agentSchedulesLocation = false
    static let journalToolNames: Set<String> = [
        "search_places", "web_search", "show_details", "manage_follow_up",
        CompanionCurrentLocationRoute.tool.name,
    ]

    /// A backend run the device cannot render as a reply. The production
    /// copy lives in CompanionHomeAgent.swift; the host only needs the shape
    /// the store presents.
    enum ReplyFailure: Error, LocalizedError {
        case noReply(status: CompanionRunStatus, reason: String?)
        case invalidMessageID(String)

        var errorDescription: String? { nil }
    }

    var researchResponder: (([CompanionHomeEntry], CompanionHomeSearchArea?) async throws -> TravelResearchReference?)?
    var conversationID: (() -> UUID?)?

    enum Progress: Equatable, Sendable {
        case thinking, authorizingLocation, locating, tool(String), nearbyActivity(CompanionAGUIActivitySnapshot)
        case locationPreview(CompanionNearbySearch.LocationPreview)
    }
    enum NearbyRouteActionError: Error { case locationUnavailable, permissionRequired }
    weak var journalStore: CompanionHomeStore?
    var scopeIsCurrent: @MainActor @Sendable () -> Bool = { true }
    var memory: (any AgentMemoryProviding)?
    var toolRouter: VoiceAgentToolRouter?
    var searchArea: (() -> CompanionHomeSearchArea?)?
    var activeCommitments: (() -> [CompanionHomeCommitment])?
    var onProgress: (@MainActor @Sendable (Progress) -> Void)?
    var requestNearbyPermission: @MainActor () async throws -> CLAuthorizationStatus? = { nil }
    var nearbyAccuracyAuthorization: @MainActor () -> CLAccuracyAuthorization? = { nil }
    var cancelPendingNearbyFix: @MainActor () -> Void = {}
    init(aiService: AIService, experienceService: ExperienceService) {}
    static func authorizeChatLocation() async throws -> CLAuthorizationStatus? { nil }
    func invalidateForegroundNearbySearch(preservingGrant: Bool = false) {}
    func replanNearbyRoute(turnID: UUID, placeID: String, mode: String, onRouting: () -> Void) async throws
        -> CompanionCurrentLocationRoute.Receipt {
        throw NearbyRouteActionError.locationUnavailable
    }
    static func locationIntentText(_ entry: CompanionHomeEntry) -> String {
        entry.text
    }
    func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
        try await respond(to: entries, acceptsLocationRequest: false)
    }
    func respond(to entries: [CompanionHomeEntry], acceptsLocationRequest: Bool) async throws -> CompanionHomeAgentResult {
        throw URLError(.notConnectedToInternet)
    }
    /// The hosted turn is unreachable in this host: every entry point fails the
    /// same way the old local model turn did, so the store's own recovery,
    /// journal and transcript behaviour stays under test.
    func prepareTurn(to entries: [CompanionHomeEntry], acceptsLocationRequest: Bool) async throws -> CompanionTurnPreparation {
        throw URLError(.notConnectedToInternet)
    }
    func complete(_ request: CompanionTurnRequest, conversationID: UUID, entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
        let run = try await executeBackendTurn(request, conversationID: conversationID)
        return try await finish(run, request: request, entries: entries)
    }
    func executeBackendTurn(_ request: CompanionTurnRequest, conversationID: UUID) async throws -> CompanionRun {
        throw URLError(.notConnectedToInternet)
    }
    func finish(_ run: CompanionRun, request: CompanionTurnRequest, entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor final class NotificationService {
    static let shared = NotificationService()
    @discardableResult
    func removeCompanionReminder(_ id: UUID, isCurrent: @escaping @MainActor () -> Bool = { true }) -> Task<CompanionReminderStatus, Never> {
        Task { isCurrent() ? .removed : .superseded }
    }
    func removeCompanionRemindersOutsideScope(contains: @escaping @MainActor (UUID) -> Bool,
                                               isCurrent: @escaping @MainActor () -> Bool) async {}
    func syncCompanionReminder(_ item: CompanionHomeCommitment, askPermission: Bool,
                               isCurrent: @escaping @MainActor () -> Bool) -> Task<CompanionReminderStatus, Never> {
        Task { isCurrent() ? .unavailable : .superseded }
    }
}

// Persist the trip selection without linking the itinerary editing service into this host.
struct TripChatFocus: Codable, Equatable, Sendable {
    let tripID: String
    let version: Int
    let date: String
    let stopIDs: [String]
}
