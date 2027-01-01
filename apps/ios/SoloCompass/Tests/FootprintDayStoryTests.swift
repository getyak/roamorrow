import CoreLocation
import MapKit
import XCTest
@testable import SoloCompass

final class FootprintDayStoryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_786_579_200)
    private let segment = UUID()

    private func point(_ seconds: Int, _ meters: Double, error: Double = 6, route: UUID? = nil,
                       mode: FootprintActivity? = nil) -> FootprintEntry {
        FootprintEntry(kind: .point, at: FootprintEntry.timestamp(start.addingTimeInterval(Double(seconds))),
                       latitude: 35 + meters / 111_000, longitude: 135, accuracy: error,
                       segment: route ?? segment, journeyActivity: mode)
    }

    private func story(_ entries: [FootprintEntry], gaps: Bool = true) -> FootprintDayStory {
        FootprintDayStory(day: FootprintDayStory.map(entries.sorted { $0.at < $1.at }),
                          interval: DateInterval(start: start, duration: 86_400), corrections: [:], allowGaps: gaps)
    }

    func testStopSummaryLeavesFixEvidenceInDetails() {
        var stop = FootprintDayStory.Moment(
            anchor: UUID(), kind: .visit, start: start, end: start.addingTimeInterval(19 * 60),
            location: CLLocationCoordinate2D(latitude: 35, longitude: 135), count: 2
        )
        let brief = String.localizedStringWithFormat(FootprintText.text("story.minutes"), 19)
        XCTAssertEqual(stop.subtitle(includingFixes: false), brief.replacingOccurrences(of: " ", with: "\u{00a0}"))
        XCTAssertEqual(stop.subtitle, brief + " · " + FootprintText.text("story.oneFix"))
        stop.count = 3
        let fixes = String.localizedStringWithFormat(FootprintText.text("story.fixes"), 2)
        XCTAssertEqual(stop.subtitle, brief + " · " + fixes)
        XCTAssertEqual(stop.subtitle(includingFixes: false), brief.replacingOccurrences(of: " ", with: "\u{00a0}"))
    }

    func testGapAndRestartNoiseAreSeparateFromDistanceAndVisits() throws {
        let first = (0...8).map { point(20 * $0, Double($0 * 22)) }
        let second = [point(2272, 2176), point(2292, 2200)]
        var visit = point(2293, 2252, error: 74)
        visit.kind = .visit
        let fixes = (0..<8).map { point(2300 + 300 * $0, Double(2200 + $0), route: UUID()) }
        let entries = first + second + [visit] + fixes
        let day = story(entries)
        XCTAssertEqual(day.gaps.count, 1)
        XCTAssertEqual(day.modes, [.walking, .movement])
        XCTAssertEqual(day.stopCount, 1)
        XCTAssertEqual(day.markers.first?.count, 9)
        XCTAssertNil(day.markers.first?.end)
        XCTAssertTrue(day.isolated.isEmpty)
        XCTAssertEqual(day.moments.map(\.id), story(entries).moments.map(\.id))
        let gap = try XCTUnwrap(day.moments.first { $0.kind == .gap })
        XCTAssertEqual(gap.distance, 2000, accuracy: 8)
        XCTAssertEqual(day.moments.filter { $0.kind != .gap }.reduce(0) { $0 + $1.distance }, 200, accuracy: 2)
        XCTAssertTrue(story(entries, gaps: false).gaps.isEmpty)
    }

    func testNoLineAcrossSilenceAndNoInventedGapWhileStationary() {
        let samples = [point(0, 0), point(10, 12), point(250, 812), point(270, 837), point(767, 860)]
        XCTAssertEqual(FootprintDayStory.map(samples).routeSamples.map(\.count), [2, 3])
        XCTAssertEqual(story(samples).gaps.count, 1)
        var hidden = samples[2]
        hidden.deleted = true
        let day = FootprintDayStory.map([samples[0], hidden, samples[3]])
        XCTAssertTrue(day.routeSamples.isEmpty)
        XCTAssertEqual(day.entries.count, 2)
    }

    func testConflictingVisitClippedToTodayAndNoConflictFromOneOutlier() {
        var stop = point(-120, 0)
        stop.kind = .visit
        stop.end = point(500, 0).at
        let entries = [stop, point(0, 150), point(5, 170)]
        XCTAssertFalse(story(entries).markers[0].uncertain)
        let day = story(entries + [point(25, 195)])
        XCTAssertEqual(day.markers[0].start, start)
        XCTAssertTrue(day.markers[0].uncertain)
    }

    func testClustersCannotWalkOrMergeAcrossAnExcursion() {
        let fixes = (0..<4).map { point(100 * $0, Double(20 * $0), route: UUID()) }
        XCTAssertEqual(story(fixes).markers.count, 2)
        XCTAssertEqual(story(fixes).stopCount, 0)
        let excursion = [point(0, 0, route: UUID()), point(40, 110), point(65, 135), point(100, 3, route: UUID())]
        XCTAssertEqual(story(excursion).isolated.count, 2)
    }

    func testGPSOnlyEvidenceAndCorrections() {
        func mode(_ meters: Double, error: Double = 5) -> FootprintActivity {
            story((0...7).map { point(20 * $0, Double($0) * meters, error: error) }).modes[0]
        }
        XCTAssertEqual(mode(16), .stroll)
        XCTAssertEqual(mode(26), .walking)
        XCTAssertEqual(mode(64), .movement)
        XCTAssertEqual(mode(240), .transit)
        XCTAssertEqual(mode(24, error: 54), .movement)
        let points = (0...5).map { point(20 * $0, Double($0 * 40), mode: .running) }
        XCTAssertEqual(story(points).modes, [.running])
        let corrected = FootprintDayStory.mode(points, corrections: [points[0].id.uuidString: .cycling])
        XCTAssertEqual(corrected.activity, .cycling)
        XCTAssertTrue(corrected.corrected)
    }

    func testSustainedChangeSharesOnlyBoundaryFix() {
        let samples = (0...7).map { point(20 * $0, Double($0 * 25), mode: $0 < 4 ? .hiking : .cycling) }
        let events = story(samples).moments
        XCTAssertEqual(events.map(\.kind), [.travel(.hiking), .travel(.cycling)])
        XCTAssertEqual(events.first?.end, events.last?.start)
        XCTAssertEqual(events.reduce(0) { $0 + $1.distance }, 175, accuracy: 1)
    }

    func testMotionNeedsFreshConsentScopedSignalAndRepeatedEvidence() throws {
        let signal = PassiveRecognition.Signal(mode: .running, at: start)
        XCTAssertNil(signal.value(at: start.addingTimeInterval(-1)))
        XCTAssertNil(signal.value(at: start.addingTimeInterval(121)))
        let ids = (0...5).map { _ in UUID() }
        var analysis = PassiveRecognition()
        func observe(_ index: Int, route: UUID) -> PassiveRecognition.Batch? {
            let date = start.addingTimeInterval(Double(index * 20))
            let sample = FootprintJourneyClassifier.Sample(
                at: date, latitude: 35 + Double(index * 55) / 111_000, longitude: 135, accuracy: 4,
                speed: 2.75, altitude: nil, verticalAccuracy: nil, motion: signal.value(at: date), place: nil)
            return analysis.observe(sample, id: ids[index], segment: route)
        }
        XCTAssertNil(observe(0, route: segment))
        XCTAssertNil(observe(1, route: segment))
        let batch = try XCTUnwrap(observe(2, route: segment))
        XCTAssertEqual(batch.activity, .running)
        XCTAssertEqual(batch.ids, [ids[1], ids[2]])
        XCTAssertEqual(observe(3, route: segment)?.ids, [ids[3]])
        XCTAssertNil(observe(4, route: UUID()))
        XCTAssertNil(observe(5, route: segment))
    }

    func testGPSModeChangesAndEditsAreLimitedToReplayLeg() throws {
        let foot = (0...6).map { point(20 * $0, Double($0 * 24)) }
        let car = (1...6).map { point(120 + 20 * $0, 144 + Double($0 * 240)) }
        let map = FootprintDayStory.map(foot + car)
        let timeline = FootprintDayStory(day: map, interval: DateInterval(start: start, duration: 3600),
                                         corrections: [foot[0].id.uuidString: .cycling], allowGaps: true)
        XCTAssertEqual(story(foot + car).moments.map(\.kind), [.travel(.walking), .travel(.transit)])
        XCTAssertEqual(timeline.moments.map(\.kind), [.travel(.cycling), .travel(.transit)])
        XCTAssertEqual(timeline.moments.map(\.corrected), [true, false])
        let trail = try XCTUnwrap(AtlasDay(map, story: timeline).overview.trails.first)
        let parts = timeline.strokes(trail)
        XCTAssertEqual(parts.map { $0.0 }, [.cycling, .transit])
        XCTAssertEqual(parts.map { $0.1.count }, [7, 7])
        let clipped = FootprintMapDay.Drawing.Trail(id: 0, coordinates: Array(trail.coordinates.suffix(3)),
                                                     isLatest: false, sourceRange: 10...12)
        XCTAssertEqual(timeline.strokes(clipped).map { $0.0 }, [.transit])
    }

    func testVenueSuggestionsNeedAccurateUnambiguousPublicVisit() throws {
        let coffee = FootprintLocalVenue(latitude: 35, longitude: 135, icon: .coffee)
        let park = FootprintLocalVenue(latitude: 35.00004, longitude: 135, icon: .outdoors)
        var visit = point(0, 2)
        visit.kind = .visit
        visit.end = point(600, 0).at
        XCTAssertEqual(FootprintLocalVenue.match(visit, in: [coffee]), .coffee)
        XCTAssertEqual(FootprintLocalVenue.match(visit, in: [park]), .outdoors)
        XCTAssertNil(FootprintLocalVenue.match(visit, in: [coffee, park]))
        XCTAssertNil(FootprintLocalVenue.match(point(0, 0, error: 75), in: [coffee]))
        func suggestion(_ memory: FootprintStopMemory?, privacy: FootprintPostcardPrivacy? = .init(places: []))
            -> FootprintStopIcon? {
            let events = FootprintDayStory(day: FootprintDayStory.map([visit]),
                                           interval: DateInterval(start: start, duration: 3600),
                                           corrections: [:], allowGaps: true, venues: [coffee], memory: memory, privacy: privacy)
            return events.markers.first?.visit?.suggestedStopIcon
        }
        XCTAssertNil(suggestion(nil))
        XCTAssertEqual(suggestion(.init()), .coffee)
        XCTAssertNil(suggestion(.init(), privacy: nil))
        let area = try XCTUnwrap(FootprintPostcardPrivacy.Place(id: UUID(), coordinate: XCTUnwrap(visit.coordinate)))
        XCTAssertNil(suggestion(.init(), privacy: .init(places: [area])))
        var skipped = FootprintStopMemory()
        skipped.skip(visit.id)
        XCTAssertNil(suggestion(skipped))
    }

    func testDriftFilterAndLocalActivityEvidenceRespectManualJourney() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try FootprintDisk(scope: "local", directory: directory)
        let first = point(60, 0)
        XCTAssertTrue(try disk.save(first))
        XCTAssertNil(try disk.trackPointForInsertion(point(90, 3), suppressDrift: true))
        XCTAssertNotNil(try disk.trackPointForInsertion(point(90, 3)))
        XCTAssertNotNil(try disk.trackPointForInsertion(point(90, 18), suppressDrift: true))
        let second = point(120, 25)
        XCTAssertTrue(try disk.save(second))
        XCTAssertTrue(try disk.saveJourneyEvidence(.hiking, from: first.date, through: first.date))
        XCTAssertTrue(try disk.savePassiveEvidence(.walking, ids: [first.id, second.id]))
        let saved = try FootprintDisk.history(at: disk.url, includePhotos: false)
        XCTAssertEqual(saved.compactMap(\.journeyActivity), [.hiking, .walking])
        XCTAssertEqual(try JSONEncoder().encode(saved).count, try JSONEncoder().encode([first, second]).count)
        try disk.setActivityCorrection(.cycling, eventID: second.id.uuidString)
        XCTAssertEqual(try FootprintDisk.activityCorrections(at: disk.url)[second.id.uuidString], .cycling)
    }

    func testCoarseDepartureWakesButIsNeverSavedAndLowPowerLimitsSampling() {
        func fix(_ second: Double, _ accuracy: Double, _ speed: Double) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 35, longitude: 135), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: -1, course: 0, courseAccuracy: 1,
                       speed: speed, speedAccuracy: 0.4, timestamp: start.addingTimeInterval(second))
        }
        var sampling = PassiveSampling()
        sampling.observe(fix(0, 6, 0))
        sampling.observe(fix(160, 6, 0))
        XCTAssertTrue(sampling.resting)
        let departure = fix(180, 90, 1.2)
        sampling.observe(departure)
        XCTAssertFalse(sampling.resting)
        XCTAssertFalse(PassiveSampling.useful(departure, after: nil, now: departure.timestamp))
        sampling.observe(fix(195, 7, 1.3))
        XCTAssertEqual(sampling.distanceFilter(lowPower: false), 13)
        XCTAssertEqual(sampling.distanceFilter(lowPower: true), 32)
        sampling.observe(fix(205, 8, 12))
        XCTAssertEqual(sampling.distanceFilter(lowPower: false), 26)
    }
}

