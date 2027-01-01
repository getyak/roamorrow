import CoreLocation
import Foundation

/// Nearby categories come from the local catalog. Require a single, precise
/// match with a clear lead over every other venue, including unrelated types.
struct FootprintLocalVenue: Sendable {
    let latitude: Double
    let longitude: Double
    let icon: FootprintStopIcon?

    static func catalog(_ experiences: [Experience]) -> [Self] {
        experiences.compactMap { item in
            guard item.status != .retired, let c = item.coordinate, CLLocationCoordinate2DIsValid(c) else { return nil }
            let name = item.shortName.lowercased()
            let park = item.category == .nature && (name.contains("公园") || name.contains("公園") ||
                name.split(whereSeparator: { !$0.isLetter }).contains("park"))
            return Self(latitude: c.latitude, longitude: c.longitude,
                        icon: item.category == .coffee ? .coffee : park ? .outdoors : nil)
        }
    }

    static func match(_ point: FootprintEntry, in catalog: [Self]) -> FootprintStopIcon? {
        guard let c = point.coordinate, let accuracy = point.accuracy, (1...20).contains(accuracy) else { return nil }
        let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
        var nearest = Double.infinity
        var runnerUp = Double.infinity
        var result: FootprintStopIcon?
        for place in catalog where abs(place.latitude - c.latitude) < 0.001 {
            let d = here.distance(from: CLLocation(latitude: place.latitude, longitude: place.longitude))
            if d < nearest {
                runnerUp = nearest
                nearest = d
                result = place.icon
            } else if d < runnerUp {
                runnerUp = d
            }
        }
        return nearest + accuracy <= 36 && runnerUp - nearest > 2 * accuracy ? result : nil
    }
}

/// A local projection. Never creates visits, replaces samples, or turns a missing route into travelled distance.
struct FootprintDayStory: Sendable {
    enum Kind: Equatable, Sendable {
        case travel(FootprintActivity), visit, nearby, gap, sample
    }

    struct Moment: Identifiable, Sendable {
        var id: String { (kind == .gap ? "gap-" : "") + anchor.uuidString }
        let anchor: UUID
        var kind: Kind
        var start: Date
        var end: Date?
        var location: CLLocationCoordinate2D
        var distance: Double = 0
        var count: Int = 1
        var visit: FootprintEntry?
        var uncertain = false
        var corrected = false
        var observed = false
    }

    /// Display evidence only. These endpoints never enter a route or a replay trail.
    struct Gap: Identifiable, Sendable {
        enum Style: Sendable { case dots, ends }
        let id: UUID
        let moment: Moment
        var from: CLLocationCoordinate2D { moment.location }
        let to: CLLocationCoordinate2D
        let style: Style

        init?(_ a: FootprintEntry, _ b: FootprintEntry, visits: [Moment]) {
            guard let from = a.coordinate, let to = b.coordinate, let distance = a.distance(to: b),
                  b.at > a.at else { return nil }
            let elapsed = b.date.timeIntervalSince(a.date)
            let precise = (1...45).contains(a.accuracy ?? 0) && (1...45).contains(b.accuracy ?? 0)
            let separated = distance > max(40, 2 * ((a.accuracy ?? 55) + (b.accuracy ?? 55)))
            // A new recording can start before the normal three-minute gap threshold.
            // Do not flag overlapping recordings, a stationary restart or a GPS jump.
            let restart = elapsed <= 180 && a.segment != nil && b.segment != nil && a.segment != b.segment
                && precise && separated && distance / elapsed <= 55
            guard restart || b.hasObservationGap(from: a, distance: distance) else { return nil }
            id = b.id
            moment = Moment(anchor: a.id, kind: .gap, start: a.date, end: b.date, location: from, distance: distance)
            self.to = to
            guard precise, distance <= 600 else { style = .ends; return }

            // A completed stay at the first fix can explain part of a long interval.
            // Use it only for the map hint. Keep both original timestamps intact.
            let localWindow: TimeInterval = 20 * 60
            let nearby = elapsed <= localWindow || visits.contains { stop in
                guard !stop.uncertain, stop.start <= a.date, let finish = stop.end,
                      finish > a.date, finish < b.date, b.date.timeIntervalSince(finish) <= localWindow,
                      let entry = stop.visit, (1...45).contains(entry.accuracy ?? 0),
                      let offset = entry.distance(to: a) else { return false }
                return offset <= 45
            }
            style = nearby ? .dots : .ends
        }
    }

