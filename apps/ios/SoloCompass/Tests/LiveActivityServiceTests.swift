import XCTest
#if targetEnvironment(simulator)
import ActivityKit
#endif
@testable import SoloCompass

/// Tests for the daily-budget ring behind Phase 2 P2.2 Live Activities
/// (#222 soloAgentHint / #223 timeCapsule / #224 dailyOmen).
///
/// Full Activity.request round-trips can't run in unit tests without a live
/// simulator + entitlement, so this suite covers what unit tests actually own:
/// the UserDefaults-backed 24h counter that gates the three new proactive kinds
/// (soloAgentHint / dailyOmen), plus the exhaustive Kind enum contract that
/// the widget switch statements depend on.
@MainActor
final class LiveActivityServiceTests: XCTestCase {

    private var service: LiveActivityService { LiveActivityService.shared }

    override func setUp() async throws {
        try await super.setUp()
        // Fresh budget for each test — never leak counter state across cases.
        for kind in [SoloCompassActivityAttributes.Kind.soloAgentHint,
                     .timeCapsule,
                     .dailyOmen] {
            service._resetDailyBudget(for: kind)
        }
    }

    // MARK: - Kind enum coverage (widget switch exhaustiveness contract)

    func testKindEnumHasAllSevenCases() {
        let allKinds: Set<SoloCompassActivityAttributes.Kind> = [
            .route, .countdown, .recording, .compile,
            .soloAgentHint, .timeCapsule, .dailyOmen
        ]
        XCTAssertEqual(allKinds.count, 7)
        // Raw values must be unique and stable — activity payloads round-trip
        // through the widget extension via Codable, so any accidental rename
        // would break in-flight activities on upgrade.
        let rawValues = allKinds.map(\.rawValue)
        XCTAssertEqual(Set(rawValues).count, rawValues.count)
    }

    // MARK: - soloAgentHint daily budget (#222)

    func testSoloAgentHintBudgetConsumesUpToMaxPerDay() {
        XCTAssertTrue(service.consumeDailyBudget(for: .soloAgentHint, max: 3))
        XCTAssertTrue(service.consumeDailyBudget(for: .soloAgentHint, max: 3))
        XCTAssertTrue(service.consumeDailyBudget(for: .soloAgentHint, max: 3))
        XCTAssertFalse(service.consumeDailyBudget(for: .soloAgentHint, max: 3),
                       "4th call same day must fail — protects users from over-nudging.")
    }

    func testSoloAgentHintBudgetRollsOverToNextDay() {
        let today = Date()
        XCTAssertTrue(service.consumeDailyBudget(for: .soloAgentHint, max: 1, now: today))
        XCTAssertFalse(service.consumeDailyBudget(for: .soloAgentHint, max: 1, now: today))

        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: today)!
        XCTAssertTrue(service.consumeDailyBudget(for: .soloAgentHint, max: 1, now: tomorrow))