extension FootprintDayStoryTests {
    func testFourMinuteGapInEveryReader() {
        let points = [point(0, 0), point(20, 20), point(260, 320), point(280, 340)]
        let map = FootprintDayStory.map(points)
        XCTAssertEqual(map.routes.map(\.count), [2, 2])
        let history = FootprintHistory(entries: points).select(.init())
        XCTAssertEqual(history.map.routeSamples, map.routeSamples)
        XCTAssertEqual(FootprintReview(entries: points, now: start.addingTimeInterval(86_400)).yesterdayGaps.count, 1)
        XCTAssertFalse(point(180, 300).breaksRoute(from: points[0]))
        XCTAssertTrue(point(181, 300).breaksRoute(from: points[0]))
        XCTAssertFalse(point(240, 90).breaksRoute(from: points[0]))
        XCTAssertFalse(point(240, 150, error: 45).breaksRoute(from: point(0, 0, error: 45)))
    }

    func testVertexSurvivesBothBudgetsWithSourceIndices() throws {
        let entries = (0...1024).map { i -> FootprintEntry in
            var entry = point(i * 3, Double(min(i, 512) * 3))
            entry.longitude = 135 + Double(max(0, i - 512)) / 30_000
            return entry
        }
        let map = FootprintMapDay(entries: entries)
        for drawing in [map.drawing(in: .world), AtlasDay(map).overview] {
            let line = try XCTUnwrap(drawing.trails.first)
            let indices = try XCTUnwrap(line.sourceIndices)
            XCTAssertTrue(indices.contains(512))
            XCTAssertEqual(indices, indices.sorted())
            XCTAssertEqual(line.coordinates.map(\.latitude), indices.compactMap { entries[$0].latitude })
        }
    }

