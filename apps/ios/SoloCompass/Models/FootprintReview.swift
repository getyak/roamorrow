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
        func contains(_ photo: FootprintEntry) -> Bool {
            guard let end = entry.end, end > entry.at, (entry.at...end).contains(photo.at),
                  photo.kind == .photo, photo.deleted != true, entry.deleted != true else { return false }
            return (entry.distance(to: photo) ?? .infinity) <= 75
        }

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
        var mapID: UUID { visits.last?.id ?? id }
        var latest: Visit { visits[0] }
        var namedOrLatest: Visit { visits.first { FootprintReview.name(of: $0.entry) != nil } ?? latest }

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

        func relatedPhotos(in photos: [FootprintEntry]) -> [FootprintEntry] {
            PhotoIndex(places: [self], photos: photos).byPlace[mapID] ?? []
        }

        func matches(_ entry: FootprintEntry) -> Bool {
            if let known = latest.entry.localPlaceID, let other = entry.localPlaceID {
                return known == other
            }
            let candidateName = FootprintReview.name(of: entry)
            if let name {
                if let candidateName {
                    return name.localizedCaseInsensitiveCompare(candidateName) == .orderedSame
                        && (latest.entry.distance(to: entry) ?? .infinity) <= 30
                }
                // A visit with no saved name can join only on a close, directly named observation.
                return visits.contains {
                    FootprintReview.name(of: $0.entry) != nil && ($0.entry.distance(to: entry) ?? .infinity) <= 30
                }
            }
            return candidateName == nil && (latest.entry.distance(to: entry) ?? .infinity) <= 50
        }
    }

    /// Merge chronological streams. Overlapping visits to one place can
    /// support a place card, but only a unique visit can own a photograph.
    struct PhotoIndex: Sendable {
        private(set) var byPlace: [UUID: [FootprintEntry]] = [:]
        private(set) var byVisit: [UUID: [FootprintEntry]] = [:]
        private(set) var owner: [UUID: UUID] = [:]

        init(places: [Place] = [], photos: [FootprintEntry] = []) {
            let visits = places.flatMap { place in place.visits.map { (visit: $0, id: place.mapID) } }
                .sorted { $0.visit.entry.at < $1.visit.entry.at }
            var cursor = 0
            var active: [(visit: Visit, id: UUID)] = []
            for photo in photos {
                if Task.isCancelled { break }
                while cursor < visits.count, visits[cursor].visit.entry.at <= photo.at {
                    active.append(visits[cursor])
                    cursor += 1
                }
                active.removeAll { ($0.visit.entry.end ?? .min) < photo.at }
                let matches = active.filter { $0.visit.contains(photo) }
                guard let match = matches.first, matches.allSatisfy({ $0.id == match.id }) else { continue }
                byPlace[match.id, default: []].append(photo)
                if matches.count == 1 {
                    owner[photo.id] = match.visit.id
                    byVisit[match.visit.id, default: []].append(photo)
                }
            }
            byPlace = byPlace.mapValues { Array($0.suffix(16).reversed()) }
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

    private let interrupted: Set<UUID>
    private let points: [FootprintEntry]
    private let visits: [FootprintEntry]

    init(entries: [FootprintEntry], now: Date, calendar: Calendar = .current) {
        let window = Window(now: now, calendar: calendar)
        self.window = window
        let ordered = entries.filter { $0.date <= now }.sorted {
            $0.at != $1.at ? $0.at < $1.at : $0.id.uuidString < $1.id.uuidString
        }
        // A tombstone is a hard break even when both remaining fixes look close.
        var hidden = false
        var interrupted = Set<UUID>()
        for entry in ordered where entry.kind == .point {
            if entry.deleted == true || entry.coordinate == nil { hidden = true; continue }
            if hidden { interrupted.insert(entry.id) }
            hidden = false
        }
        self.interrupted = interrupted
        let rows = ordered.filter { $0.deleted != true }
        points = rows.filter { $0.kind == .point && $0.coordinate != nil }
        visits = rows.filter { $0.kind == .visit }
        yesterdayVisits = visits.compactMap { Self.visit($0, from: window.yesterday, to: window.today) }
        yesterdayGaps = zip(points, points.dropFirst()).compactMap { before, after in
            guard !interrupted.contains(after.id), before.at < after.at, after.date > window.yesterday, before.date < window.today,
                  after.breaksRoute(from: before) else { return nil }
            return Gap(start: before.date, end: after.date)
        }

        let recentVisits = visits.reversed().compactMap { Self.visit($0, from: window.recentStart, to: window.now) }
        let places = Self.groupPlaces(recentVisits)
        recentPlaces = places
        longestPlaces = places.map { ($0, $0.totalSeconds) }.filter { $0.1 > 0 }.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.latest.entry.at > $1.0.latest.entry.at
        }.map(\.0)
    }

    static func mapPlaces(_ entries: [FootprintEntry]) -> [Place] {
        groupPlaces(entries.filter { $0.kind == .visit && $0.deleted != true && $0.coordinate != nil }.map { entry in
            let interval = entry.end.flatMap { $0 > entry.at ? DateInterval(start: entry.date, end: date($0)) : nil }
            return Visit(entry: entry, intervalInWindow: interval)
        })
    }

    private struct PlaceCell: Hashable {
        let x: Int
        let y: Int
        let z: Int

        init(x: Int, y: Int, z: Int) { self.x = x; self.y = y; self.z = z }

        init(_ coordinate: CLLocationCoordinate2D) {
            let latitude = coordinate.latitude * .pi / 180
            let longitude = coordinate.longitude * .pi / 180
            let scale = 6_371_000.0 / 150
            self.init(x: Int(floor(scale * cos(latitude) * cos(longitude))),
                      y: Int(floor(scale * cos(latitude) * sin(longitude))),
                      z: Int(floor(scale * sin(latitude))))
        }

        var neighbors: [Self] {
            (x - 1...x + 1).flatMap { x in
                (y - 1...y + 1).flatMap { y in
                    (z - 1...z + 1).map { Self(x: x, y: y, z: $0) }
                }
            }
        }
    }

    private static func groupPlaces(_ visits: [Visit]) -> [Place] {
        let ordered = visits.sorted {
            $0.entry.at != $1.entry.at ? $0.entry.at > $1.entry.at : $0.id.uuidString > $1.id.uuidString
        }
        // Establish identities first. An ambiguous, unconfirmed visit must never
        // become a bridge between two confirmed stores (including batch renames).
        let confirmed = ordered.filter { $0.entry.localPlaceID != nil }
        let unconfirmed = ordered.filter { $0.entry.localPlaceID == nil }
        let namedVisits = unconfirmed.filter { name(of: $0.entry) != nil }
        let unnamedVisits = unconfirmed.filter { name(of: $0.entry) == nil }
        var places: [Place] = []
        var placeIndices: [PlaceCell: [Int]] = [:]
        for visit in confirmed + namedVisits + unnamedVisits {
            if Task.isCancelled { break }
            let cell = visit.entry.coordinate.map(PlaceCell.init)
            let matches = (cell?.neighbors.flatMap { placeIndices[$0] ?? [] } ?? [])
                .filter { places[$0].matches(visit.entry) }
            let namedMatches = matches.filter { places[$0].name != nil }
            let candidates = namedMatches.count == 1 ? namedMatches : matches.filter { places[$0].name == nil }
            if candidates.count == 1, let index = candidates.first {
                places[index].visits.append(visit)
            } else {
                if let cell { placeIndices[cell, default: []].append(places.count) }
                places.append(Place(name: name(of: visit.entry), visits: [visit]))
            }
        }
        for index in places.indices {
            places[index].visits.sort { $0.entry.at > $1.entry.at }
        }
        places.sort { $0.latest.entry.at > $1.latest.entry.at }
        return places
    }

    func position(at date: Date) -> Position {
        let target = FootprintEntry.timestamp(date)
        let nextIndex = points.partitioningIndex { $0.at >= target }
        let after = nextIndex < points.endIndex ? points[nextIndex] : nil
        let before = nextIndex > points.startIndex ? points[nextIndex - 1] : nil
        if let after, after.at == target { return .sample(after) }

        // A nearby point supports an estimate only when both sides belong to the same route.
        let nearby: FootprintEntry?
        if let before, let after, !interrupted.contains(after.id), !after.breaksRoute(from: before) {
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
