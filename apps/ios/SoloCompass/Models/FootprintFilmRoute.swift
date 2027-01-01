import Foundation

struct FootprintFilmPoint: Equatable, Sendable {
    var x: Double
    var y: Double
}

struct FootprintFilmRouteExclusion: Equatable, Sendable {
    var x: Double
    var y: Double
    var radius: Double
}

/// The exact edge-first privacy clip shared by product routes and the synthetic
/// G01–G13 cases. Edges are never simplified, joined across breaks or allowed
/// to graze an exclusion circle.
enum FootprintFilmRouteClipper {
    static func clip(points: [FootprintFilmPoint], breaks: Set<Int> = [], omitted: Set<Int> = [],
                     exclusions: [FootprintFilmRouteExclusion], route: Bool,
                     privacyReady: Bool) -> [[Int]] {
        guard route, privacyReady, points.count > 1 else { return [] }
        var runs: [[Int]] = []
        for j in 1..<points.count {
            if breaks.contains(j) || omitted.contains(j - 1) || omitted.contains(j) { continue }
            let a = points[j - 1]
            let b = points[j]
            if !isFinite(a) || !isFinite(b) || a == b { continue }
            if exclusions.contains(where: { blocked(a, b, $0) }) { continue }
            if var last = runs.last, last.last == j - 1 {
                last.append(j)
                runs[runs.count - 1] = last
            } else {
                runs.append([j - 1, j])
            }
        }
        return runs
    }

    private static func isFinite(_ point: FootprintFilmPoint) -> Bool {
        point.x.isFinite && point.y.isFinite
    }

    private static func blocked(_ a: FootprintFilmPoint, _ b: FootprintFilmPoint,
                                _ zone: FootprintFilmRouteExclusion) -> Bool {
        guard zone.x.isFinite, zone.y.isFinite, zone.radius.isFinite, zone.radius >= 0 else { return true }
        let dx = b.x - a.x
        let dy = b.y - a.y
        let length = dx * dx + dy * dy
        let t = length > 0 ? min(1, max(0, ((zone.x - a.x) * dx + (zone.y - a.y) * dy) / length)) : 0
        return hypot(zone.x - (a.x + t * dx), zone.y - (a.y + t * dy)) <= zone.radius
    }
}

struct FootprintFilmLocalProjection: Equatable, Sendable {
    let originLatitude: Double
    let originLongitude: Double
    let cosLatitude: Double
    private static let earthRadius = 6_371_008.8

    static func make(origin: FootprintFilmCoordinate) -> FootprintFilmLocalProjection? {
        guard origin.isValid, abs(origin.latitude) <= 85 else { return nil }
        return FootprintFilmLocalProjection(originLatitude: origin.latitude,
                                            originLongitude: origin.longitude,
                                            cosLatitude: cos(origin.latitude * .pi / 180))
    }

    func point(_ coordinate: FootprintFilmCoordinate) -> FootprintFilmPoint? {
        guard coordinate.isValid else { return nil }
        let deltaLongitude = Self.wrappedLongitude(coordinate.longitude - originLongitude)
        let radians = Double.pi / 180
        let x = Self.earthRadius * deltaLongitude * radians * cosLatitude
        let y = Self.earthRadius * (coordinate.latitude - originLatitude) * radians
        guard x.isFinite, y.isFinite else { return nil }
        return FootprintFilmPoint(x: x, y: y)
    }

    static func wrappedLongitude(_ delta: Double) -> Double {
        var value = delta.truncatingRemainder(dividingBy: 360)
        if value > 180 { value -= 360 }
        if value < -180 { value += 360 }
        return value
    }
}

struct FootprintFilmRouteSample: Equatable, Sendable {
    let x: Double
    let y: Double
    let at: Int64
}

struct FootprintFilmRouteSegment: Equatable, Sendable {
    let samples: [FootprintFilmRouteSample]
}

struct FootprintFilmRouteSource: Equatable, Sendable {
    let projection: FootprintFilmLocalProjection?
    let segments: [FootprintFilmRouteSegment]
    let baseExclusions: [FootprintFilmRouteExclusion]
    let privacyReady: Bool

