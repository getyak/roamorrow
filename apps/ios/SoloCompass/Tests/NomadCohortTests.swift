import XCTest
@testable import SoloCompass

/// Preferences saved by earlier releases must still round-trip.
final class NomadCohortTests: XCTestCase {

    @MainActor
    func testCohortPersistsAcrossLaunches() {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let preferences = UserPreferences(defaults: defaults)

        XCTAssertEqual(preferences.nomadCohort, .unset,
                       "A fresh user must start with no cohort signal")

        preferences.nomadCohort = .active

        let reloaded = UserPreferences(defaults: defaults)
        XCTAssertEqual(reloaded.nomadCohort, .active,
                       "The selected cohort must persist across launches")
    }

    /// The typed accessor writes back into the raw string, and reading an
    /// unknown stored value degrades to `.unset` rather than trapping — this is
    /// what lets a future band ship without breaking older clients.
    @MainActor
    func testUnknownRawDegradesToUnset() {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let preferences = UserPreferences(defaults: defaults)

        preferences.nomadCohortRaw = "some-band-added-in-2027"
        XCTAssertEqual(preferences.nomadCohort, .unset,
                       "An unrecognized raw band must read back as .unset")

        preferences.nomadCohort = .frequent
        XCTAssertEqual(preferences.nomadCohortRaw, "frequent",
                       "The typed setter must write the raw rawValue")
    }

    func testStoredBandValuesRemainCompatible() {
        XCTAssertEqual(
            UserPreferences.NomadCohort.allCases.map(\.rawValue),
            ["unset", "settled", "slow", "active", "frequent"]
        )
    }
}
