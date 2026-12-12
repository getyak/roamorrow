import MapKit
import CoreLocation
import Observation
import XCTest
@testable import SoloCompass

@MainActor
final class FootprintMapStateTests: XCTestCase {
    func testChangingAndRestoringAFilterInvalidatesTheOriginalRequest() {
        var state = FootprintMapState()
        let original = state.filter
        let firstEpoch = state.epoch
        state.selection = UUID()
        state.routePreview = .init(trails: [], bounds: .world)
        state.presentedRoutePreview = state.routePreview

        XCTAssertTrue(state.setFilter(FootprintFilter(cityID: "cmi")))
        XCTAssertNil(state.selection)
        XCTAssertNil(state.routePreview)
        XCTAssertNil(state.presentedRoutePreview)
        XCTAssertTrue(state.setFilter(original))
        XCTAssertNotEqual(state.epoch, firstEpoch)

        let currentEpoch = state.epoch
        XCTAssertFalse(state.setFilter(original))
        XCTAssertEqual(state.epoch, currentEpoch)
    }

    func testClearingHistoryDiscardsAccountSpecificPresentation() {
        var state = FootprintMapState()
        state.loadedFilter = state.filter
        state.historyRevision = 12
        state.loadingPhotos = true
        state.showsJournal = true
        state.showsFilters = true
        state.presentedRoutePreview = .init(trails: [], bounds: .world)
        let originalEpoch = state.epoch

        state.clearHistory()

        XCTAssertNotEqual(state.epoch, originalEpoch)
        XCTAssertNil(state.loadedFilter)
        XCTAssertNil(state.historyRevision)
        XCTAssertFalse(state.loadingPhotos)
        XCTAssertFalse(state.showsJournal)
        XCTAssertFalse(state.showsFilters)
        XCTAssertNil(state.presentedRoutePreview)
    }

    func testLocationStatusOnlyInvalidatesWhenFixQualityChanges() {
        let display = CompanionMapLocation()
        let first = CLLocation(latitude: 22, longitude: 114)
        let second = CLLocation(latitude: 22.01, longitude: 114)
        let deadline = Date().addingTimeInterval(30)
        display.update(.init(location: first, quality: .reliable, expiresAt: deadline))

        let statusChanged = DispatchSemaphore(value: 0)
        withObservationTracking { _ = display.quality } onChange: { statusChanged.signal() }
        let locationChanged = DispatchSemaphore(value: 0)
        withObservationTracking { _ = display.fix } onChange: { locationChanged.signal() }

        display.update(.init(location: second, quality: .reliable, expiresAt: deadline))

        XCTAssertEqual(locationChanged.wait(timeout: .now()), .success)
        XCTAssertEqual(statusChanged.wait(timeout: .now()), .timedOut)
        XCTAssertEqual(display.fix?.location, second)

        display.update(nil)

        XCTAssertEqual(statusChanged.wait(timeout: .now()), .success)
        XCTAssertNil(display.quality)
    }
}
