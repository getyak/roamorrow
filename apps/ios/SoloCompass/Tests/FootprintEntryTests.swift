import CoreLocation
import XCTest
@testable import SoloCompass

final class FootprintEntryTests: XCTestCase {
    func testDurationOnlyAppearsAtTenMinutes() {
        var visit = FootprintEntry(kind: .visit, at: 1_000)
        XCTAssertNil(visit.displayedMinutes)
        visit.end = visit.at + 599_999
        XCTAssertNil(visit.displayedMinutes)
        visit.end = visit.at + 600_000
        XCTAssertEqual(visit.displayedMinutes, 10)
    }

    func testGapsAndImpossibleJumpsSplitRoute() {
        XCTAssertFalse(FootprintEntry.startsNewSegment(elapsed: 10, distance: 25))
        XCTAssertTrue(FootprintEntry.startsNewSegment(elapsed: 601, distance: 25))
        XCTAssertTrue(FootprintEntry.startsNewSegment(elapsed: 3, distance: 6000))
    }

    func testOnlyConnectedLocationsAreCountedAsRoutes() {
        let entries = [
            FootprintEntry(kind: .point, at: 0, latitude: 18.786, longitude: 98.989),
            FootprintEntry(kind: .point, at: 60_000, latitude: 18.786, longitude: 98.990),
            FootprintEntry(kind: .point, at: 900_000, latitude: 18.790, longitude: 98.990),
            FootprintEntry(kind: .point, at: 1_800_000, latitude: 18.791, longitude: 98.990)
        ]
        let day = FootprintMapDay(entries: entries)
        XCTAssertEqual(day.routes.map(\.count), [2])
        XCTAssertEqual(day.isolatedPoints.count, 2)
        XCTAssertNil(day.routeEndpoint)
        XCTAssertTrue(day.hasMap)

        let sparseDay = FootprintMapDay(entries: Array(entries.suffix(2)))
        XCTAssertTrue(sparseDay.routes.isEmpty)
        XCTAssertEqual(sparseDay.isolatedPoints.count, 2)
        XCTAssertNotNil(sparseDay.cameraPosition)
    }

    func testFavoriteRemovalProducesNewerTombstoneWithoutLocationOrImage() {
        var photo = FootprintEntry(kind: .photo, at: 1_000, latitude: 18.79,
                                   longitude: 98.99, preview: Data([1]), version: 10)
        let previous = photo
        photo.removePhoto()
        XCTAssertEqual(photo.id, previous.id)
        XCTAssertGreaterThan(photo.version, previous.version)
        XCTAssertEqual(photo.deleted, true)
        XCTAssertNil(photo.coordinate)
        XCTAssertNil(photo.preview)
    }

    func testHistoryDefaultsToAllDaysAndCombinesDateAndCity() throws {
        let calendar = Calendar(identifier: .gregorian)
        let older = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 2, day: 20)))
        let newer = try XCTUnwrap(calendar.date(byAdding: .day, value: 3, to: older))
        let chiangMai = FootprintCity(id: "cmi", name: "Chiang Mai", center: .init(latitude: 18.79, longitude: 98.99))
        let bangkok = FootprintCity(id: "bkk", name: "Bangkok", center: .init(latitude: 13.75, longitude: 100.50))
        let first = FootprintEntry(kind: .visit, at: FootprintEntry.timestamp(older), latitude: 18.79, longitude: 98.99)
        let second = FootprintEntry(kind: .photo, at: FootprintEntry.timestamp(newer), latitude: 13.75, longitude: 100.50)
        let third = FootprintEntry(kind: .visit, at: second.at + 60_000, latitude: 18.79, longitude: 98.99)
        let unknown = FootprintEntry(kind: .photo, at: second.at + 90_000)
        let history = FootprintHistory(entries: [first, second, third, unknown], cities: [chiangMai, bangkok], calendar: calendar)

        XCTAssertEqual(history.matchingDays(FootprintFilter()).map(\.date), [older, newer])
        let scope = FootprintFilter(time: .custom(newer...newer), cityID: chiangMai.id)
        XCTAssertEqual(history.select(scope).map.entries, [third])
        XCTAssertEqual(history.matchingDays(scope).first?.stops, 1)
        XCTAssertEqual(history.select(FootprintFilter(cityID: FootprintCity.unassignedID)).map.entries, [unknown])
    }

    func testCityFilterDoesNotJoinAcrossAnExcludedPoint() {
        let city = FootprintCity(id: "cmi", name: "Chiang Mai", center: .init(latitude: 18.79, longitude: 98.99))
        let entries = [
            FootprintEntry(kind: .point, at: 0, latitude: 18.79, longitude: 98.99),
            FootprintEntry(kind: .point, at: 300_000, latitude: 19.50, longitude: 98.99),
            FootprintEntry(kind: .point, at: 560_000, latitude: 18.80, longitude: 98.99)
        ]
        let history = FootprintHistory(entries: entries, cities: [city])
        let map = history.select(FootprintFilter(cityID: city.id)).map
        XCTAssertTrue(map.routes.isEmpty)
        XCTAssertEqual(map.isolatedPoints.count, 2)
    }
}