    var moments: [Moment] = []
    struct Section: Sendable {
        let offset: Int
        let activity: FootprintActivity
    }

    var modes: [FootprintActivity] = []
    var sections: [Int: [Section]] = [:]
    var gaps: [Gap] = []
    var markers: [Moment] = []
    var isolated: [CLLocationCoordinate2D] = []
    var stopCount = 0
    var highlight: Moment?

    init() {}

    static func map(_ entries: [FootprintEntry], allowed: Set<UUID>? = nil) -> FootprintMapDay {
        FootprintMapDay(entries: entries, allowedEntryIDs: allowed)
    }

    init(day: FootprintMapDay, interval: DateInterval, corrections: [String: FootprintActivity],
         allowGaps: Bool, venues: [FootprintLocalVenue] = [], memory: FootprintStopMemory? = nil,
         privacy: FootprintPostcardPrivacy? = nil) {
        let groups = day.recordedSegments
        var events: [Moment] = []
        var singles: [FootprintEntry] = []
        var longest: Moment?
        var ends: [FootprintEntry] = []
        for group in groups {
            guard let first = group.first, let last = group.last, let coordinate = first.coordinate else { continue }
            if group.count == 1 {
                singles.append(first)
                continue
            }
            var colors: [Section] = []
            var offset = 0
            for leg in Self.legs(group, corrections: corrections) {
                guard let start = leg.first, let end = leg.last else { continue }
                let estimate = Self.mode(leg, corrections: corrections)
                colors.append(Section(offset: offset, activity: estimate.activity))
                offset += leg.count - 1
                let event = Moment(anchor: start.id, kind: .travel(estimate.activity), start: start.date, end: end.date,
                                   location: start.coordinate ?? coordinate, distance: estimate.distance, count: leg.count,
                                   corrected: estimate.corrected, observed: estimate.observed)
                if event.distance > (longest?.distance ?? 0) { longest = event }
                events.append(event)
            }
            if colors.count > 1 { sections[modes.count] = colors }
            modes.append(colors.first?.activity ?? .movement)
            ends.append(last)
        }
        highlight = longest
        let points = day.entries.filter { $0.kind == .point && $0.coordinate != nil }
        var stops: [Moment] = []
        for stop in day.stops {
            guard let coordinate = stop.coordinate else { continue }
            let start = max(stop.date, interval.start)
            let end = stop.end.map { min(Date(timeIntervalSince1970: Double($0) / 1000), interval.end) }
            let upper = end ?? interval.end
            guard upper > start else { continue }
            let conflict = Self.contradicts(stop, in: points, from: start, until: upper)
            let corrected = corrections[stop.id.uuidString]
            var display = stop
            if !conflict, display.label == nil, display.stopIcon == nil, display.suggestedStopIcon == nil,
               stop.displayedMinutes != nil, memory?.protects(stop) == false, memory?.skipped.contains(stop.id) == false,
               privacy?.shareableEntries([stop]).isEmpty == false {
                display.suggestedStopIcon = FootprintLocalVenue.match(stop, in: venues)
            }
            if !conflict, allowGaps,
               let night = FootprintNightStay.window(for: stop, within: interval) {
                display.nightStay = FootprintNightStay.evaluate(stop, during: night, memory: memory, privacy: privacy,
                                                               entries: day.entries, corrections: corrections)
                // A nearby business alone is weak evidence for a long night stop.
                if display.nightStay != nil && stop.suggestedStopIcon == nil { display.suggestedStopIcon = nil }
            }
            if corrected == .cafe { display.stopIcon = .coffee }
            if corrected == .stop { display.stopIcon = .pin }
            stops.append(Moment(anchor: stop.id, kind: .visit, start: start, end: end, location: coordinate,
                                visit: display, uncertain: conflict, corrected: corrected != nil))
        }

        if allowGaps {
            // Sweep by start time but advance the frontier only when coverage
            // grows. A second device's shorter trail may sit inside the first.
            let ordered = groups.sorted { ($0.first?.at ?? 0) < ($1.first?.at ?? 0) }
            var previous: FootprintEntry?
            for group in ordered {
                guard let first = group.first, let last = group.last else { continue }
                if let a = previous, let gap = Gap(a, first, visits: stops) {
                    gaps.append(gap)
                    events.append(gap.moment)
                }
                if last.at > (previous?.at ?? .min) { previous = last }
            }
        }

        // Compare with the cluster's first fix, not its last: a slow walk must not
        // become a stationary chain. Keep a bound on comparisons for large imports.
        var clusters: [[FootprintEntry]] = []
        for fix in singles {
            if let anchor = clusters.last?.first, let distance = anchor.distance(to: fix),
               (anchor.accuracy ?? 100) <= 45, (fix.accuracy ?? 100) <= 45, distance <= 30,
               !Self.hasMovement(between: anchor, and: fix, ends: ends) {
                clusters[clusters.count - 1].append(fix)
            } else {
                clusters.append([fix])
            }
        }
        for cluster in clusters {
            guard let first = cluster.first, let last = cluster.last, let position = first.coordinate else { continue }
            if let i = stops.lastIndex(where: { stop in
                guard stop.start <= first.date, (stop.end ?? interval.end) >= last.date, let visit = stop.visit,
                      let d = visit.distance(to: first) else { return false }
                return d <= min(80, max(35, visit.accuracy ?? 0))
            }) {
                stops[i].count += cluster.count
                if cluster.count > 1 { stops[i].location = position }
            } else if cluster.count >= 2 {
                stops.append(Moment(anchor: first.id, kind: .nearby, start: first.date, end: last.date,
                                    location: position, count: cluster.count))
            } else {
                isolated.append(position)
                events.append(Moment(anchor: first.id, kind: .sample, start: first.date, location: position))
            }
        }
        stopCount = stops.filter { $0.kind == .visit }.count
        markers = stops.sorted { $0.start < $1.start }
        moments = (events + stops).sorted { $0.start < $1.start }
    }

