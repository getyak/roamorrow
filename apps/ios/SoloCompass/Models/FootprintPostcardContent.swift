import CoreLocation
import MapKit

/// Places deliberately marked in the current device journal.
struct FootprintPostcardPrivacy: Equatable {
    struct Place: Equatable {
        let id: UUID
        let latitude: Double
        let longitude: Double

        init?(id: UUID, coordinate: CLLocationCoordinate2D) {
            guard coordinate.latitude.isFinite, coordinate.longitude.isFinite,
                  CLLocationCoordinate2DIsValid(coordinate) else { return nil }
            self.id = id
            latitude = coordinate.latitude
            longitude = coordinate.longitude
        }

        var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    let places: [Place]

    func protects(_ id: UUID) -> Bool { places.contains { $0.id == id } }

    fileprivate var exclusions: [FootprintPostcardExclusion] {
        places.map { FootprintPostcardExclusion($0.coordinate) }
    }

    /// An episode with an unknown or protected geometry is excluded from
    /// recommendation evidence. Check each complete edge as well as point visits.
    func allowsActivityEvidence(id: UUID?, coordinates: [CLLocationCoordinate2D]) -> Bool {
        guard !coordinates.isEmpty,
              coordinates.allSatisfy({ CLLocationCoordinate2DIsValid($0) }),
              id.map({ !protects($0) }) ?? true else { return false }
        let protectedAreas = exclusions
        guard !protectedAreas.isEmpty else { return true }
        let points = coordinates.map(MKMapPoint.init)
        if points.count == 1 {
            let point = points[0]
            return !protectedAreas.contains { $0.touches(point, point) }
        }
        return !zip(points, points.dropFirst()).contains { previous, next in
            protectedAreas.contains { $0.touches(previous, next) }
        }
    }

    func shareableEntries(_ entries: [FootprintEntry]) -> [FootprintEntry] {
        let protectedIDs = Set(places.map(\.id))
        let exclusions = self.exclusions + entries.compactMap { entry in
            protectedIDs.contains(entry.id) ? entry.coordinate.map(FootprintPostcardExclusion.init) : nil
        }
        return entries.filter { entry in
            guard !protectedIDs.contains(entry.id) else { return false }
            guard let coordinate = entry.coordinate else { return exclusions.isEmpty }
            let point = MKMapPoint(coordinate)
            return !exclusions.contains { $0.touches(point, point) }
        }
    }
}

/// Geometry comes from deliberately selected stops and the surviving parts of the selected route.
struct FootprintPostcardContent {
    let stops: [FootprintEntry]
    private let routeRuns: [[FootprintEntry]]

    var routes: [[CLLocationCoordinate2D]] { routeRuns.map { $0.compactMap(\.coordinate) } }

    var illustratedLegs: [FootprintReplay.Trail] {
        // Classify only after clipping, so hidden samples cannot affect a
        // shared leg's visual treatment or reveal a private activity correction.
        routeRuns.flatMap { FootprintReplay.Trail.activityTrails($0, corrections: [:]) }
    }

    init(day: FootprintMapDay, stopIDs: Set<UUID>, includesRoute: Bool, privacy: FootprintPostcardPrivacy?) {
        guard let privacy else {
            stops = []
            routeRuns = []
            return
        }
        stops = Array(privacy.shareableEntries(day.stops)
            .filter { stopIDs.contains($0.id) }.sorted { $0.at < $1.at }.prefix(3))
        guard includesRoute, let first = stops.first, let last = stops.last, first.at < last.at else {
            routeRuns = []
            return
        }

        let window = first.at...last.at
        let selectedIDs = Set(stops.map(\.id))
        let omittedStops = day.stops.filter { !selectedIDs.contains($0.id) }.compactMap(\.coordinate)
        let exclusions = privacy.exclusions + (day.postcardRedactions + omittedStops).map(FootprintPostcardExclusion.init)
        routeRuns = day.routeSamples.flatMap { route in
            var runs: [[FootprintEntry]] = []
            var run: [FootprintEntry] = []
            for (previous, next) in zip(route, route.dropFirst()) {
                if window.contains(previous.at), window.contains(next.at),
                   let start = previous.coordinate, let end = next.coordinate,
                   !exclusions.contains(where: { $0.touches(MKMapPoint(start), MKMapPoint(end)) }) {
                    if run.isEmpty { run.append(previous) }
                    run.append(next)
                } else if !run.isEmpty {
                    runs.append(run)
                    run = []
                }
            }
            if !run.isEmpty { runs.append(run) }
            return runs
        }
    }

    var viewport: FootprintPostcardViewport? {
        FootprintPostcardViewport(coordinates: stops.compactMap(\.coordinate) + routes.flatMap { $0 })
    }
}

private struct FootprintPostcardExclusion {
    let center: MKMapPoint
    let radius: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        center = MKMapPoint(coordinate)
        radius = 180 * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
    }

    func touches(_ start: MKMapPoint, _ end: MKMapPoint) -> Bool {
        let dx = FootprintPostcardViewport.wrapped(end.x - start.x)
        let dy = end.y - start.y
        let centerX = FootprintPostcardViewport.wrapped(center.x - start.x)
        let centerY = center.y - start.y
        guard radius.isFinite, dx.isFinite, dy.isFinite, centerX.isFinite, centerY.isFinite else { return true }
        let length = dx * dx + dy * dy
        let projection = length > 0 ? min(1, max(0, (centerX * dx + centerY * dy) / length)) : 0
        return hypot(centerX - projection * dx, centerY - projection * dy) <= radius
    }
}

struct FootprintPostcardViewport: Hashable {
    let x: Double
    let y: Double
    let span: Double

    init?(coordinates: [CLLocationCoordinate2D]) {
        guard let anchor = coordinates.first.map(MKMapPoint.init) else { return nil }
        let points = coordinates.map(MKMapPoint.init)
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let offsets = points.map { Self.wrapped($0.x - anchor.x) }
        guard let minX = offsets.min(), let maxX = offsets.max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return nil }
        x = anchor.x + (minX + maxX) / 2
        y = (minY + maxY) / 2
        let latitude = min(85, max(-85, anchor.coordinate.latitude))
        let minimum = 440 * MKMapPointsPerMeterAtLatitude(latitude)
        let world = MKMapSize.world.width
        span = min(world, max(minimum, max(maxX - minX, (maxY - minY) * 1.64) * 1.28))
    }

    static func wrapped(_ delta: Double) -> Double {
        let world = MKMapSize.world.width
        return delta - (delta / world).rounded() * world
    }

    func position(_ point: MKMapPoint, in size: CGSize) -> CGPoint {
        let scale = size.width / span
        return CGPoint(x: size.width / 2 + Self.wrapped(point.x - x) * scale,
                       y: size.height / 2 + (point.y - y) * scale)
    }
}
