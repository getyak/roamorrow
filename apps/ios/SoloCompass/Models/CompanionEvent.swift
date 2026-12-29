import Foundation

/// Wire models for the harness companion-events feed.
///
/// The feed is two-way:
///  • **out** — `CompanionJourneySignal` describes one moment of the
///    traveler's journey (walking / staying / arrival / departure). The app
///    uploads these in batches so the server can compose a companion event.
///  • **in** — `CompanionFeedEvent` is one composed event the server wants to
///    surface in the atlas. Expired or irrelevant suggestions are acked silently.
///
/// Field names stay in the wire's snake_case so the encoded payload matches
/// the harness contract without a translation layer.

/// The event detector only needs walking and dwell intervals and the local
/// time zone for quiet hours. Never encode coordinates, speed or place labels.
struct CompanionJourneySignal: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case walking, staying
    }

    let id: String
    let kind: Kind
    let started_at: String
    let ended_at: String
    let dwell_seconds: Int
    let metadata: [String: String]

    init(kind: Kind, startedAt: Date, endedAt: Date, timeZone: String) {
        self.id = UUID().uuidString.lowercased()
        self.kind = kind
        self.started_at = CompanionEventTime.string(from: startedAt)
        self.ended_at = CompanionEventTime.string(from: endedAt)
        self.dwell_seconds = kind == .staying ? Int(min(86_400, max(0, endedAt.timeIntervalSince(startedAt)))) : 0
        self.metadata = ["timezone": timeZone]
    }
}

/// One composed event pulled from `GET /v1/harness/companion-events`.
struct CompanionFeedEvent: Codable, Identifiable, Equatable, Sendable {
    /// The event flavours the feed currently produces.
    enum Kind: String, Sendable {
        case walking
        case stay
    }

    private enum CodingKeys: String, CodingKey {
        case id, type, title, body
        case place_name
        case created_at
        case dedupe_key
        case payload
    }

    let id: String
    /// Kept as the raw string: a new server flavour must not break the feed.
    let type: String
    let title: String
    let body: String
    let place_name: String
    let created_at: String
    let dedupe_key: String
    let payload: [String: CompanionEventValue]

    init(id: String, type: String, title: String, body: String, placeName: String,
         createdAt: String, dedupeKey: String, payload: [String: CompanionEventValue]) {
        self.id = id
        self.type = type
        self.title = title
        self.body = body
        self.place_name = placeName
        self.created_at = createdAt
        self.dedupe_key = dedupeKey
        self.payload = payload
    }

    /// Lenient decoding — a missing optional-looking field never costs the
    /// whole page. `payload` is free-form JSON, so it is read defensively.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        place_name = try container.decodeIfPresent(String.self, forKey: .place_name) ?? ""
        created_at = try container.decodeIfPresent(String.self, forKey: .created_at) ?? ""
        dedupe_key = try container.decodeIfPresent(String.self, forKey: .dedupe_key) ?? ""
        payload = (try? container.decodeIfPresent([String: CompanionEventValue].self, forKey: .payload)) ?? [:]
    }

    var kind: Kind { Kind(rawValue: type) ?? .stay }

    /// When the server composed the event.
    var createdAt: Date? { CompanionEventTime.date(from: created_at) }

    func isFresh(at now: Date) -> Bool {
        guard Kind(rawValue: type) != nil, let createdAt else { return false }
        return (0...120).contains(now.timeIntervalSince(createdAt))
    }

    func canSuggestRest(during walk: FootprintWalkSession?, at now: Date, calendar: Calendar) -> Bool {
        guard isFresh(at: now), type == Kind.walking.rawValue, let walk,
              [.walking, .stroll, .hiking, .running].contains(walk.stage),
              (8..<23).contains(calendar.component(.hour, from: now)),
              let last = walk.lastObservedAt, (0...120).contains(now.timeIntervalSince(last)),
              case .string(let startText) = payload["started_at"],
              case .string(let observedText) = payload["observed_at"],
              let start = CompanionEventTime.date(from: startText),
              let observed = CompanionEventTime.date(from: observedText),
              start >= max(walk.startedAt, walk.stageStartedAt).addingTimeInterval(-1),
              observed.timeIntervalSince(start) >= 600, (0...120).contains(now.timeIntervalSince(observed))
        else { return false }
        return true
    }

    /// The identity used for dedupe: the server's key, or the event id when the
    /// server did not send one.
    var dedupeIdentity: String { dedupe_key.isEmpty ? id : dedupe_key }
}

/// RFC3339 timestamps in UTC — the format the harness contract uses.
enum CompanionEventTime {
    /// `2026-01-02T03:04:05Z`
    static func string(from date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// Parses an RFC3339 stamp, with or without fractional seconds.
    static func date(from text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        if let date = try? Date(text, strategy: Date.ISO8601FormatStyle()) { return date }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return try? Date(text, strategy: fractional)
    }
}

/// A free-form JSON value, used for the event's `payload` object. Named for
/// the feed so it never collides with the tool envelope's own JSON tree.
enum CompanionEventValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: CompanionEventValue])
    case array([CompanionEventValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([String: CompanionEventValue].self) {
            self = .object(value)
            return
        }
        if let value = try? container.decode([CompanionEventValue].self) {
            self = .array(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}
