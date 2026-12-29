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
    let firstDay: Date?

    init(_ map: FootprintMapDay, period: AtlasPeriod, calendar: Calendar, interval: DateInterval?) {
        firstDay = interval?.start
        self.period = period
        self.calendar = calendar
        let places = FootprintReview.mapPlaces(map.stops)
        self.places = places
        var byID: [UUID: Int] = [:]
        for (index, place) in places.enumerated() {
            for visit in place.visits { byID[visit.id] = index }
        }
        placesByVisit = byID

        let photos = FootprintReview.PhotoIndex(places: places, photos: map.photos)
        photoVisit = photos.owner
        photosByVisit = photos.byVisit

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
            guard point.x.isFinite, point.y.isFinite else { return nil }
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

    func includes(_ entry: FootprintEntry, in selection: AtlasSelection) -> Bool {
        if let area = selection.area {
            var name = Self.areaName(entry)
            if name.isEmpty, entry.kind == .photo, let owner = photoVisit[entry.id],
               let visit = place(for: owner)?.visits.first(where: { $0.id == owner }) {
                name = Self.areaName(visit.entry)
            }
            if name != area { return false }
        }
        guard let day = selection.day, let interval = calendar.dateInterval(of: .day, for: day) else { return true }
        return entry.date < interval.end && (entry.date >= day || (entry.end ?? entry.at) > FootprintEntry.timestamp(day))
    }

    func visitPhotos(_ id: UUID, on day: Date?) -> [FootprintEntry] {
        let entries = photosByVisit[id] ?? []
        guard let day else { return entries }
        return entries.filter { calendar.isDate(day, inSameDayAs: $0.date) }
    }

    func selection(for entry: FootprintEntry, within filter: AtlasSelection = .init()) -> AtlasSelection {
        let visit = entry.kind == .photo ? photoVisit[entry.id] : entry.id
        let date = max(firstDay ?? entry.date, entry.date)
        let day = includes(entry, in: filter) ? filter.day : nil
        return AtlasSelection(visit: visit, photo: entry.kind == .photo ? entry.id : nil,
                              day: day ?? calendar.startOfDay(for: date), area: filter.area)
    }
}

extension FootprintPostcardViewport {
    /// Draw and hit-test the same two short copies at the map seam.
    func edges(_ a: CGPoint, _ b: CGPoint, width: CGFloat) -> [(CGPoint, CGPoint)] {
        let world = MKMapSize.world.width / span * width
        let delta = b.x - a.x
        guard abs(delta) > world / 2 else { return [(a, b)] }
        let wrap = delta > 0 ? world : -world
        return [(a, CGPoint(x: b.x - wrap, y: b.y)), (CGPoint(x: a.x + wrap, y: a.y), b)]
    }
}

extension AtlasDay {
    func restored(_ selection: AtlasSelection) -> AtlasSelection {
        if let photo = selection.photo {
            guard ids.contains(photo) else { return AtlasSelection() }
            var result = selection
            result.visit = memory.photoVisit[photo]
            return result
        }
        guard !selection.passages.isEmpty else { return selection }
        let wanted = Set(selection.passages.map(\.id))
        var result = selection
        var matches: [AtlasPassage] = []
        for (trail, samples) in map.routeSamples.enumerated() {
            for (index, fix) in samples.enumerated() where wanted.contains(fix.id) {
                matches.append(.init(id: fix.id, trail: trail, index: index, date: fix.date))
            }
        }
        guard !matches.isEmpty else { return AtlasSelection() }
        result.passages = matches.sorted { $0.date > $1.date }
        result.passage = matches.first { $0.id == selection.passage?.id }
        result.day = result.passage.map { memory.calendar.startOfDay(for: $0.date) }
        return result
    }

    var coverPhoto: FootprintEntry? {
        if let stop = story.markers.last(where: { $0.kind == .visit && !$0.uncertain && $0.visit?.displayedMinutes != nil }) {
            return memory.photosByVisit[stop.anchor]?.last
        }
        return map.photos.last
    }

    func passages(near tap: CGPoint, drawing: FootprintMapDay.Drawing,
                  view: FootprintPostcardViewport, size: CGSize) -> [AtlasPassage] {
        var hits: [(AtlasPassage, Double)] = []
        for trail in drawing.trails {
            let points = trail.coordinates.map { view.position(MKMapPoint($0), in: size) }
            let samples = map.routeSamples[trail.id]
            var last: Int?
            for i in points.indices.dropLast() {
                let start = trail.sourceIndices?[i] ?? i
                let end = trail.sourceIndices?[i + 1] ?? (i + 1)
                for (a, b) in view.edges(points[i], points[i + 1], width: size.width) {
                    let dx = b.x - a.x
                    let dy = b.y - a.y
                    let t = min(1, max(0, ((tap.x - a.x) * dx + (tap.y - a.y) * dy) / max(0.0001, dx * dx + dy * dy)))
                    let distance = hypot(a.x + dx * t - tap.x, a.y + dy * t - tap.y)
                    guard distance <= 18 else { continue }
                    if hypot(a.x - tap.x, a.y - tap.y) > 18 { last = nil }
                    // Use an observed, retained endpoint. Interpolating indices would
                    // assign a time to a discarded GPS spike on nonuniform samples.
                    let index = t < 0.5 ? start : end
                    let fix = samples[index]
                    let hit = AtlasPassage(id: fix.id, trail: trail.id, index: index, date: fix.date)
                    if let last, abs(hits[last].0.date.timeIntervalSince(hit.date)) < 120 {
                        if distance < hits[last].1 { hits[last] = (hit, distance) }
                    } else if hits.last?.0.id != hit.id {
                        last = hits.count
                        hits.append((hit, distance))
                    }
                }
            }
        }
        return hits.sorted { $0.0.date > $1.0.date }.map(\.0)
    }
}
