import Foundation
import MapKit
import XCTest
@testable import SoloCompass

final class FootprintReviewTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .gmt
        return calendar
    }

    private var today: Date { calendar.startOfDay(for: Date(timeIntervalSince1970: 1_796_169_600)) }

    private func date(_ hours: Double) -> Date { today.addingTimeInterval(hours * 3600) }

    private func visit(_ start: Double, _ end: Double?, _ name: String?, latitude: Double = 31.23) -> FootprintEntry {
        FootprintEntry(kind: .visit, at: FootprintEntry.timestamp(date(start)),
                       end: end.map { FootprintEntry.timestamp(date($0)) },
                       latitude: latitude, longitude: 121.47, accuracy: 15, label: name)
    }

    private func point(_ hours: Double, segment: UUID) -> FootprintEntry {
        FootprintEntry(kind: .point, at: FootprintEntry.timestamp(date(hours)),
                       latitude: 31.24, longitude: 121.47, accuracy: 8, segment: segment)
    }

    func testYesterdayClipsOvernightVisitsAndKeepsUnknownDuration() {
        let overnight = visit(-25, -23, "Hotel")
        let open = visit(-3, nil, "Cafe")
        let review = FootprintReview(entries: [open, overnight, visit(0, 1, "Today")], now: date(2), calendar: calendar)

        XCTAssertEqual(review.yesterdayVisits.map(\.id), [overnight.id, open.id])
        XCTAssertEqual(review.yesterdayVisits.map(\.secondsInWindow), [3600, nil])
        XCTAssertEqual(review.yesterdayVisits.first?.durationSeconds, 7200)
    }

    func testLookupShowsVisitNearbySampleAndUnbridgedGap() {
        let stay = visit(-31, -30, "Museum")
        let firstSegment = UUID()
        let before = point(-10, segment: firstSegment)
        let after = point(-9, segment: UUID())
        let adjacent = point(-8.99, segment: after.segment ?? UUID())
        let review = FootprintReview(entries: [after, stay, adjacent, before], now: date(2), calendar: calendar)

        XCTAssertEqual(review.position(at: date(-30.5)), .visit(stay))
        XCTAssertEqual(review.position(at: before.date), .sample(before))
        XCTAssertEqual(review.position(at: date(-8.997)), .sample(after))
        XCTAssertEqual(review.position(at: date(-9.5)), .missing(before: before.date, after: after.date))
        XCTAssertEqual(review.position(at: date(-8)), .missing(before: adjacent.date, after: nil))
        XCTAssertEqual(review.yesterdayGaps.map(\.start), [before.date])
        XCTAssertEqual(review.yesterdayGaps.map(\.end), [after.date])
    }

    func testChangedSegmentDoesNotGuessBetweenNearbySamples() {
        let before = point(-10, segment: UUID())
        let after = point(-9.99, segment: UUID())
        let review = FootprintReview(entries: [before, after], now: date(2), calendar: calendar)

        XCTAssertEqual(review.position(at: date(-9.995)), .missing(before: before.date, after: after.date))
    }

    func testNearRouteSampleWinsOverConflictingVisit() {
        let visit = visit(-11, -8, "Cafe")
        let segment = UUID()
        let before = point(-10.01, segment: segment)
        let after = point(-9.98, segment: segment)
        let review = FootprintReview(entries: [visit, before, after], now: date(2), calendar: calendar)

        XCTAssertEqual(review.position(at: date(-10)), .sample(before))
    }

    func testRepeatedUnnamedVisitJoinsAnUnambiguousNamedPlace() throws {
        let named = visit(-25, -24, "Library")
        let unnamed = visit(-15, -13, nil, latitude: 31.2301)
        let other = visit(-10, -9, "Cafe", latitude: 31.2305)
        let review = FootprintReview(entries: [named, unnamed, other], now: date(2), calendar: calendar)

        let longest = try XCTUnwrap(review.longestPlaces.first)
        XCTAssertEqual(longest.name, "Library")
        XCTAssertEqual(longest.totalSeconds, 10_800)
        XCTAssertEqual(longest.visits.map(\.id), [unnamed.id, named.id])
        XCTAssertEqual(review.recentPlaces.count, 2)
    }

    func testUnnamedVisitStaysSeparateWhenTwoNamedPlacesCouldMatch() {
        let cafe = visit(-25, -24, "Cafe", latitude: 31.23005)
        let library = visit(-21, -20, "Library", latitude: 31.23010)
        let unnamed = visit(-15, -13, nil, latitude: 31.23015)
        let repeated = visit(-9, -8, nil, latitude: 31.23015)
        let review = FootprintReview(entries: [cafe, library, unnamed, repeated], now: date(2), calendar: calendar)

        XCTAssertEqual(review.recentPlaces.count, 3)
        XCTAssertNil(review.recentPlaces.first?.name)
        XCTAssertEqual(review.recentPlaces.first?.visits.map(\.id), [repeated.id, unnamed.id])
        XCTAssertEqual(review.longestPlaces.first?.totalSeconds, 10_800)
    }

    func testCalendarWindowsUseActualDayStartAfterMidnightClockChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 9, day: 8, hour: 12)))
        let window = FootprintReview.Window(now: now, calendar: calendar)

        XCTAssertEqual(calendar.component(.hour, from: window.today), 1)
        XCTAssertEqual(calendar.component(.hour, from: window.yesterday), 0)
        XCTAssertEqual(calendar.component(.hour, from: window.dayBefore), 0)
        XCTAssertEqual(calendar.component(.hour, from: window.recentStart), 0)
    }

    func testRecentPlacesSeparateDistantNamesAndRankByNonOverlappingTime() throws {
        let old = visit(-193, -192, "Old")
        let first = visit(-65, -61, "Library")
        let overlaps = visit(-63, -60, "Library", latitude: 31.2301)
        let returns = visit(-15, -14, "Library")
        let other = visit(-8, -7, "Library", latitude: 31.25)
        let open = visit(-2, nil, "Current")
        let review = FootprintReview(entries: [returns, open, old, overlaps, other, first], now: date(2),
                                     calendar: calendar)

        XCTAssertEqual(review.recentPlaces.first?.name, "Current")
        XCTAssertEqual(review.recentPlaces.filter { $0.name == "Library" }.count, 2)
        let longest = try XCTUnwrap(review.longestPlaces.first)
        XCTAssertEqual(longest.name, "Library")
        XCTAssertEqual(longest.totalSeconds, 21_600)
        XCTAssertEqual(longest.visits.map(\.id), [returns.id, overlaps.id, first.id])
        XCTAssertEqual(longest.longestVisit?.id, first.id)
        XCTAssertFalse(review.longestPlaces.contains { $0.name == "Current" })
        XCTAssertFalse(review.recentPlaces.contains { $0.name == "Old" })
    }

    func testMapPlacesGroupOldVisitsWithoutCountingTheSameTimeTwice() throws {
        let first = visit(-240, -239, "Library")
        let overlap = visit(-239.5, -238, "Library", latitude: 31.2301)
        let next = visit(-20, -19, "Library")
        let adjacent = visit(-20, -19, "Bakery", latitude: 31.2301)
        var deleted = visit(-8, -5, "Library")
        deleted.deleted = true

        let places = FootprintReview.mapPlaces([next, overlap, adjacent, first, deleted])
        let library = try XCTUnwrap(places.first { $0.name == "Library" })
        XCTAssertEqual(places.count, 2)
        XCTAssertEqual(library.mapID, first.id)
        XCTAssertEqual(library.visits.map(\.id), [next.id, overlap.id, first.id])
        XCTAssertEqual(library.totalSeconds, 10_800)
    }

    func testPlacePhotosRespectOverlapsGapsDistanceAndLimit() throws {
        let place = try XCTUnwrap(FootprintReview.mapPlaces([
            visit(1, 4, "Library"), visit(2, 3, "Library"), visit(6, 7, "Library"), visit(8, nil, "Library")
        ]).first)
        func photo(_ hour: Double, latitude: Double = 31.23) -> FootprintEntry {
            FootprintEntry(kind: .photo, at: FootprintEntry.timestamp(date(hour)), latitude: latitude, longitude: 121.47)
        }
        let inside = [photo(1), photo(2.5), photo(3.8), photo(6), photo(7)]
        let outside = [photo(0), photo(5), photo(6.5, latitude: 31.3), photo(8.5)]
        let journal = (inside + outside).sorted { $0.at < $1.at }
        XCTAssertEqual(place.relatedPhotos(in: journal), Array(inside.reversed()))
        let burst = (0..<40).map { photo(2 + Double($0) / 100) }
        XCTAssertEqual(place.relatedPhotos(in: burst), Array(burst.suffix(16).reversed()))
    }

    @MainActor
    func testJournalResamplesPhotoMarkersWhenZoomingAndPanning() throws {
        let first = FootprintEntry(kind: .photo, at: 1, latitude: 35.68, longitude: 139.75)
        let second = FootprintEntry(kind: .photo, at: 2, latitude: 35.68, longitude: 139.76)
        let day = FootprintMapDay(entries: [first, second])
        let projection = MapKitCoordinateSpace(renderStyles: [.standard]).renderProjection()
        let point = MKMapPoint(try XCTUnwrap(first.coordinate))
        let city = MKMapRect(x: point.x - 2_000, y: point.y - 5_000, width: 12_000, height: 10_000)
        let street = MKMapRect(x: point.x - 500, y: point.y - 500, width: 1_000, height: 1_000)

        XCTAssertEqual(day.journalDrawing(in: .world, projection: projection).drawing.markers.map(\.id), [second.id])
        XCTAssertEqual(day.journalDrawing(in: city, projection: projection).drawing.markers.map(\.id), [second.id, first.id])
        XCTAssertEqual(day.journalDrawing(in: street, projection: projection).drawing.markers.map(\.id), [first.id])
    }

    @MainActor
    func testJournalKeepsUnverifiedRoutesInTheIndependentPreviewOnly() throws {
        let day = FootprintMapDay(entries: [
            .init(kind: .point, at: 0, latitude: 32.147, longitude: 114.091),
            .init(kind: .point, at: 60_000, latitude: 32.149, longitude: 114.091)
        ])
        let projection = MapKitCoordinateSpace(renderStyles: [.standard]).renderProjection()
        let bounds = try XCTUnwrap(day.latestTrailFrame?.position.rect)
        let output = day.journalDrawing(in: bounds, projection: projection)
        XCTAssertTrue(output.drawing.trails.isEmpty)
        XCTAssertEqual(output.preview?.trails.count, 1)
        XCTAssertEqual(output.preview?.bounds.width, bounds.width)
        XCTAssertNil(day.journalDrawing(in: bounds.offsetBy(dx: 100_000, dy: 0), projection: projection).preview)
    }

    func testPhotoRequestsDistinguishEqualVersionsAndAccountChanges() {
        let journal = FootprintJournalIdentity(scope: "one", generation: 1)
        let first = FootprintEntry(kind: .photo, at: 1, version: 10)
        let second = FootprintEntry(kind: .photo, at: 2, version: 10)
        let request = FootprintPhotoRequest(entry: first, journal: journal)
        XCTAssertNotEqual(request, FootprintPhotoRequest(entry: second, journal: journal))
        XCTAssertNotEqual(request, FootprintPhotoRequest(entry: first, journal: .init(scope: "one", generation: 2)))
        XCTAssertNotEqual(request, FootprintPhotoRequest(entry: first, journal: .init(scope: "two", generation: 1)))
        XCTAssertNotEqual(request, FootprintPhotoRequest(entry: first, journal: nil))
        var updated = first
        updated.version += 1
        XCTAssertNotEqual(request, FootprintPhotoRequest(entry: updated, journal: journal))
    }

    func testVisitDetailReadSeesEditsAndRespectsJournalAndDeletion() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "one", directory: folder)
        let other = try FootprintDisk(scope: "two", directory: folder)
        var entry = visit(-5, -4, "Library")
        try disk.save(entry)
        XCTAssertEqual(try FootprintDisk.visit(at: disk.url, id: entry.id), entry)
        XCTAssertNil(try FootprintDisk.visit(at: other.url, id: entry.id))
        entry.label = "Cafe"
        entry.version += 1
        try disk.save(entry)
        XCTAssertEqual(try FootprintDisk.visit(at: disk.url, id: entry.id)?.label, "Cafe")
        XCTAssertEqual(try disk.removeEntries([entry.id], kind: .visit, pending: false), 1)
        XCTAssertNil(try FootprintDisk.visit(at: disk.url, id: entry.id))
    }
}

