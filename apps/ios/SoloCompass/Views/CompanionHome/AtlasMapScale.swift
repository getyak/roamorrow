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
