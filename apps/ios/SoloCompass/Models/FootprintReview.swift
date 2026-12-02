import CoreLocation
import Foundation

struct FootprintReview: Sendable {
    struct Window: Sendable {
        let calendar: Calendar
        let now: Date
        let today: Date
        let yesterday: Date
        let dayBefore: Date
        let recentStart: Date

        init(now: Date, calendar: Calendar) {
            self.calendar = calendar
            self.now = now
            today = calendar.startOfDay(for: now)
            yesterday = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -1, to: now) ?? today)
            dayBefore = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -2, to: now) ?? yesterday)
            recentStart = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -6, to: now) ?? dayBefore)
        }
    }

    struct Visit: Identifiable, Sendable {
        let entry: FootprintEntry
        let intervalInWindow: DateInterval?

        var id: UUID { entry.id }
        var departure: Date? { entry.end.flatMap { $0 > entry.at ? FootprintReview.date($0) : nil } }
        var durationSeconds: Int? { departure.map { Int($0.timeIntervalSince(entry.date)) } }
        var secondsInWindow: Int? { intervalInWindow.map { Int($0.duration) } }
    }

    struct Gap: Identifiable, Sendable {
        let start: Date
        let end: Date

        var id: Date { start }
    }

    struct Place: Identifiable, Sendable {
        let name: String?
        var visits: [Visit]

        var id: UUID { visits[0].id }
        var latest: Visit { visits[0] }

        var longestVisit: Visit? {
            visits.filter { $0.secondsInWindow != nil }.max { ($0.secondsInWindow ?? 0) < ($1.secondsInWindow ?? 0) }
        }

        var totalSeconds: Int {
            var intervals: [DateInterval] = []
            for next in visits.compactMap(\.intervalInWindow).sorted(by: { $0.start < $1.start }) {
                if let previous = intervals.last, next.start <= previous.end {
                    intervals[intervals.count - 1] = DateInterval(start: previous.start, end: max(previous.end, next.end))
                } else {
                    intervals.append(next)
                }
            }
            return Int(intervals.reduce(0) { $0 + $1.duration })
        }

        func matches(_ entry: FootprintEntry) -> Bool {
            let candidateName = FootprintReview.name(of: entry)
            if let name {
                if let candidateName {
                    return name.localizedCaseInsensitiveCompare(candidateName) == .orderedSame
                        && (latest.entry.distance(to: entry) ?? .infinity) <= 100
                }
                // A visit with no saved name can join only on a close, directly named observation.
                return visits.contains {
                    FootprintReview.name(of: $0.entry) != nil && ($0.entry.distance(to: entry) ?? .infinity) <= 30
                }
            }
            return candidateName == nil && (latest.entry.distance(to: entry) ?? .infinity) <= 50
        }
    }

    enum Position: Equatable, Sendable {
        case visit(FootprintEntry)
        case sample(FootprintEntry)
        case missing(before: Date?, after: Date?)
    }

    let window: Window
    let yesterdayVisits: [Visit]
    let yesterdayGaps: [Gap]
    let recentPlaces: [Place]
    let longestPlaces: [Place]

    private let points: [FootprintEntry]
    private let visits: [FootprintEntry]

    init(entries: [FootprintEntry], now: Date, calendar: Calendar = .current) {
        let window = Window(now: now, calendar: calendar)
        self.window = window
        let rows = entries.filter { $0.deleted != true && $0.date <= now }.sorted {
            $0.at != $1.at ? $0.at < $1.at : $0.id.uuidString < $1.id.uuidString
        }
        points = rows.filter { $0.kind == .point && $0.coordinate != nil }
        visits = rows.filter { $0.kind == .visit }
        yesterdayVisits = visits.compactMap { Self.visit($0, from: window.yesterday, to: window.today) }
        yesterdayGaps = zip(points, points.dropFirst()).compactMap { before, after in
            guard before.at < after.at, after.date > window.yesterday, before.date < window.today,
                  after.breaksRoute(from: before) else { return nil }
            return Gap(start: before.date, end: after.date)
        }

        let recentVisits = visits.reversed().compactMap { Self.visit($0, from: window.recentStart, to: window.now) }
        let namedVisits = recentVisits.filter { Self.name(of: $0.entry) != nil }
        let unnamedVisits = recentVisits.filter { Self.name(of: $0.entry) == nil }
        var places: [Place] = []
        for visit in namedVisits + unnamedVisits {
            let matches = places.indices.filter { places[$0].matches(visit.entry) }
            let namedMatches = matches.filter { places[$0].name != nil }
            let candidates = namedMatches.count == 1 ? namedMatches : matches.filter { places[$0].name == nil }
            if candidates.count == 1, let index = candidates.first {
                places[index].visits.append(visit)
            } else {
                places.append(Place(name: Self.name(of: visit.entry), visits: [visit]))
            }
        }
        for index in places.indices {
            places[index].visits.sort { $0.entry.at > $1.entry.at }
        }
        places.sort { $0.latest.entry.at > $1.latest.entry.at }
        recentPlaces = places
        longestPlaces = places.map { ($0, $0.totalSeconds) }.filter { $0.1 > 0 }.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.latest.entry.at > $1.0.latest.entry.at
        }.map(\.0)
    }

    func position(at date: Date) -> Position {
        let target = FootprintEntry.timestamp(date)
        let nextIndex = points.partitioningIndex { $0.at >= target }
        let after = nextIndex < points.endIndex ? points[nextIndex] : nil
        let before = nextIndex > points.startIndex ? points[nextIndex - 1] : nil
        if let after, after.at == target { return .sample(after) }

        // A nearby point supports an estimate only when both sides belong to the same route.
        let nearby: FootprintEntry?
        if let before, let after, !after.breaksRoute(from: before) {
            let nearest = target - before.at <= after.at - target ? before : after
            nearby = abs(nearest.at - target) <= 120_000 ? nearest : nil
        } else {
            nearby = nil
        }

        let matches = visits.filter { entry in
            entry.coordinate != nil && (entry.at == target || (entry.at < target && (entry.end ?? entry.at) > target))
        }
        if let visit = matches.first, matches.dropFirst().allSatisfy({ (visit.distance(to: $0) ?? .infinity) <= 50 }) {
            if let nearby, let distance = visit.distance(to: nearby) {
                let uncertainty = min(200, max(60, (visit.accuracy ?? 0) + (nearby.accuracy ?? 0)))
                if distance > uncertainty { return .sample(nearby) }
            }
            return .visit(visit)
        }
        if let nearby { return .sample(nearby) }
        return .missing(before: before?.date, after: after?.date)
    }

    private static func visit(_ entry: FootprintEntry, from start: Date, to end: Date) -> Visit? {
        guard entry.date < end else { return nil }
        let start = max(entry.date, start)
        let departure = entry.end.flatMap { $0 > entry.at ? date($0) : nil }
        if let departure, min(departure, end) > start {
            return Visit(entry: entry, intervalInWindow: DateInterval(start: start, end: min(departure, end)))
        }
        return entry.date >= start ? Visit(entry: entry, intervalInWindow: nil) : nil
    }

    private static func name(of entry: FootprintEntry) -> String? {
        guard let label = entry.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return nil }
        return label
    }

    private static func date(_ timestamp: Int64) -> Date {
        Date(timeIntervalSince1970: Double(timestamp) / 1000)
    }
}

private extension Array where Element == FootprintEntry {
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(self[middle]) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }
}
