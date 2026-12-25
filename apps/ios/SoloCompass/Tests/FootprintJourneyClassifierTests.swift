import XCTest
@testable import SoloCompass

final class FootprintJourneyClassifierTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_786_579_200)

    func testAccurateStationaryClusterConfirmsAnUnnamedStopAtZeroCoordinates() {
        var classifier = FootprintJourneyClassifier()
        XCTAssertEqual(classifier.observe(sample(0))?.stage, .unknown)
        XCTAssertEqual(classifier.observe(sample(30, east: 6))?.stage, .unknown)
        let stop = classifier.observe(sample(60, east: -4))
        XCTAssertEqual(stop, .init(stage: .stop, startedAt: start))
    }

    func testCafeRequiresContinuedPlaceEvidenceAndDwell() {
        var classifier = FootprintJourneyClassifier()
        XCTAssertEqual(classifier.observe(sample(0, speed: 0, place: .cafe))?.stage, .unknown)
        XCTAssertEqual(classifier.observe(sample(30, east: 4, place: .cafe))?.stage, .unknown)
        XCTAssertEqual(classifier.observe(sample(60, east: 2, place: .cafe))?.stage, .unknown)
        XCTAssertEqual(classifier.observe(sample(90, east: 5, place: .cafe))?.stage, .cafe)

        var passing = FootprintJourneyClassifier()
        _ = passing.observe(sample(0, place: .cafe))
        _ = passing.observe(sample(30, east: 2))
        _ = passing.observe(sample(60, east: 4))
        XCTAssertEqual(passing.observe(sample(90, east: 2))?.stage, .stop)
    }

    func testWalkingPastCafeAndStationaryInParkDoNotAdoptVenueStage() {
        var walking = FootprintJourneyClassifier()
        _ = walking.observe(sample(0, speed: 1.2, place: .cafe))
        _ = walking.observe(sample(15, east: 18, speed: 1.2, place: .cafe))
        XCTAssertEqual(walking.observe(sample(30, east: 36, speed: 1.2, place: .cafe))?.stage, .walking)

        var stationary = FootprintJourneyClassifier()
        _ = stationary.observe(sample(0, motion: .stationary, place: .park))
        _ = stationary.observe(sample(35, motion: .stationary, place: .park))
        XCTAssertEqual(stationary.observe(sample(70, motion: .stationary, place: .park))?.stage, .stop)
    }

    func testClusterCannotDriftAndSparseOrPoorFixesDoNotCountAsDwell() {
        var drifting = FootprintJourneyClassifier()
        for index in 0...5 {
            let observation = drifting.observe(sample(index * 30, east: Double(index) * 7))
            XCTAssertNotEqual(observation?.stage, .stop)
        }

        var sparse = FootprintJourneyClassifier()
        _ = sparse.observe(sample(0, place: .cafe))
        _ = sparse.observe(sample(45, place: .cafe))
        XCTAssertNil(sparse.observe(sample(90, accuracy: 80, place: .cafe)))
        XCTAssertEqual(sparse.observe(sample(165, place: .cafe))?.stage, .unknown)
        XCTAssertEqual(sparse.observe(sample(205, place: .cafe))?.stage, .unknown)
        let cafe = sparse.observe(sample(255, place: .cafe))
        XCTAssertEqual(cafe, .init(stage: .cafe, startedAt: start.addingTimeInterval(165)))
    }

    func testEstablishedCafeBecomesUnsupportedAfterGapUntilMovementIsConfirmed() {
        var classifier = FootprintJourneyClassifier()
        _ = classifier.observe(sample(0, place: .cafe))
        _ = classifier.observe(sample(45, place: .cafe))
        let cafe = classifier.observe(sample(90, place: .cafe))
        XCTAssertEqual(cafe?.stage, .cafe)
        XCTAssertTrue(classifier.lastObservationSupportsState)

        XCTAssertEqual(classifier.observe(sample(250, place: .cafe)), cafe)
        XCTAssertFalse(classifier.lastObservationSupportsState)
        XCTAssertEqual(classifier.observe(sample(265, east: 18, speed: 1.2, motion: .walking)), cafe)
        XCTAssertFalse(classifier.lastObservationSupportsState)
        let walking = classifier.observe(sample(280, east: 36, speed: 1.2, motion: .walking))
        XCTAssertEqual(walking, .init(stage: .walking, startedAt: start.addingTimeInterval(265)))
        XCTAssertTrue(classifier.lastObservationSupportsState)
    }

    func testRestoredCafeStartsFreshAfterReconfirmationAtSamePlace() {
        let cafe = FootprintJourneyClassifier.State(stage: .cafe, startedAt: start)
        var classifier = FootprintJourneyClassifier(restoring: cafe)
        XCTAssertEqual(classifier.observe(sample(250, place: .cafe)), cafe)
        XCTAssertFalse(classifier.lastObservationSupportsState)
        XCTAssertEqual(classifier.observe(sample(295, place: .cafe)), cafe)
        XCTAssertFalse(classifier.lastObservationSupportsState)
        XCTAssertEqual(classifier.observe(sample(340, place: .cafe)),
                       .init(stage: .cafe, startedAt: start.addingTimeInterval(250)))
        XCTAssertTrue(classifier.lastObservationSupportsState)
    }

    func testSustainedSlowMovementSeparatesStrollFromWalkingAndPark() {
        var classifier = FootprintJourneyClassifier()
        _ = classifier.observe(sample(0, speed: 0.65, motion: .walking))
        _ = classifier.observe(sample(20, east: 13, speed: 0.65, motion: .walking))
        _ = classifier.observe(sample(40, east: 26, speed: 0.65, motion: .walking))
        XCTAssertEqual(classifier.observe(sample(60, east: 39, speed: 0.65, motion: .walking))?.stage, .stroll)
        XCTAssertEqual(classifier.observe(sample(80, east: 58, speed: 0.95, motion: .walking))?.stage, .stroll)

        _ = classifier.observe(sample(100, east: 84, speed: 1.3, motion: .walking, place: .park))
        _ = classifier.observe(sample(116, east: 105, speed: 1.3, motion: .walking, place: .park))
        _ = classifier.observe(sample(132, east: 126, speed: 1.3, motion: .walking, place: .park))
        XCTAssertEqual(classifier.observe(sample(148, east: 147, speed: 1.3, motion: .walking, place: .park))?.stage,
                       .park)
    }

    func testBriefVehicleSignalCannotReplaceStableWalking() {
        var classifier = FootprintJourneyClassifier()
        _ = classifier.observe(sample(0, speed: 1.2))
        _ = classifier.observe(sample(15, east: 18, speed: 1.2))
        let walking = classifier.observe(sample(30, east: 36, speed: 1.2))
        XCTAssertEqual(walking?.stage, .walking)
        XCTAssertTrue(classifier.lastObservationSupportsState)
        XCTAssertEqual(classifier.observe(sample(45, east: 126, speed: 6, motion: .automotive)), walking)
        XCTAssertFalse(classifier.lastObservationSupportsState)
        XCTAssertEqual(classifier.observe(sample(60, east: 144, speed: 1.2, motion: .walking)), walking)
        XCTAssertTrue(classifier.lastObservationSupportsState)
    }

    func testBoatNeedsAContinuousWaterPathAndNoWheeledMotion() {
        var boat = FootprintJourneyClassifier()
        var bridge = FootprintJourneyClassifier()
        var shoreline = FootprintJourneyClassifier()
        for index in 0...3 {
            let elapsed = index * 30
            let distance = Double(elapsed) * 4
            let openWater = boat.observe(sample(elapsed, east: distance, speed: 4, place: .water))
            XCTAssertEqual(openWater?.stage, index == 3 ? .boat : .unknown)
            let wheeled = bridge.observe(sample(elapsed, east: distance, speed: 4, motion: .automotive, place: .water))
            XCTAssertNotEqual(wheeled?.stage, .boat)
            let intermittent = shoreline.observe(sample(elapsed, east: distance, speed: 4,
                                                         place: index.isMultiple(of: 2) ? .water : nil))
            XCTAssertNotEqual(intermittent?.stage, .boat)
        }
    }

    func testFlightNeedsSustainedAccuratelyMeasuredAltitudeAndDisplacement() {
        var plane = FootprintJourneyClassifier()
        var highSpeedGround = FootprintJourneyClassifier()
        var inaccurateAltitude = FootprintJourneyClassifier()
        var spuriousSpeed = FootprintJourneyClassifier()
        for index in 0...3 {
            let elapsed = index * 30
            let distance = Double(elapsed) * 155
            let flying = plane.observe(sample(elapsed, east: distance, speed: 155, altitude: 3_500,
                                              verticalAccuracy: 15))
            XCTAssertEqual(flying?.stage, index == 3 ? .flight : .unknown)

            let train = highSpeedGround.observe(sample(elapsed, east: distance, speed: 155, altitude: 975,
                                                        verticalAccuracy: 15, place: .airport))
            XCTAssertEqual(train?.stage, index == 3 ? .transit : .unknown)

            let imprecise = inaccurateAltitude.observe(sample(elapsed, east: distance, speed: 155, altitude: 3_500,
                                                               verticalAccuracy: 150))
            XCTAssertNotEqual(imprecise?.stage, .flight)

            let jumpInSpeed = spuriousSpeed.observe(sample(elapsed, east: Double(elapsed), speed: 155,
                                                          altitude: 3_500, verticalAccuracy: 15))
            XCTAssertNotEqual(jumpInSpeed?.stage, .flight)
        }
    }

    func testAccurateSustainedClimbCanConfirmFlightBelowCruiseAltitude() {
        var classifier = FootprintJourneyClassifier()
        var result: FootprintJourneyClassifier.State?
        for index in 0...3 {
            let elapsed = index * 30
            result = classifier.observe(sample(elapsed, east: Double(elapsed) * 155, altitude: 1_050 + Double(elapsed) * 6,
                                               verticalAccuracy: 15))
        }
        XCTAssertEqual(result?.stage, .flight)
    }

    func testOscillatingAltitudeDoesNotConfirmClimb() {
        var classifier = FootprintJourneyClassifier()
        for index in 0...5 {
            let elapsed = index * 30
            let altitude = index.isMultiple(of: 2) ? 1_000.0 : 1_250
            let state = classifier.observe(sample(elapsed, east: Double(elapsed) * 155, speed: 155,
                                                  altitude: altitude, verticalAccuracy: 15))
            XCTAssertNotEqual(state?.stage, .flight)
        }
    }

    func testRestoringStableStageDoesNotRestorePendingEvidenceOrAcceptOldFixes() throws {
        let stable = FootprintJourneyClassifier.State(stage: .walking, startedAt: start.addingTimeInterval(20))
        let saved = try JSONEncoder().encode(stable)
        var classifier = FootprintJourneyClassifier(
            restoring: try JSONDecoder().decode(FootprintJourneyClassifier.State.self, from: saved)
        )
        XCTAssertNil(classifier.observe(sample(19)))
        XCTAssertEqual(classifier.observe(sample(100, place: .cafe)), stable)
        XCTAssertNil(classifier.observe(sample(100, place: .cafe)))
        XCTAssertNil(classifier.observe(sample(150, east: .infinity)))
        XCTAssertEqual(classifier.observe(sample(145, place: .cafe)), stable)
        XCTAssertEqual(classifier.observe(sample(190, place: .cafe))?.stage, .cafe)
    }

    func testSustainedRunningMotionConfirmsRunning() {
        var classifier = FootprintJourneyClassifier()
        _ = classifier.observe(sample(0, speed: 2.8, motion: .running))
        _ = classifier.observe(sample(20, east: 56, speed: 2.8, motion: .running))
        XCTAssertEqual(classifier.observe(sample(40, east: 112, speed: 2.8, motion: .running))?.stage, .running)
    }

    func testBriefRunningSignalCannotReplaceStableWalking() {
        var classifier = FootprintJourneyClassifier()
        _ = classifier.observe(sample(0, speed: 1.2, motion: .walking))
        _ = classifier.observe(sample(15, east: 18, speed: 1.2, motion: .walking))
        let walking = classifier.observe(sample(30, east: 36, speed: 1.2, motion: .walking))
        XCTAssertEqual(walking?.stage, .walking)
        XCTAssertEqual(classifier.observe(sample(45, east: 78, speed: 2.8, motion: .running))?.stage, .walking)
        XCTAssertFalse(classifier.lastObservationSupportsState)
    }

    func testCyclingMotionConfirmsCyclingWhileFastRidingRemainsTransit() {
        var bike = FootprintJourneyClassifier()
        _ = bike.observe(sample(0, speed: 4, motion: .cycling))
        _ = bike.observe(sample(30, east: 120, speed: 4, motion: .cycling))
        XCTAssertEqual(bike.observe(sample(60, east: 240, speed: 4, motion: .cycling))?.stage, .cycling)

        var fast = FootprintJourneyClassifier()
        for index in 0...3 {
            let elapsed = index * 30
            let state = fast.observe(sample(elapsed, east: Double(elapsed) * 12, speed: 12, motion: .cycling))
            XCTAssertNotEqual(state?.stage, .cycling)
        }
    }

    func testSustainedAscentAtFootPaceConfirmsHiking() {
        var classifier = FootprintJourneyClassifier()
        var stage: FootprintWalkActivityStage?
        for index in 0...7 {
            let elapsed = index * 30
            stage = classifier.observe(sample(elapsed, east: Double(elapsed) * 1.2, accuracy: 8,
                                              speed: 1.2, altitude: 1_200 + Double(index) * 5,
                                              verticalAccuracy: 8, motion: .walking))?.stage
        }
        XCTAssertEqual(stage, .hiking)
    }

    func testFlatWalkingOrUnreliableAltitudeDoesNotConfirmHiking() {
        var flat = FootprintJourneyClassifier()
        var imprecise = FootprintJourneyClassifier()
        for index in 0...7 {
            let elapsed = index * 30
            let flatState = flat.observe(sample(elapsed, east: Double(elapsed) * 1.2, accuracy: 8,
                                                speed: 1.2, altitude: 1_200, verticalAccuracy: 8,
                                                motion: .walking))
            XCTAssertNotEqual(flatState?.stage, .hiking)
            let impreciseState = imprecise.observe(sample(elapsed, east: Double(elapsed) * 1.2, accuracy: 8,
                                                          speed: 1.2, altitude: 1_200 + Double(index) * 8,
                                                          verticalAccuracy: 50, motion: .walking))
            XCTAssertNotEqual(impreciseState?.stage, .hiking)
        }
    }

    func testShadowLogIsBoundedAndRoundTripsWithoutCoordinates() throws {
        var log = FootprintStateShadowLog()
        for index in 0..<(FootprintStateShadowLog.capacity + 5) {
            log.record(.init(at: start.addingTimeInterval(Double(index)),
                             stage: index.isMultiple(of: 2) ? .walking : .running,
                             motion: "walking", speedMetersPerSecond: 1.2, horizontalAccuracyMeters: 6))
        }
        XCTAssertEqual(log.entries.count, FootprintStateShadowLog.capacity)
        XCTAssertEqual(log.entries.first?.at, start.addingTimeInterval(5))
        XCTAssertEqual(FootprintStateShadowLog.decode(log.encoded()), log)
        XCTAssertEqual(FootprintStateShadowLog.decode(nil).entries, [])
        XCTAssertEqual(FootprintStateShadowLog.decode(Data("corrupt".utf8)).entries, [])
    }

    private func sample(_ seconds: Int, east: Double = 0, accuracy: Double = 7, speed: Double? = nil,
                        altitude: Double? = nil, verticalAccuracy: Double? = nil,
                        motion: FootprintJourneyClassifier.Motion? = nil, place: FootprintJourneyClassifier.Place? = nil)
        -> FootprintJourneyClassifier.Sample {
        .init(at: start.addingTimeInterval(Double(seconds)), latitude: 0, longitude: east / 111_195,
              accuracy: accuracy, speed: speed, altitude: altitude, verticalAccuracy: verticalAccuracy,
              motion: motion, place: place)
    }
}
