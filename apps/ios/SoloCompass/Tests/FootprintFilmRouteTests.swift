import XCTest
@testable import SoloCompass

final class FootprintFilmRouteTests: XCTestCase {
    private struct GeometryCase {
        let id: String
        let xy: [[Double]]
        let breaks: Set<Int>
        let omitted: Set<Int>
        let excluded: [FootprintFilmRouteExclusion]
        let route: Bool
        let ready: Bool
        let expect: [[Int]]

        init(_ id: String, xy: [[Double]], breaks: [Int] = [], omitted: [Int] = [],
             excluded: [[Double]] = [], route: Bool = true, ready: Bool = true, expect: [[Int]]) {
            self.id = id
            self.xy = xy
            self.breaks = Set(breaks)
            self.omitted = Set(omitted)
            self.excluded = excluded.map { FootprintFilmRouteExclusion(x: $0[0], y: $0[1], radius: $0[2]) }
            self.route = route
            self.ready = ready
            self.expect = expect
        }
    }

    private let cases: [GeometryCase] = [
        GeometryCase("G01", xy: [[0,0],[210,0],[270,50],[380,100],[620,100]],
                     excluded: [[0,0,180],[620,100,180]], expect: [[1,2,3]]),
        GeometryCase("G02", xy: [[-460,0],[-200,0],[200,0],[310,20]],
                     excluded: [[0,0,180]], expect: [[0,1],[2,3]]),
        GeometryCase("G03", xy: [[-460,0],[-200,0],[200,0],[310,20]],
                     excluded: [[0,0,180]], route: false, expect: []),
        GeometryCase("G04", xy: [[0,0],[20,0],[40,0],[60,0],[80,0]], omitted: [2], expect: [[0,1],[3,4]]),
        GeometryCase("G05", xy: [[0,0],[20,0],[25,0],[60,0]], breaks: [2], expect: [[0,1],[2,3]]),
        GeometryCase("G06", xy: [[-250,180],[250,180],[250,330]], excluded: [[0,0,180]], expect: [[1,2]]),
        GeometryCase("G07", xy: [[0,0],[5,0],[15,0]], excluded: [[0,0,180]], expect: []),
        GeometryCase("G08", xy: [[0,0]], expect: []),
        GeometryCase("G09", xy: [[0,0],[0,0],[5,0]], expect: [[1,2]]),
        GeometryCase("G10", xy: [[1,0],[1,20],[1,0],[20,0]], expect: [[0,1,2,3]]),
        GeometryCase("G11", xy: [[0,0],[8,0]], ready: false, expect: []),
        GeometryCase("G12", xy: [[0,0],[2,0],[4,0],[6,0],[7,0]], breaks: [1,2,3], expect: [[3,4]]),
        GeometryCase("G13", xy: [[-220,0],[-220,240],[240,240],[240,0]], excluded: [[0,0,180]], expect: [[0,1,2,3]])
    ]

    func testGeometryCasesG01ThroughG13() {
        for testCase in cases {
            let points = testCase.xy.map { FootprintFilmPoint(x: $0[0], y: $0[1]) }
            let result = FootprintFilmRouteClipper.clip(
                points: points, breaks: testCase.breaks, omitted: testCase.omitted,
                exclusions: testCase.excluded, route: testCase.route, privacyReady: testCase.ready)
            XCTAssertEqual(result, testCase.expect, testCase.id)
        }
    }

    func testEvidenceCasesE01ThroughE12() {
        let facts: [(String, FootprintFilmEvidenceFacts, String)] = [
            ("E01", .init(kind: "visit", category: "cafe", confirmed: "sip"), "sip"),
            ("E02", .init(kind: "visit", category: "cafe"), "cafe_pause"),
            ("E03", .init(kind: "visit", nearby: "cafe"), "pause"),
            ("E04", .init(kind: "move", observed: "run", conflict: true), "trace"),
            ("E05", .init(kind: "move", observed: "walk", slow: true), "walk"),
            ("E06", .init(kind: "move", confirmed: "stroll", observed: "walk"), "stroll"),
            ("E07", .init(kind: "move", speedKph: 91), "trace"),
            ("E08", .init(kind: "gap"), "cut"),
            ("E09", .init(kind: "visit", hidden: true, category: "cafe", confirmed: "sip"), "omit"),
            ("E10", .init(kind: "sample"), "still"),
            ("E11", .init(kind: "move", observed: "run"), "run"),
            ("E12", .init(kind: "possibleStop", nearby: "park"), "omit")
        ]
        for (id, input, expected) in facts {
            XCTAssertEqual(FootprintFilmEvidenceResolver.resolve(input).code, expected, id)
        }
    }

