import Foundation
import CryptoKit

/// Bounded JSON at tool/provider boundaries. Never interpreted as host authority.
indirect enum TravelJSON: Codable, Equatable, Sendable {
    case object([String: TravelJSON]), array([TravelJSON]), string(String), number(Double), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: TravelJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([TravelJSON].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    subscript(_ key: String) -> TravelJSON { object[key] ?? .null }
    var object: [String: TravelJSON] { if case .object(let v) = self { return v }; return [:] }
    var array: [TravelJSON] { if case .array(let v) = self { return v }; return [] }
    var string: String { if case .string(let v) = self { return v }; return "" }
    var int: Int { if case .number(let v) = self, v.isFinite, abs(v) < Double(Int.max) { return Int(v) }; return 0 }
    var isNull: Bool { self == .null }
    static func parse(_ raw: String) throws -> Self {
        guard raw.utf8.count <= 256_000 else { throw TravelResearchError.invalidArguments }
        return try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
    }
    static func from<T: Encodable>(_ value: T) throws -> Self { try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value)) }
    func decoded<T: Decodable>(_ type: T.Type) throws -> T { try JSONDecoder().decode(type, from: JSONEncoder().encode(self)) }
    func encoded() throws -> String {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try e.encode(self), as: UTF8.self)
    }
    static func result(_ data: Self, status: String = "ok", missing: [String] = []) -> Self {
        .object(["contractVersion": .number(1), "status": .string(status), "data": data,
                 "coverage": .object(["kind": .string(missing.isEmpty ? "complete" : "partial"), "missing": .array(missing.map(Self.string))]),
                 "observedAt": .string(Date().ISO8601Format())])
    }
    static func problem(_ code: String, status: String = "unavailable") -> Self {
        .object(["contractVersion": .number(1), "status": .string(status), "data": .null,
                 "coverage": .object(["kind": .string("unknown"), "missing": .array([.string(code)])]),
                 "error": .object(["code": .string(code), "retryable": .bool(true)])])
    }
    static func webSearchResult(queries: [Self], missing: [String], fetchRefs: [String: Self]) -> Self {
        let status = queries.isEmpty && !missing.isEmpty ? "unavailable"
            : !missing.isEmpty ? "partial"
            : queries.allSatisfy({ $0["results"].array.isEmpty }) ? "empty" : "ok"
        var envelope = result(.object(["queries": .array(queries)]), status: status, missing: missing).object
        envelope["_hostFetchRefs"] = .object(fetchRefs)
        return .object(envelope)
    }
}

struct TravelScope: Codable, Equatable, Sendable {
    var owner: String
    var generation: UInt64
    var reference: String { TravelIdentity.hash(owner) }
    var isAccount: Bool { owner != "device" }
}
enum TravelIdentity {
    static func instant(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
    static func fetchRef(_ url: String) -> String { "fetch_" + hash(url) }
    static func hash(_ raw: String) -> String { SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined() }
}
enum TravelResearchError: Error, Equatable {
    case invalidArguments, notFound, versionConflict, lockedField, budgetExhausted, scopeChanged, persistence, expired, unavailable, placeTimezoneMismatch
}

struct TravelLocationHint: Sendable {
    var label: String
    var longitude: Double
    var latitude: Double
}

struct TravelContext: Codable, Equatable, Sendable {
    /// Explicit destination in this message outranks map selection; neither proves physical location.
    var message: String
    var selectedArea: String?
    var authorizedLocation: String?
    var history: String = ""
    var capturedAt: String = Date().ISO8601Format()
    var clockTimezone: String = TimeZone.current.identifier
    var capabilities: [String: Bool]?
    var areaLongitude: Double?
    var areaLatitude: Double?
    var authorizedAreaLongitude: Double?
    var authorizedAreaLatitude: Double?
    var sourceSummaryOnly: Bool?