    private static func hasMovement(between left: FootprintEntry, and right: FootprintEntry,
                                    ends: [FootprintEntry]) -> Bool {
        let i = lowerBound(ends, date: left.date)
        return i < ends.count && ends[i].at < right.at
    }

    private static func lowerBound(_ points: [FootprintEntry], date: Date) -> Int {
        var low = 0
        var high = points.count
        while low < high {
            let mid = (low + high) / 2
            if points[mid].date < date { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private static func contradicts(_ stop: FootprintEntry, in points: [FootprintEntry],
                                    from start: Date, until end: Date) -> Bool {
        var outside: Date?
        for point in points.dropFirst(lowerBound(points, date: start)) {
            if point.date >= end { break }
            guard let accuracy = point.accuracy, accuracy <= 35, let distance = point.distance(to: stop) else { continue }
            if distance <= max(90, (stop.accuracy ?? 65) + accuracy + 15) {
                outside = nil
            } else if let outside {
                if point.date.timeIntervalSince(outside) >= 20 { return true }
            } else {
                outside = point.date
            }
        }
        return false
    }

    /// Respect the exact start and end of a replay edit. Short, unconfirmed
    /// changes stay in the surrounding leg to avoid splitting a walk at every light.
    static func legs(_ points: [FootprintEntry], corrections: [String: FootprintActivity]) -> [[FootprintEntry]] {
        guard points.count >= 3 else { return [points] }
        let trails = FootprintReplay.Trail.activityTrails(points, corrections: corrections)
        guard trails.count > 1 else { return [points] }
        var boundaries = Set<Int>()
        var lastMode: FootprintActivity?
        var index = 0
        for trail in trails {
            let end = index + trail.samples.count - 1
            defer { index = end }
            if corrections[trail.id.uuidString]?.isStop == false {
                boundaries.insert(index)
                boundaries.insert(end)
                lastMode = nil
                continue
            }
            guard let activity = trail.activity, !activity.isStop, activity != .movement,
                  trail.observed || (trail.samples.count >= 4 && trail.end - trail.start >= 30_000) else { continue }
            if let lastMode, activity != lastMode { boundaries.insert(index) }
            lastMode = activity
        }
        guard !boundaries.isEmpty else { return [points] }
        boundaries.insert(0)
        boundaries.insert(points.count - 1)
        let ordered = boundaries.sorted()
        return zip(ordered, ordered.dropFirst()).map { Array(points[$0...$1]) }
    }

    func strokes(_ trail: FootprintMapDay.Drawing.Trail) -> [(FootprintActivity, [CLLocationCoordinate2D])] {
        let points = trail.coordinates
        let mode = modes.indices.contains(trail.id) ? modes[trail.id] : .movement
        guard let changes = sections[trail.id], points.count > 1 else { return [(mode, points)] }
        let lower = trail.sourceRange?.lowerBound ?? 0
        let upper = trail.sourceRange?.upperBound ?? (points.count - 1)
        var pieces: [(FootprintActivity, [CLLocationCoordinate2D])] = []
        var start = 0
        var current = 0
        for i in 0..<(points.count - 1) {
            let source = trail.sourceIndices?[i] ?? (lower + i * (upper - lower) / (points.count - 1))
            var next = current
            while next + 1 < changes.count && changes[next + 1].offset <= source { next += 1 }
            if next != current {
                if i > start { pieces.append((changes[current].activity, Array(points[start...i]))) }
                start = i
                current = next
            }
        }
        pieces.append((changes[current].activity, Array(points[start...])))
        return pieces
    }

    struct Mode {
        var activity: FootprintActivity = .movement
        var distance = 0.0
        var observed = false
        var corrected = false
    }

    /// Conservative fallback for existing GPS-only days. Give long intervals a
    /// bounded vote. A car, a train and a bus cannot be distinguished by speed.
    static func mode(_ points: [FootprintEntry], corrections: [String: FootprintActivity]) -> Mode {
        var result = Mode()
        var votes: [FootprintActivity: Double] = [:]
        var evidence: [FootprintActivity: Double] = [:]
        var usable = 0.0
        var intervals = 0
        for (a, b) in zip(points, points.dropFirst()) {
            guard let distance = a.distance(to: b) else { continue }
            let elapsed = b.date.timeIntervalSince(a.date)
            guard elapsed > 0 else { continue }
            result.distance += distance
            guard (2...180).contains(elapsed), (1...35).contains(a.accuracy ?? 0),
                  (1...35).contains(b.accuracy ?? 0) else { continue }
            let weight = min(30, elapsed)
            usable += weight
            intervals += 1
            if let activity = a.journeyActivity, activity == b.journeyActivity, !activity.isStop {
                evidence[activity, default: 0] += weight
            }
            let speed = distance / elapsed
            if (0.55...2.2).contains(speed) {
                votes[.walking, default: 0] += weight
                if speed <= 0.95 { votes[.stroll, default: 0] += weight }
            } else if (7...55).contains(speed), distance >= 60 {
                votes[.transit, default: 0] += weight
            }
        }
        if let first = points.first, let label = corrections[first.id.uuidString], !label.isStop {
            result.activity = label
            result.corrected = true
        } else if let best = evidence.max(by: { $0.value < $1.value }), best.value >= usable * 0.55 {
            result.activity = best.key
            result.observed = true
        } else if intervals >= 4, usable >= 45, result.distance >= 80 {
            if votes[.walking, default: 0] >= usable * 0.72 {
                result.activity = votes[.stroll, default: 0] >= usable * 0.65 ? .stroll : .walking
            } else if votes[.transit, default: 0] >= usable * 0.7, result.distance >= 300 {
                result.activity = .transit
            }
        }
        return result
    }
}
