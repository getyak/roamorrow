import CoreLocation
import XCTest
@testable import SoloCompass

/// A location permission withdrawn mid-journey must stop evidence at the gate
/// itself. The recorder keeps its walk session until the authorization
/// callback lands, so a refresh that trusts that session alone can still post
/// an observation in between. The gate therefore reads live authorization.
@MainActor
final class CompanionJourneyPermissionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func observed(secondsAgo: TimeInterval) -> Date { now.addingTimeInterval(-secondsAgo) }

    private func gate(_ status: CLAuthorizationStatus, walk: Bool = true,
                      fresh: TimeInterval? = 30, ready: Bool = true,
                      enabled: Bool = true, ownerMatches: Bool = true) -> Bool {
        CompanionChecks.mayObserveJourney(ready: ready, enabled: enabled, ownerMatches: ownerMatches,
                                          status: status, hasWalk: walk,
                                          observed: fresh.map { observed(secondsAgo: $0) }, now: now)
    }

    func testAuthorizedJourneyWithFreshWalkIsObserved() {
        XCTAssertTrue(gate(.authorizedAlways), "an always-authorized journey still reports")
        XCTAssertTrue(gate(.authorizedWhenInUse), "a while-in-use journey still reports")
    }

    func testEveryUnauthorizedStatusStopsObservation() {
        for status in [CLAuthorizationStatus.notDetermined, .restricted, .denied] {
            XCTAssertFalse(gate(status), "a walk session must not imply permission it no longer has")
        }
    }

    func testStaleOrMissingObservationIsNotSent() {
        XCTAssertFalse(gate(.authorizedAlways, fresh: 121), "evidence older than two minutes proves nothing")
        XCTAssertFalse(gate(.authorizedAlways, fresh: nil), "a walk without an observation has nothing to send")
    }

    func testGateNeedsAccountToggleOwnerAndWalk() {
        XCTAssertFalse(gate(.authorizedAlways, ready: false), "no account means no journey evidence")
        XCTAssertFalse(gate(.authorizedAlways, enabled: false), "a paused journal shares nothing")
        XCTAssertFalse(gate(.authorizedAlways, ownerMatches: false), "another owner's journal is not this account's")
        XCTAssertFalse(gate(.authorizedAlways, walk: false), "no walk means no journey to observe")
    }
}
