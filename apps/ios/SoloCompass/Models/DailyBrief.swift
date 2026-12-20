import Foundation

struct DailyBriefCapabilities: Decodable {
    let available: Bool
    let push: Bool
}

struct DailyBriefSchedule: Decodable, Identifiable, Hashable, Sendable {
    let id: UUID
    let localTime: String
    let timeZone: String
    let destination: String
    let includeFootprints: Bool
    let notify: Bool
    let enabled: Bool
    let revision: Int64
    let nextRunAt: String?
}

struct DailyBriefScheduleDraft: Encodable, Hashable, Sendable {
    let id: UUID
    let expectedRevision: Int64
    var localTime: String
    var timeZone: String
    var destination: String
    var includeFootprints: Bool
    var notify: Bool
    var enabled: Bool

    private enum CodingKeys: String, CodingKey {
        case expectedRevision, localTime, timeZone, destination, includeFootprints, notify, enabled
    }

    init(localTime: String = "09:00", timeZone: String = TimeZone.current.identifier,
         destination: String = "", includeFootprints: Bool = false, notify: Bool = false) {
        id = UUID()
        expectedRevision = 0
        self.localTime = localTime
        self.timeZone = timeZone
        self.destination = destination
        self.includeFootprints = includeFootprints
        self.notify = notify
        enabled = true
    }

    init(schedule: DailyBriefSchedule) {
        id = schedule.id
        expectedRevision = schedule.revision
        localTime = schedule.localTime
        timeZone = schedule.timeZone
        destination = schedule.destination
        includeFootprints = schedule.includeFootprints
        notify = schedule.notify
        enabled = schedule.enabled
    }
}

struct DailyBriefReport: Decodable, Identifiable, Sendable {
    struct Visit: Decodable, Sendable {
        let city: String?
        let district: String?
        let startedAt: String?
        let endedAt: String?
    }

    struct Yesterday: Decodable, Sendable {
        let date: String
        let coverage: String
        let visits: [Visit]

        private enum CodingKeys: String, CodingKey { case date, coverage, visits }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            date = try values.decode(String.self, forKey: .date)
            coverage = try values.decode(String.self, forKey: .coverage)
            visits = try values.decodeIfPresent([Visit].self, forKey: .visits) ?? []
        }
    }

    struct Suggestion: Decodable, Sendable {
        let text: String
        let source: String?
        let kind: String?
    }

    struct Cafe: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
        let address: String?
        let mapsURL: String?
        let source: String
        let attributionURL: String?

        var safeMapsURL: URL? { mapsURL.flatMap(Self.safeMapsURL) }

        static func safeMapsURL(_ value: String) -> URL? {
            guard let parts = URLComponents(string: value),
                  parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
                  let host = parts.host?.lowercased() else { return nil }
            let mapHosts = ["maps.apple.com", "maps.google.com", "maps.app.goo.gl", "www.openstreetmap.org"]
            guard mapHosts.contains(host) || host == "www.google.com" && parts.path.hasPrefix("/maps/") else {
                return nil
            }
            return parts.url
        }
    }

    struct Content: Decodable, Sendable {
        let yesterday: Yesterday
        let suggestions: [Suggestion]
        let cafes: [Cafe]
        let missing: [String]

        var footprintCoverageKeys: [String] {
            if missing.contains("footprints_opt_out") { return ["coverageNotRequested"] }
            if missing.contains("footprints_synced_empty") { return ["coverageSyncedEmpty"] }
            let pending = missing.contains("footprints_sync_pending")
            if yesterday.coverage == "partial" {
                return pending ? ["coveragePartial", "coverageSyncPending"] : ["coveragePartial"]
            }
            if pending { return ["coverageSyncPending"] }
            if missing.contains("footprints_no_server_evidence") { return ["coverageNoServerEvidence"] }
            if missing.contains("footprints_no_synced_visits") { return ["coverageNoSyncedVisits"] }
            return [yesterday.coverage == "complete" ? "coverageComplete" : "coverageUnknown"]
        }

        private enum CodingKeys: String, CodingKey { case yesterday, suggestions, cafes, missing }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            yesterday = try values.decode(Yesterday.self, forKey: .yesterday)
            suggestions = try values.decodeIfPresent([Suggestion].self, forKey: .suggestions) ?? []
            cafes = try values.decodeIfPresent([Cafe].self, forKey: .cafes) ?? []
            missing = try values.decodeIfPresent([String].self, forKey: .missing) ?? []
        }
    }

    let id: UUID
    let scheduleId: UUID?
    let localDate: String
    let timeZone: String
    let destination: String
    let content: Content
    let createdAt: String
}

extension DailyBriefScheduleDraft {
    init?(presentation fields: [String: CompanionJSONValue]) {
        guard let time = fields["time"]?.stringValue,
              time.range(of: #"^(?:[01][0-9]|2[0-3]):[0-5][0-9]$"#, options: .regularExpression) != nil else { return nil }
        let zone = fields["zone"]?.stringValue ?? TimeZone.current.identifier
        guard TimeZone(identifier: zone) != nil else { return nil }
        self.init(localTime: time, timeZone: zone, includeFootprints: fields["include_footprints"] == .bool(true),
                  notify: fields["notify"] == .bool(true))
    }
}


/// A local observation exercise, independent of place lookup and account history.
/// Use the report's civil day so opening an older brief never changes its idea.
enum DailyWalkIdea {
    static func key(for date: Date) -> String {
        let calendar = Calendar(identifier: .gregorian)
        return "walkIdea" + String(calendar.component(.weekday, from: date))
    }

    static func key(localDate: String) -> String {
        let parts = localDate.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return "walkIdea1" }
        let calendar = Calendar(identifier: .gregorian)
        let components = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)
        guard let date = calendar.date(from: components) else { return "walkIdea1" }
        return key(for: date)
    }
}
