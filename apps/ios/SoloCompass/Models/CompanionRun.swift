import Foundation

/// Wire contract of the backend companion loop (`v1/harness/companion-runs`).
///
/// The device owns no model turn any more: it sends one turn context, polls the
/// run and answers the device tools the backend asks for. Every value here is
/// the backend's shape, so the device never has to translate a reply.
enum CompanionRunStatus: String, Decodable, Sendable {
    case queued, running, waiting, completed, partial, failed, cancelled
    /// A status this build does not know yet must not fail the whole turn.
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CompanionRunStatus(rawValue: raw) ?? .unknown
    }

    /// Polling stops on every terminal status.
    ///
    /// `.unknown` is not terminal: the server may have added a status this
    /// build does not know yet. It is bounded by the session instead, which
    /// reports the turn as unreadable after a couple of answers.
    var isTerminal: Bool {
        switch self {
        case .completed, .partial, .failed, .cancelled: return true
        case .queued, .running, .waiting, .unknown: return false
        }
    }

    /// The status is one this build does not understand.
    var isUnknown: Bool { self == .unknown }
}

enum CompanionRunPhase: String, Decodable, Sendable {
    case queued, planning, tools, waiting, synthesizing, finished
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CompanionRunPhase(rawValue: raw) ?? .unknown
    }
}

