import CoreLocation
import Foundation
import MapKit
import Observation
import SwiftUI

/// Geometry for the 3D street walk. Every recorded segment stays its own leg:
/// activity changes may split a leg, but a recording gap is never bridged.
struct FootprintStreetWalkRoute: Sendable {
    struct Leg: Identifiable, Sendable {
        let id: UUID
        let coordinates: [CLLocationCoordinate2D]
        let cumulative: [Double]
        let activity: FootprintActivity?
        let gapBefore: Bool

        var distance: Double { cumulative.last ?? 0 }

        func coordinate(at local: Double) -> CLLocationCoordinate2D {
            let target = min(max(local, 0), distance)
            guard target > 0 else { return coordinates[0] }
            guard target < distance else { return coordinates[coordinates.count - 1] }
            var low = 0
            var high = cumulative.count - 1
            while low + 1 < high {
                let middle = (low + high) / 2
                if cumulative[middle] < target { low = middle } else { high = middle }
            }
            let span = cumulative[high] - cumulative[low]
            let fraction = span > 0 ? (target - cumulative[low]) / span : 0
            return FootprintStreetWalkRoute.interpolate(coordinates[low], coordinates[high], fraction: fraction)
        }

        func heading(at local: Double) -> Double {
            let target = min(max(local, 0), distance)
            let here = coordinate(at: target)
            let ahead = coordinate(at: min(distance, target + 16))
            if FootprintStreetWalkRoute.meters(here, ahead) >= 1 {
                return FootprintStreetWalkRoute.bearing(from: here, to: ahead)
            }
            let behind = coordinate(at: max(0, target - 16))
            if FootprintStreetWalkRoute.meters(behind, here) >= 1 {
                return FootprintStreetWalkRoute.bearing(from: behind, to: here)
            }
            return 0
        }
    }

    struct Sample: Sendable {
        let coordinate: CLLocationCoordinate2D
        let heading: Double
        let legIndex: Int
        let distanceAlongLeg: Double
        let gapBefore: Bool
        let activity: FootprintActivity?
    }

    static let gapThreshold: Double = 30
    static let earthRadius: Double = 6_371_008.8

    let legs: [Leg]
    let totalDistance: Double
    let stopCoordinates: [CLLocationCoordinate2D]

    init?(replay: FootprintReplay) {
        var built: [Leg] = []
        var previousEnd: CLLocationCoordinate2D?
        var gaps: [CLLocationCoordinate2D] = []
        for trail in replay.trails {
            let coordinates = trail.coordinates.filter { $0.latitude.isFinite && $0.longitude.isFinite }
            guard coordinates.count >= 2 else { continue }
            var cumulative: [Double] = [0]
            for index in 1..<coordinates.count {
                let step = Self.meters(coordinates[index - 1], coordinates[index])
                cumulative.append((cumulative.last ?? 0) + step)
            }
            guard let length = cumulative.last, length > 1 else { continue }
            let gapBefore = previousEnd.map { Self.meters($0, coordinates[0]) > Self.gapThreshold } ?? false
            built.append(Leg(id: trail.id, coordinates: coordinates, cumulative: cumulative,
                             activity: trail.activity, gapBefore: gapBefore))
            previousEnd = coordinates.last
            if gapBefore, let first = coordinates.first { gaps.append(first) }
        }
        guard !built.isEmpty else { return nil }
        let total = built.reduce(0) { $0 + $1.distance }
        guard total > 1 else { return nil }
        legs = built
        totalDistance = total
        stopCoordinates = gaps
    }

    init?(day: FootprintMapDay, date: Date, calendar: Calendar = .current) {
        self.init(replay: FootprintReplay(day: day, date: date, calendar: calendar))
    }

    func sample(at distance: Double) -> Sample? {
        guard !legs.isEmpty else { return nil }
        var offset = min(max(distance, 0), totalDistance)
        for (index, leg) in legs.enumerated() {
            if offset <= leg.distance || index == legs.count - 1 {
                let local = min(max(offset, 0), leg.distance)
                return Sample(coordinate: leg.coordinate(at: local), heading: leg.heading(at: local),
                              legIndex: index, distanceAlongLeg: local, gapBefore: leg.gapBefore,
                              activity: leg.activity)
            }
            offset -= leg.distance
        }
        return nil
    }

    func lookAheadCoordinate(from distance: Double, lead: Double) -> CLLocationCoordinate2D? {
        guard let sample = sample(at: distance) else { return nil }
        let leg = legs[sample.legIndex]
        return leg.coordinate(at: min(leg.distance, sample.distanceAlongLeg + max(0, lead)))
    }

    /// Degrees clockwise from north. Returns 0..<360.
    static func bearing(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let phi1 = from.latitude * .pi / 180
        let phi2 = to.latitude * .pi / 180
        let deltaLon = (to.longitude - from.longitude) * .pi / 180
        let y = sin(deltaLon) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(deltaLon)
        guard x != 0 || y != 0 else { return 0 }
        let degrees = atan2(y, x) * 180 / .pi
        return (degrees + 360).truncatingRemainder(dividingBy: 360)
    }

