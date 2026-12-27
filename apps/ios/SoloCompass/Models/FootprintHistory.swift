import CoreLocation
import Foundation

enum FootprintTimeFilter: Equatable, Sendable {
    case all, today, week, month
    case custom(ClosedRange<Date>)

    func days(endingOn today: Date, calendar: Calendar) -> ClosedRange<Date>? {
        switch self {
        case .all: return nil
        case .today: return today...today
        case .week, .month:
            let offset = self == .week ? -6 : -29
            return (calendar.date(byAdding: .day, value: offset, to: today) ?? today)...today
        case .custom(let days): return days
        }
    }
}

struct FootprintFilter: Equatable, Sendable {
    var time: FootprintTimeFilter = .all
    var cityID: String?
    var isActive: Bool { self != Self() }
}

struct FootprintCity: Identifiable, Sendable, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name &&
            lhs.center.latitude == rhs.center.latitude && lhs.center.longitude == rhs.center.longitude
    }

    static let unassignedID = "unassigned"
    let id: String
    let name: String
    let center: CLLocationCoordinate2D
}

struct FootprintHistory: Sendable {
    struct Day: Identifiable, Sendable {
        let date: Date
        var points = 0
        var stops = 0
        var photos = 0
        var id: Date { date }
        var entryCount: Int { points + stops + photos }
    }

    struct Selection: Sendable {
        let map: FootprintMapDay
        let days: [Day]
        let cities: [FootprintCity]
    }

    // SQLite returns (at, id) order. Keep each local day independent so a new
    // point doesn't force a second decoding or route build for earlier years.
    private struct Slice: Sendable {
        let date: Date
        let raw: [FootprintEntry]
        let ids: Set<UUID>
        let cityIDs: [String]
        let totals: Day
        let byCity: [String: Day]
        let latest: [String: Int64]
        let map: FootprintMapDay

        init(date: Date, entries: [FootprintEntry], cities: [FootprintCity]) {
            self.date = date
            raw = entries
            ids = Set(entries.map(\.id))
            var assignments: [String] = []
            assignments.reserveCapacity(entries.count)
            var totals = Day(date: date)
            var byCity: [String: Day] = [:]
            var latest: [String: Int64] = [:]
            var previous: CLLocationCoordinate2D?
            var city = FootprintCity.unassignedID
            for entry in entries {
                if Task.isCancelled { break }
                if let coordinate = entry.coordinate {
                    if coordinate.latitude != previous?.latitude || coordinate.longitude != previous?.longitude {
                        city = FootprintHistory.nearestCity(to: coordinate, among: cities)
                        previous = coordinate
                    }
                } else {
                    previous = nil
                    city = FootprintCity.unassignedID
                }
                assignments.append(city)
                guard entry.deleted != true else { continue }
                totals.add(entry.kind)
                byCity[city, default: Day(date: date)].add(entry.kind)
                latest[city] = entry.at
            }
            self.totals = totals
            self.byCity = byCity
            self.latest = latest
            cityIDs = assignments
            map = FootprintMapDay(entries: entries)
        }
    }

    private let slices: [Slice]
    private let daysByCity: [String: [Day]]
    let catalog: [FootprintCity]
    let days: [Day]
    let cities: [FootprintCity]
    let calendar: Calendar
    let hasUnassigned: Bool
    var today: Date { calendar.startOfDay(for: Date()) }
    var domain: ClosedRange<Date> {
        min(days.first?.date ?? today, today)...today
    }

    init(entries: [FootprintEntry] = [], cities: [FootprintCity] = [], calendar: Calendar = .current) {
        var slices: [Slice] = []
        var start = entries.startIndex
        while start < entries.endIndex, !Task.isCancelled {
            guard let interval = calendar.dateInterval(of: .day, for: entries[start].date) else { break }
            let until = FootprintEntry.timestamp(interval.end)
            var end = start + 1
            while end < entries.endIndex && entries[end].at < until { end += 1 }
            slices.append(Slice(date: interval.start, entries: Array(entries[start..<end]), cities: cities))
            start = end
        }
        self.init(slices: slices, catalog: cities, calendar: calendar)
    }

