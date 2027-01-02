import CoreLocation
import MapKit
import SwiftUI

/// Spatial scale presets for the hand-drawn atlas. They are deliberately three
/// different questions, not three zoom steps: Where am I in the city? What did
/// this period look like? What is happening on this street corner?
enum AtlasMapScale: String, CaseIterable, Identifiable, Sendable {
    case city
    case footprint
    case street

    var id: String { rawValue }
    var titleKey: String { "atlas.scale.\(rawValue)" }
}

extension FootprintPostcardViewport {
    /// Approximate horizontal span in meters at the viewport's latitude.
    var approximateSpanMeters: Double {
        let point = MKMapPoint(x: x, y: min(max(y, 0), MKMapSize.world.height))
        let perMeter = MKMapPointsPerMeterAtLatitude(point.coordinate.latitude)
        guard perMeter > 0, span.isFinite else { return 0 }
        return span / perMeter
    }
}

/// Projects the whole selected period into the small persistent overview card
/// and draws the current viewport as a rectangle. Kept as a pure value so the
/// mini-map and its tests use the same geometry.
struct AtlasMiniMapGeometry {
    let bounds: MKMapRect
    let size: CGSize
    let inset: CGFloat
    let scale: Double

    init(bounds: MKMapRect, size: CGSize, inset: CGFloat = 7) {
        self.bounds = bounds
        self.size = size
        self.inset = inset
        let availableWidth = max(1, Double(size.width - inset * 2))
        let availableHeight = max(1, Double(size.height - inset * 2))
        let width = max(1, bounds.width)
        let height = max(1, bounds.height)
        scale = min(availableWidth / width, availableHeight / height)
    }

    func point(_ coordinate: CLLocationCoordinate2D) -> CGPoint {
        point(MKMapPoint(coordinate))
    }

    func point(_ mapPoint: MKMapPoint) -> CGPoint {
        let dx = FootprintPostcardViewport.wrapped(mapPoint.x - bounds.midX) * scale
        let dy = (mapPoint.y - bounds.midY) * scale
        return CGPoint(x: Double(size.width) / 2 + dx, y: Double(size.height) / 2 + dy)
    }

    /// Current viewport rectangle, kept inside the overview card when small and
    /// centred on the card when the viewport is larger than the whole period.
    func viewportRect(for view: FootprintPostcardViewport, mapSize: CGSize) -> CGRect {
        let projected = point(MKMapPoint(x: view.x, y: view.y))
        let halfWidth = max(2, view.span * scale / 2)
        let aspect = mapSize.width > 0 ? mapSize.height / mapSize.width : 1
        let halfHeight = max(2, view.span * aspect * scale / 2)
        let minX = Double(inset) + halfWidth
        let maxX = Double(size.width) - Double(inset) - halfWidth
        let minY = Double(inset) + halfHeight
        let maxY = Double(size.height) - Double(inset) - halfHeight
        let centerX = minX <= maxX ? min(max(Double(projected.x), minX), maxX) : Double(size.width) / 2
        let centerY = minY <= maxY ? min(max(Double(projected.y), minY), maxY) : Double(size.height) / 2
        return CGRect(x: centerX - halfWidth, y: centerY - halfHeight,
                      width: halfWidth * 2, height: halfHeight * 2)
    }
}

/// Pinch around the actual contact point. Keep world coordinates independent
/// of the previous day, so a short trail does not limit how far we can zoom out.
extension FootprintPostcardViewport {
    func moved(by motion: TripMapMotion, size: CGSize) -> Self {
        guard size.width > 0, motion.factor.isFinite, motion.factor > 0 else { return self }
        let world = MKMapSize.world.width
        let latitude = max(-85, min(85, MKMapPoint(x: x, y: y).coordinate.latitude))
        let minimum = 80 * MKMapPointsPerMeterAtLatitude(latitude)
        let width = min(world, max(minimum, span / motion.factor))
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let anchor = motion.point ?? center
        let dx = (anchor.x - center.x) * (span - width) - motion.translation.width * span
        let dy = (anchor.y - center.y) * (span - width) - motion.translation.height * span
        let nextX = (x + dx / size.width).truncatingRemainder(dividingBy: world)
        let nextY = max(0, min(world, y + dy / size.width))
        return Self(center: MKMapPoint(x: nextX < 0 ? nextX + world : nextX, y: nextY), span: width)
    }
}

struct AtlasGlide: Equatable {
    typealias Viewport = FootprintPostcardViewport
    let from: Viewport
    let to: Viewport

    static func destination(_ released: Viewport, size: CGSize, remaining: CGSize, reduceMotion: Bool) -> Viewport {
        let distance = hypot(remaining.width, remaining.height)
        guard !reduceMotion, distance.isFinite, distance > 10 else { return released }
        let amount = min(0.45, min(90, size.width * 0.22) / distance)
        var motion = TripMapMotion()
        motion.translation = CGSize(width: remaining.width * amount, height: remaining.height * amount)
        return released.moved(by: motion, size: size)
    }

    func frame(at progress: Double) -> Viewport {
        if progress <= 0 { return from }
        if progress >= 1 { return to }
        let t = 1 - pow(1 - progress, 3)
        let dx = Viewport.wrapped(to.x - from.x)
        let point = MKMapPoint(x: from.x + dx * t, y: from.y + (to.y - from.y) * t)
        return Viewport(center: point, span: from.span * pow(to.span / from.span, t))
    }
}

/// A manual pan suspends live updates but leaves the locate button usable,
/// even if a first location has not arrived yet.
struct AtlasLocationMode: Equatable {
    let available: Bool
    let manual: Bool
    let hasFootprint: Bool
    let following: Bool
    let retry: Int

    var tracking: Bool { available && !manual && (following || !hasFootprint) }
    var showsLocate: Bool { available }
}

enum AtlasLocation {
    static func accepts(_ sample: CLLocation, now: Date = .now) -> Bool {
        CLLocationCoordinate2DIsValid(sample.coordinate) && abs(sample.coordinate.latitude) <= 85.05113
            && sample.horizontalAccuracy > 0 && sample.horizontalAccuracy <= LocationService.maxAcceptableAccuracy
            && (0..<LocationService.maxFixAge).contains(now.timeIntervalSince(sample.timestamp))
    }

    static func viewport(_ coordinate: CLLocationCoordinate2D, scale: AtlasMapScale, size: CGSize,
                         top: CGFloat, bottom: CGFloat) -> FootprintPostcardViewport {
        let meters: Double = scale == .street ? 520 : scale == .city ? 8_000 : 1_200
        let span = meters * MKMapPointsPerMeterAtLatitude(coordinate.latitude)
        let point = MKMapPoint(coordinate)
        let offset = min(max((bottom - top) * 0.5, -size.height * 0.18), size.height * 0.18)
        return .init(center: .init(x: point.x, y: point.y + offset * span / max(1, size.width)), span: span)
    }
}
