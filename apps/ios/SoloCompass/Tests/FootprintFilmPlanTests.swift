import XCTest
@testable import SoloCompass

final class FootprintFilmPlanTests: XCTestCase {
    private let copy = FootprintFilmCopy(language: .zhHans, strings: [:])
    private let dayStart = ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!

    private func interval(_ start: TimeInterval, _ duration: TimeInterval) -> DateInterval {
        DateInterval(start: dayStart.addingTimeInterval(start), duration: duration)
    }

    private func j01Events() -> [FootprintFilmRawEvent] {
        [
            .init(token: "a", action: .walk, evidence: .observed, knownDuration: 720,
                  interval: interval(8 * 3600, 720)),
            .init(token: "b", action: .cafePause, canConfirmSip: true, evidence: .confirmed,
                  knownDuration: 2520, interval: interval(8 * 3600 + 720, 2520),
                  coordinate: .init(latitude: 31.232, longitude: 121.477), isVisit: true, isCafeVisit: true),
            .init(token: "c", action: .run, evidence: .observed, knownDuration: 720,
                  interval: interval(8 * 3600 + 3240, 720)),
            .init(token: "d", action: .stroll, evidence: .confirmed, knownDuration: 840,
                  interval: interval(8 * 3600 + 3960, 840))
        ]
    }

    private func routeSource(samples: [FootprintFilmRouteSample]? = nil) -> FootprintFilmRouteSource {
        let startAt = Int64((dayStart.timeIntervalSince1970 + 8 * 3600) * 1000)
        let totalMs: Int64 = 4800 * 1000
        let samples = samples ?? (0...120).map { index in
            let t = Double(index) / 120.0
            let x = 0 + t * 760
            let y = 240 * sin(t * Double.pi * 1.4) + 220 * t
            return FootprintFilmRouteSample(x: x, y: y, at: startAt + Int64(Double(totalMs) * t))
        }
        return FootprintFilmRouteSource(
            projection: FootprintFilmLocalProjection.make(origin: .init(latitude: 0, longitude: 0)),
            segments: [.init(samples: samples)],
            baseExclusions: [
                FootprintFilmRouteExclusion(x: samples.first?.x ?? 0, y: samples.first?.y ?? 0, radius: 180),
                FootprintFilmRouteExclusion(x: samples.last?.x ?? 0, y: samples.last?.y ?? 0, radius: 180)
            ], privacyReady: true)
    }

    private func makeSource(events: [FootprintFilmRawEvent], route: FootprintFilmRouteSource = .unavailable) -> FootprintFilmSource {
        FootprintFilmSource(events: events, routeSource: route, copy: copy)
    }

    private func date(_ absolute: TimeInterval) -> Date {
        dayStart.addingTimeInterval(absolute)
    }

