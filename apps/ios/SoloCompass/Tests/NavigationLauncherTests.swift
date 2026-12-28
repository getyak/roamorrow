import XCTest
import CoreLocation
@testable import SoloCompass

@MainActor
final class NavigationLauncherTests: XCTestCase {

    // Asakusa Senso-ji, Tokyo — chosen as a representative WGS-84 coordinate.
    private let coordinate = CLLocationCoordinate2D(latitude: 35.7148, longitude: 139.7967)

    // MARK: - url(for:coordinate:name:)

    func test_url_appleMaps_returnsNil() {
        // Apple Maps is dispatched through MKMapItem.openInMaps, not a URL scheme.
        XCTAssertNil(NavigationLauncher.url(for: .appleMaps, coordinate: coordinate, name: "Senso-ji"))
    }

    func test_url_googleMaps_buildsExpectedDeepLink() {
        let url = NavigationLauncher.url(for: .googleMaps, coordinate: coordinate, name: "Senso-ji")
        XCTAssertNotNil(url)
        let s = url!.absoluteString
        XCTAssertTrue(s.hasPrefix("comgooglemaps://"), "got: \(s)")
        XCTAssertTrue(s.contains("daddr=35.7148,139.7967"), "missing daddr; got: \(s)")
        XCTAssertTrue(s.contains("q=Senso-ji"), "missing q; got: \(s)")
        XCTAssertTrue(s.contains("directionsmode=walking"), "missing walking mode; got: \(s)")
    }

    func test_url_percentEncodesNonAsciiName() {
        let url = NavigationLauncher.url(for: .googleMaps, coordinate: coordinate, name: "浅草寺")
        XCTAssertNotNil(url)
        let s = url!.absoluteString
        XCTAssertFalse(s.contains("浅草寺"), "name should be percent-encoded; got: \(s)")
        XCTAssertTrue(s.contains("q=%E6%B5%85%E8%8D%89%E5%AF%BA"), "missing percent-encoded name; got: \(s)")
    }

    func test_url_nilName_producesEmptyQuery() {
        let url = NavigationLauncher.url(for: .googleMaps, coordinate: coordinate, name: nil)
        XCTAssertNotNil(url)
        XCTAssertTrue(url!.absoluteString.contains("q=&"), "nil name should yield empty q=; got: \(url!.absoluteString)")
    }

    func testNamesCannotInjectNavigationParameters() throws {
        let name = "店 A&B?dev=0#楼上"
        let url = try XCTUnwrap(NavigationLauncher.url(for: .googleMaps, coordinate: coordinate, name: name))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "q" }?.value, name)
        XCTAssertFalse(items.contains { $0.name == "dev" })
    }

    func testInvalidDestinationsDoNotOpenMaps() async {
        let invalid = [
            CLLocationCoordinate2D(latitude: .nan, longitude: 114),
            CLLocationCoordinate2D(latitude: 32, longitude: .infinity),
            CLLocationCoordinate2D(latitude: 91, longitude: 114),
            CLLocationCoordinate2D(latitude: 32, longitude: 181),
        ]
        for destination in invalid {
            await NavigationLauncher.openWalkingDirections(to: destination, name: nil) { _, _ in
                XCTFail("Invalid destination")
            }
            XCTAssertNil(NavigationLauncher.url(for: .googleMaps, coordinate: destination, name: nil))
        }
    }

    func testWalkingDirectionsPreserveMainlandDestinationInAppleMaps() async {
        let destination = CLLocationCoordinate2D(latitude: 32.1469, longitude: 114.0910)
        var openedAppleMaps = false
        await NavigationLauncher.openWalkingDirections(
            to: destination,
            name: "信阳市",
            openAppleMaps: { coordinate, name in
                XCTAssertEqual(coordinate.latitude, destination.latitude)
                XCTAssertEqual(coordinate.longitude, destination.longitude)
                XCTAssertEqual(name, "信阳市")
                openedAppleMaps = true
            }
        )
        XCTAssertTrue(openedAppleMaps)
    }

    // MARK: - availableApps(canOpen:)

    func test_availableApps_alwaysIncludesAppleMaps_evenWhenNothingInstalled() {
        let apps = NavigationLauncher.availableApps { _ in false }
        XCTAssertEqual(apps, [.appleMaps])
    }

    func test_availableApps_includesGoogleWhenInstalled() {
        let apps = NavigationLauncher.availableApps { url in
            url.scheme == "comgooglemaps"
        }
        XCTAssertEqual(apps, [.appleMaps, .googleMaps])
    }

    func test_availableApps_allInstalled_returnsCanonicalOrder() {
        let apps = NavigationLauncher.availableApps { _ in true }
        XCTAssertEqual(apps, [.appleMaps, .googleMaps])
    }

    // MARK: - soleApp(canOpen:)

    func test_soleApp_onlyAppleMaps_returnsAppleMaps() {
        // The common case: nothing extra installed → launch Apple Maps directly,
        // no one-option picker.
        XCTAssertEqual(NavigationLauncher.soleApp { _ in false }, .appleMaps)
    }

    func test_soleApp_multipleInstalled_returnsNil() {
        // A real choice exists → caller should present the picker.
        XCTAssertNil(NavigationLauncher.soleApp { url in url.scheme == "comgooglemaps" })
        XCTAssertNil(NavigationLauncher.soleApp { _ in true })
    }
}
