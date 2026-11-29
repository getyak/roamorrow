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

enum DailyBriefChatIntent {
    static func schedule(_ text: String, timeZone: TimeZone = .current) -> DailyBriefScheduleDraft? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let repeated = #"每天|每日|每早|每晚|\bdaily\b|\bevery\s+(?:day|morning|evening|night)\b"#
        let report = #"晨报|早报|行程.{0,8}(?:报告|总结|回顾)|旅行.{0,8}(?:简报|报告)|\b(?:brief(?:ing)?|(?:travel|itinerary|trip)\s+(?:report|summary))\b"#
        let request = #"给(?:我|一个|一份|一条)|发给我|发我|生成|安排|设置|提醒我|推送|定时|\b(?:schedule|create|set\s+up|send|give|prepare|remind)\b"#
        let negated = #"^(?:不要|别|取消|停掉|怎么|如何|what\b|how\b|why\b|don't\b|cancel\b|stop\b)"#
        guard input.count <= 1_200,
              input.range(of: repeated, options: .regularExpression) != nil,
              input.range(of: report, options: .regularExpression) != nil,
              input.range(of: request, options: .regularExpression) != nil,
              input.range(of: negated, options: .regularExpression) == nil else { return nil }

        let explicitTimeZone = match(#"([a-z][a-z_+-]*/[a-z][a-z0-9_+/-]*)"#, in: input)
            .flatMap { value in
                TimeZone.knownTimeZoneIdentifiers.first { $0.caseInsensitiveCompare(value[1]) == .orderedSame }
            }
        let zone = input.contains("北京时间") ? "Asia/Shanghai" : explicitTimeZone ?? timeZone.identifier
        let footprintRequest = #"足迹|轨迹|昨天.{0,4}行程|yesterday.{0,12}(?:trip|itinerary|route|footprints)|\bfootprints\b"#
        let notifyRequest = #"提醒|通知|推送|\b(?:notify|notification|remind)\b"#
        return .init(localTime: parsedTime(input) ?? "09:00", timeZone: zone,
                     includeFootprints: input.range(of: footprintRequest, options: .regularExpression) != nil,
                     notify: input.range(of: notifyRequest, options: .regularExpression) != nil)
    }

    private static func parsedTime(_ input: String) -> String? {
        if let value = match(#"\b(\d{1,2})(?::([0-5]\d))?\s*(am|pm)\b"#, in: input),
           let hour = Int(value[1]), (1...12).contains(hour) {
            return wallTime(hour % 12 + (value[3] == "pm" ? 12 : 0), Int(value[2]) ?? 0)
        }
        if let value = match(#"(?:^|\D)(\d{1,2}):([0-5]\d)(?!\d)"#, in: input),
           let hour = Int(value[1]), let minute = Int(value[2]) {
            return wallTime(hour, minute)
        }
        if let value = match(#"(早上|上午|中午|下午|晚上|凌晨)?\s*([0-9一二三四五六七八九十零〇两]{1,3})\s*[点時时]\s*(?:(半)|([0-9一二三四五六七八九十零〇两]{1,3})\s*分)?"#, in: input),
           let hour = number(value[2]) {
            let afternoon = ["下午", "晚上", "中午"].contains(value[1])
            return wallTime(afternoon && hour < 12 ? hour + 12 : hour,
                            value[3].isEmpty ? number(value[4]) ?? 0 : 30)
        }
        if let value = match(#"\bat\s+(\d{1,2})\b"#, in: input), let hour = Int(value[1]) {
            return wallTime(hour, 0)
        }
        return nil
    }

    private static func wallTime(_ hour: Int, _ minute: Int) -> String? {
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return String(format: "%02d:%02d", hour, minute)
    }

    private static func number(_ input: String) -> Int? {
        if let result = Int(input) { return result }
        let digits: [Character: Int] = ["零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let parts = input.split(separator: "十", omittingEmptySubsequences: false)
        if parts.count == 2 {
            let tens = parts[0].isEmpty ? 1 : parts[0].first.flatMap { digits[$0] }
            let ones = parts[1].isEmpty ? 0 : parts[1].first.flatMap { digits[$0] }
            if let tens, let ones { return tens * 10 + ones }
        }
        if input.count == 1, let digit = input.first { return digits[digit] }
        return nil
    }

    private static func match(_ pattern: String, in input: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(in: input, range: NSRange(input.startIndex..<input.endIndex, in: input)) else {
            return nil
        }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: input).map { String(input[$0]) } ?? ""
        }
    }
}
