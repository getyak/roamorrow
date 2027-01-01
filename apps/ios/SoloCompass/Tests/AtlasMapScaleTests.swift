import CoreLocation
import MapKit
import XCTest
@testable import SoloCompass

final class AtlasMapScaleTests: XCTestCase {
    private let size = CGSize(width: 393, height: 852)
    private let top: CGFloat = 125
    private let bottom: CGFloat = 213
    private var visibleBand: ClosedRange<CGFloat> { top...(size.height - bottom) }
    private let origin = CLLocationCoordinate2D(latitude: 31.230, longitude: 121.470)

    private func coordinate(x: Double, y: Double) -> CLLocationCoordinate2D {
        let earth = 6_371_008.8
        let latitude = origin.latitude + y / earth * 180 / .pi
        let longitude = origin.longitude + x / (earth * cos(origin.latitude * .pi / 180)) * 180 / .pi
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private func day(width: Double = 260, points: Int = 4) -> AtlasDay {
        let segment = UUID()
        let entries = (0..<points).map { index -> FootprintEntry in
            let t = points > 1 ? Double(index) / Double(points - 1) : 0
            let here = coordinate(x: width * t, y: 25 * sin(t * .pi))
            return FootprintEntry(kind: .point, at: Int64(index * 300_000), latitude: here.latitude,
                                  longitude: here.longitude, accuracy: 5, segment: segment)
        }
        return AtlasDay(FootprintMapDay(entries: entries))
    }

    func testScalePresetsFrameCityFootprintAndStreet() throws {
        let page = day()
        let footprint = page.viewport(size: size, top: top, bottom: bottom, scale: .footprint)
        let city = page.viewport(size: size, top: top, bottom: bottom, scale: .city)
        let street = page.viewport(size: size, top: top, bottom: bottom, scale: .street,
                                   streetCoordinate: coordinate(x: 130, y: 0))
        XCTAssertGreaterThanOrEqual(footprint.approximateSpanMeters, 1_195)
        XCTAssertLessThan(footprint.approximateSpanMeters, 1_400)
        XCTAssertGreaterThanOrEqual(city.approximateSpanMeters, 7_950)
        XCTAssertEqual(street.approximateSpanMeters, 520, accuracy: 2)
        XCTAssertGreaterThan(city.approximateSpanMeters, footprint.approximateSpanMeters * 4)
        XCTAssertLessThan(street.approximateSpanMeters, footprint.approximateSpanMeters / 2)

        // The whole footprint remains inside the visible band between the top
        // toolbar and the footer, at both context-preserving scales.
        for view in [footprint, city] {
            for entry in page.map.entries {
                let point = view.position(MKMapPoint(try XCTUnwrap(entry.coordinate)), in: size)
                XCTAssertTrue((0...size.width).contains(point.x))
                XCTAssertTrue(visibleBand.contains(point.y), "point \(point.y) outside \(visibleBand)")
            }
        }
    }

    func testStreetScaleCentersItsAnchorInTheVisibleBand() throws {
        let page = day()
        let anchor = coordinate(x: 130, y: 12)
        let view = page.viewport(size: size, top: top, bottom: bottom, scale: .street,
                                 streetCoordinate: anchor)
        let point = view.position(MKMapPoint(anchor), in: size)
        let bandCenter = (top + (size.height - bottom)) / 2
        XCTAssertEqual(point.x, size.width / 2, accuracy: 0.5)
        XCTAssertEqual(point.y, bandCenter, accuracy: 1)
    }

    func testStreetScaleWithoutAnchorStillUsesAStreetSizedViewport() throws {
        let page = day()
        let bounds = try XCTUnwrap(page.bounds)
        let view = page.viewport(size: size, top: top, bottom: bottom, scale: .street)
        XCTAssertEqual(view.approximateSpanMeters, 520, accuracy: 2)
        let center = (top + (size.height - bottom)) / 2
        let mid = view.position(MKMapPoint(x: bounds.midX, y: bounds.midY), in: size)
        XCTAssertEqual(mid.y, center, accuracy: 1)
    }

    func testLongDayCityScaleShowsTheWholeRouteWithContext() throws {
        // About 9 km north-south; the city preset must not crop it.
        let page = day(width: 0, points: 1)
        let segment = UUID()
        let entries = [0.0, 0.07, 0.14].enumerated().map { index, delta -> FootprintEntry in
            let c = CLLocationCoordinate2D(latitude: origin.latitude + delta, longitude: origin.longitude)
            return FootprintEntry(kind: .point, at: Int64(index * 300_000), latitude: c.latitude,
                                  longitude: c.longitude, accuracy: 5, segment: segment)
        }
        let long = AtlasDay(FootprintMapDay(entries: entries))
        XCTAssertNotNil(page.bounds)
        let city = long.viewport(size: size, top: top, bottom: bottom, scale: .city)
        XCTAssertGreaterThan(city.approximateSpanMeters, 12_000)
        for entry in entries {
            let p = city.position(MKMapPoint(try XCTUnwrap(entry.coordinate)), in: size)
            XCTAssertTrue((0...size.width).contains(p.x))
            XCTAssertTrue(visibleBand.contains(p.y))
        }
        XCTAssertLessThan(city.span, MKMapSize.world.width / 10)
    }

    func testApproximateSpanMetersUsesLatitude() {
        let latitude = 31.23
        let span = 1_000 * MKMapPointsPerMeterAtLatitude(latitude)
        let center = MKMapPoint(origin)
        let view = FootprintPostcardViewport(center: center, span: span)
        XCTAssertEqual(view.approximateSpanMeters, 1_000, accuracy: 1)
    }

    func testMiniMapGeometryFitsBoundsClampsViewportAndShowsLocation() {
        let bounds = MKMapRect(x: 1_000, y: 1_000, width: 2_000, height: 1_000)
        let mini = CGSize(width: 104, height: 84)
        let geometry = AtlasMiniMapGeometry(bounds: bounds, size: mini, inset: 7)
        let left = geometry.point(MKMapPoint(x: 1_000, y: 1_500))
        let right = geometry.point(MKMapPoint(x: 3_000, y: 1_500))
        XCTAssertGreaterThanOrEqual(left.x, 7 - 0.001)
        XCTAssertLessThanOrEqual(right.x, mini.width - 7 + 0.001)
        XCTAssertEqual(geometry.point(MKMapPoint(x: 2_000, y: 1_500)).x, mini.width / 2, accuracy: 0.01)
        XCTAssertEqual(geometry.point(MKMapPoint(x: 2_000, y: 1_500)).y, mini.height / 2, accuracy: 0.01)

        let mapSize = CGSize(width: 393, height: 852)
        let inside = FootprintPostcardViewport(center: MKMapPoint(x: 2_000, y: 1_500), span: 400)
        let insideRect = geometry.viewportRect(for: inside, mapSize: mapSize)
        XCTAssertGreaterThan(insideRect.width, 4)
        XCTAssertGreaterThan(insideRect.height, insideRect.width)
        XCTAssertGreaterThanOrEqual(insideRect.minX, 7 - 0.001)
        XCTAssertLessThanOrEqual(insideRect.maxX, mini.width - 7 + 0.001)
        XCTAssertGreaterThanOrEqual(insideRect.minY, 7 - 0.001)
        XCTAssertLessThanOrEqual(insideRect.maxY, mini.height - 7 + 0.001)

        let far = FootprintPostcardViewport(center: MKMapPoint(x: 50_000, y: 1_500), span: 400)
        let farRect = geometry.viewportRect(for: far, mapSize: mapSize)
        XCTAssertGreaterThanOrEqual(farRect.minX, 7 - 0.001)
        XCTAssertLessThanOrEqual(farRect.maxX, mini.width - 7 + 0.001)

        let huge = FootprintPostcardViewport(center: MKMapPoint(x: 2_000, y: 1_500), span: 100_000)
        let hugeRect = geometry.viewportRect(for: huge, mapSize: mapSize)
        XCTAssertEqual(hugeRect.midX, mini.width / 2, accuracy: 1)
        XCTAssertEqual(hugeRect.midY, mini.height / 2, accuracy: 1)
    }
}
