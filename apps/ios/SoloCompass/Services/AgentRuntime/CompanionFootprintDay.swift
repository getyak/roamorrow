import Foundation

/// A local calendar range explicitly requested in the current turn.
enum CompanionFootprintDay {
    static let toolName = "get_footprint_day"
    static let recentToolName = "get_recent_footprint_visits"

    struct Intent {
        enum Range {
            case day(String)
            case recent(Int)
        }
        let range: Range
        let language: String

        init(range: Range, language: String) {
            self.range = range
            self.language = language
        }

        init(day: String, language: String) {
            self.init(range: .day(day), language: language)
        }

        func query(at date: Date, timeZone: TimeZone = .current) -> Query? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let day: String
            switch range {
            case .day(let localDate):
                day = localDate
            case .recent(let days):
                guard days > 0 else { return nil }
                guard let today = calendar.dateInterval(of: .day, for: date),
                      let start = calendar.date(byAdding: .day, value: 1 - days, to: today.start) else { return nil }
                return Query(window: DateInterval(start: start, end: today.end), timeZoneID: timeZone.identifier, recent: true)
            }
            let offset = ["today": 0, "yesterday": -1][day]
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

    static func intent(fields: [String: CompanionJSONValue], language: String) -> Intent? {
        switch fields["view"]?.stringValue {
        case "day":
            guard fields["days"] == nil, let date = fields["date"]?.stringValue else { return nil }
            return Intent(day: date, language: language)
        case "recent":
            guard fields["date"] == nil, let n = (fields["days"] ?? .number(7)).numberValue,
                  let days = Int(exactly: n), (1...99).contains(days) else { return nil }
            return Intent(range: .recent(days), language: language)
        default: return nil
        }
    }

    @MainActor
    static func reply(query: Query, language: String, visits: [FootprintEntry]?, summaryOnly: Bool = false) -> String {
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

        let heading = String(format: localized("companion.footprints.stops", language: language), day, stops.count)
        if summaryOnly { return heading }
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
            var row = "\(time)–\(format.string(from: departure)) · \(name) · \(dwell)"
            if let night = stop.nightStay, query.timeZoneID == TimeZone.current.identifier {
                let key = night == .lodging ? "companion.footprints.nightLodging" : "companion.footprints.night"
                row += " · " + localized(key, language: language)
            }
            return row
        }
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