    private init(slices: [Slice], catalog: [FootprintCity], calendar: Calendar) {
        self.slices = slices
        self.calendar = calendar
        self.catalog = catalog
        var latest: [String: Int64] = [:]
        var cityDays: [String: [Day]] = [:]
        for slice in slices {
            for (id, day) in slice.byCity { cityDays[id, default: []].append(day) }
            for (id, at) in slice.latest { latest[id] = at }
        }
        days = slices.compactMap { $0.totals.entryCount > 0 ? $0.totals : nil }
        daysByCity = cityDays
        hasUnassigned = latest[FootprintCity.unassignedID] != nil
        cities = catalog.filter { latest[$0.id] != nil }.sorted {
            let lhs = latest[$0.id] ?? 0
            let rhs = latest[$1.id] ?? 0
            return lhs == rhs ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : lhs > rhs
        }
    }

    func affectedDays(_ changes: FootprintHistoryChanges.Delta) -> Set<Date> {
        // An edit or a sync conflict may move a record to a different day.
        var dates = Set(changes.timestamps.map { calendar.startOfDay(for: Date(timeIntervalSince1970: Double($0) / 1000)) })
        for slice in slices where !slice.ids.isDisjoint(with: changes.ids) { dates.insert(slice.date) }
        return dates
    }

    func replacing(_ dates: Set<Date>, with entries: [FootprintEntry]) -> Self {
        let updated = Self(entries: entries, cities: catalog, calendar: calendar)
        let retained = slices.filter { !dates.contains($0.date) }
        return Self(slices: (retained + updated.slices).sorted { $0.date < $1.date }, catalog: catalog, calendar: calendar)
    }

    func entryIDs(on date: Date, cityID: String) -> Set<UUID> {
        let start = calendar.startOfDay(for: date)
        guard let slice = slices.first(where: { $0.date == start }) else { return [] }
        return Set(zip(slice.raw, slice.cityIDs).compactMap { entry, city in
            city == cityID && entry.deleted != true ? entry.id : nil
        })
    }

    func matchingDays(_ filter: FootprintFilter) -> [Day] {
        let candidates = filter.cityID.map { daysByCity[$0] ?? [] } ?? days
        guard let range = filter.time.days(endingOn: today, calendar: calendar) else { return candidates }
        return candidates.filter { range.contains($0.date) }
    }

    func select(_ filter: FootprintFilter) -> Selection {
        let range = filter.time.days(endingOn: today, calendar: calendar)
        let included = slices.filter { range?.contains($0.date) ?? true }
        let map: FootprintMapDay
        if let cityID = filter.cityID,
           included.allSatisfy({ $0.byCity.count == 1 && $0.totals.entryCount == $0.raw.count }) {
            // Whole days in one city already have a complete segment index.
            map = Self.combinedMap(included.filter { $0.byCity[cityID] != nil })
        } else if let cityID = filter.cityID {
            var entries: [FootprintEntry] = []
            var breaks = Set<UUID>()
            var skippedPoint = false
            for slice in included {
                if Task.isCancelled { break }
                if slice.byCity[cityID] == nil && slice.totals.entryCount == slice.raw.count {
                    if slice.totals.points > 0 { skippedPoint = true }
                    continue
                }
                for (entry, city) in zip(slice.raw, slice.cityIDs) {
                    guard cityID == city else {
                        if entry.kind == .point { skippedPoint = true }
                        continue
                    }
                    if entry.kind == .point && skippedPoint {
                        breaks.insert(entry.id)
                        skippedPoint = false
                    }
                    entries.append(entry)
                }
            }
            map = FootprintMapDay(entries: entries, breakBefore: breaks)
        } else {
            map = Self.combinedMap(included)
        }
        let visibleCities = cities.filter { city in
            (filter.cityID == nil || filter.cityID == city.id) &&
                !matchingDays(FootprintFilter(time: filter.time, cityID: city.id)).isEmpty
        }
        return Selection(map: map, days: matchingDays(filter), cities: visibleCities)
    }