    func testJ01BothModesShareFactsTimingAndSummary() throws {
        let source = makeSource(events: j01Events(), route: routeSource())
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        let stage = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: draft, requestedRoute: false))
        XCTAssertEqual(stage.plan.mode, .stage)
        XCTAssertNil(stage.plan.route)
        XCTAssertTrue(stage.routeAvailable)
        XCTAssertEqual(stage.plan.summary.totalSeconds ?? 0, 4800, accuracy: 0.01)
        XCTAssertEqual(stage.plan.summary.text, "4 个片段 · 1 小时 20 分钟")
        XCTAssertEqual(stage.plan.shots.count, 5)
        XCTAssertEqual(stage.plan.shots.map(\.captionTitle), ["步行", "喝杯咖啡", "跑步", "散步", "这一天"])
        XCTAssertEqual(stage.plan.shots.map(\.captionDetail), ["12 分钟", "停留 42 分钟", "12 分钟", "14 分钟", "4 个片段 · 1 小时 20 分钟"])
        XCTAssertEqual(stage.plan.shots.map(\.action), [.walk, .sip, .run, .stroll, .sip])
        XCTAssertEqual(stage.plan.focusEventIndex, 1)
        XCTAssertEqual(stage.plan.finaleGesture, .raiseCup)
        XCTAssertEqual(stage.plan.fps, 30)
        XCTAssertEqual(stage.plan.width, 1080)
        XCTAssertEqual(stage.plan.height, 1920)
        var expectedStart = 0
        for (index, shot) in stage.plan.shots.enumerated() {
            XCTAssertEqual(shot.index, index)
            XCTAssertEqual(shot.frames.lowerBound, expectedStart)
            XCTAssertGreaterThan(shot.frames.count, 0)
            expectedStart = shot.frames.upperBound
        }
        XCTAssertEqual(stage.plan.totalFrames, expectedStart)
        XCTAssertEqual(stage.plan.totalFrames, Int(stage.plan.duration * 30 + 0.5), accuracy: 1)
        XCTAssertTrue(stage.plan.shots[1].frames.contains(stage.plan.posterFrame))
        XCTAssertNil(stage.plan.shots[0].routeRunIndex)

        draft.includesRoute = true
        let route = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: draft, requestedRoute: true))
        XCTAssertEqual(route.plan.mode, .route)
        XCTAssertNotNil(route.plan.route)
        XCTAssertEqual(route.plan.summary, stage.plan.summary)
        XCTAssertEqual(route.plan.shots.map(\.captionTitle), stage.plan.shots.map(\.captionTitle))
        XCTAssertEqual(route.plan.shots.map(\.captionDetail), stage.plan.shots.map(\.captionDetail))
        XCTAssertEqual(route.plan.seed, stage.plan.seed)
        XCTAssertEqual(route.plan.totalFrames, stage.plan.totalFrames)
        XCTAssertNotNil(route.plan.overviewMarkerRunIndex)
        XCTAssertNotNil(route.plan.shots[0].routeRunIndex)
        XCTAssertNotNil(route.plan.shots[2].routeRunIndex)
        XCTAssertNotNil(route.plan.shots[3].routeRunIndex)
        let walk = route.plan.shots[0]
        let run = route.plan.shots[2]
        XCTAssertLessThan(walk.routeStart ?? 1, walk.routeEnd ?? 0)
        XCTAssertLessThan(run.routeStart ?? 1, run.routeEnd ?? 0)
    }

    func testStagePlanIgnoresHiddenDifferencesButRouteGeometryDoesNotLeakThem() throws {
        let visible = j01Events()
        let earth = 6_371_008.8
        let hiddenVisit = FootprintFilmRawEvent(
            token: "hidden-visit", action: .cafePause, canConfirmSip: true, evidence: .confirmed,
            knownDuration: 1200, interval: interval(10 * 3600, 1200),
            coordinate: .init(latitude: 300.0 / earth * 180 / .pi, longitude: 304.0 / earth * 180 / .pi),
            isVisit: true, isCafeVisit: true)
        let visibleSource = makeSource(events: visible, route: routeSource())
        let hiddenSource = makeSource(events: visible + [hiddenVisit], route: routeSource())
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        var hiddenDraft = draft
        hiddenDraft.edits["hidden-visit"] = .init(hidden: true)
        let visiblePlan = try XCTUnwrap(FootprintFilmPlanner.build(source: visibleSource, draft: draft, requestedRoute: false))
        let hiddenPlan = try XCTUnwrap(FootprintFilmPlanner.build(source: hiddenSource, draft: hiddenDraft, requestedRoute: false))
        XCTAssertEqual(visiblePlan.plan, hiddenPlan.plan)
        XCTAssertEqual(visiblePlan.plan.summary, hiddenPlan.plan.summary)
        XCTAssertNil(hiddenPlan.plan.route)

        // Route mode clips near the hidden place without changing visible copy or stats.
        hiddenDraft.includesRoute = true
        draft.includesRoute = true
        let hiddenRoute = try XCTUnwrap(FootprintFilmPlanner.build(source: hiddenSource, draft: hiddenDraft, requestedRoute: true))
        let visibleRoute = try XCTUnwrap(FootprintFilmPlanner.build(source: visibleSource, draft: draft, requestedRoute: true))
        XCTAssertEqual(hiddenRoute.plan.summary, visibleRoute.plan.summary)
        XCTAssertEqual(hiddenRoute.plan.shots.map(\.captionTitle), visibleRoute.plan.shots.map(\.captionTitle))
        XCTAssertNotEqual(hiddenRoute.plan.route, visibleRoute.plan.route)
    }

    func testSingleVisitWithoutEndNeverInventsDurationAndStillPlays() throws {
        let visit = FootprintFilmRawEvent(
            token: "visit", action: .cafePause, canConfirmSip: true, evidence: .observed,
            knownDuration: nil, interval: nil,
            coordinate: .init(latitude: 31.23, longitude: 121.47), isVisit: true, isCafeVisit: true)
        let result = try XCTUnwrap(FootprintFilmPlanner.build(source: makeSource(events: [visit]),
                                                             draft: FootprintFilmDraftState(), requestedRoute: false))
        XCTAssertEqual(result.plan.shots.map(\.captionTitle), ["咖啡馆", "这一天"])
        XCTAssertNil(result.plan.shots[0].captionDetail)
        XCTAssertNil(result.plan.summary.totalSeconds)
        XCTAssertEqual(result.plan.summary.text, "1 个片段")
        XCTAssertEqual(result.plan.finaleGesture, .handsOnHips)
        XCTAssertEqual(result.plan.totalFrames, Int((3.0 + 2.8) * 30 + 0.5), accuracy: 1)
        XCTAssertFalse(result.routeAvailable)
    }

    func testSingleSampleIsShortStillWithoutDuration() throws {
        let sample = FootprintFilmRawEvent(
            token: "sample", action: .still, evidence: .unknown, knownDuration: nil, interval: nil,
            coordinate: .init(latitude: 31.23, longitude: 121.47), isVisit: false, isCafeVisit: false)
        let result = try XCTUnwrap(FootprintFilmPlanner.build(source: makeSource(events: [sample]),
                                                             draft: FootprintFilmDraftState(), requestedRoute: false))
        XCTAssertEqual(result.plan.shots.map(\.captionTitle), ["一个足迹点", "这一天"])
        XCTAssertEqual(result.plan.shots.map(\.action), [.still, .still])
        XCTAssertNil(result.plan.shots[0].captionDetail)
        XCTAssertNil(result.plan.summary.totalSeconds)
        XCTAssertEqual(result.plan.totalFrames, Int((2.0 + 2.8) * 30 + 0.5), accuracy: 1)
    }

    func testOverlappingVisitAndMovementCountOnceInSummary() throws {
        let walk = FootprintFilmRawEvent(
            token: "walk", action: .walk, evidence: .observed, knownDuration: 120,
            interval: interval(1000, 120))
        let visit = FootprintFilmRawEvent(
            token: "visit", action: .pause, evidence: .observed, knownDuration: 240,
            interval: interval(1060, 240), coordinate: .init(latitude: 31.23, longitude: 121.47),
            isVisit: true, isCafeVisit: false)
        let result = try XCTUnwrap(FootprintFilmPlanner.build(source: makeSource(events: [walk, visit]),
                                                             draft: FootprintFilmDraftState(), requestedRoute: false))
        XCTAssertEqual(result.plan.summary.totalSeconds ?? 0, 300, accuracy: 0.01)
        XCTAssertEqual(result.plan.summary.text, "2 个片段 · 5 分钟")
        XCTAssertEqual(result.plan.shots.count, 3)
    }

    func testHidingClipRecalculatesSummaryFocusAndFinale() throws {
        let source = makeSource(events: j01Events())
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        draft.edits["b"]?.hidden = true
        let result = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: draft, requestedRoute: false))
        XCTAssertEqual(result.plan.shots.map(\.captionTitle), ["步行", "跑步", "散步", "这一天"])
        XCTAssertEqual(result.plan.summary.totalSeconds ?? 0, 2280, accuracy: 0.01)
        XCTAssertEqual(result.plan.summary.text, "3 个片段 · 38 分钟")
        XCTAssertEqual(result.plan.focusEventIndex, 1) // run
        XCTAssertEqual(result.plan.finaleGesture, .catchBreath)
        XCTAssertEqual(result.bindings.compactMap(\.token), ["a", "c", "d"])
    }

    func testFocusOverrideAndDisallowedEdits() throws {
        let source = makeSource(events: j01Events())
        var draft = FootprintFilmDraftState()
        draft.focusToken = "d"
        draft.edits["b"] = .init(action: .sip)
        let result = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: draft, requestedRoute: false))
        XCTAssertEqual(result.plan.focusEventIndex, 3)
        XCTAssertEqual(result.plan.finaleGesture, .lookBack)
        XCTAssertEqual(result.plan.shots.last?.action, .stroll)

        var invalid = FootprintFilmDraftState()
        invalid.edits["a"] = .init(action: .sip)
        invalid.edits["b"] = .init(action: .walk)
        let invalidPlan = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: invalid, requestedRoute: false))
        XCTAssertEqual(invalidPlan.plan.shots[0].action, .walk)
        XCTAssertEqual(invalidPlan.plan.shots[1].action, .cafePause)
        XCTAssertEqual(invalidPlan.plan.shots[1].captionTitle, "咖啡馆")
    }

    func testZeroVisibleEventsProduceNoPlan() {
        let source = makeSource(events: j01Events())
        var draft = FootprintFilmDraftState()
        for token in ["a", "b", "c", "d"] { draft.edits[token] = .init(hidden: true) }
        XCTAssertNil(FootprintFilmPlanner.build(source: source, draft: draft, requestedRoute: false))
    }

    func testRouteUnavailableFallsBackToStage() throws {
        let source = makeSource(events: j01Events(), route: .unavailable)
        var draft = FootprintFilmDraftState()
        draft.includesRoute = true
        let result = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: draft, requestedRoute: true))
        XCTAssertFalse(result.routeAvailable)
        XCTAssertEqual(result.plan.mode, .stage)
        XCTAssertNil(result.plan.route)
    }

    func testLanguageCopyAndDurationFormatting() {
        let en = FootprintFilmCopy(language: .en, strings: [:])
        XCTAssertEqual(en.duration(4800), "1 hr 20 min")
        XCTAssertEqual(copy.duration(4800), "1 小时 20 分钟")
        XCTAssertEqual(copy.duration(42 * 60), "42 分钟")
        XCTAssertEqual(copy.duration(20), "不到 1 分钟")
        XCTAssertEqual(en.duration(20), "Under a minute")
        XCTAssertEqual(copy.format("summary.withDuration", ["4", "1 小时 20 分钟"]), "4 个片段 · 1 小时 20 分钟")
        XCTAssertEqual(copy.format("currentClip", ["步行"]), "当前片段：步行")
        XCTAssertEqual(en.format("currentClip", ["Walking"]), "Current clip: Walking")
        XCTAssertEqual(en.format("exporting", ["63"]), "Creating video · 63%")
        XCTAssertEqual(en.text("entry"), "Share a film")
    }

    func testRouteExclusionsTrimEndsInProductPath() throws {
        let samples = (0...100).map { index in
            FootprintFilmRouteSample(x: Double(index) * 10, y: 0, at: Int64(index) * 60_000)
        }
        let source = FootprintFilmRouteSource(
            projection: nil, segments: [.init(samples: samples)],
            baseExclusions: [
                FootprintFilmRouteExclusion(x: 0, y: 0, radius: 180),
                FootprintFilmRouteExclusion(x: 1000, y: 0, radius: 180)
            ], privacyReady: true)
        let geometry = try XCTUnwrap(source.geometry(hiddenVisits: [], hiddenIntervals: []))
        XCTAssertEqual(geometry.runs.count, 1)
        let run = geometry.runs[0]
        XCTAssertGreaterThanOrEqual(run.points.first!.x, 180)
        XCTAssertLessThanOrEqual(run.points.last!.x, 820)
        XCTAssertLessThan(run.points.count, 101)
        XCTAssertEqual(run.points.first!.x, 190, accuracy: 0.001)
        XCTAssertEqual(run.points.last!.x, 810, accuracy: 0.001)
    }
}
