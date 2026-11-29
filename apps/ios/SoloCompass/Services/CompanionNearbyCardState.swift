import Foundation

/// Persisted presentation facts. The location fix and route geometry stay out of the card.
struct CompanionNearbyCardState: Identifiable, Codable, Equatable, Sendable {
    struct Candidate: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let name: String
    }

    struct Route: Codable, Equatable, Sendable {
        let meters: Int
        let seconds: Int
        let mode: String
        let approximate: Bool
    }

    enum Phase: String, Codable, Sendable {
        case locating, searching, routing, ready
        case routeUnavailable, needsLocation, needsPermission, needsAccuracy

        var isWorking: Bool { self == .locating || self == .searching || self == .routing }
    }

    let id: UUID
    var candidates: [Candidate] = []
    var selectedPlaceID: String?
    var phase: Phase = .locating
    var route: Route?
    var preferredMode: String = "walk"
    var replacesRouteText = false

    var selection: Candidate? { candidates.first { $0.id == selectedPlaceID } }
    var activityMessageID: String { "nearby-route-\(id.uuidString)" }

    var modelContext: String {
        guard let selection else { return "" }
        let name = (try? JSONEncoder().encode(selection.name)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        let estimate = route.map { " Mode: \($0.mode). Map estimate: \($0.meters) meters, \($0.seconds) seconds." } ?? ""
        return "Historical nearby card's selected destination: \(name).\(estimate) This records a planned destination, not the traveler's present location."
    }

    mutating func addCandidates(_ results: [Candidate]) {
        var seen = Set(candidates.map(\.id))
        candidates.append(contentsOf: results.filter { seen.insert($0.id).inserted })
        candidates = Array(candidates.prefix(15))
        if selectedPlaceID == nil { selectedPlaceID = candidates.first?.id }
    }

    mutating func beginRoute(to placeID: String, mode: String) {
        guard candidates.contains(where: { $0.id == placeID }) else { return }
        selectedPlaceID = placeID
        preferredMode = mode
        route = nil
        phase = .routing
    }
}

/// The local AG-UI subset used by the nearby card. A snapshot replaces the
/// content for the existing activity message ID on the current run.
struct CompanionAGUIActivitySnapshot: Codable, Equatable, Sendable {
    let type: String
    let messageId: String
    let activityType: String
    let content: CompanionNearbyCardState
    let replace: Bool

    init(_ card: CompanionNearbyCardState) {
        type = "ACTIVITY_SNAPSHOT"
        messageId = card.activityMessageID
        activityType = "nearby_route"
        content = card
        replace = true
    }
}
