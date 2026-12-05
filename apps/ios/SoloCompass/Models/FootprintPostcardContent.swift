import CoreLocation
import MapKit

/// A shareable view of a journal day. Geometry used for framing and rendering comes only
/// from deliberately selected stops and the surviving parts of the selected walk.
struct FootprintPostcardContent {
    let stops: [FootprintEntry]
    let routes: [[CLLocationCoordinate2D]]

    init(day: FootprintMapDay, stopIDs: Set<UUID>, includesRoute: Bool) {
        stops = day.stops.filter { stopIDs.contains($0.id) }.sorted { $0.at < $1.at }
        guard includesRoute, let first = stops.first, let last = stops.last, first.at < last.at else {
            routes = []
            return
        }

        let window = first.at...last.at
        let privateStops = day.stops.filter { !stopIDs.contains($0.id) }.compactMap(\.coordinate)
        let exclusions = (day.postcardRedactions + privateStops).map(Exclusion.init)
        routes = day.routeSamples.flatMap { route in
            var runs: [[CLLocationCoordinate2D]] = []
            var run: [CLLocationCoordinate2D] = []
            for (previous, next) in zip(route, route.dropFirst()) {
                if window.contains(previous.at), window.contains(next.at),
                   let start = previous.coordinate, let end = next.coordinate,
                   !exclusions.contains(where: { $0.touches(MKMapPoint(start), MKMapPoint(end)) }) {
                    if run.isEmpty { run.append(start) }
                    run.append(end)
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

    private struct Exclusion {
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
            let length = dx * dx + dy * dy
            let projection = length > 0 ? min(1, max(0, (centerX * dx + centerY * dy) / length)) : 0
            return hypot(centerX - projection * dx, centerY - projection * dy) <= radius
        }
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
