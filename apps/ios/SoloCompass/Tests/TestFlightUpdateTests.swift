import XCTest
@testable import SoloCompass

final class TestFlightUpdateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 100)
    private let os = OperatingSystemVersion(majorVersion: 17, minorVersion: 2, patchVersion: 0)

    func testComparesNumericVersionsAndBuilds() {
        XCTAssertTrue(isAvailable(installedVersion: "1.0.9", installedBuild: "100"))
        XCTAssertTrue(isAvailable(installedVersion: "1.0.10", installedBuild: "9"))
        XCTAssertFalse(isAvailable(installedVersion: "1.0.10", installedBuild: "10"))
        XCTAssertFalse(isAvailable(installedVersion: "1.0.10", installedBuild: "11"))
        XCTAssertFalse(isAvailable(installedVersion: "1.1.0", installedBuild: "1"))
    }

    func testExpiredIncompatibleAndMalformedBuildsStayHidden() {
        XCTAssertFalse(isAvailable(minimumOS: "17.2.1"))
        XCTAssertFalse(isAvailable(minimumOS: "17..2"))
        XCTAssertFalse(isAvailable(availableBuild: "invalid"))
        XCTAssertFalse(isAvailable(expiresAt: 100))
    }

    private func isAvailable(
        installedVersion: String = "1.0.9", installedBuild: String = "9",
        availableBuild: String = "10", minimumOS: String = "17.2", expiresAt: Int = 101
    ) -> Bool {
        TestFlightUpdate(version: "1.0.10", build: availableBuild, minimumOS: minimumOS, expiresAt: expiresAt)
            .isAvailable(installedVersion: installedVersion, installedBuild: installedBuild, os: os, now: now)
    }
}