    func testDriftOnlyAffectsRenderingAndKeepsPreciseReturn() throws {
        let fixes = [point(0, 0), point(10, 35, error: 40), point(20, 2), point(30, 35), point(40, 2)]
        let map = FootprintMapDay(entries: fixes)
        XCTAssertEqual(map.recordedSegments.first, fixes)
        XCTAssertEqual(map.drawing(in: .world).trails.first?.sourceIndices, [0, 2, 3, 4])
        var photo = fixes[1]
        photo.kind = .photo
        photo.id = UUID()
        XCTAssertEqual(AtlasDay(FootprintMapDay(entries: fixes + [photo])).overview.trails.first?.sourceIndices, [0, 1, 2, 3, 4])
    }
}

extension FootprintDayStoryTests {
    func testRestartBeyondBothErrorCirclesIsVisibleButNeverTravelled() {
        let other = UUID()
        let samples = [point(0, 0), point(15, 20), point(85, 90, route: other), point(100, 110, route: other)]
        let day = story(samples)
        XCTAssertEqual(day.gaps.count, 1)
        XCTAssertEqual(day.moments.filter { $0.kind == .gap }.count, 1)
        XCTAssertEqual(day.moments.filter { $0.kind != .gap }.reduce(0) { $0 + $1.distance }, 40, accuracy: 1)
        let map = FootprintDayStory.map(samples)
        XCTAssertEqual(map.routeSamples.map(\.count), [2, 2])
        XCTAssertEqual(AtlasDay(map, story: day).overview.trails.count, 2)
        XCTAssertNil(FootprintReplay(day: map, date: start).position(at: point(50, 0).at))
        XCTAssertTrue(story(samples, gaps: false).gaps.isEmpty)
        XCTAssertTrue(story([point(0, 0), point(60, 20, route: other)]).gaps.isEmpty)
        XCTAssertTrue(story([point(0, 0, error: 30), point(60, 75, error: 30, route: other)]).gaps.isEmpty)
        XCTAssertTrue(story([point(0, 0), point(1, 400, route: other)]).gaps.isEmpty)
        XCTAssertTrue(story([point(0, 0), point(0, 70, route: other)]).gaps.isEmpty)
    }

