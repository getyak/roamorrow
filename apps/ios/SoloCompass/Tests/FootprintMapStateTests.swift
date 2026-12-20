import MapKit
import CoreLocation
import Observation
import SwiftUI
import XCTest
@testable import SoloCompass

@MainActor
final class FootprintMapStateTests: XCTestCase {
    func testChangingAndRestoringAFilterInvalidatesTheOriginalRequest() {
        var state = FootprintMapState()
        let original = state.filter
        let firstEpoch = state.epoch
        state.selection = UUID()
        state.routePreview = .init(trails: [], bounds: .world)
        state.presentedRoutePreview = state.routePreview

        XCTAssertTrue(state.setFilter(FootprintFilter(cityID: "cmi")))
        XCTAssertNil(state.selection)
        XCTAssertNil(state.routePreview)
        XCTAssertNil(state.presentedRoutePreview)
        XCTAssertTrue(state.setFilter(original))
        XCTAssertNotEqual(state.epoch, firstEpoch)

        let currentEpoch = state.epoch
        XCTAssertFalse(state.setFilter(original))
        XCTAssertEqual(state.epoch, currentEpoch)
    }

    func testClearingHistoryDiscardsAccountSpecificPresentation() {
        var state = FootprintMapState()
        state.loadedFilter = state.filter
        state.historyRevision = 12
        state.loadingPhotos = true
        state.showsJournal = true
        state.showsFilters = true
        state.presentedRoutePreview = .init(trails: [], bounds: .world)
        let originalEpoch = state.epoch

        state.clearHistory()

        XCTAssertNotEqual(state.epoch, originalEpoch)
        XCTAssertNil(state.loadedFilter)
        XCTAssertNil(state.historyRevision)
        XCTAssertFalse(state.loadingPhotos)
        XCTAssertFalse(state.showsJournal)
        XCTAssertFalse(state.showsFilters)
        XCTAssertNil(state.presentedRoutePreview)
    }

    func testLocationStatusOnlyInvalidatesWhenFixQualityChanges() {
        let display = CompanionMapLocation()
        let first = CLLocation(latitude: 22, longitude: 114)
        let second = CLLocation(latitude: 22.01, longitude: 114)
        let deadline = Date().addingTimeInterval(30)
        display.update(.init(location: first, quality: .reliable, expiresAt: deadline))

        let statusChanged = DispatchSemaphore(value: 0)
        withObservationTracking { _ = display.quality } onChange: { statusChanged.signal() }
        let locationChanged = DispatchSemaphore(value: 0)
        withObservationTracking { _ = display.fix } onChange: { locationChanged.signal() }

        display.update(.init(location: second, quality: .reliable, expiresAt: deadline))

        XCTAssertEqual(locationChanged.wait(timeout: .now()), .success)
        XCTAssertEqual(statusChanged.wait(timeout: .now()), .timedOut)
        XCTAssertEqual(display.fix?.location, second)

        display.update(nil)

        XCTAssertEqual(statusChanged.wait(timeout: .now()), .success)
        XCTAssertNil(display.quality)
    }
}

extension FootprintMapStateTests {
    func testReopeningUsesSettledMapKitCameraUntilSelectionOrJournalChanges() throws {
        var state = FootprintMapState()
        let presentation = MapCoordinatePresentation()
        let camera = MapCamera(centerCoordinate: .init(latitude: 18, longitude: 99),
                               distance: 3_500, heading: 25, pitch: 15)
        state.settledCamera = camera
        state.userMovedCamera = true
        state.restoreCamera(on: presentation)
        let restored = try XCTUnwrap(presentation.position.camera)
        XCTAssertEqual(restored.centerCoordinate.latitude, camera.centerCoordinate.latitude)
        XCTAssertEqual(restored.centerCoordinate.longitude, camera.centerCoordinate.longitude)
        XCTAssertEqual(restored.distance, camera.distance)
        XCTAssertEqual(restored.heading, camera.heading)
        XCTAssertEqual(restored.pitch, camera.pitch)
        XCTAssertTrue(state.userMovedCamera)

        XCTAssertTrue(state.setFilter(.init(time: .week)))
        XCTAssertNil(state.settledCamera)
        state.settledCamera = camera
        state.clearHistory()
        XCTAssertNil(state.settledCamera)
    }

