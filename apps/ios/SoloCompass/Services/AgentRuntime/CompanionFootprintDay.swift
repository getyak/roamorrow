import Foundation

/// A single day of saved footprints, explicitly requested in the current turn.
enum CompanionFootprintDay {
    static let toolName = "get_footprint_day"
    static let recentToolName = "get_recent_footprint_visits"

    struct Intent {
        let day: String
        let language: String

        func query(at date: Date, timeZone: TimeZone = .current) -> Query? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if let days = Self.recentDayCount(day), days > 0 {
                guard let today = calendar.dateInterval(of: .day, for: date),
                      let start = calendar.date(byAdding: .day, value: 1 - days, to: today.start) else { return nil }
                return Query(window: DateInterval(start: start, end: today.end), timeZoneID: timeZone.identifier, recent: true)
            }
            let offset = ["today": 0, "yesterday": -1, "今天": 0, "昨天": -1, "前天": -2][day]
            let target: Date?
            if let offset {
                target = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date))
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = calendar
                formatter.timeZone = timeZone
                formatter.dateFormat = "yyyy-MM-dd"
                guard let parsed = formatter.date(from: day), formatter.string(from: parsed) == day else { return nil }
                target = parsed
            }
            guard let target, let window = calendar.dateInterval(of: .day, for: target) else { return nil }
            return Query(window: window, timeZoneID: timeZone.identifier)
        }

        private static func recentDayCount(_ day: String) -> Int? {
            if ["最近", "最近一周", "过去一周", "recently"].contains(day) { return 7 }
            if day.hasPrefix("in the last "), day.hasSuffix(" days") {
                return Int(day.dropFirst("in the last ".count).dropLast(" days".count))
            }
            guard (day.hasPrefix("最近") || day.hasPrefix("过去")), day.hasSuffix("天") else { return nil }
            let count = day.dropFirst(2).dropLast().trimmingCharacters(in: .whitespaces)
            if let days = Int(count) { return days }
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "zh-Hans")
            formatter.numberStyle = .spellOut
            return formatter.number(from: count)?.intValue
        }
    }

    struct Query: Codable, Equatable, Sendable {
        let window: DateInterval
        let timeZoneID: String
        var recent: Bool? = nil

        var toolName: String { recent == true ? CompanionFootprintDay.recentToolName : CompanionFootprintDay.toolName }

        var dateInCurrentCalendar: Date? {
            guard let originalTimeZone = TimeZone(identifier: timeZoneID) else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            let day = calendar.dateComponents(in: originalTimeZone, from: recent == true ? window.end.addingTimeInterval(-1) : window.start)
            calendar.timeZone = .current
            return calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day))
        }
    }

    static func intent(for text: String) -> Intent? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 120, !text.contains(where: \.isNewline) else { return nil }
        let chineseDay = #"今天|昨天|前天|(?:最近|过去)(?:一周|(?:[0-9]{1,2}|[一二两三四五六七八九十]{1,3})\s*天)|最近|[0-9]{4}-[0-9]{2}-[0-9]{2}"#
        let englishDay = #"today|yesterday|recently|in the last [0-9]{1,2} days|[0-9]{4}-[0-9]{2}-[0-9]{2}"#
        let whereWord = #"(?:哪|那)(?:里|裡|裏|儿)"#
        let places = #"\#(whereWord)|哪些地方|哪几个地方|什么地方"#
        let chinese = #"^(?:请问|请|麻烦你)?\s*(?:(?:帮我)?(?:查一下|查|看看|查看|回顾一下|回放|总结一下)\s*|帮我\s*)?(?:我)?\s*(\#(chineseDay))\s*(?:(?:我)?(?:都)?(?:去了|去过|到过|经过)(?:\#(places))(?:[，,]\s*(?:分别)?(?:待了|停留了)多久)?|(?:我)?(?:都)?去(?:了)?(?:\#(whereWord)|哪)了|(?:的)?(?:足迹|停留记录|轨迹|路线)(?:有哪些|是什么)?|(?:我)?(?:有|有哪些|都有哪些)(?:什么)?(?:足迹|停留记录)|(?:我)?在(?:\#(places))(?:待过|停留过|待了多久|停留了多久))(?:呀|啊|呢)?[？?。！!]*$"#
        let english = #"^(?:please\s+)?(?:(?:where (?:did i (?:go|stop)|have i been|was i)|what places (?:did i visit|have i visited))|(?:show|check|summarize|replay)\s+(?:me\s+)?my\s+(?:footprints|saved visits|stops|recorded route|route))\s+(?:(?:from|on)\s+)?(\#(englishDay))[?.!]*$"#
        for (pattern, language) in [(chinese, "zh-Hans"), (english, "en")] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let dateRange = Range(match.range(at: 1), in: text) else { continue }
            return Intent(day: text[dateRange].lowercased(), language: language)
        }
        return nil
    }

    @MainActor
    static func reply(query: Query, language: String, visits: [FootprintEntry]?) -> String {
        let format = DateFormatter()
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = TimeZone(identifier: query.timeZoneID) ?? .current
        format.locale = Locale(identifier: language)
        format.dateFormat = "yyyy-MM-dd"
        let firstDay = format.string(from: query.window.start)
        let isRecent = query.recent == true
        let day = isRecent ? "\(firstDay) – \(format.string(from: query.window.end.addingTimeInterval(-1)))" : firstDay

        guard let visits else { return String(format: localized("companion.footprints.readUnavailable", language: language), day) }
        let start = FootprintEntry.timestamp(query.window.start)
        let end = FootprintEntry.timestamp(query.window.end)
        let stops = visits.filter { visit in
            guard visit.kind == .visit, visit.deleted != true, visit.at < end else { return false }
            return visit.end.map { $0 > max(visit.at, start) } ?? (visit.at >= start)
        }.sorted { $0.at < $1.at }
        guard !stops.isEmpty else {
            return String(format: localized("companion.footprints.noStops", language: language), day)
        }

        format.dateFormat = isRecent ? "MM-dd HH:mm" : "HH:mm"
        var durationCalendar = format.calendar ?? Calendar(identifier: .gregorian)
        durationCalendar.locale = format.locale
        let duration = DateComponentsFormatter()
        duration.calendar = durationCalendar
        duration.allowedUnits = [.hour, .minute]
        duration.unitsStyle = .abbreviated
        duration.zeroFormattingBehavior = .dropAll
        let limit = 10
        let rows = (isRecent ? stops.suffix(limit) : stops.prefix(limit)).map { stop in
            let arrival = max(stop.date, query.window.start)
            let time = format.string(from: arrival)
            let name: String
            if let label = cleanName(stop.label) {
                name = label
            } else if let area = cleanName(stop.district) ?? cleanName(stop.city) {
                name = String(format: localized("companion.footprints.areaOnly", language: language), area)
            } else if let coordinate = stop.coordinate,
                      let city = FootprintRecorder.knownCity(near: coordinate, accuracy: stop.accuracy) {
                name = String(format: localized("companion.footprints.areaOnly", language: language), city)
            } else {
                name = localized("companion.footprints.unnamedStop", language: language)
            }
            guard let endedAt = stop.end else {
                return "\(time) · \(name) · \(localized("companion.footprints.noDeparture", language: language))"
            }
            let departure = min(Date(timeIntervalSince1970: Double(endedAt) / 1000), query.window.end)
            let seconds = departure.timeIntervalSince(arrival)
            let dwell = seconds < 60 ? localized("companion.footprints.underMinute", language: language)
                : duration.string(from: floor(seconds / 60) * 60) ?? ""
            return "\(time)–\(format.string(from: departure)) · \(name) · \(dwell)"
        }
        let heading = String(format: localized("companion.footprints.stops", language: language), day, stops.count)
        let coverageKey = stops.count > limit
            ? (isRecent ? "companion.footprints.moreRecentStops" : "companion.footprints.moreStops")
            : "companion.footprints.partial"
        let coverage = localized(coverageKey, language: language)
        return heading + "\n\n" + rows.joined(separator: "\n") + "\n\n" + coverage
    }

    static func localized(_ key: String, language: String) -> String {
        let bundle = Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
        return NSLocalizedString(key, bundle: bundle, comment: "Local footprint day reply")
    }

    private static func cleanName(_ text: String?) -> String? {
        guard let line = text?.split(whereSeparator: \.isNewline).first else { return nil }
        let name = String(line.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