    func testLocalGuideBecomesRealTrailWhenMissingSamplesArrive() throws {
        let a = point(0, 0)
        let b = point(300, 420)
        let initial = story([a, b])
        XCTAssertEqual(try XCTUnwrap(initial.gaps.first).style, .dots)
        XCTAssertTrue(initial.modes.isEmpty)
        let backfill = [point(100, 130), point(200, 290)]
        let updated = story([b, a] + backfill)
        XCTAssertTrue(updated.gaps.isEmpty)
        XCTAssertFalse(updated.moments.contains { $0.kind == .gap })
        XCTAssertEqual(updated.modes.count, 1)
        // Overlapping data from a second device must not introduce a phantom gap.
        let extra = point(50, 450, route: UUID())
        XCTAssertTrue(story([a, extra, b] + backfill).gaps.isEmpty)
    }

    func testLongSilenceNeedsReliableCompletedStayAtOriginForDots() throws {
        let a = point(0, 0, error: 22)
        let b = point(3200, 450, error: 27, route: UUID())
        var stop = point(-300, 8, error: 35)
        stop.kind = .visit
        func gap(_ visit: FootprintEntry) throws -> FootprintDayStory.Gap {
            try XCTUnwrap(story([visit, a, b]).gaps.first)
        }
        XCTAssertEqual(try gap(stop).style, .ends)
        stop.end = point(3000, 0).at
        let result = try gap(stop)
        XCTAssertEqual(result.style, .dots)
        XCTAssertEqual(result.moment.start, a.date)
        XCTAssertEqual(result.moment.end, b.date)
        XCTAssertEqual(result.moment.distance, 450, accuracy: 2)
        stop.accuracy = 80
        XCTAssertEqual(try gap(stop).style, .ends)
        stop.accuracy = 10
        stop.latitude = b.latitude
        XCTAssertEqual(try gap(stop).style, .ends)
        XCTAssertEqual(try XCTUnwrap(story([a, point(300, 1100)]).gaps.first).style, .ends)
        XCTAssertEqual(try XCTUnwrap(story([a, point(300, 450, error: 75)]).gaps.first).style, .ends)
    }

