import MapKit
import XCTest
@testable import SoloCompass

final class AtlasMemoryTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }

    func testCalendarRangeAndDST() throws {
        var local = calendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let end = try XCTUnwrap(local.date(from: DateComponents(year: 2026, month: 3, day: 10, hour: 12)))
        let week = try XCTUnwrap(AtlasPeriod.week.interval(through: end, calendar: local))
        XCTAssertEqual(week.duration, 167 * 3600)
        let month = try XCTUnwrap(AtlasPeriod.month.interval(through: end, calendar: local))
        XCTAssertEqual(local.dateComponents([.day], from: month.start, to: month.end).day, 30)
        XCTAssertEqual(local.component(.hour, from: month.start), 0)
    }

    func testThreeVisitsOnTwoDaysAndAmbiguousPhoto() {
        func visit(_ at: Int64) -> FootprintEntry {
            .init(kind: .visit, at: at, end: at + 1_800_000, latitude: 1, longitude: 1, label: "Cafe")
        }
        let early = visit(0)
        let later = visit(3_600_000)
        let last = visit(86_400_000)
        let photo = FootprintEntry(kind: .photo, at: 1_000, latitude: 1, longitude: 1)
        let day = AtlasDay(.init(entries: [early, photo, later, last]), period: .week, calendar: calendar)
        XCTAssertEqual(day.memory.days.count, 2)
        XCTAssertEqual(day.memory.place(for: early.id)?.visits.count, 3)
        XCTAssertEqual(day.memory.selection(for: photo).visit, early.id)
        let ambiguous = AtlasDay(.init(entries: [early, visit(200), photo]), period: .week, calendar: calendar)
        XCTAssertNil(ambiguous.memory.photoVisit[photo.id])
    }

    func testOvernightAppearsOnBothDaysButCountsOnce() {
        let late = FootprintEntry(kind: .visit, at: 86_000_000, end: 90_000_000, latitude: 1, longitude: 1)
        let page = AtlasDay(.init(entries: [late]), period: .month, calendar: calendar,
                            interval: DateInterval(start: Date(timeIntervalSince1970: 0), duration: 172_800))
        XCTAssertEqual(page.memory.days.count, 2)
        XCTAssertEqual(page.memory.places.count, 1)
    }

    func testOverlapIsSelectableByJourneyAndFrequencyCountsDays() throws {
        func leg(_ at: Int64) -> [FootprintEntry] {
            let id = UUID()
            return [FootprintEntry(kind: .point, at: at, latitude: 1, longitude: 1, segment: id),
                    FootprintEntry(kind: .point, at: at + 30_000, latitude: 1, longitude: 1.001, segment: id)]
        }
        let entries = leg(0) + leg(300_000) + leg(86_400_000)
        let day = AtlasDay(.init(entries: entries), period: .week, calendar: calendar)
        let view = try XCTUnwrap(FootprintPostcardViewport(coordinates: entries.compactMap(\.coordinate)))
        let hits = day.passages(near: CGPoint(x: 200, y: 200), drawing: day.overview,
                                view: view, size: CGSize(width: 400, height: 400))
        XCTAssertEqual(hits.count, 3)
        XCTAssertEqual(day.memory.frequency.first, [2, 2])
    }
}

extension AtlasMemoryTests {
    func testNoAcrossWorldHitAndQuickReturnIsSelectable() {
        let size = CGSize(width: 400, height: 400)
        let tap = CGPoint(x: 200, y: 200)
        func day(_ x: [Double]) -> AtlasDay {
            let points = x.enumerated().map { index, lng in
                FootprintEntry(kind: .point, at: Int64(index) * 30_000, latitude: 0, longitude: lng)
            }
            return AtlasDay(FootprintMapDay(entries: points))
        }
        let view = FootprintPostcardViewport(center: MKMapPoint(.init(latitude: 0, longitude: 0)), span: 4000)
        let crossing = day([179.999, -179.999])
        XCTAssertTrue(crossing.passages(near: tap, drawing: crossing.overview, view: view, size: size).isEmpty)
        let loop = day([0, 0.001, 0])
        XCTAssertEqual(loop.passages(near: tap, drawing: loop.overview, view: view, size: size).count, 2)
    }
}