    private static func combinedMap(_ slices: [Slice]) -> FootprintMapDay {
        var maps: [FootprintMapDay] = []
        var start = 0
        while start < slices.count, !Task.isCancelled {
            var end = start + 1
            // A journey can cross midnight. Re-segment adjoining slices only
            // when the gap leaves open the possibility of a continuous route.
            while end < slices.count, let last = slices[end - 1].raw.last, let next = slices[end].raw.first,
                  !FootprintEntry.startsNewSegment(elapsed: next.date.timeIntervalSince(last.date), distance: 0) {
                end += 1
            }
            maps.append(end == start + 1 ? slices[start].map : FootprintMapDay(entries: slices[start..<end].flatMap(\.raw)))
            start = end
        }
        return maps.count == 1 ? maps[0] : FootprintMapDay(joining: maps)
    }

    private static func nearestCity(to coordinate: CLLocationCoordinate2D, among cities: [FootprintCity]) -> String {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var closest = FootprintCity.unassignedID
        var bestDistance: CLLocationDistance = 75_000
        for city in cities where abs(city.center.latitude - coordinate.latitude) <= 0.7 {
            let center = CLLocation(latitude: city.center.latitude, longitude: city.center.longitude)
            let distance = location.distance(from: center)
            if distance < bestDistance {
                closest = city.id
                bestDistance = distance
            }
        }
        return closest
    }
}

private extension FootprintHistory.Day {
    mutating func add(_ kind: FootprintEntry.Kind) {
        switch kind {
        case .point: points += 1
        case .visit: stops += 1
        case .photo: photos += 1
        }
    }
}

/// In-memory hints only. Missed revisions (including account changes, bulk
/// deletes and label edits) always fall back to an authoritative full read.
struct FootprintHistoryChanges {
    struct Delta: Sendable {
        var ids = Set<UUID>()
        var timestamps = Set<Int64>()
        var visits: [Range<Int64>] = []
    }

    private var batches: [(revision: Int, delta: Delta)] = []
    private var size = 0

    mutating func record(_ entries: [FootprintEntry], revision: Int) {
        let visits = entries.compactMap { entry -> Range<Int64>? in
            guard entry.kind == .visit, let end = entry.end, end > entry.at else { return nil }
            return entry.at..<end
        }
        append(Delta(ids: Set(entries.map(\.id)), timestamps: Set(entries.map(\.at)), visits: visits), revision: revision)
    }

    mutating func recordEvidence(from start: Date, through end: Date, revision: Int) {
        // Longer intervals may span several local midnights. Leave a gap
        // in that case so the next refresh requests a complete snapshot.
        guard (0...3600).contains(end.timeIntervalSince(start)) else { return }
        append(Delta(timestamps: [FootprintEntry.timestamp(start), FootprintEntry.timestamp(end)]), revision: revision)
    }

    private mutating func append(_ delta: Delta, revision: Int) {
        let cost = delta.ids.count + delta.timestamps.count + delta.visits.count + 1
        // Retain bounded invalidation metadata, never coordinates or images.
        if size + cost > 8192 || batches.last?.revision != revision - 1 {
            batches.removeAll()
            size = 0
        }
        guard cost <= 8192 else { return }
        batches.append((revision, delta))
        size += cost
    }

    func changes(since revision: Int, through latest: Int) -> Delta? {
        guard let first = batches.first, first.revision <= revision + 1,
              batches.last?.revision == latest else { return nil }
        var result = Delta()
        for batch in batches where batch.revision > revision {
            result.ids.formUnion(batch.delta.ids)
            result.timestamps.formUnion(batch.delta.timestamps)
            result.visits.append(contentsOf: batch.delta.visits)
        }
        return result
    }
}