    func testDotsAreLegibleBelowOldCutoffAndOpenMiddleIsNotTappable() throws {
        let size = CGSize(width: 390, height: 840)
        func mark(_ meters: Double, _ width: Double) throws -> AtlasGapMark {
            let gap = try XCTUnwrap(story([point(0, 0), point(300, meters)]).gaps.first)
            return try XCTUnwrap(AtlasGapMark(gap: gap, start: .zero, finish: CGPoint(x: width, y: 0), size: size))
        }
        let short = try mark(300, 32)
        XCTAssertEqual(short.dots.count, 3)
        XCTAssertEqual(short.distance(to: CGPoint(x: 16, y: 0)), 0, accuracy: 0.1)
        let long = try mark(1000, 200)
        XCTAssertGreaterThan(long.distance(to: CGPoint(x: 100, y: 0)), 18)
        XCTAssertLessThan(long.distance(to: CGPoint(x: 32, y: 0)), 1)
        let zoom = try mark(300, 1_000_000)
        XCTAssertLessThan(zoom.dots.count, 60)
        XCTAssertNil(AtlasGapMark(gap: short.gap, start: .zero, finish: CGPoint(x: 5, y: 0), size: size))
        XCTAssertNil(AtlasGapMark(gap: long.gap, start: CGPoint(x: -500, y: 300),
                                  finish: CGPoint(x: 500, y: 300), size: size))
    }

    func testWrappedGapNeverSpansWholeMap() throws {
        let gap = try XCTUnwrap(story([point(0, 0), point(300, 360)]).gaps.first)
        let size = CGSize(width: 390, height: 840)
        let view = FootprintPostcardViewport(center: MKMapPoint(x: 0, y: 0), span: MKMapSize.world.width)
        let copies = view.edges(CGPoint(x: 16, y: 300), CGPoint(x: 374, y: 300), width: size.width)
        let marks = copies.compactMap { AtlasGapMark(gap: gap, start: $0.0, finish: $0.1, size: size) }
        XCTAssertEqual(marks.count, 2)
        XCTAssertTrue(marks.allSatisfy { $0.distance(to: CGPoint(x: 195, y: 300)) > 150 })
    }
}

extension FootprintDayStoryTests {
    func testDottedEndBesideRecordedLineRespectsNearestVisibleInk() throws {
        let gap = try XCTUnwrap(story([point(0, 0), point(7_200, 245)]).gaps.first)
        let mark = try XCTUnwrap(AtlasGapMark(gap: gap, start: CGPoint(x: 10, y: 100),
                                              finish: CGPoint(x: 110, y: 100), size: CGSize(width: 390, height: 840)))
        // A recorded east-west stroke passes 12 points above a fading dot.
        func hit(_ x: CGFloat, _ y: CGFloat) -> UUID? {
            AtlasGapMark.hit(CGPoint(x: x, y: y), in: [mark]) { radius in abs(y - 88) < radius }?.id
        }
        XCTAssertEqual(hit(26, 96), gap.id)
        XCTAssertNil(hit(26, 89))
        XCTAssertNil(hit(60, 100))
        XCTAssertNil(hit(26, 125))
    }
}