    static let unavailable = FootprintFilmRouteSource(projection: nil, segments: [], baseExclusions: [], privacyReady: false)

    func geometry(hiddenVisits: [FootprintFilmCoordinate], hiddenIntervals: [DateInterval],
                  exclusionRadius: Double = 180) -> FootprintFilmRouteGeometry? {
        guard privacyReady else { return nil }
        var exclusions = baseExclusions
        if !hiddenVisits.isEmpty {
            guard let projection else { return nil }
            for visit in hiddenVisits {
                guard let point = projection.point(visit) else { return nil }
                exclusions.append(FootprintFilmRouteExclusion(x: point.x, y: point.y, radius: exclusionRadius))
            }
        }
        let hiddenMilliseconds: [(start: Int64, end: Int64)] = hiddenIntervals.compactMap { interval in
            guard interval.duration > 0 else { return nil }
            let start = Int64((interval.start.timeIntervalSince1970 * 1000).rounded())
            let end = Int64((interval.end.timeIntervalSince1970 * 1000).rounded())
            return end > start ? (start, end) : nil
        }
        var output: [FootprintFilmRouteGeometry.Run] = []
        for segment in segments {
            let samples = segment.samples
            guard samples.count > 1 else { continue }
            let points = samples.map { FootprintFilmPoint(x: $0.x, y: $0.y) }
            var omitted = Set<Int>()
            var breaks = Set<Int>()
            for (index, sample) in samples.enumerated() {
                if hiddenMilliseconds.contains(where: { sample.at >= $0.start && sample.at <= $0.end }) {
                    omitted.insert(index)
                }
                if index > 0 {
                    let previous = samples[index - 1].at
                    if hiddenMilliseconds.contains(where: { $0.start <= sample.at && $0.end >= previous }) {
                        breaks.insert(index)
                    }
                }
            }
            let runs = FootprintFilmRouteClipper.clip(points: points, breaks: breaks, omitted: omitted,
                                                      exclusions: exclusions, route: true, privacyReady: true)
            for run in runs where run.count > 1 {
                let runPoints = run.map { points[$0] }
                let startAt = run.first.flatMap { samples.indices.contains($0) ? samples[$0].at : nil }
                let endAt = run.last.flatMap { samples.indices.contains($0) ? samples[$0].at : nil }
                output.append(.init(points: runPoints, startAt: startAt, endAt: endAt))
            }
        }
        guard !output.isEmpty else { return nil }
        output.sort { ($0.startAt ?? 0, $0.endAt ?? 0, $0.points.count) < ($1.startAt ?? 0, $1.endAt ?? 0, $1.points.count) }
        return FootprintFilmRouteGeometry(runs: output)
    }
}

struct FootprintFilmBounds: Equatable, Sendable {
    var minX: Double
    var maxX: Double
    var minY: Double
    var maxY: Double

    var width: Double { maxX - minX }
    var height: Double { maxY - minY }
    var center: FootprintFilmPoint { FootprintFilmPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2) }
}

struct FootprintFilmRouteGeometry: Equatable, Sendable {
    struct Run: Equatable, Sendable {
        let points: [FootprintFilmPoint]
        let startAt: Int64?
        let endAt: Int64?
    }

    let runs: [Run]
    let bounds: FootprintFilmBounds
    let totalLength: Double

    init(runs: [Run]) {
        self.runs = runs
        var minX = Double.infinity, maxX = -Double.infinity
        var minY = Double.infinity, maxY = -Double.infinity
        var length = 0.0
        for run in runs {
            for point in run.points {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            for (a, b) in zip(run.points, run.points.dropFirst()) {
                length += hypot(b.x - a.x, b.y - a.y)
            }
        }
        if !minX.isFinite || !minY.isFinite {
            minX = 0; maxX = 0; minY = 0; maxY = 0
        }
        bounds = FootprintFilmBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
        totalLength = length
    }

    var isValid: Bool { !runs.isEmpty }
}