        service._resetDailyBudget(for: .soloAgentHint, on: tomorrow)
    }

    // MARK: - dailyOmen budget (#224)

    func testDailyOmenBudgetIsOnePerDayByDefault() {
        XCTAssertTrue(service.consumeDailyBudget(for: .dailyOmen, max: 1))
        XCTAssertFalse(service.consumeDailyBudget(for: .dailyOmen, max: 1))
    }

    // MARK: - timeCapsule not rate-limited (#223)

    /// #223 doesn't call `consumeDailyBudget` at all — capsule discovery is a
    /// hard-earned moment; we don't cap it. Instead we assert that the state
    /// struct with capsule fields is initializable and other-kind fields
    /// default to "" (no cross-kind bleed).
    func testTimeCapsuleStateStructIsolatesFields() {
        let state = SoloCompassActivityState(
            capsulePreview: "半年前的自己给你留了一句",
            capsuleAnchorName: "湄公河河堤"
        )
        XCTAssertEqual(state.capsulePreview, "半年前的自己给你留了一句")
        XCTAssertEqual(state.capsuleAnchorName, "湄公河河堤")
        XCTAssertEqual(state.hintText, "")
        XCTAssertEqual(state.omenLine, "")
    }

    // MARK: - State struct default values (widget backward-compat guard)

    /// Existing route/countdown/recording/compile fields must retain their
    /// pre-#220 defaults, otherwise in-flight activities on device would render
    /// blank strings after upgrade.
    func testStateStructDefaultsBackwardCompatible() {
        let state = SoloCompassActivityState()
        XCTAssertEqual(state.routeTitle, "")
        XCTAssertEqual(state.nextStopName, "")
        XCTAssertEqual(state.nextStopMeta, "")
        XCTAssertEqual(state.etaText, "")
        XCTAssertEqual(state.currentStopIndex, 0)
        XCTAssertEqual(state.totalStops, 0)
        XCTAssertNil(state.departureDate)
        XCTAssertEqual(state.compileProgress, -1)
        // New fields (#220) default to "" too.
        XCTAssertEqual(state.hintText, "")
        XCTAssertEqual(state.hintAnchorName, "")
        XCTAssertEqual(state.capsulePreview, "")
        XCTAssertEqual(state.capsuleAnchorName, "")
        XCTAssertEqual(state.omenLine, "")
        XCTAssertEqual(state.omenMicroTask, "")
    }

    func testWalkPayloadRoundTripsWithoutChangingLegacyRouteFields() throws {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        var walk = SoloCompassActivityState(footprintWalk: .init(startedAt: startedAt, stage: .park, distanceMeters: 382))
        walk.contextID = "footprint-walk:session"
        let encoded = try JSONEncoder().encode(walk)
        let decoded = try JSONDecoder().decode(SoloCompassActivityState.self, from: encoded)
        XCTAssertEqual(decoded, walk)
        XCTAssertEqual(decoded.footprintWalk?.distanceMeters, 375)
        XCTAssertNil(decoded.footprintWalk?.neighborhoodName)
        XCTAssertNil(decoded.footprintWalk?.returnURL)
        XCTAssertTrue(decoded.routeTitle.isEmpty)
    }

    func testFeaturedWalkKeepsItsReturnLinkAcrossActivityUpdates() throws {
        let link = try XCTUnwrap(URL(string: "solocompass://companion/walk?session=preview"))
        var progress = FootprintWalkActivityProgress(
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), stage: .walking,
            neighborhoodName: "Chiang Mai Old City", returnURL: link
        )
        progress.update(stage: .park, distanceMeters: 110)
        let decoded = try JSONDecoder().decode(
            FootprintWalkActivityProgress.self, from: JSONEncoder().encode(progress)
        )
        XCTAssertEqual(decoded.neighborhoodName, "Chiang Mai Old City")
        XCTAssertEqual(decoded.returnURL, link)
        XCTAssertEqual(decoded.stage, .park)
        XCTAssertEqual(decoded.distanceMeters, 100)
    }

    func testExistingActivityPayloadWithoutWalkFieldsDecodes() throws {
        let route = SoloCompassActivityState(routeTitle: "River walk", nextStopName: "Promenade")
        let bytes = try JSONEncoder().encode(route)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        legacy.removeValue(forKey: "footprintWalk")
        let decoded = try JSONDecoder().decode(
            SoloCompassActivityState.self,
            from: JSONSerialization.data(withJSONObject: legacy)
        )
        XCTAssertEqual(decoded.routeTitle, "River walk")
        XCTAssertEqual(decoded.nextStopName, "Promenade")
        XCTAssertNil(decoded.footprintWalk)
    }

    func testWalkProgressKeepsDistanceAcrossStageOnlyUpdates() {
        var progress = FootprintWalkActivityProgress(startedAt: Date(), stage: .walking, distanceMeters: .nan)
        XCTAssertNil(progress.distanceMeters)
        progress.update(stage: .walking, distanceMeters: 264)
        progress.update(stage: .cafe, distanceMeters: nil)
        XCTAssertEqual(progress.stage, .cafe)
        XCTAssertEqual(progress.distanceMeters, 250)
    }

    func testLegacyRouteStateDecodesWithoutWalkingPose() throws {
        let state = SoloCompassActivityState(routeTitle: "Walk", currentStopIndex: 2, totalStops: 3)
        let data = try JSONEncoder().encode(state)
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(legacy["routeWalkingStarted"])
        XCTAssertEqual(try JSONDecoder().decode(SoloCompassActivityState.self, from: data), state)
    }
}

#if targetEnvironment(simulator)
extension LiveActivityServiceTests {
    func testPinnedCheckReschedulesAndEndsWithoutDisplacingAnotherActivity() async throws {
        guard service.isEnabled, service.current == nil else { throw XCTSkip("Requires an idle simulator with Live Activities enabled") }
        let first = Date.now.addingTimeInterval(1800)
        let identifier = UUID().uuidString
        await service.syncCheck(id: identifier, date: first, reminder: false)
        let activity = try XCTUnwrap(service.current)
        XCTAssertEqual(activity.attributes.kind, .soloAgentHint)
        XCTAssertEqual(activity.content.state.checkDate, first)
        XCTAssertEqual(activity.content.staleDate, first)
        let second = first.addingTimeInterval(-600)
        await service.syncCheck(id: identifier, date: second, reminder: false)
        XCTAssertEqual(service.current?.id, activity.id)
        // ActivityKit may publish the new snapshot after update returns.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while service.current?.content.state.checkDate != second && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(service.current?.content.state.checkDate, second)
        XCTAssertEqual(service.current?.content.staleDate, second)
        var ended: String?
        let replacement = UUID().uuidString
        await service.syncCheck(id: replacement, date: second, reminder: true) { ended = $0 }
        XCTAssertEqual(ended, activity.id)
        XCTAssertNotEqual(service.current?.id, activity.id)
        XCTAssertEqual(service.current?.content.state.contextID, "check-" + replacement)
        await service.syncCheck(id: nil, date: nil, reminder: false)
        XCTAssertNil(service.current)
        await service.syncCheck(id: identifier, date: .distantPast, reminder: false)
        XCTAssertNil(service.current)
    }
}
#endif
