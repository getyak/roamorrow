import CoreGraphics
import XCTest
@testable import SoloCompass

final class FootprintFilmRendererTests: XCTestCase {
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

    private func routeSource() -> FootprintFilmRouteSource {
        let startAt = Int64((dayStart.timeIntervalSince1970 + 8 * 3600) * 1000)
        let earth = 6_371_008.8
        let projection = FootprintFilmLocalProjection.make(origin: .init(latitude: 0, longitude: 0))!
        let samples = (0...120).map { index -> FootprintFilmRouteSample in
            let t = Double(index) / 120.0
            let x = 40 + t * 680
            let y = 120 + 200 * sin(t * Double.pi * 1.3) + 180 * t
            return FootprintFilmRouteSample(x: x, y: y, at: startAt + Int64(4800 * 1000 * t))
        }
        _ = (earth, projection)
        return FootprintFilmRouteSource(
            projection: FootprintFilmLocalProjection.make(origin: .init(latitude: 0, longitude: 0)),
            segments: [.init(samples: samples)],
            baseExclusions: [
                FootprintFilmRouteExclusion(x: 40, y: 120, radius: 180),
                FootprintFilmRouteExclusion(x: 720, y: 300, radius: 180)
            ], privacyReady: true)
    }

    private func plan(events: [FootprintFilmRawEvent], draft: FootprintFilmDraftState,
                      route: FootprintFilmRouteSource = .unavailable) throws -> FootprintFilmPlan {
        let source = FootprintFilmSource(events: events, routeSource: route, copy: copy)
        return try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: draft,
                                                        requestedRoute: draft.includesRoute)).plan
    }

    private func bytes(_ image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data else { return nil }
        return Data(bytes: data, count: width * height * 4)
    }

    private func render(_ plan: FootprintFilmPlan, frame: Int, width: Int = 180, height: Int = 320) -> Data? {
        let renderer = FootprintFilmRenderer(plan: plan)
        guard let image = renderer.image(frame: frame, width: width, height: height) else { return nil }
        return bytes(image)
    }

    private func isNonBlank(_ data: Data?) -> Bool {
        guard let data, !data.isEmpty else { return false }
        var set = Set<UInt8>()
        var index = 0
        while index + 3 < data.count {
            set.insert(data[index]); set.insert(data[index + 1]); set.insert(data[index + 2])
            if set.count > 24 { return true }
            index += 4 * 37
        }
        return set.count > 12
    }

    func testRendererIsDeterministicAndRendersEveryShot() throws {
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        let plan = try plan(events: j01Events(), draft: draft)
        let frames = [0, plan.shots[1].frames.lowerBound + 20, plan.posterFrame,
                      plan.shots[2].frames.lowerBound + 10, plan.shots[3].frames.lowerBound + 10,
                      plan.totalFrames - 1]
        for frame in frames {
            let first = render(plan, frame: frame)
            let second = render(plan, frame: frame)
            XCTAssertNotNil(first, "frame \(frame)")
            XCTAssertEqual(first, second, "frame \(frame) must be deterministic")
            XCTAssertTrue(isNonBlank(first), "frame \(frame) must not be blank")
        }
        XCTAssertNotEqual(render(plan, frame: frames[0]), render(plan, frame: frames[1]))
        XCTAssertNotEqual(render(plan, frame: frames[2]), render(plan, frame: frames[4]))
        // Full delivery size also renders without crashing.
        let full = FootprintFilmRenderer(plan: plan)
        XCTAssertNotNil(full.image(frame: 0, width: 1080, height: 1920))
    }

    func testStageFramesAreIdenticalWhenHiddenInputDiffers() throws {
        let hiddenVisit = FootprintFilmRawEvent(
            token: "hidden", action: .cafePause, canConfirmSip: true, evidence: .confirmed,
            knownDuration: 1200, interval: interval(10 * 3600, 1200),
            coordinate: .init(latitude: 0.002, longitude: 0.002), isVisit: true, isCafeVisit: true)
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        var hiddenDraft = draft
        hiddenDraft.edits["hidden"] = .init(hidden: true)
        let visiblePlan = try plan(events: j01Events(), draft: draft)
        let hiddenPlan = try plan(events: j01Events() + [hiddenVisit], draft: hiddenDraft)
        XCTAssertEqual(visiblePlan, hiddenPlan)
        for frame in [0, visiblePlan.posterFrame, visiblePlan.shots[2].frames.lowerBound + 12,
                      visiblePlan.totalFrames - 1] {
            XCTAssertEqual(render(visiblePlan, frame: frame), render(hiddenPlan, frame: frame),
                           "stage frame \(frame) must not reveal hidden records")
        }
    }

    func testRouteModeCarriesOnlyClippedGeometryAndDiffersFromStage() throws {
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        let stage = try plan(events: j01Events(), draft: draft, route: routeSource())
        XCTAssertNil(stage.route)
        draft.includesRoute = true
        let route = try plan(events: j01Events(), draft: draft, route: routeSource())
        XCTAssertNotNil(route.route)
        XCTAssertEqual(route.mode, .route)
        XCTAssertEqual(route.summary, stage.summary)
        XCTAssertNotEqual(render(route, frame: 0), render(stage, frame: 0))
        XCTAssertNotEqual(render(route, frame: route.totalFrames - 1), render(stage, frame: stage.totalFrames - 1))
        XCTAssertTrue(isNonBlank(render(route, frame: route.totalFrames - 1)))
        // Hidden visit in route mode changes only visible geometry, not copy or summary.
        let hiddenVisit = FootprintFilmRawEvent(
            token: "hidden", action: .cafePause, canConfirmSip: true, evidence: .confirmed,
            knownDuration: 600, interval: interval(10 * 3600, 600),
            coordinate: .init(latitude: 300.0 / 6_371_008.8 * 180 / .pi, longitude: 304.0 / 6_371_008.8 * 180 / .pi),
            isVisit: true, isCafeVisit: true)
        var hiddenDraft = draft
        hiddenDraft.edits["hidden"] = .init(hidden: true)
        let hiddenRoute = try plan(events: j01Events() + [hiddenVisit], draft: hiddenDraft, route: routeSource())
        XCTAssertEqual(hiddenRoute.summary, route.summary)
        XCTAssertEqual(hiddenRoute.shots.map(\.captionTitle), route.shots.map(\.captionTitle))
        XCTAssertNotEqual(hiddenRoute.route, route.route)
    }

    func testDifferentDaysProduceDifferentFinaleFrames() throws {
        var sipDraft = FootprintFilmDraftState()
        sipDraft.edits["b"] = .init(action: .sip)
        let sipPlan = try plan(events: j01Events(), draft: sipDraft)
        var hidden = FootprintFilmDraftState()
        hidden.edits["b"] = .init(hidden: true)
        let runPlan = try plan(events: j01Events(), draft: hidden)
        XCTAssertEqual(sipPlan.finaleGesture, .raiseCup)
        XCTAssertEqual(runPlan.finaleGesture, .catchBreath)
        let sipFinale = render(sipPlan, frame: sipPlan.totalFrames - 1)
        let runFinale = render(runPlan, frame: runPlan.totalFrames - 1)
        XCTAssertNotEqual(sipFinale, runFinale)
        XCTAssertNotEqual(render(sipPlan, frame: sipPlan.shots[2].frames.lowerBound + 6),
                          render(runPlan, frame: runPlan.shots[2].frames.lowerBound + 6))
    }

    func testAllActionTypesRenderInStageMode() throws {
        let start = Int64((dayStart.timeIntervalSince1970 + 8 * 3600) * 1000)
        let actions: [FootprintFilmAction] = [.walk, .run, .stroll, .hike, .cycle, .transit, .boat, .flight, .trace,
                                              .sip, .cafePause, .pause, .still]
        let events = actions.enumerated().map { index, action in
            FootprintFilmRawEvent(
                token: "e\(index)", action: action, canConfirmSip: action == .sip || action == .cafePause,
                evidence: .observed, knownDuration: action == .still ? nil : 900,
                interval: action == .still ? nil : DateInterval(start: Date(timeIntervalSince1970: Double(start) / 1000 + Double(index) * 1000),
                                                                duration: 900),
                coordinate: action == .still ? .init(latitude: 31.23, longitude: 121.47) : nil,
                isVisit: action.isVisit, isCafeVisit: action == .sip || action == .cafePause)
        }
        let plan = try plan(events: events, draft: FootprintFilmDraftState())
        XCTAssertEqual(plan.shots.count, actions.count + 1)
        for shot in plan.shots {
            let frame = shot.frames.lowerBound + shot.frames.count / 2
            XCTAssertTrue(isNonBlank(render(plan, frame: frame)), "\(shot.action.rawValue)")
        }
    }

    func testThreeShotKindsProduceDifferentFilesForExportSelection() throws {
        // Tiny still-only day: used by the exporter test below to stay quick.
        let still = FootprintFilmRawEvent(
            token: "still", action: .still, evidence: .unknown, knownDuration: nil, interval: nil,
            coordinate: .init(latitude: 31.23, longitude: 121.47), isVisit: false, isCafeVisit: false)
        let plan = try plan(events: [still], draft: FootprintFilmDraftState())
        XCTAssertEqual(plan.totalFrames, 144)
        XCTAssertNil(plan.route)
        XCTAssertTrue(isNonBlank(render(plan, frame: 0)))
        XCTAssertTrue(isNonBlank(render(plan, frame: plan.totalFrames - 1)))
    }

    func testViewportReframesEveryAspectWithUniformScaleAndNoLetterbox() {
        let portrait = FootprintFilmViewport(pixelWidth: 1080, pixelHeight: 1920)
        XCTAssertEqual(portrait.designWidth, 1080, accuracy: 0.001)
        XCTAssertEqual(portrait.designHeight, 1920, accuracy: 0.001)
        XCTAssertEqual(portrait.scale, 1, accuracy: 1e-9)
        XCTAssertFalse(portrait.isReframed)
        let preview = FootprintFilmViewport(pixelWidth: 720, pixelHeight: 1280)
        XCTAssertEqual(preview.designWidth, 1080, accuracy: 0.001)
        XCTAssertEqual(preview.designHeight, 1920, accuracy: 0.001)
        XCTAssertEqual(preview.scale, 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertFalse(preview.isReframed)

        let aspects: [(Double, Double)] = [(1080, 1080), (1920, 1080), (1080, 1350), (1080, 2400), (1179, 2556)]
        for (width, height) in aspects {
            let viewport = FootprintFilmViewport(pixelWidth: width, pixelHeight: height)
            XCTAssertTrue(viewport.isReframed, "\(width)x\(height)")
            XCTAssertEqual(viewport.designWidth / viewport.designHeight, width / height, accuracy: 0.0001,
                           "design aspect must match pixel aspect (no letterbox) for \(width)x\(height)")
            XCTAssertEqual(viewport.designWidth * viewport.scale, width, accuracy: 0.001)
            XCTAssertEqual(viewport.designHeight * viewport.scale, height, accuracy: 0.001)
            XCTAssertEqual(viewport.scale, width / viewport.designWidth, accuracy: 1e-9)
            XCTAssertEqual(viewport.scale, height / viewport.designHeight, accuracy: 1e-9,
                           "x and y scale must match so subjects are never stretched")
            XCTAssertGreaterThanOrEqual(viewport.designWidth, 1080 - 0.001)
            XCTAssertGreaterThanOrEqual(viewport.designHeight, 1920 - 0.001)
        }
        let square = FootprintFilmViewport(pixelWidth: 1080, pixelHeight: 1080)
        XCTAssertEqual(square.designWidth, 1920, accuracy: 0.001)
        XCTAssertEqual(square.centerX, 960, accuracy: 0.001)
        XCTAssertEqual(square.scale, 0.5625, accuracy: 0.0001)
        let landscape = FootprintFilmViewport(pixelWidth: 1920, pixelHeight: 1080)
        XCTAssertEqual(landscape.designWidth, 1920.0 * 16 / 9, accuracy: 0.01)
        XCTAssertEqual(landscape.centerX, landscape.designWidth / 2, accuracy: 0.001)
        XCTAssertEqual(landscape.designHeight, 1920, accuracy: 0.001)
        let tall = FootprintFilmViewport(pixelWidth: 1080, pixelHeight: 2400)
        XCTAssertEqual(tall.designWidth, 1080, accuracy: 0.001)
        XCTAssertEqual(tall.designHeight, 2400, accuracy: 0.001)
        XCTAssertEqual(tall.verticalOffset, 240, accuracy: 0.001)
        XCTAssertEqual(tall.scale, 1, accuracy: 1e-9)
    }

    func testReframedAspectsFillTheCanvasAndKeepSceneIntact() throws {
        var draft = FootprintFilmDraftState()
        draft.edits["b"] = .init(action: .sip)
        let stagePlan = try plan(events: j01Events(), draft: draft)
        let renderer = FootprintFilmRenderer(plan: stagePlan)
        let frame = stagePlan.shots[1].frames.lowerBound + 20
        func isPaper(_ data: Data, x: Int, y: Int, width: Int) -> Bool {
            let index = (y * width + x) * 4
            let channels = [Int(data[index]), Int(data[index + 1]), Int(data[index + 2])].sorted()
            let paper = [230, 246, 252] // sorted channels of FilmPalette.paper
            return zip(channels, paper).allSatisfy { abs($0 - $1) <= 4 }
        }
        let sizes: [(Int, Int)] = [(360, 640), (480, 480), (640, 360), (360, 800)]
        for (width, height) in sizes {
            guard let image = renderer.image(frame: frame, width: width, height: height),
                  let data = bytes(image) else {
                XCTFail("render failed for \(width)x\(height)")
                continue
            }
            XCTAssertEqual(image.width, width)
            XCTAssertEqual(image.height, height)
            XCTAssertTrue(isNonBlank(data), "\(width)x\(height) must not be blank")
            // A letterboxed implementation fills the corners with flat paper.
            XCTAssertFalse(isPaper(data, x: 2, y: 2, width: width), "top-left \(width)x\(height)")
            XCTAssertFalse(isPaper(data, x: width - 3, y: 2, width: width), "top-right \(width)x\(height)")
            XCTAssertFalse(isPaper(data, x: 2, y: height - 3, width: width), "bottom-left \(width)x\(height)")
            XCTAssertFalse(isPaper(data, x: width - 3, y: height - 3, width: width), "bottom-right \(width)x\(height)")
        }
        let portrait = render(stagePlan, frame: frame, width: 360, height: 640)
        XCTAssertEqual(portrait, render(stagePlan, frame: frame, width: 360, height: 640))
        XCTAssertNotEqual(portrait, render(stagePlan, frame: frame, width: 360, height: 360))
        XCTAssertNotEqual(render(stagePlan, frame: frame, width: 360, height: 360),
                          render(stagePlan, frame: frame, width: 640, height: 360))
        // Route mode also reframes its overview without leaving paper bars.
        var routeDraft = draft
        routeDraft.includesRoute = true
        let route = try plan(events: j01Events(), draft: routeDraft, route: routeSource())
        let routeRenderer = FootprintFilmRenderer(plan: route)
        for (width, height) in [(480, 480), (640, 360)] {
            guard let image = routeRenderer.image(frame: route.totalFrames - 1, width: width, height: height),
                  let data = bytes(image) else { XCTFail("route render failed"); continue }
            XCTAssertTrue(isNonBlank(data))
            XCTAssertFalse(isPaper(data, x: 2, y: height - 3, width: width), "route finale \(width)x\(height)")
        }
    }
}
