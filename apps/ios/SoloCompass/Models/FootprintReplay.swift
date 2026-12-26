import CoreLocation
import Foundation
import MapKit

enum FootprintActivity: String, Codable, CaseIterable, Sendable {
    case walking, cafe, park, transit, stop, movement, stroll, boat, flight, running, hiking, cycling

    init(_ stage: FootprintWalkActivityStage) {
        self = Self(rawValue: stage.rawValue) ?? .movement
    }

    var title: String { FootprintText.text("activity." + rawValue) }

    var symbol: String {
        switch self {
        case .walking: "figure.walk"
        case .cafe: "cup.and.saucer.fill"
        case .park: "tree.fill"
        case .transit: "bus.fill"
        case .stop: "mappin.circle.fill"
        case .movement: "location.north.line"
        case .stroll: "figure.walk"
        case .boat: "ferry.fill"
        case .flight: "airplane"
        case .running: "figure.run"
        case .hiking: "figure.hiking"
        case .cycling: "bicycle"
        }
    }

    var isStop: Bool { self == .cafe || self == .stop }
}

/// A playback snapshot of the account's saved journal, including single samples and capture gaps.
struct FootprintReplay {
    enum Kind: String {
        case walk, movement, visit, possibleStop, gap, sample

        var symbol: String {
            switch self {
            case .walk: "figure.walk"
            case .movement: "point.topleft.down.to.point.bottomright.curvepath"
            case .visit: "mappin.circle"
            case .possibleStop: "scope"
            case .gap: "ellipsis"
            case .sample: "location.circle"
            }
        }
    }

    struct Event: Identifiable {
        let id: String
        let kind: Kind
        let start: Int64
        let end: Int64
        let entry: FootprintEntry?
        var activity: FootprintActivity? = nil
        var coordinates: [CLLocationCoordinate2D] = []
        var corrected = false
        var observed = false

        var date: Date { Date(timeIntervalSince1970: Double(start) / 1_000) }
        var coordinate: CLLocationCoordinate2D? { coordinates.first }
    }

    struct Trail: Identifiable {
        struct Sample {
            let at: Int64
            let coordinate: CLLocationCoordinate2D
            let accuracy: Double?
        }

        let id: UUID
        let samples: [Sample]
        let kind: Kind
        let activity: FootprintActivity?
        let observed: Bool

        var start: Int64 { samples[0].at }
        var end: Int64 { samples[samples.count - 1].at }
        var coordinates: [CLLocationCoordinate2D] { samples.map(\.coordinate) }

        init?(entries: [FootprintEntry], activity: FootprintActivity? = nil, observed: Bool = false) {
            guard let id = entries.first?.id else { return nil }
            let samples = entries.sorted { $0.at < $1.at }.compactMap { sample in
                sample.coordinate.map { Sample(at: sample.at, coordinate: $0, accuracy: sample.accuracy) }
            }
            guard !samples.isEmpty else { return nil }
            self.id = id
            self.samples = samples
            self.observed = observed
            kind = samples.count == 1 ? .sample : Self.hasWalkingPace(samples) ? .walk : .movement
            self.activity = samples.count == 1 ? nil : activity ?? (kind == .walk ? .walking : .movement)
        }

        static func activityTrails(_ entries: [FootprintEntry], corrections: [String: FootprintActivity]) -> [Self] {
            let ordered = entries.filter { $0.coordinate != nil }.sorted {
                $0.at == $1.at ? $0.id.uuidString < $1.id.uuidString : $0.at < $1.at
            }
            guard let first = ordered.first else { return [] }
            let intervals = zip(ordered, ordered.dropFirst()).map { pair -> (activity: FootprintActivity, observed: Bool) in
                let (left, right) = pair
                if let activity = left.journeyActivity, activity == right.journeyActivity,
                   (2_000...180_000).contains(right.at - left.at) {
                    return (activity, true)
                }
                return (classifyInterval(pair), false)
            }
            var legs: [(start: Int, end: Int, activity: FootprintActivity, observed: Bool)] = []
            var start = 0
            while start < intervals.count {
                let hint = intervals[start]
                var end = start + 1
                while end < intervals.count && intervals[end] == hint { end += 1 }
                // A current classifier estimate has already passed persistence and accuracy checks.
                let accepted = hint.observed || end - start >= 2 ? hint.activity : .movement
                if let last = legs.last, last.activity == accepted, last.observed == hint.observed {
                    legs[legs.count - 1].end = end
                } else {
                    legs.append((start, end, accepted, hint.observed))
                }
                start = end
            }
            if legs.isEmpty { return Self(entries: [first]).map { [$0] } ?? [] }
            return legs.compactMap { leg in
                let samples = Array(ordered[leg.start...leg.end])
                guard let id = samples.first?.id.uuidString else { return nil }
                let correction = corrections[id].flatMap { $0.isStop == leg.activity.isStop ? $0 : nil }
                // Historical GPS-only walking still has to meet the longer pace test.
                let estimate = leg.observed || leg.activity == .transit ? leg.activity : nil
                return Self(entries: samples, activity: correction ?? estimate, observed: leg.observed)
            }
        }

