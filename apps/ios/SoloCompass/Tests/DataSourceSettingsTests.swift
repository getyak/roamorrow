import XCTest
@testable import SoloCompass

final class DataSourceSettingsTests: XCTestCase {

    private let limitKey = "ds.poiFetchLimit"

    override func setUp() {
        super.setUp()
        // Start each test from a clean slate so defaults are exercised.
        UserDefaults.standard.removeObject(forKey: limitKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: limitKey)
        super.tearDown()
    }

    // MARK: - Fetch limit

    func testFetchLimitDefault() {
        XCTAssertEqual(DataSourceSettings.poiFetchLimit, DataSourceSettings.defaultPOIFetchLimit)
    }

    func testFetchLimitPersistsWithinRange() {
        DataSourceSettings.poiFetchLimit = 45
        XCTAssertEqual(DataSourceSettings.poiFetchLimit, 45)
    }

    func testFetchLimitClampsAboveMax() {
        DataSourceSettings.poiFetchLimit = 10_000
        XCTAssertEqual(DataSourceSettings.poiFetchLimit, DataSourceSettings.poiFetchLimitRange.upperBound)
    }

    func testFetchLimitClampsBelowMin() {
        DataSourceSettings.poiFetchLimit = 1
        XCTAssertEqual(DataSourceSettings.poiFetchLimit, DataSourceSettings.poiFetchLimitRange.lowerBound)
    }

    // MARK: - Reset

    func testResetRestoresDefaults() {
        DataSourceSettings.poiFetchLimit = 100
        DataSourceSettings.reset()
        XCTAssertEqual(DataSourceSettings.poiFetchLimit, DataSourceSettings.defaultPOIFetchLimit)
    }
}
