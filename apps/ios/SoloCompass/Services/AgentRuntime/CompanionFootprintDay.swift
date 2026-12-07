import Foundation

/// A single day's saved visits, explicitly requested in the current conversation turn.
enum CompanionFootprintDay {
    static let toolName = "get_footprint_day"

    struct Intent {
        let offset: Int
        let language: String

        func query(at date: Date, timeZone: TimeZone = .current) -> Query? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            guard let target = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: date)),
                  let window = calendar.dateInterval(of: .day, for: target) else { return nil }
            return Query(window: window, timeZoneID: timeZone.identifier)
        }
    }

    struct Query: Codable {
        let window: DateInterval
        let timeZoneID: String
    }

    static func intent(for text: String) -> Intent? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 120, !text.contains(where: \.isNewline) else { return nil }
        let chinese = #"^(?:请问|请|麻烦你)?\s*(?:(?:帮我)?(?:查一下|查|看看|回顾一下|总结一下)\s*|帮我\s*)?(?:我)?\s*(今天|昨天)\s*(?:(?:我)?(?:都)?(?:去了|去过|到过|经过)(?:哪(?:里|儿|些地方|几个地方)|什么地方)|(?:我)?(?:都)?去(?:了)?哪(?:儿|里)?了|(?:的)?(?:足迹|停留记录)(?:有哪些|是什么)?|(?:我)?(?:有|有哪些|都有哪些)(?:什么)?(?:足迹|停留记录)|(?:我)?在(?:哪里|哪儿|哪些地方)(?:待过|停留过))(?:呀|啊|呢)?[？?。！!]*$"#
        let english = #"^(?:please\s+)?(?:(?:where (?:did i (?:go|stop)|have i been|was i)|what places (?:did i visit|have i visited)) (today|yesterday)|(?:show|check|summarize)\s+(?:me\s+)?my\s+(?:footprints|saved visits|stops)\s+(?:from\s+)?(today|yesterday))[?.!]*$"#
        if text.range(of: chinese, options: .regularExpression) != nil {
            return Intent(offset: text.contains("昨天") ? -1 : 0, language: "zh-Hans")
        }
        if text.range(of: english, options: [.regularExpression, .caseInsensitive]) != nil {
            return Intent(offset: text.lowercased().contains("yesterday") ? -1 : 0, language: "en")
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
        let day = format.string(from: query.window.start)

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

        format.dateFormat = "HH:mm"
        let limit = 10
        let rows = stops.prefix(limit).map { stop in
            let time = format.string(from: max(stop.date, query.window.start))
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
            let missingDeparture = stop.end == nil
                ? " · " + localized("companion.footprints.noDeparture", language: language) : ""
            return "\(time) · \(name)\(missingDeparture)"
        }
        let heading = String(format: localized("companion.footprints.stops", language: language), day, stops.count)
        let coverageKey = stops.count > limit ? "companion.footprints.moreStops" : "companion.footprints.partial"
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