        private static func classifyInterval(_ pair: (FootprintEntry, FootprintEntry)) -> FootprintActivity {
            let (left, right) = pair
            let elapsed = Double(right.at - left.at) / 1_000
            guard (2...180).contains(elapsed), let accuracy = left.accuracy, let nextAccuracy = right.accuracy,
                  (1...35).contains(accuracy), (1...35).contains(nextAccuracy), let distance = left.distance(to: right)
            else { return .movement }
            let speed = distance / elapsed
            if (0.55...2.2).contains(speed) { return .walking }
            if (7...55).contains(speed), distance >= 60 { return .transit }
            return .movement
        }

        private func nextIndex(at instant: Int64) -> Int {
            var low = 0
            var high = samples.count
            while low < high {
                let middle = (low + high) / 2
                if samples[middle].at <= instant { low = middle + 1 } else { high = middle }
            }
            return low
        }

        func position(at instant: Int64) -> CLLocationCoordinate2D? {
            guard instant >= start, instant <= end else { return nil }
            return position(at: instant, next: nextIndex(at: instant))
        }

        func travelled(at instant: Int64) -> [CLLocationCoordinate2D] {
            let next = nextIndex(at: instant)
            var route = samples.prefix(next).map(\.coordinate)
            if next > 0, next < samples.count, samples[next - 1].at < instant {
                route.append(position(at: instant, next: next))
            }
            return route
        }

        private func position(at instant: Int64, next: Int) -> CLLocationCoordinate2D {
            let previous = samples[next - 1]
            guard next < samples.count, previous.at < instant else { return previous.coordinate }
            let finish = samples[next]
            let fraction = Double(instant - previous.at) / Double(finish.at - previous.at)
            let a = MKMapPoint(previous.coordinate)
            let b = MKMapPoint(finish.coordinate)
            let dx = FootprintPostcardViewport.wrapped(b.x - a.x)
            let world = MKMapSize.world.width
            let x = (a.x + dx * fraction + world).truncatingRemainder(dividingBy: world)
            return MKMapPoint(x: x, y: a.y + (b.y - a.y) * fraction).coordinate
        }

        private static func hasWalkingPace(_ samples: [Sample]) -> Bool {
            guard samples.count >= 3 else { return false }
            var metres = 0.0
            var seconds = 0.0
            var walkingSeconds = 0.0
            for (left, right) in zip(samples, samples.dropFirst()) {
                let elapsed = Double(right.at - left.at) / 1_000
                guard elapsed > 0 else { continue }
                seconds += elapsed
                guard elapsed <= 180, goodAccuracy(left), goodAccuracy(right) else { continue }
                let distance = Self.distance(left.coordinate, right.coordinate)
                guard (0.55...2.2).contains(distance / elapsed) else { continue }
                metres += distance
                walkingSeconds += elapsed
            }
            return seconds >= 60 && metres >= 70 && walkingSeconds >= seconds * 0.8
        }

        private static func goodAccuracy(_ sample: Sample) -> Bool {
            sample.accuracy.map { $0 > 0 && $0 <= 35 } ?? false
        }

        func possibleStops() -> [Event] {
            var candidates: [Event] = []
            var index = 0
            while index < samples.count {
                let anchor = samples[index]
                guard Self.goodAccuracy(anchor) else { index += 1; continue }
                var last = index + 1
                while last < samples.count,
                      Self.goodAccuracy(samples[last]),
                      samples[last].at - samples[last - 1].at <= 300_000,
                      Self.distance(anchor.coordinate, samples[last].coordinate) <= 35 {
                    last += 1
                }
                let finish = samples[last - 1].at
                if last - index >= 3, finish - anchor.at >= 300_000 {
                    candidates.append(Event(id: "stop-\(id)-\(anchor.at)", kind: .possibleStop,
                                            start: anchor.at, end: finish, entry: nil, activity: .stop,
                                            coordinates: [anchor.coordinate]))
                }
                index = last
            }
            return candidates
        }

