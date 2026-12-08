import XCTest
@testable import SoloCompass

@MainActor
final class FootprintMapStateTests: XCTestCase {
    func testChangingAndRestoringAFilterInvalidatesTheOriginalRequest() {
        var state = FootprintMapState()
        let original = state.filter
        let firstEpoch = state.epoch
        state.selection = UUID()
        state.showsPreview = true

        XCTAssertTrue(state.setFilter(FootprintFilter(cityID: "cmi")))
        XCTAssertNil(state.selection)
        XCTAssertFalse(state.showsPreview)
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
        let originalEpoch = state.epoch

        state.clearHistory()

        XCTAssertNotEqual(state.epoch, originalEpoch)
        XCTAssertNil(state.loadedFilter)
        XCTAssertNil(state.historyRevision)
        XCTAssertFalse(state.loadingPhotos)
        XCTAssertFalse(state.showsJournal)
        XCTAssertFalse(state.showsFilters)
    }
}
