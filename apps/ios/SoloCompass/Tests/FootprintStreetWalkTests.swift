import CoreLocation
import MapKit
import XCTest
@testable import SoloCompass

@MainActor
final class FootprintStreetWalkTests: XCTestCase {
    private let date = ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!
    private let origin = CLLocationCoordinate2D(latitude: 31.230, longitude: 121.470)

    private func coordinate(x: Double, y: Double) -> CLLocationCoordinate2D {
        let earth = 6_371_008.8
        let latitude = origin.latitude + y / earth * 180 / .pi
        let longitude = origin.longitude + x / (earth * cos(origin.latitude * .pi / 180)) * 180 / .pi
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private func point(_ at: Int64, x: Double, y: Double, segment: UUID) -> FootprintEntry {
        let here = coordinate(x: x, y: y)
        return FootprintEntry(kind: .point, at: at, latitude: here.latitude, longitude: here.longitude,
                              accuracy: 5, segment: segment)
    }

    private func day() -> FootprintMapDay {
        let first = UUID()
        let second = UUID()
        return FootprintMapDay(entries: [
            point(0, x: 0, y: 0, segment: first),
            point(60_000, x: 50, y: 0, segment: first),
            point(120_000, x: 100, y: 0, segment: first),
            point(400_000, x: 0, y: 200, segment: second),
            point(460_000, x: 0, y: 260, segment: second)
        ])
    }

    private func route() throws -> FootprintStreetWalkRoute {
        try XCTUnwrap(FootprintStreetWalkRoute(day: day(), date: date))
    }

    func testRouteKeepsRecordedSegmentsSeparateAndMarksGap() throws {
        let route = try route()
        XCTAssertEqual(route.legs.count, 2)
        XCTAssertFalse(route.legs[0].gapBefore)
        XCTAssertTrue(route.legs[1].gapBefore)
        XCTAssertEqual(route.legs[0].distance, 100, accuracy: 6)
        XCTAssertEqual(route.legs[1].distance, 60, accuracy: 5)
        XCTAssertEqual(route.totalDistance, route.legs.reduce(0) { $0 + $1.distance }, accuracy: 0.001)
        // No leg may bridge the gap between recordings.
        let firstEnd = try XCTUnwrap(route.legs[0].coordinates.last)
        let secondStart = try XCTUnwrap(route.legs[1].coordinates.first)
        XCTAssertGreaterThan(FootprintStreetWalkRoute.meters(firstEnd, secondStart), 150)
    }

    func testSampleInterpolatesCoordinatesAndHeadsAlongTheLeg() throws {
        let route = try route()
        let start = try XCTUnwrap(route.sample(at: 0))
        let middle = try XCTUnwrap(route.sample(at: 50))
        let end = try XCTUnwrap(route.sample(at: route.legs[0].distance))
        XCTAssertEqual(start.heading, 90, accuracy: 3)
        XCTAssertEqual(middle.heading, 90, accuracy: 3)
        XCTAssertEqual(end.heading, 90, accuracy: 3)
        XCTAssertGreaterThan(middle.coordinate.longitude, start.coordinate.longitude)
        XCTAssertLessThan(middle.coordinate.longitude, end.coordinate.longitude)
        XCTAssertEqual(middle.legIndex, 0)
        XCTAssertEqual(middle.activity, route.legs[0].activity)

        let second = try XCTUnwrap(route.sample(at: route.legs[0].distance + 20))
        XCTAssertEqual(second.legIndex, 1)
        XCTAssertTrue(second.gapBefore)
        XCTAssertEqual(second.distanceAlongLeg, 20, accuracy: 0.5)
        XCTAssertEqual(second.heading, 0, accuracy: 4)
    }

    func testHeadingInterpolationTakesTheShortestArc() {
        XCTAssertEqual(FootprintStreetWalkRoute.interpolatedHeading(from: 350, to: 10, fraction: 0.5), 0, accuracy: 0.001)
        XCTAssertEqual(FootprintStreetWalkRoute.interpolatedHeading(from: 10, to: 350, fraction: 0.5), 0, accuracy: 0.001)
        XCTAssertEqual(FootprintStreetWalkRoute.interpolatedHeading(from: 10, to: 100, fraction: 0.5), 55, accuracy: 0.001)
        XCTAssertEqual(FootprintStreetWalkRoute.interpolatedHeading(from: 170, to: -170, fraction: 0.5), 180, accuracy: 0.001)
    }

    func testLookAheadNeverCrossesAGap() throws {
        let route = try route()
        let firstEnd = try XCTUnwrap(route.legs[0].coordinates.last)
        let lookAhead = try XCTUnwrap(route.lookAheadCoordinate(from: route.legs[0].distance - 5, lead: 26))
        XCTAssertLessThan(FootprintStreetWalkRoute.meters(lookAhead, firstEnd), 3)
        let secondStart = try XCTUnwrap(route.legs[1].coordinates.first)
        XCTAssertGreaterThan(FootprintStreetWalkRoute.meters(lookAhead, secondStart), 150)
    }

    func testPlaybackModelAdvancesSeeksSpeedsAndShowsGapNotice() throws {
        let route = try route()
        let model = FootprintStreetWalkModel(route: route)
        XCTAssertEqual(model.baseDuration, min(36, max(6, route.totalDistance / 12)), accuracy: 0.001)
        XCTAssertEqual(model.distance, 0)
        XCTAssertFalse(model.playing)
        model.advance(by: 0.5)
        XCTAssertGreaterThan(model.distance, 0)
        XCTAssertLessThanOrEqual(model.distance, route.totalDistance)
        model.seek(to: route.totalDistance * 0.5)
        XCTAssertEqual(model.fraction, 0.5, accuracy: 0.001)
        XCTAssertFalse(model.isAtEnd)
        model.toggleSpeed()
        XCTAssertEqual(model.speedMultiplier, 2)
        model.toggleSpeed()
        XCTAssertEqual(model.speedMultiplier, 1)

        model.seek(to: route.legs[0].distance + 5)
        XCTAssertTrue(model.showsGapNotice)
        model.seek(to: route.legs[0].distance + route.legs[1].distance - 5)
        XCTAssertFalse(model.showsGapNotice)

        model.seek(to: route.totalDistance)
        XCTAssertTrue(model.isAtEnd)
        model.advance(by: 10)
        XCTAssertEqual(model.distance, route.totalDistance, accuracy: 0.001)

        let camera = FootprintStreetWalkModel.camera(for: route, distance: 0, heading: 90)
        XCTAssertEqual(camera.distance, FootprintStreetWalkModel.followDistance, accuracy: 0.1)
        XCTAssertEqual(camera.pitch, FootprintStreetWalkModel.followPitch, accuracy: 0.1)
        XCTAssertEqual(camera.heading, 90, accuracy: 0.1)
        let center = try XCTUnwrap(route.lookAheadCoordinate(from: 0, lead: FootprintStreetWalkModel.lookAhead))
        XCTAssertEqual(camera.centerCoordinate.latitude, center.latitude, accuracy: 0.000001)
        XCTAssertEqual(camera.centerCoordinate.longitude, center.longitude, accuracy: 0.000001)
        model.shutdown()
    }
}
