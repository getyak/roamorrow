import XCTest
import CoreLocation
import MapKit
@testable import SoloCompass

// MARK: - MapKit free-text POI search

/// The search entry point the Nearby box escalates to when its local card
/// filter comes up empty. Network-dependent paths aren't exercised here (unit
/// tests stay offline); what's guaranteed is the input contract: an empty or
/// whitespace query never wastes a network round-trip and returns no pins.
@MainActor
final class MapKitSearchTests: XCTestCase {

    private let sf = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194)

    func testSelectedLocationWaitsForItsCalibrationBeforeReturningMapCoordinate() async throws {
        let original = CLLocationCoordinate2D(latitude: 31.72, longitude: 113.37)
        let native = CoordinateConverter.applyingGCJ02Offset(original)
        let item = MKMapItem(placemark: MKPlacemark(coordinate: native))
        var requestedAnchors: [String] = []
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { anchor in
            requestedAnchors.append(anchor.id)
            let point = CoordinateConverter.applyingGCJ02Offset(anchor.coordinate)
            return .init(anchorID: anchor.id, search: point, nativeAnnotation: point)
        })
        XCTAssertNil(space.canonicalSearchCoordinate(native))

        let selected = try await LocationSearchService().resolvedSearchCoordinate(for: item, using: space)

        XCTAssertEqual(requestedAnchors, MapKitCoordinateSpace.anchors(for: .mainland).map(\.id))
        XCTAssertEqual(selected.latitude, original.latitude, accuracy: 0.00001)
        XCTAssertEqual(selected.longitude, original.longitude, accuracy: 0.00001)
        XCTAssertNotNil(space.mapCoordinate(selected))
    }

    func testSelectedLocationCanStillSupplyBrowseScopeWithoutVerifiedMapProjection() async throws {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: 31.72, longitude: 113.37)))
        let space = MapKitCoordinateSpace(renderStyles: [], fetchSample: { anchor in
            .init(anchorID: anchor.id, search: anchor.coordinate, nativeAnnotation: anchor.coordinate)
        })

        let coordinate = try await LocationSearchService().resolvedSearchCoordinate(for: item, using: space)
        XCTAssertEqual(coordinate.longitude, item.placemark.coordinate.longitude)
        XCTAssertEqual(coordinate.latitude, item.placemark.coordinate.latitude)
        XCTAssertNil(space.mapCoordinate(coordinate))
    }

    func testEmptyQueryShortCircuits() async throws {
        let service = MapKitPOIService()
        let results = try await service.search(query: "", near: sf)
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(service.isFetching)
    }

    func testWhitespaceQueryShortCircuits() async throws {
        let service = MapKitPOIService()
        let results = try await service.search(query: "   \n\t ", near: sf)
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(service.isFetching)
    }
}