    func testReuseRequiresUnchangedJournalAccessDayAndFilter() throws {
        let journal = FootprintJournalIdentity(scope: "fixture", generation: 1)
        let snapshot = FootprintJournalSnapshot(journal: journal, accessRevision: 0)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var state = FootprintMapState()
        state.snapshot = snapshot
        state.loadedDay = today
        state.loadedFilter = state.filter
        state.historyRevision = 17
        let projection = FootprintDrawingQuery(revision: 3, calibration: 1, bounds: .world)
        state.projectedQuery = projection
        XCTAssertTrue(state.canReuse(revision: 17, snapshot: snapshot, today: today, calendar: calendar))
        XCTAssertFalse(state.canReuse(revision: 18, snapshot: snapshot, today: today, calendar: calendar))
        XCTAssertFalse(state.canReuse(revision: 17, snapshot: nil, today: today, calendar: calendar))
        let deleted = FootprintJournalSnapshot(journal: journal, accessRevision: 1)
        let rebound = FootprintJournalSnapshot(journal: .init(scope: "fixture", generation: 2), accessRevision: 0)
        for other in [deleted, rebound] {
            XCTAssertFalse(state.canReuse(revision: 17, snapshot: other, today: today, calendar: calendar))
        }
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
        XCTAssertFalse(state.canReuse(revision: 17, snapshot: snapshot, today: tomorrow, calendar: calendar))
        XCTAssertTrue(state.setFilter(.init(time: .week)))
        XCTAssertNil(state.projectedQuery)
        XCTAssertTrue(state.setFilter(.init()))
        XCTAssertFalse(state.canReuse(revision: 17, snapshot: snapshot, today: today, calendar: calendar))
        state.clearHistory()
        XCTAssertNil(state.snapshot)
        XCTAssertNil(state.loadedDay)
    }