    func testDatelineProjectionWrapsTheShortArc() throws {
        let origin = FootprintFilmCoordinate(latitude: 10, longitude: 179.9999)
        let projection = try XCTUnwrap(FootprintFilmLocalProjection.make(origin: origin))
        let across = try XCTUnwrap(projection.point(FootprintFilmCoordinate(latitude: 10, longitude: -179.9999)))
        let almostSame = try XCTUnwrap(projection.point(FootprintFilmCoordinate(latitude: 10, longitude: 179.9998)))
        XCTAssertEqual(across.x, -almostSame.x * 2, accuracy: 0.6)
        XCTAssertLessThan(abs(across.x), 60)
        XCTAssertEqual(FootprintFilmLocalProjection.wrappedLongitude(359.9998), -0.0002, accuracy: 0.00001)
    }

    func testPolarProjectionDegradesInsteadOfInventingShape() {
        XCTAssertNil(FootprintFilmLocalProjection.make(origin: FootprintFilmCoordinate(latitude: 88, longitude: 10)))
    }

    func testDenseRouteKeepsEveryCornerPoint() throws {
        // J12: 1025 points every 3m with a right angle at index 512.
        var samples: [FootprintFilmRouteSample] = []
        for i in 0..<1025 {
            let at = Int64(i) * 3_000
            if i <= 512 {
                samples.append(.init(x: Double(i) * 3, y: 0, at: at))
            } else {
                let offset = Double(i - 512) * 3
                samples.append(.init(x: 512 * 3, y: offset, at: at))
            }
        }
        let source = FootprintFilmRouteSource(projection: nil, segments: [.init(samples: samples)],
                                              baseExclusions: [], privacyReady: true)
        // Use a minimal projection so hidden visit projection is not needed; geometry uses local samples as-is.
        let geometry = try XCTUnwrap(FootprintFilmRouteSource(projection: nil, segments: [.init(samples: samples)],
                                                               baseExclusions: [], privacyReady: true)
            .geometry(hiddenVisits: [], hiddenIntervals: [], exclusionRadius: 180))
        _ = source
        XCTAssertEqual(geometry.runs.count, 1)
        XCTAssertEqual(geometry.runs[0].points.count, 1025)
        XCTAssertEqual(geometry.runs[0].points[512], FootprintFilmPoint(x: 512 * 3, y: 0))
        XCTAssertEqual(geometry.runs[0].points[513], FootprintFilmPoint(x: 512 * 3, y: 3))
    }

    func testHiddenVisitCutsRouteAndHiddenIntervalDoesNotBridge() throws {
        let samples = (0..<61).map { i in
            FootprintFilmRouteSample(x: Double(i) * 10, y: 0, at: Int64(i) * 60_000)
        }
        let source = FootprintFilmRouteSource(projection: nil, segments: [.init(samples: samples)],
                                              baseExclusions: [], privacyReady: true)
        let full = try XCTUnwrap(source.geometry(hiddenVisits: [], hiddenIntervals: []))
        XCTAssertEqual(full.runs.count, 1)
        XCTAssertEqual(full.runs[0].points.count, 61)
        // Hidden interval removes samples 20..25 and prevents a bridge between the remaining sides.
        let start = Date(timeIntervalSince1970: Double(samples[20].at) / 1000)
        let end = Date(timeIntervalSince1970: Double(samples[25].at) / 1000)
        let cut = try XCTUnwrap(source.geometry(hiddenVisits: [], hiddenIntervals: [DateInterval(start: start, end: end)]))
        XCTAssertEqual(cut.runs.count, 2)
        XCTAssertLessThan(cut.runs[0].points.last!.x, cut.runs[1].points.first!.x)
        XCTAssertGreaterThan(cut.runs[1].points.first!.x - cut.runs[0].points.last!.x, 20)
        // No usable projection means hidden visit geometry cannot be verified: route hides.
        XCTAssertNil(FootprintFilmRouteSource(projection: nil, segments: [.init(samples: samples)],
                                              baseExclusions: [], privacyReady: true)
            .geometry(hiddenVisits: [FootprintFilmCoordinate(latitude: 31.2, longitude: 121.4)],
                      hiddenIntervals: []))
    }

    func testPrivacyUnavailableNeverProducesRoute() {
        let source = FootprintFilmRouteSource(projection: nil, segments: [], baseExclusions: [], privacyReady: false)
        XCTAssertNil(source.geometry(hiddenVisits: [], hiddenIntervals: []))
    }
}
