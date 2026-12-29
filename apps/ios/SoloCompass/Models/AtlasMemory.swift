import MapKit

enum AtlasPeriod: Int, CaseIterable, Sendable {
    case day = 1, week = 7, month = 30

    func interval(through date: Date, calendar: Calendar) -> DateInterval? {
        guard let day = calendar.dateInterval(of: .day, for: date),
              let first = calendar.date(byAdding: .day, value: 1 - rawValue, to: day.start) else { return nil }
        return DateInterval(start: calendar.startOfDay(for: first), end: day.end)
    }
}

struct AtlasPassage: Identifiable, Equatable, Sendable {
    let id: UUID
    let trail: Int
    let index: Int
    let date: Date
}

struct AtlasSelection: Equatable {
    var visit: UUID?
    var photo: UUID?
    var passages: [AtlasPassage] = []
    var passage: AtlasPassage?
    var day: Date?
    var area: String?
}

/// All derived values use the same journal read. A date is a local calendar day,
/// a visit is a distinct recorded stay, and a cell is only a neighborhood.
struct AtlasMemory: Sendable {
    struct Area: Identifiable, Sendable {
        let id: String
        let dates: [Date]
    }

    let places: [FootprintReview.Place]
    let placesByVisit: [UUID: Int]
    let photoVisit: [UUID: UUID]
    let photosByVisit: [UUID: [FootprintEntry]]
    let days: [Date]
    let areas: [Area]
    let routeDays: [[Date]]
    let frequency: [[Int]]
    let calendar: Calendar
    let period: AtlasPeriod

    init(_ map: FootprintMapDay, period: AtlasPeriod, calendar: Calendar, interval: DateInterval?) {
        self.period = period
        self.calendar = calendar
        let places = FootprintReview.mapPlaces(map.stops)
        self.places = places
        var byID: [UUID: Int] = [:]
        for (index, place) in places.enumerated() {
            for visit in place.visits { byID[visit.id] = index }
        }
        placesByVisit = byID

        // Merge chronological streams. Ambiguous overlapping stays have no automatic owner.
        let visits = places.flatMap(\.visits).sorted { $0.entry.at < $1.entry.at }
        var cursor = 0
        var active: [FootprintReview.Visit] = []
        var owners: [UUID: UUID] = [:]
        var related: [UUID: [FootprintEntry]] = [:]
        for photo in map.photos {
            while cursor < visits.count, visits[cursor].entry.at <= photo.at {
                active.append(visits[cursor])
                cursor += 1
            }
            active.removeAll { ($0.entry.end ?? .min) < photo.at }
            let candidates = active.filter { $0.contains(photo) }
            if candidates.count == 1, let match = candidates.first {
                owners[photo.id] = match.id
                related[match.id, default: []].append(photo)
            }
        }
        photoVisit = owners
        photosByVisit = related

        var days = Set<Date>()
        var areaDays: [String: Set<Date>] = [:]
        var previous: DateInterval?
        var cells: [Cell: Set<Date>] = [:]
        var dates: [UUID: Date] = [:]
        for entry in map.entries {
            let time = max(entry.date, interval?.start ?? entry.date)
            if previous == nil || time >= (previous?.end ?? time) || time < (previous?.start ?? time) {
                previous = calendar.dateInterval(of: .day, for: time)
            }
            let date = previous?.start ?? calendar.startOfDay(for: time)
            days.insert(date)
            let area = Self.areaName(entry)
            if !area.isEmpty { areaDays[area, default: []].insert(date) }
            if entry.kind == .visit, let end = entry.end, let interval {
                let limit = min(interval.end, Date(timeIntervalSince1970: Double(end) / 1000))
                var next = date
                while let d = calendar.date(byAdding: .day, value: 1, to: next), d < limit, d > next {
                    next = calendar.startOfDay(for: d)
                    days.insert(next)
                    if !area.isEmpty { areaDays[area, default: []].insert(next) }
                }
            }
            if entry.kind == .point {
                dates[entry.id] = date
                if period != .day, let cell = Cell(entry) { cells[cell, default: []].insert(date) }
            }
        }
        self.days = days.sorted(by: >)
        areas = areaDays.map { Area(id: $0.key, dates: $0.value.sorted(by: >)) }.sorted {
            $0.dates.count == $1.dates.count ? $0.id < $1.id : $0.dates.count > $1.dates.count
        }
        routeDays = map.routeSamples.map { route in
            route.map { dates[$0.id] ?? calendar.startOfDay(for: $0.date) }
        }
        frequency = period == .day ? [] : map.routeSamples.map { route in
            route.map { sample in Cell(sample).flatMap { cells[$0]?.count } ?? 1 }
        }
    }

    private struct Cell: Hashable {
        let x: Int
        let y: Int
        init?(_ sample: FootprintEntry) {
            guard let coordinate = sample.coordinate else { return nil }
            let point = MKMapPoint(coordinate)
            x = Int(point.x / 1024)
            y = Int(point.y / 1024)
        }
    }

    static func areaName(_ entry: FootprintEntry) -> String {
        [entry.city, entry.district].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func place(for id: UUID) -> FootprintReview.Place? {
        placesByVisit[id].map { places[$0] }
    }

    func selection(for entry: FootprintEntry) -> AtlasSelection {
        let visit = entry.kind == .photo ? photoVisit[entry.id] : entry.id
        return AtlasSelection(visit: visit, photo: entry.kind == .photo ? entry.id : nil,
                              day: calendar.startOfDay(for: entry.date))
    }
}

extension AtlasDay {
    /// Hit test the actual rendered edges. Separate local minima preserve an
    /// out-and-back within a single recording as well as separate journeys.
    func passages(near tap: CGPoint, drawing: FootprintMapDay.Drawing,
                  view: FootprintPostcardViewport, size: CGSize) -> [AtlasPassage] {
        var hits: [(AtlasPassage, Double)] = []
        for trail in drawing.trails {
            let points = trail.coordinates.map { view.position(MKMapPoint($0), in: size) }
            let samples = map.routeSamples[trail.id]
            var last: Int?
            for i in points.indices.dropLast() {
                let a = points[i]
                let b = points[i + 1]
                let dx = b.x - a.x
                let dy = b.y - a.y
                let t = min(1, max(0, ((tap.x - a.x) * dx + (tap.y - a.y) * dy) / max(0.0001, dx * dx + dy * dy)))
                let distance = hypot(a.x + dx * t - tap.x, a.y + dy * t - tap.y)
                guard distance <= 18 else { last = nil; continue }
                let start = trail.sourceIndices?[i] ?? i
                let end = trail.sourceIndices?[i + 1] ?? (i + 1)
                let index = start + Int((Double(end - start) * t).rounded())
                let fix = samples[index]
                let hit = AtlasPassage(id: fix.id, trail: trail.id, index: index, date: fix.date)
                if let last, abs(hits[last].0.date.timeIntervalSince(hit.date)) < 120 {
                    if distance < hits[last].1 { hits[last] = (hit, distance) }
                } else {
                    last = hits.count
                    hits.append((hit, distance))
                }
            }
        }
        return hits.sorted { $0.0.date > $1.0.date }.map(\.0)
    }
}