    func testPreviewSkipsPhotoOnlyDaysAndKeepsPointTombstones() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "fixture", directory: folder)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 3, day: 9)))
        let day = try XCTUnwrap(calendar.dateInterval(of: .day, for: date))
        XCTAssertEqual(day.duration, 23 * 3600)
        let start = FootprintEntry.timestamp(day.start)
        let end = FootprintEntry.timestamp(day.end)
        let range = start..<end
        let visit = FootprintEntry(kind: .visit, at: start - 60_000, end: start + 60_000)
        try disk.save(visit)
        let points = (0..<3).map { index in
            FootprintEntry(kind: .point, at: start + Int64(index * 1000), latitude: 37,
                           longitude: -122, deleted: index == 1 ? true : nil)
        }
        for entry in points { try disk.save(entry) }
        let photo = FootprintEntry(kind: .photo, at: end, latitude: 37, longitude: -122, preview: Data([42]))
        try disk.save(photo)
        let preview = try FootprintDisk.mapEntries(at: disk.url, calendar: calendar)
        XCTAssertEqual(preview, points)
        XCTAssertTrue(FootprintMapDay(entries: preview).routes.isEmpty)
        XCTAssertFalse(try FootprintDisk.hasPhotos(at: disk.url, in: range))
        XCTAssertTrue(try FootprintDisk.hasPhotos(at: disk.url, in: end..<(end + 1)))
        let window = try FootprintDisk.mapEntries(at: disk.url, calendar: calendar, days: [day.start, day.end])
        XCTAssertEqual(window.map(\.id), points.map(\.id) + [photo.id])
        XCTAssertNil(window.last?.preview)
        let journal = try FootprintDisk.history(at: disk.url, includePhotos: true, range: range)
        XCTAssertEqual(journal, [visit] + points)
    }

    func testIncrementalHistoryMatchesFullReadAfterMovingAndRemovingEntries() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let city = FootprintCity(id: "city", name: "Fixture", center: .init(latitude: 18, longitude: 99))
        let midnight = FootprintEntry.timestamp(today)
        let segment = UUID()
        let points = [-2, -1, 1, 2].map { offset in
            FootprintEntry(kind: .point, at: midnight + Int64(offset * 1000), latitude: 18, longitude: 99, segment: segment)
        }
        var photo = FootprintEntry(kind: .photo, at: midnight - 5000, latitude: 18, longitude: 99)
        let old = FootprintHistory(entries: [photo] + points, cities: [city], calendar: calendar)
        XCTAssertEqual(old.select(.init()).map.routes.map(\.count), [4])
        XCTAssertEqual(old.select(.init(time: .custom(today...today))).map.routes.map(\.count), [2])
        photo.at = midnight + 5000
        var log = FootprintHistoryChanges()
        log.record([photo], revision: 11)
        let moved = try XCTUnwrap(log.changes(since: 10, through: 11))
        XCTAssertEqual(old.affectedDays(moved), [yesterday, today])
        var latest = points
        latest[2].deleted = true
        log.record([latest[2]], revision: 12)
        let delta = try XCTUnwrap(log.changes(since: 10, through: 12))
        let updated = old.replacing(old.affectedDays(delta), with: latest + [photo])
        let full = FootprintHistory(entries: latest + [photo], cities: [city], calendar: calendar)
        XCTAssertEqual(updated.select(.init()).map.recordedSegments, full.select(.init()).map.recordedSegments)
        XCTAssertEqual(updated.select(.init()).map.routes.map(\.count), [2])
        XCTAssertEqual(updated.days.map(\.entryCount), [2, 2])
        XCTAssertEqual(updated.entryIDs(on: today, cityID: city.id), [points[3].id, photo.id])
        XCTAssertTrue(updated.entryIDs(on: today, cityID: "other").isEmpty)
        XCTAssertNil(log.changes(since: 9, through: 12))
        XCTAssertNil(log.changes(since: 11, through: 13))
        log.record([photo], revision: 14)
        XCTAssertNil(log.changes(since: 12, through: 14))
    }

    func testUnchangedDaysKeepIndependentRoutesAndZoomRefinesVisibleSamples() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let start = FootprintEntry.timestamp(today)
        let segment = UUID()
        let points = (0..<2048).map { index in
            FootprintEntry(kind: .point, at: start + Int64(index * 1000), latitude: 18,
                           longitude: 99 + Double(index) / 10_000, segment: segment)
        }
        let older = [FootprintEntry(kind: .point, at: start - 8_000_000, latitude: 18, longitude: 99)]
        let history = FootprintHistory(entries: older + points, calendar: calendar)
        let updated = history.replacing([today], with: points)
        let map = updated.select(.init()).map
        XCTAssertEqual(map.entries, older + points)
        XCTAssertEqual(map.isolatedPoints.count, 1)
        XCTAssertEqual(map.recordedSegments.map(\.count), [1, points.count])
        let world = try XCTUnwrap(map.drawing(in: .world).trails.first)
        XCTAssertEqual(world.coordinates.count, FootprintMapDay.routePointLimit)
        let focus = try XCTUnwrap(points[1050].coordinate)
        let p = MKMapPoint(focus)
        let bounds = MKMapRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20)
        let detail = try XCTUnwrap(map.drawing(in: bounds).trails.first)
        XCTAssertEqual(detail.id, world.id)
        XCTAssertTrue(detail.coordinates.contains { $0.longitude == focus.longitude })
        XCTAssertLessThan(detail.coordinates.count, world.coordinates.count)
        XCTAssertEqual(map.routeSamples.first, points)
    }
}
