import CoreLocation
import Foundation
import MapKit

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

        var date: Date { Date(timeIntervalSince1970: Double(start) / 1_000) }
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

        var start: Int64 { samples[0].at }
        var end: Int64 { samples[samples.count - 1].at }
        var coordinates: [CLLocationCoordinate2D] { samples.map(\.coordinate) }

        init?(entries: [FootprintEntry]) {
            guard let id = entries.first?.id else { return nil }
            let samples = entries.sorted { $0.at < $1.at }.compactMap { sample in
                sample.coordinate.map { Sample(at: sample.at, coordinate: $0, accuracy: sample.accuracy) }
            }
            guard !samples.isEmpty else { return nil }
            self.id = id
            self.samples = samples
            kind = samples.count == 1 ? .sample : Self.hasWalkingPace(samples) ? .walk : .movement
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
                                            start: anchor.at, end: finish, entry: nil))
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

    init(day: FootprintMapDay, date: Date, calendar: Calendar = .current) {
        let bounds = calendar.dateInterval(of: .day, for: date)
        let dayStart = bounds.map { FootprintEntry.timestamp($0.start) } ?? 0
        let dayEnd = bounds.map { FootprintEntry.timestamp($0.end) } ?? .max
        let trails = day.recordedSegments.compactMap(Trail.init(entries:)).sorted { $0.start < $1.start }
        let stops = day.stops.filter { $0.coordinate != nil }
        let visits = stops.map { stop in
            Event(id: stop.id.uuidString, kind: .visit, start: max(dayStart, min(dayEnd, stop.at)),
                  end: max(dayStart, min(dayEnd, stop.end ?? stop.at)), entry: stop)
        }
        let movement = trails.map { trail in
            Event(id: trail.id.uuidString, kind: trail.kind, start: trail.start, end: trail.end, entry: nil)
        }
        var gaps: [Event] = []
        var coveredThrough: Int64?
        for trail in trails {
            if let coveredThrough, coveredThrough < trail.start {
                gaps.append(Event(id: "gap-\(trail.id)", kind: .gap, start: coveredThrough, end: trail.start, entry: nil))
            }
            coveredThrough = max(coveredThrough ?? trail.end, trail.end)
        }
        let possible = trails.flatMap { $0.possibleStops() }.filter { candidate in
            !visits.contains { $0.start <= candidate.end && candidate.start <= $0.end }
        }
        self.trails = trails
        self.stops = stops
        pointCount = trails.reduce(0) { $0 + $1.samples.count }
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
        for kind: Kind in [.visit, .possibleStop, .walk, .movement, .sample, .gap] {
            if let event = covering.last(where: { $0.kind == kind }) { return event }
        }
        return nil
    }

    func position(at instant: Int64) -> CLLocationCoordinate2D? {
        trails.reversed().lazy.compactMap { $0.position(at: instant) }.first
    }
}