extension FootprintReviewTests {
    func testBranchIdentityAndPhotoBelongToOriginalVisit() throws {
        var early = visit(-21, -20, "Cafe")
        var later = visit(-7, -6, "Cafe", latitude: 31.2307)
        var photo = visit(-20.5, nil, nil, latitude: 31.23001)
        photo.kind = .photo
        let separate = FootprintReview.mapPlaces([early, later])
        XCTAssertEqual(separate.count, 2)
        XCTAssertEqual(separate.last?.relatedPhotos(in: [photo]), [photo])
        XCTAssertEqual(separate.first?.relatedPhotos(in: [photo]), [])
        early.localPlaceID = UUID()
        later.localPlaceID = early.localPlaceID
        let confirmed = try XCTUnwrap(FootprintReview.mapPlaces([early, later]).first)
        XCTAssertEqual(confirmed.visits.count, 2)
        XCTAssertEqual(confirmed.relatedPhotos(in: [photo]), [photo])
        later.latitude = early.latitude
        later.localPlaceID = UUID()
        XCTAssertEqual(FootprintReview.mapPlaces([early, later]).count, 2)
        let unconfirmed = visit(-3, -2, "Cafe")
        XCTAssertEqual(FootprintReview.mapPlaces([unconfirmed, early, later]).count, 3)
    }

    func testDeletedFixCannotSupplyPositionInReview() {
        let segment = UUID()
        let a = point(-10, segment: segment)
        var b = point(-9.99, segment: segment)
        b.deleted = true
        let c = point(-9.98, segment: segment)
        let review = FootprintReview(entries: [a, b, c], now: today, calendar: calendar)
        XCTAssertEqual(review.position(at: b.date), .missing(before: a.date, after: c.date))
    }
}
