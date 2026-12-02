import Foundation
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
}