/// A JSON value of a device tool result. The backend stores the result as raw
/// JSON, so the device keeps the same shape instead of flattening it.
enum CompanionJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: CompanionJSONValue])
    case array([CompanionJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: CompanionJSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([CompanionJSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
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

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var objectValue: [String: CompanionJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

/// One backend run. `pending_tool` is only present while the run waits for
/// the device to answer one device tool.
struct CompanionRun: Decodable, Equatable, Sendable {
    struct ToolCall: Decodable, Equatable, Sendable {
        let name: String
        let status: String
        struct Validation: Decodable, Equatable, Sendable {
            let field: String
            let rule: String
        }
        var presentation: [String: CompanionJSONValue]? = nil
        var validation: Validation? = nil
        var locationAnswered: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case name, status, presentation, validation
            case locationAnswered = "location_answered"
        }
    }

    /// Structured payloads the device renders as cards. They come from
    /// verified tool results only; the model never writes them.
    struct Cards: Decodable, Equatable, Sendable {
        struct Place: Decodable, Equatable, Sendable {
            let id: String
            let name: String
            let category: String?
            let latitude: Double
            let longitude: Double
            let distanceMeters: Double?
            let address: String?
            let mapsURL: String?

            enum CodingKeys: String, CodingKey {
                case id, name, category, latitude, longitude, address
                case distanceMeters = "distance_meters"
                case mapsURL = "maps_url"
            }
        }

        let places: [Place]?
        var mentions: [Place]? = nil
        let placeOrigin: String?
        let route: CompanionJSONValue?

        enum CodingKeys: String, CodingKey {
            case places, mentions, route
            case placeOrigin = "place_origin"
        }
    }

    struct Output: Decodable, Equatable, Sendable {
        let reply: String
        let toolCalls: [ToolCall]?
        let sources: [String]?
        let cards: Cards?

        enum CodingKeys: String, CodingKey {
            case reply, sources, cards
            case toolCalls = "tool_calls"
        }
    }

    struct PendingTool: Decodable, Equatable, Sendable {
        let callID: String
        let name: String
        let arguments: CompanionJSONValue?

        enum CodingKeys: String, CodingKey {
            case name, arguments
            case callID = "call_id"
        }

        /// The arguments of a device tool are a flat object. Unknown keys are
        /// ignored instead of failing the turn.
        var fields: [String: CompanionJSONValue] { arguments?.objectValue ?? [:] }
    }

    let id: String
    let conversationID: String
    let messageID: String
    let status: CompanionRunStatus
    let phase: CompanionRunPhase
    let toolCalls: Int?
    let error: String?
    let result: Output?
    let pendingTool: PendingTool?

    /// Publish only counters and tool identifiers. A call may still be in
    /// progress, so this is neither a count of sources nor completed tasks.
    struct Progress: Equatable, Sendable {
        let calls: Int
        let pendingName: String?
    }

    var progress: Progress? {
        guard !status.isTerminal, !status.isUnknown else { return nil }
        let pending = status == .waiting ? pendingTool?.name : nil
        let calls = max(0, toolCalls ?? 0)
        guard pending != nil || calls > 0 else { return nil }
        return Progress(calls: calls, pendingName: pending)
    }

    enum CodingKeys: String, CodingKey {
        case id, status, phase, error, result
        case conversationID = "conversation_id"
        case messageID = "message_id"
        case toolCalls = "tool_calls"
        case pendingTool = "pending_tool"
    }
}

/// The turn context the device freezes when the user sends a message. It is
/// the only place a position, a scope or an attachment may travel.
struct CompanionRunContext: Encodable, Equatable, Sendable {
    struct FollowUp: Encodable, Equatable, Sendable {
        let id: String
        let title: String
    }

    struct HistoryMessage: Encodable, Equatable, Sendable {
        let role: String
        let text: String
    }

    struct Fix: Encodable, Equatable, Sendable {
        let latitude: Double
        let longitude: Double
        let accuracy: Double?
        let approximate: Bool?
    }

    struct Area: Encodable, Equatable, Sendable {
        let name: String
        let latitude: Double
        let longitude: Double
    }

    struct Place: Encodable, Equatable, Sendable {
        let name: String
        let latitude: Double
        let longitude: Double
    }

    var locale: String
    var usesCurrentLocation: Bool
    var location: Fix?
    var searchArea: Area?
    var placeScope: Place?
    var attachments: [String]?
    var deviceTools: [String]
    var localTime: String
    var timeZone: String
    var history: [HistoryMessage] = []
    var followUps: [FollowUp] = []
    // Negotiated as a header so strict v1 decoders never see an unknown field.
    var selectedTrip = false

    enum CodingKeys: String, CodingKey {
        case locale, location, attachments, history
        case usesCurrentLocation = "uses_current_location"
        case searchArea = "search_area"
        case placeScope = "place_scope"
        case deviceTools = "device_tools"
        case localTime = "local_time"
        case timeZone = "time_zone"
        case followUps = "follow_ups"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(locale, forKey: .locale)
        try container.encode(usesCurrentLocation, forKey: .usesCurrentLocation)
        try container.encodeIfPresent(location, forKey: .location)
        try container.encodeIfPresent(searchArea, forKey: .searchArea)
        try container.encodeIfPresent(placeScope, forKey: .placeScope)
        try container.encodeIfPresent(attachments, forKey: .attachments)
        try container.encode(deviceTools, forKey: .deviceTools)
        try container.encode(localTime, forKey: .localTime)
        try container.encode(timeZone, forKey: .timeZone)
        if !history.isEmpty { try container.encode(history, forKey: .history) }
        if !followUps.isEmpty { try container.encode(followUps, forKey: .followUps) }
    }
}

/// Body of `POST /v1/harness/companion-runs`.
struct CompanionRunCreateRequest: Encodable, Sendable {
    let conversationID: String
    let runID: String
    let messageID: String
    let text: String
    let context: CompanionRunContext

    enum CodingKeys: String, CodingKey {
        case text, context
        case conversationID = "conversation_id"
        case runID = "run_id"
        case messageID = "message_id"
    }
}

/// Body of `POST /v1/harness/companion-runs/{conversation}/{run}/tool-results`.
struct CompanionToolResultRequest: Encodable, Sendable {
    let callID: String
    let name: String
    let result: [String: CompanionJSONValue]

    enum CodingKeys: String, CodingKey {
        case name, result
        case callID = "call_id"
    }
}

/// One stored message of a backend conversation.
struct CompanionConversationMessage: Decodable, Equatable, Sendable {
    let id: String
    let role: String
    let text: String
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, role, text
        case createdAt = "created_at"
    }
}

struct CompanionConversationHistory: Decodable, Sendable {
    let messages: [CompanionConversationMessage]
}

/// Bounds how long a status this build does not know may keep a turn alive.
///
/// The server gets one more answer; after that the turn is reported as
/// unreadable instead of burning the whole polling budget.
struct CompanionRunStatusWatch {
    /// How many unknown answers are tolerated.
    let tolerance: Int
    /// How many unknown answers were seen in a row.
    private(set) var unknownAnswers = 0

    init(tolerance: Int = 1) {
        self.tolerance = max(0, tolerance)
    }

    /// Records one answer and reports whether the turn may keep polling.
    mutating func observe(_ status: CompanionRunStatus) -> Bool {
        guard status.isUnknown else {
            unknownAnswers = 0
            return true
        }
        unknownAnswers += 1
        return unknownAnswers <= tolerance
    }
}

/// Read-only account history. No device actions, permissions or tool receipts
/// are reconstructed from a message.
struct CompanionAccountPage: Decodable, Sendable {
    struct Message: Decodable, Sendable {
        let id: UUID
        let role: String
        let text: String
        let createdAt: Date
        let conversation: UUID
        let replyTo: UUID?

        enum CodingKeys: String, CodingKey {
            case id, role, text, conversation, replyTo
            case createdAt = "created_at"
        }
    }

    let home: UUID
    let cursor: Int64
    let more: Bool
    let messages: [Message]
    let active: Int
}
