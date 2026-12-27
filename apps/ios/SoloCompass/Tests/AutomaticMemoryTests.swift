import CoreLocation
import MapKit
import XCTest

@testable import SoloCompass

final class AutomaticMemoryTests: XCTestCase {
    func testBackgroundWritesAlreadyHaveChaptersBeforeAnyViewIsOpened() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let day = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86400)
        let disk = try FootprintDisk(scope: "a", directory: root)
        let other = try FootprintDisk(scope: "b", directory: root)
        let point = FootprintEntry(kind: .point, at: 10, latitude: 35, longitude: 135)
        var photo = FootprintEntry(kind: .photo, at: 200, version: 2)
        var stop = FootprintEntry(kind: .visit, at: 1000, version: 2)
        try disk.save(point)
        try disk.save(point)
        try disk.save(stop)
        try disk.save(photo)
        stop.end = 3000
        stop.version += 1
        try disk.save(stop)
        let reopened = try FootprintDisk(scope: "a", directory: root)
        XCTAssertEqual(try FootprintDisk.latestMemory(at: reopened.url, before: day.end), day.start)
        XCTAssertNil(try FootprintDisk.latestMemory(at: other.url, before: day.end))
        XCTAssertEqual(try FootprintDisk.memory(at: reopened.url, day: day), .init(points: 1, visits: 1, photos: 1))
        XCTAssertEqual(try FootprintDisk.memory(at: other.url, day: day), .init())
        photo.deleted = true
        photo.version += 1
        try disk.save(photo)
        _ = try disk.clearRoutes(through: 4000)
        XCTAssertEqual(try FootprintDisk.memory(at: disk.url, day: day), .init(visits: 1))
        XCTAssertTrue(try disk.sealGuestJournal(for: "b", mayClaim: true))
        XCTAssertEqual(try FootprintDisk.memory(at: disk.url, day: day), .init())
        try other.importGuestJournal(disk, scope: "b")
        XCTAssertEqual(try FootprintDisk.memory(at: other.url, day: day), .init(visits: 1))
    }

    func testLatestIsolatedPointCentersWithoutInventingALine() {
        let visit = FootprintEntry(kind: .visit, at: 50, latitude: 35, longitude: 135)
        let start = FootprintEntry(kind: .point, at: 70, latitude: 35, longitude: 135)
        let last = FootprintEntry(kind: .point, at: 800000, latitude: 35.1, longitude: 135)
        let day = FootprintMapDay(entries: [visit, start, last])
        XCTAssertEqual(day.atlasAnchor?.id, last.id)
        XCTAssertTrue(day.routes.isEmpty)
        XCTAssertNil(day.routeEndpoint)
        XCTAssertEqual(day.isolatedPoints.count, 2)
    }

    func testAlwaysAuthorizationCannotOverrideBackgroundOptOut() {
        XCTAssertFalse(
            PassiveSampling.permits(foreground: false, journey: false, background: false, permission: .authorizedAlways)
        )
        XCTAssertFalse(
            PassiveSampling.permits(
                foreground: false, journey: false, background: true, permission: .authorizedWhenInUse))
        XCTAssertTrue(
            PassiveSampling.permits(
                foreground: false, journey: true, background: false, permission: .authorizedWhenInUse))
        XCTAssertTrue(
            PassiveSampling.permits(foreground: false, journey: false, background: true, permission: .authorizedAlways))
        XCTAssertFalse(PassiveSampling.permits(foreground: true, journey: true, background: true, permission: .denied))
    }

    func testPassiveSamplingRejectsJitterAndRecoversOnMovement() {
        func fix(_ seconds: Double, _ latitude: Double, _ error: Double = 8) -> CLLocation {
            CLLocation(
                coordinate: .init(latitude: latitude, longitude: 135), altitude: 0, horizontalAccuracy: error,
                verticalAccuracy: -1, timestamp: Date(timeIntervalSince1970: seconds))
        }
        let start = fix(10, 35)
        let rest = fix(175, 35.00004)
        let departure = fix(215, 35.00075)
        var sampling = PassiveSampling()
        sampling.observe(start)
        sampling.observe(rest)
        XCTAssertTrue(sampling.resting)
        XCTAssertFalse(PassiveSampling.useful(rest, after: start, now: rest.timestamp))
        XCTAssertFalse(PassiveSampling.useful(fix(190, 35.002, 78), after: start, now: departure.timestamp))
        XCTAssertFalse(PassiveSampling.useful(departure, after: start, now: rest.timestamp))
        var cell = sampling
        let signal = fix(185, 35.02, 300)
        cell.observe(fix(180, 35.001, 300))
        XCTAssertTrue(cell.resting)
        cell.observe(signal)
        XCTAssertFalse(cell.resting)
        XCTAssertFalse(PassiveSampling.useful(signal, after: start, now: departure.timestamp))
        sampling.observe(departure)
        XCTAssertFalse(sampling.resting)
        XCTAssertTrue(PassiveSampling.useful(departure, after: start, now: departure.timestamp))
    }

    func testPortraitTilesIncludeTheEdgesAndUseRealRiverGeometry() async throws {
        let view = AtlasRequest.sample
        let request = AtlasRequest(view: view, size: CGSize(width: 390, height: 844), online: false, retry: 0)
        let tiles = FootprintPostcardTiles.covering(view, aspect: 844.0 / 390)
        XCTAssertEqual(tiles, [AtlasTiles.kyoto])
        let layers = try await AtlasTiles().load(request)
        XCTAssertTrue(layers.contains { $0.layer == .building })
        let painting = try AtlasPainting.paint(request, layers: layers)
        XCTAssertFalse(painting.lights.isEmpty)
        XCTAssertEqual(painting.image.width, 780)
    }
}
