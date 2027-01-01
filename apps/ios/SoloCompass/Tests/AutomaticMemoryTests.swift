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

    func testBlueIndicatorPreferenceNeverChangesSamplingOrGrantsBackgroundAccess() {
        let permissions: [CLAuthorizationStatus] = [.notDetermined, .restricted, .denied, .authorizedWhenInUse, .authorizedAlways]
        for permission in permissions {
            for automatic in [false, true] {
                for journey in [false, true] {
                    let quiet = FootprintBackgroundPolicy(authorization: permission, automatic: automatic,
                                                          journey: journey, showIndicator: false)
                    let visible = FootprintBackgroundPolicy(authorization: permission, automatic: automatic,
                                                            journey: journey, showIndicator: true)
                    let expected = PassiveSampling.permits(foreground: false, journey: journey,
                                                          background: automatic, permission: permission)
                    XCTAssertEqual(quiet.allowsUpdates, expected)
                    XCTAssertEqual(visible.allowsUpdates, expected)
                    XCTAssertEqual(quiet.pausesAutomatically, !expected)
                    XCTAssertEqual(visible.pausesAutomatically, !expected)
                    XCTAssertEqual(quiet.monitorsVisits, automatic && permission == .authorizedAlways)
                    XCTAssertEqual(visible.monitorsVisits, quiet.monitorsVisits)
                    XCTAssertFalse(quiet.requestsIndicator)
                    XCTAssertEqual(visible.requestsIndicator, expected && permission == .authorizedAlways)
                }
            }
        }
    }

    func testQuietRecordingSurvivesExplicitJourneyAndPermissionDowngrade() {
        func policy(_ authorization: CLAuthorizationStatus, _ journey: Bool) -> FootprintBackgroundPolicy {
            FootprintBackgroundPolicy(authorization: authorization, automatic: true, journey: journey, showIndicator: false)
        }
        for journey in [false, true, false] {
            let always = policy(.authorizedAlways, journey)
            XCTAssertTrue(always.allowsUpdates)
            XCTAssertTrue(always.monitorsVisits)
            XCTAssertFalse(always.requestsIndicator)
        }
        XCTAssertFalse(policy(.authorizedWhenInUse, false).allowsUpdates)
        XCTAssertTrue(policy(.authorizedWhenInUse, true).allowsUpdates)
        XCTAssertFalse(policy(.authorizedWhenInUse, true).monitorsVisits)
        XCTAssertFalse(policy(.denied, true).allowsUpdates)
        XCTAssertFalse(policy(.denied, true).monitorsVisits)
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

final class AtlasNavigationTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    func testAllSegmentsAreRepresentedWithoutJoiningGaps() {
        let entries: [FootprintEntry] = (0..<90).flatMap { i -> [FootprintEntry] in
            let segment = UUID()
            let at = Int64(i * 60_000)
            return [.init(kind: .point, at: at, latitude: 35, longitude: 135, segment: segment),
                    .init(kind: .point, at: at + 30_000, latitude: 35.001, longitude: 135, segment: segment)]
        }
        let page = AtlasDay(.init(entries: entries))
        XCTAssertEqual(page.overview.trails.count, 90)
        XCTAssertTrue(page.overview.trails.allSatisfy { $0.coordinates.count == 2 })
        XCTAssertFalse(AtlasWindow.canKeepFrame(page, after: .init(ids: [entries[0].id])))
        XCTAssertFalse(AtlasWindow.canKeepFrame(page, after: nil))
        XCTAssertTrue(AtlasWindow.canKeepFrame(page, after: .init(ids: [UUID()])))
    }

    func testPageFitsEarlyRouteEvenWhenLastPointIsIsolated() throws {
        let entries = [
            FootprintEntry(kind: .point, at: 0, latitude: 35, longitude: 135),
            FootprintEntry(kind: .point, at: 120_000, latitude: 35.02, longitude: 135.02),
            FootprintEntry(kind: .visit, at: 650_000, latitude: 35.08, longitude: 134.92),
            FootprintEntry(kind: .point, at: 1_500_000, latitude: 35.12, longitude: 135.04),
        ]
        let page = AtlasDay(FootprintMapDay(entries: entries))
        XCTAssertEqual(page.map.routes.count, 1)
        XCTAssertNil(page.map.routeEndpoint)
        let size = CGSize(width: 393, height: 852)
        let view = page.viewport(size: size, top: 125, bottom: 213)
        for point in entries.compactMap(\.coordinate) {
            let position = view.position(MKMapPoint(point), in: size)
            XCTAssertTrue((0...size.width).contains(position.x))
            XCTAssertTrue((125...639).contains(position.y))
        }
        let request = AtlasRequest(view: view, size: size, online: false, retry: 0)
        XCTAssertEqual(page.map.drawing(in: request.rect).trails.first?.coordinates.count, 2)
    }

    func testPageFitsSeparatedObservationsWithoutInventingAnEarlyRoute() {
        let entries = [
            FootprintEntry(kind: .point, at: 0, latitude: 35, longitude: 135),
            FootprintEntry(kind: .point, at: 300_000, latitude: 35.02, longitude: 135.02),
            FootprintEntry(kind: .visit, at: 650_000, latitude: 35.08, longitude: 134.92),
            FootprintEntry(kind: .point, at: 1_500_000, latitude: 35.12, longitude: 135.04),
        ]
        let page = AtlasDay(FootprintMapDay(entries: entries))
        XCTAssertTrue(page.map.routes.isEmpty)
        XCTAssertNil(page.map.routeEndpoint)
        XCTAssertEqual(page.map.isolatedPoints.count, 3)
        let size = CGSize(width: 393, height: 852)
        let view = page.viewport(size: size, top: 125, bottom: 213)
        let request = AtlasRequest(view: view, size: size, online: false, retry: 0)
        XCTAssertTrue(page.map.drawing(in: request.rect).trails.isEmpty)
        for point in entries.compactMap(\.coordinate) {
            let position = view.position(MKMapPoint(point), in: size)
            XCTAssertTrue((0...size.width).contains(position.x))
            XCTAssertTrue((125...639).contains(position.y))
        }
    }

    func testCrossingDateLineFitsNearbyPointsWithoutWorldZoom() {
        let page = AtlasDay(FootprintMapDay(entries: [
            .init(kind: .point, at: 0, latitude: 34.1, longitude: 179.99),
            .init(kind: .point, at: 90_000, latitude: 34.1, longitude: -179.99),
        ]))
        let size = CGSize(width: 375, height: 812)
        let view = page.viewport(size: size, top: 115, bottom: 211)
        XCTAssertLessThan(view.span, MKMapSize.world.width / 100)
        for p in page.map.entries.compactMap(\.coordinate) {
            XCTAssertTrue((0...size.width).contains(view.position(MKMapPoint(p), in: size).x))
        }
    }

    func testAdjacentPagesSurviveUnrelatedGPSButNotMovedOrMissingChanges() {
        let yesterday = Date(timeIntervalSince1970: 0)
        let today = Date(timeIntervalSince1970: 86400)
        let old = FootprintEntry(kind: .point, at: 10, latitude: 35, longitude: 135)
        var window = AtlasWindow()
        window.advance(to: 0, changes: nil, calendar: calendar)
        window.insert(AtlasDay(.init(entries: [old])), on: yesterday, selected: today, calendar: calendar)
        window.insert(AtlasDay(.init()), on: today, selected: today, calendar: calendar)
        window.advance(to: 1, changes: .init(timestamps: [86_408_000]), calendar: calendar)
        XCTAssertNotNil(window.pages[yesterday])
        XCTAssertNil(window.pages[today])
        window.advance(to: 2, changes: .init(ids: [old.id]), calendar: calendar)
        XCTAssertNil(window.pages[yesterday])
        window.insert(AtlasDay(.init()), on: yesterday, selected: yesterday, calendar: calendar)
        window.advance(to: 4, changes: nil, calendar: calendar)
        XCTAssertTrue(window.pages.isEmpty)
        XCTAssertEqual(AtlasWindow.neighbors(of: today, through: today, calendar: calendar), [yesterday])
    }

    func testNewVisitCrossingMidnightRefreshesPreviouslyEmptyDay() {
        let midnight = Date(timeIntervalSince1970: 86400)
        var log = FootprintHistoryChanges()
        log.record([.init(kind: .visit, at: 85_500_000, end: 88_200_000)], revision: 3)
        var window = AtlasWindow()
        window.advance(to: 2, changes: nil, calendar: calendar)
        window.insert(AtlasDay(.init()), on: midnight, selected: midnight, calendar: calendar)
        window.advance(to: 3, changes: log.changes(since: 2, through: 3), calendar: calendar)
        XCTAssertNil(window.pages[midnight])
    }

    func testWindowEvictsFarDaysAndRespectsDST() throws {
        var local = calendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let today = try XCTUnwrap(local.date(from: DateComponents(year: 2026, month: 3, day: 9)))
        let dates = AtlasWindow.neighbors(of: today, through: today, calendar: local)
        let yesterday = try XCTUnwrap(dates.first)
        XCTAssertEqual(today.timeIntervalSince(yesterday), 23 * 3600)
        var window = AtlasWindow()
        for offset in 0...30 {
            let date = try XCTUnwrap(local.date(byAdding: .day, value: -offset, to: today))
            window.insert(AtlasDay(.init()), on: date, selected: date, calendar: local)
            XCTAssertLessThanOrEqual(window.pages.count, 3)
        }
        XCTAssertNil(window.pages[today])
    }

    func testTileStoreIsScopedBoundedAndClearable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AtlasTileStore(root: root, budget: 5)
        let tile = AtlasTiles.kyoto
        let second = FootprintPostcardTiles.Tile(zoom: 14, x: 52, y: 412)
        await store.write(Data([1, 2, 3]), tile: tile, scope: "one", generation: 0)
        let isolated = await store.read(tile, scope: "two")
        XCTAssertNil(isolated)
        await store.write(Data([4, 5, 6]), tile: second, scope: "one", generation: 0)
        let old = await store.read(tile, scope: "one")
        XCTAssertNil(old)
        let saved = await store.read(second, scope: "one")
        XCTAssertEqual(saved, Data([4, 5, 6]))
        await store.clear(scope: "one")
        await store.write(Data([7]), tile: second, scope: "one", generation: 0)
        let cleared = await store.read(second, scope: "one")
        XCTAssertNil(cleared)
    }

    private actor FetchCounts {
        var attempts: [AtlasTiles.Tile: Int] = [:]
        func record(_ tile: AtlasTiles.Tile) -> Int {
            attempts[tile, default: 0] += 1
            return attempts[tile, default: 0]
        }
    }

    func testSlowTileRecoversWithoutRefetchingOtherStreets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "KamoRiver", withExtension: "mvt")))
        let center = MKMapPoint(x: MKMapSize.world.width / 2, y: MKMapSize.world.height / 2)
        let view = FootprintPostcardViewport(center: center, span: 3_000)
        let request = AtlasRequest(view: view, size: CGSize(width: 400, height: 800), online: true, retry: 0)
        let tiles = FootprintPostcardTiles.covering(view, aspect: 2)
        let slow = try XCTUnwrap(tiles.first)
        let counts = FetchCounts()
        let loader = AtlasTiles(scope: "test", store: AtlasTileStore(root: root), index: { "test" }) { tile, _ in
            let attempt = await counts.record(tile)
            if tile == slow, attempt == 1 { throw URLError(.timedOut) }
            return sample
        }
        let result = try await loader.load(request)
        XCTAssertFalse(result.isEmpty)
        let attempts = await counts.attempts
        XCTAssertGreaterThan(tiles.count, 1)
        for tile in tiles { XCTAssertEqual(attempts[tile], tile == slow ? 2 : 1) }
    }

    func testReadyStreetsArePaintedBeforeLastTileCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sample = try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "KamoRiver", withExtension: "mvt")))
        let center = MKMapPoint(x: MKMapSize.world.width / 2, y: MKMapSize.world.height / 2)
        let view = FootprintPostcardViewport(center: center, span: 3_000)
        let request = AtlasRequest(view: view, size: CGSize(width: 400, height: 800), online: true, retry: 0)
        let tiles = FootprintPostcardTiles.covering(view, aspect: 2)
        let slow = try XCTUnwrap(tiles.first)
        let (previews, feed) = AsyncStream<Int>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let ready = try FootprintPostcardTiles.decode(sample, tile: slow).count * (tiles.count - 1)
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            release.finish()
        }
        defer { timeout.cancel() }
        let loader = AtlasTiles(scope: "test", store: AtlasTileStore(root: root), index: { "test" }) { tile, _ in
            if tile == slow { for await _ in gate { break } }
            return sample
        }
        let result = try await loader.load(request) { layers in
            feed.yield(layers.count)
            if layers.count == ready { release.finish() }
        }
        feed.finish()
        var sizes: [Int] = []
        for await count in previews { sizes.append(count) }
        XCTAssertEqual(sizes, [result.count / 4, result.count * 3 / 4])
    }

    func testTileRetryStopsOnPersistentFailureOfflineOrRevokedAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let tile = AtlasTiles.Tile(zoom: 14, x: 52, y: 412)
        let view = FootprintPostcardViewport(center: MKMapPoint(x: tile.rect.midX, y: tile.rect.midY), span: 3_000)
        let request = AtlasRequest(view: view, size: CGSize(width: 400, height: 800), online: true, retry: 0)
        for code in [URLError.timedOut, .notConnectedToInternet, .badServerResponse, .networkConnectionLost] {
            let counts = FetchCounts()
            let store = AtlasTileStore(root: root)
            let loader = AtlasTiles(scope: "test", store: store, index: { "test" }) { key, _ in
                _ = await counts.record(key)
                if code == .networkConnectionLost { await store.clear(scope: "test") }
                throw URLError(code)
            }
            do {
                _ = try await loader.load(request)
                XCTFail("Missing tile should remain retryable")
            } catch is CancellationError {
                XCTAssertEqual(code, .networkConnectionLost, "Only the cleared scope should be cancelled")
            } catch let error as URLError {
                XCTAssertNotEqual(code, .networkConnectionLost)
                XCTAssertEqual(error.code, .cannotLoadFromNetwork)
            }
            let attempts = await counts.attempts
            XCTAssertEqual(attempts[tile], code == .timedOut ? 2 : 1)
        }
    }

    func testWarmLaunchWorksOfflineAndLocalModeCannotReuseNetworkTiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AtlasTileStore(root: root)
        let sample = try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "KamoRiver", withExtension: "mvt")))
        let view = FootprintPostcardViewport(center: MKMapPoint(.init(latitude: 47.6, longitude: -122.3)), span: 3_000)
        let request = AtlasRequest(view: view, size: CGSize(width: 393, height: 852), online: true, retry: 0)
        let first = AtlasTiles(scope: "a", store: store, index: { "test" }, fetch: { _, _ in sample })
        let features = try await first.load(request)
        XCTAssertFalse(features.isEmpty)
        let second = AtlasTiles(scope: "a", store: AtlasTileStore(root: root), index: { throw URLError(.notConnectedToInternet) })
        let hit = try await second.load(request)
        XCTAssertEqual(features.count, hit.count)
        let outline = try await second.load(AtlasRequest(view: view, size: request.size, online: false, retry: 0))
        XCTAssertTrue(outline.isEmpty)
    }
}
