import Foundation

/// The synthetic evidence table (E01–E12) and the product adapter share these
/// conservative rules: privacy first, no inference of purpose from speed.
struct FootprintFilmEvidenceFacts: Equatable, Sendable {
    var kind: String
    var hidden = false
    var category: String?
    var confirmed: String?
    var observed: String?
    var conflict = false
    var speedKph: Double?
    var nearby: String?
    var slow = false
}

enum FootprintFilmDecision: Equatable, Sendable {
    case action(FootprintFilmAction)
    case omit
    case cut

    var code: String {
        switch self {
        case .omit: "omit"
        case .cut: "cut"
        case .action(let action):
            switch action {
            case .sip: "sip"
            case .cafePause: "cafe_pause"
            case .pause: "pause"
            case .walk: "walk"
            case .run: "run"
            case .stroll: "stroll"
            case .hike: "hike"
            case .cycle: "cycle"
            case .transit: "transit"
            case .boat: "boat"
            case .flight: "flight"
            case .trace: "trace"
            case .still: "still"
            }
        }
    }
}

enum FootprintFilmEvidenceResolver {
    static func resolve(_ facts: FootprintFilmEvidenceFacts) -> FootprintFilmDecision {
        if facts.hidden { return .omit }
        switch facts.kind {
        case "gap":
            return .cut
        case "possibleStop":
            return .omit
        case "sample":
            return .action(.still)
        case "visit":
            if let confirmed = facts.confirmed, confirmed == "sip", facts.category == "cafe" {
                return .action(.sip)
            }
            if facts.category == "cafe" { return .action(.cafePause) }
            return .action(.pause)
        case "move":
            if let confirmed = facts.confirmed {
                return .action(action(named: confirmed) ?? .trace)
            }
            if facts.conflict { return .action(.trace) }
            if let observed = facts.observed {
                let resolved = action(named: observed) ?? .trace
                if resolved == .stroll && facts.slow && facts.confirmed == nil {
                    return .action(.walk)
                }
                return .action(resolved)
            }
            return .action(.trace)
        default:
            return .omit
        }
    }

    static func action(named name: String) -> FootprintFilmAction? {
        switch name {
        case "walk", "walking": .walk
        case "run", "running": .run
        case "stroll": .stroll
        case "hike", "hiking": .hike
        case "cycle", "cycling": .cycle
        case "transit", "boat", "flight", "trace", "sip", "still": FootprintFilmAction(rawValue: name)
        case "cafe_pause": .cafePause
        case "pause": .pause
        default: FootprintFilmAction(rawValue: name)
        }
    }
}