        private static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
            CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        }
    }

    let trails: [Trail]
    let stops: [FootprintEntry]
    let events: [Event]
    let viewport: FootprintPostcardViewport?
    let pointCount: Int
    let start: Int64
    let end: Int64

    init(day: FootprintMapDay, date: Date, calendar: Calendar = .current,
         corrections: [String: FootprintActivity] = [:]) {
        let bounds = calendar.dateInterval(of: .day, for: date)
        let dayStart = bounds.map { FootprintEntry.timestamp($0.start) } ?? 0
        let dayEnd = bounds.map { FootprintEntry.timestamp($0.end) } ?? .max
        let rawTrails = day.recordedSegments.compactMap { Trail(entries: $0) }
        var trails: [Trail] = []
        for segment in day.recordedSegments {
            trails.append(contentsOf: Trail.activityTrails(segment, corrections: corrections))
        }
        trails.sort { left, right in
            if left.start == right.start { return left.id.uuidString < right.id.uuidString }
            return left.start < right.start
        }
        let stops = day.stops.filter { $0.coordinate != nil }
        let candidates = rawTrails.flatMap { $0.possibleStops() }
        // A system visit can arrive after the traveler labels a provisional
        // stop. Retain the label only when there is a unique nearby match.
        var priorStopByVisit: [UUID: Event] = [:]
        var ambiguousVisits = Set<UUID>()
        for candidate in candidates where corrections[candidate.id]?.isStop == true {
            guard let point = candidate.coordinate else { continue }
            let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
            let matchingVisits = stops.filter { visit in
                guard candidate.start <= (visit.end ?? visit.at), visit.at <= candidate.end,
                      let coordinate = visit.coordinate else { return false }
                return location.distance(from: CLLocation(latitude: coordinate.latitude,
                                                          longitude: coordinate.longitude)) <= 35
            }
            guard matchingVisits.count == 1, let visit = matchingVisits.first else { continue }
            if priorStopByVisit.updateValue(candidate, forKey: visit.id) != nil { ambiguousVisits.insert(visit.id) }
        }
        let visits = stops.map { stop in
            let id = stop.id.uuidString
            let direct = corrections[id].flatMap { $0.isStop ? $0 : nil }
            let prior = direct == nil && !ambiguousVisits.contains(stop.id) ? priorStopByVisit[stop.id] : nil
            let correction = direct ?? prior.flatMap { corrections[$0.id] }
            return Event(id: prior?.id ?? id, kind: .visit, start: max(dayStart, min(dayEnd, stop.at)),
                         end: max(dayStart, min(dayEnd, stop.end ?? stop.at)), entry: stop,
                         activity: correction ?? .stop, coordinates: stop.coordinate.map { [$0] } ?? [],
                         corrected: correction != nil)
        }
        let movement = trails.map { trail in
            let id = trail.id.uuidString
            let kind: Kind = trail.activity?.isStop == true ? .possibleStop : trail.kind
            return Event(id: id, kind: kind, start: trail.start, end: trail.end, entry: nil,
                         activity: trail.activity, coordinates: trail.coordinates,
                         corrected: trail.activity != nil && corrections[id] == trail.activity, observed: trail.observed)
        }
        var gaps: [Event] = []
        var coveredThrough: Int64?
        for trail in trails {
            if let coveredThrough, coveredThrough < trail.start {
                gaps.append(Event(id: "gap-\(trail.id)", kind: .gap, start: coveredThrough, end: trail.start, entry: nil))
            }
            coveredThrough = max(coveredThrough ?? trail.end, trail.end)
        }
        let possible = candidates.filter { candidate in
            !visits.contains { $0.start <= candidate.end && candidate.start <= $0.end }
                && !movement.contains {
                    $0.kind == .possibleStop && $0.start <= candidate.end && candidate.start <= $0.end
                }
        }.map { candidate in
            guard let correction = corrections[candidate.id], correction.isStop else { return candidate }
            var event = candidate
            event.activity = correction
            event.corrected = true
            return event
        }
        self.trails = trails
        self.stops = stops
        pointCount = rawTrails.reduce(0) { $0 + $1.samples.count }
        let events = (visits + movement + gaps + possible).sorted { a, b in
            if a.start != b.start { return a.start < b.start }
            if a.kind == .gap { return false }
            if b.kind == .gap { return true }
            return a.id < b.id
        }
        self.events = events
        start = events.first?.start ?? dayStart
        end = events.map(\.end).max() ?? start
        viewport = FootprintPostcardViewport(coordinates: trails.flatMap(\.coordinates) + stops.compactMap(\.coordinate))
    }

    var duration: Double { Double(end - start) / 1_000 }

    func event(at instant: Int64) -> Event? {
        let covering = events.filter { $0.start <= instant && instant <= $0.end }
        for kind: Kind in [.visit, .possibleStop] {
            if let event = covering.last(where: { $0.kind == kind }) { return event }
        }
        return covering.last(where: { $0.kind == .walk || $0.kind == .movement })
            ?? covering.last(where: { $0.kind == .sample })
            ?? covering.last(where: { $0.kind == .gap })
    }

    func position(at instant: Int64) -> CLLocationCoordinate2D? {
        trails.reversed().lazy.compactMap { $0.position(at: instant) }.first
    }
}