    static func requestsSourceSummary(_ userText: String) -> Bool {
        let addressPattern = #"(?i)https?://[^\s。，；！？]+"#
        let text = userText.replacingOccurrences(of: addressPattern, with: " ", options: .regularExpression)
            .lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let summary = #"\b(?:summari[sz](?:e|ing)|summary of|short summary|gist|tl;?dr|key takeaways)\b|总结|摘要|概括|(?:主要)?(?:说|讲)(?:的|了)?什么|要約|まとめ"#
        let englishRequest = #"(?:(?:please|help me|can you|could you)\s+)?"#
        let englishAction = englishRequest + #"(?:plan|book|schedule|save|send|search|verify|add)\b"#
        let chineseRequest = #"(?:请|帮我|麻烦你)*"#
        let chineseAction = chineseRequest + #"(?:规划|制定|安排|预约|保存|发送|搜索|核实|加入)"#
        let combinedRequests = [
            #"^(?:(?:please|help me)\s+)?summari[sz]e\s+(?:this|the)\s+(?:article|guide|page|source|link)[, ]+\s*(?:and(?: then)?|then|also)\s+"# + englishAction,
            #"^(?:请|帮我|麻烦你)*(?:总结|概括)(?:这篇|该)?(?:文章|网页|攻略|资料)[ ，。；]*(?:并且?|同时|然后|再|顺便)\s*"# + chineseAction,
        ]
        if text.range(of: summary, options: .regularExpression) != nil {
            return !combinedRequests.contains { text.range(of: $0, options: .regularExpression) != nil }
        }
        let standaloneActions = [
            "^" + englishAction,
            "^" + englishRequest + #"(?:draft|create|generate|build|make)\s+.{1,80}\b(?:itinerary|trip plan|route)\b"#,
            #"^(?:please\s+)?use\s+.{1,100}\s+to\s+(?:plan|draft|make|create)\b"#,
            "^" + chineseAction,
            "^" + chineseRequest + #"根据.{1,80}[，,]\s*"# + chineseAction,
            "^" + chineseRequest + #"(?:把|将).{1,100}(?:做成|改成|生成|转成).{0,18}(?:行程|路线|旅行)"#,
            "^" + chineseRequest + #"生成.{0,28}(?:行程|路线|旅行)"#,
        ]
        guard !standaloneActions.contains(where: { text.range(of: $0, options: .regularExpression) != nil }) else { return false }
        // A bare link keeps the existing link-to-trip entry. A question accompanying
        // a link stays scoped to the source unless the user requests another action.
        return !text.isEmpty && userText.range(of: addressPattern, options: .regularExpression) != nil
    }

    static func refersToArticle(_ userText: String) -> Bool {
        userText.range(of: #"(?i)\b(?:article|web\s?page|source|link|guide)\b|文章|网页|这篇|来源|链接|攻略|記事|ページ"#,
                       options: .regularExpression) != nil
    }
}
struct TravelDateScope: Codable, Equatable, Sendable {
    var kind: String
    var startDate: String?
    var endDate: String?
    var timezone: String?
}
struct TravelStopTime: Codable, Equatable, Sendable {
    var kind: String
    var instant: String?
    var timezone: String?
    var startLocal: String?
    var endLocal: String?
}
struct TravelPlace: Codable, Equatable, Sendable {
    var ref: String
    var name: String
    var coordinates: [Double] // GeoJSON [longitude, latitude].
    var timezone: String? = nil // Host/provider IANA zone, never the device clock zone.
}
struct TravelStop: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var candidateRef: String?
    var experienceRef: String?
    var place: TravelPlace?
    var time: TravelStopTime
    var durationMinutes: Int?
    var claimRefs: [String]
    var lockedFields: [String]
}
struct TravelDay: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var date: String?
    var label: String
    var stops: [TravelStop]
}
struct TravelPlanInput: Codable, Equatable, Sendable {
    var stablePlanId: String
    var title: String
    var dateScope: TravelDateScope
    var days: [TravelDay]
    var assumptions: [String]
    var allStops: [TravelStop] { days.flatMap(\.stops) }
}
struct TravelDraft: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var version: Int
    var plan: TravelPlanInput
    var baseItinerary: TravelJSON?
}
struct TravelConversation: Codable, Equatable, Sendable {
    var role: String
    var content: String?
    var calls: [TravelModelCall] = []
    var callID: String?
    var name: String?
}
struct TravelModelCall: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var arguments: String
}
struct TravelModelResponse: Sendable { var text: String?; var calls: [TravelModelCall] }
struct TravelStep: Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var batch: AgentToolBatch?
    var completed: Bool = false
}
struct TravelResearchTask: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var messageID: UUID
    var activeMessageID: UUID?
    var linkInputAliases: [UUID]?
    var inputRevisions: [String: Int]?
    var scopeRef: String
    var context: TravelContext
    var contextRevision: Int = 1
    var url: String
    var invocationID: UUID?
    var state: String = "running"
    var sourceReads: Int = 0
    var queries: Int = 0
    var dispatches: Int = 0
    var modelSteps: Int = 0
    var evidenceOnlyReply: Bool?
    var evidenceReplyDeadline: Date?
    var activeSeconds: Double = 0
    var sourceFetchRefs: [String: String]?
    var sources: [String: TravelJSON] = [:]
    var places: [String: TravelPlace] = [:]
    var research: TravelJSON = .null
    var researchVersion: Int = 0
    var usedCalendarContext: Bool?
    var calendarAvailabilityRevision: String?
    var draft: TravelDraft?
    var userEditedDraft: Bool?
    var proposals: [String: TravelJSON] = [:]
    var operations: [String: TravelJSON] = [:]
    var steps: [TravelStep] = []
    var conversation: [TravelConversation] = []
    var answer: String = ""
    var pauseReason: String?
    var updatedAt: Date = Date()
}