    static func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let phi1 = a.latitude * .pi / 180
        let phi2 = b.latitude * .pi / 180
        let deltaPhi = (b.latitude - a.latitude) * .pi / 180
        let deltaLambda = (b.longitude - a.longitude) * .pi / 180
        let h = sin(deltaPhi / 2) * sin(deltaPhi / 2)
            + cos(phi1) * cos(phi2) * sin(deltaLambda / 2) * sin(deltaLambda / 2)
        return 2 * earthRadius * asin(min(1, sqrt(max(0, h))))
    }

    static func interpolate(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D,
                            fraction: Double) -> CLLocationCoordinate2D {
        let t = min(max(fraction, 0), 1)
        let delta = wrappedLongitude(b.longitude - a.longitude)
        let longitude = wrappedLongitude(a.longitude + delta * t)
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                      longitude: longitude)
    }

    static func wrappedLongitude(_ degrees: Double) -> Double {
        let value = (degrees + 540).truncatingRemainder(dividingBy: 360) - 180
        return value == -180 && degrees > 0 ? 180 : value
    }

    /// Interpolates headings across the shortest arc so a 350° → 10° turn
    /// passes through 0° rather than sweeping the long way around.
    static func interpolatedHeading(from: Double, to: Double, fraction: Double) -> Double {
        var delta = (to - from).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return (from + delta * min(max(fraction, 0), 1) + 360).truncatingRemainder(dividingBy: 360)
    }
}

struct FootprintStreetWalkDraft: Identifiable {
    let id = UUID()
    let date: Date
    let day: FootprintMapDay
    let route: FootprintStreetWalkRoute

    init?(date: Date, day: FootprintMapDay) {
        guard let route = FootprintStreetWalkRoute(day: day, date: date) else { return nil }
        self.date = date
        self.day = day
        self.route = route
    }

    #if DEBUG
    static func qaFixture() -> FootprintStreetWalkDraft? {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let entries = FootprintRoutePreviewFixture.filmEntries(today: today)
        let map = FootprintMapDay(entries: entries.filter { calendar.isDate($0.date, inSameDayAs: today) })
        return FootprintStreetWalkDraft(date: today, day: map)
    }
    #endif
}

/// Drives a compressed cinematic playback of the route (default 6–36 s) while
/// keeping the geometric distance factual. Camera look-ahead follows the route
/// within the current leg, and crossing a gap jumps honestly to the next leg.
@MainActor
@Observable
final class FootprintStreetWalkModel {
    let route: FootprintStreetWalkRoute
    let baseDuration: Double
    let baseSpeed: Double
    private(set) var distance: Double = 0
    private(set) var playing = false
    private(set) var heading: Double = 0
    var camera: MapCameraPosition
    var speedMultiplier: Double = 1

    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var lastTick: Date?
    @ObservationIgnored private var lastLegIndex: Int?

    static let followDistance: CLLocationDistance = 165
    static let followPitch: CGFloat = 62
    static let lookAhead: Double = 26

    init(route: FootprintStreetWalkRoute) {
        self.route = route
        let duration = min(36, max(6, route.totalDistance / 12))
        baseDuration = duration
        baseSpeed = route.totalDistance / duration
        let start = route.sample(at: 0)
        let initialHeading = start?.heading ?? 0
        heading = initialHeading
        lastLegIndex = start?.legIndex
        camera = .camera(Self.camera(for: route, distance: 0, heading: initialHeading))
    }

    var fraction: Double {
        route.totalDistance > 0 ? min(1, max(0, distance / route.totalDistance)) : 0
    }

    var isAtEnd: Bool {
        route.totalDistance > 0 && distance >= route.totalDistance - 0.5
    }

    var currentSample: FootprintStreetWalkRoute.Sample? {
        route.sample(at: distance)
    }

    /// True briefly after jumping over a recording gap (within ~35 m).
    var showsGapNotice: Bool {
        guard let sample = currentSample else { return false }
        return sample.gapBefore && sample.distanceAlongLeg < 35
    }

    func togglePlay() {
        if playing { pause() } else { start() }
    }

    func start() {
        guard !playing else { return }
        if isAtEnd { seek(to: 0) }
        playing = true
        lastTick = Date()
        setDistance(distance, smooth: false, dt: 0)
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard let self, self.playing else { break }
                self.tick()
            }
        }
    }

    func pause() {
        playing = false
        ticker?.cancel()
        ticker = nil
        lastTick = nil
    }

    func shutdown() {
        pause()
    }

    func toggleSpeed() {
        speedMultiplier = speedMultiplier >= 2 ? 1 : 2
    }

    func seek(to value: Double) {
        pause()
        setDistance(value, smooth: false, dt: 0)
    }

    private func tick() {
        guard playing else { return }
        let now = Date()
        let dt = min(0.12, max(0, now.timeIntervalSince(lastTick ?? now)))
        lastTick = now
        advance(by: dt)
    }

    /// Deterministic progress step, also used by tests.
    func advance(by dt: Double) {
        guard dt > 0 else { return }
        let next = min(route.totalDistance, distance + baseSpeed * speedMultiplier * dt)
        setDistance(next, smooth: true, dt: dt)
        if isAtEnd { pause() }
    }

    private func setDistance(_ value: Double, smooth: Bool, dt: Double) {
        let oldLeg = route.sample(at: distance)?.legIndex
        distance = min(max(value, 0), route.totalDistance)
        guard let sample = route.sample(at: distance) else { return }
        if smooth, oldLeg == sample.legIndex, dt > 0 {
            let factor = 1 - exp(-dt * 4.0)
            heading = FootprintStreetWalkRoute.interpolatedHeading(from: heading, to: sample.heading,
                                                                   fraction: factor)
        } else {
            heading = sample.heading
        }
        lastLegIndex = sample.legIndex
        camera = .camera(Self.camera(for: route, distance: distance, heading: heading))
    }

    static func camera(for route: FootprintStreetWalkRoute, distance: Double, heading: Double) -> MapCamera {
        let center = route.lookAheadCoordinate(from: distance, lead: lookAhead)
            ?? route.sample(at: distance)?.coordinate
            ?? route.legs[0].coordinates[0]
        return MapCamera(centerCoordinate: center, distance: followDistance,
                         heading: heading, pitch: followPitch)
    }
}
