import XCTest
@testable import SoloCompass

final class TripImportMarkdownTests: XCTestCase {
    func testGroupsDatesOrdersLocalTimesAndLeavesMissingFieldsEmpty() throws {
        let source = TripImportSource(id: "S1", name: "booking.any", text: "Train 09:30\nMuseum 12:00\nGet a pass")
        let draft = try TripImportMarkdown.parse("""
        ```markdown
        # Week in Tokyo
        <!-- roamorrow-itinerary:v1 -->
        ## ?
        - ? | Get a pass | ? | ? | S1 | Get a pass
        ## 2026-12-02
        - 12:00 | Museum | Ueno | Asia/Tokyo | S1 | Museum 12:00
        - 09:30 | Train | ? | Asia/Tokyo | S1 | Train 09:30
        ```
        """, sources: [source])
        XCTAssertEqual(draft.days.map(\.date), ["2026-12-02", nil])
        XCTAssertEqual(draft.days.first?.events.map(\.title), ["Train", "Museum"])
        XCTAssertNil(draft.days.last?.events.first?.time)
        XCTAssertNil(draft.days.last?.events.first?.location)
        XCTAssertEqual(draft.days.first?.events.first?.sourceName, "booking.any")
    }

    func testDropsInvalidDatesTimesUnknownSourcesAndUnverifiedQuotes() throws {
        let source = TripImportSource(id: "S1", name: "receipt", text: "Check in\n 15:00")
        let draft = try TripImportMarkdown.parse("""
        # Trip
        <!-- roamorrow-itinerary:v1 -->
        ## 2026-02-30
        - 15:00 | Impossible | ? | ? | S1 | Check in 15:00
        ## 2026-12-02
        - 25:00 | Impossible | ? | ? | S1 | Check in 15:00
        - 15:00 | Unknown source | ? | ? | S2 | Check in 15:00
        - 15:00 | Fake quote | ? | ? | S1 | Check out 02:00
        - 15:00 | Check in | ? | ? | S1 | Check in 15:00
        """, sources: [source])
        XCTAssertEqual(draft.days.first?.events.map(\.title), ["Check in"])
        XCTAssertEqual(draft.skippedRows, 4)
        XCTAssertThrowsError(try TripImportMarkdown.parse("# Trip\n- unstructured", sources: [source]))
    }

    func testAddingFilesRetainsEarlierItemsAndKeepsConflictingSources() throws {
        let a = TripImportSource(id: "S1", name: "original.md", text: "Train 09:30")
        let b = TripImportSource(id: "S1", name: "updated.txt", text: "Train 10:30")
        let initial = try makeTrain(source: a, time: "09:30")
        let additional = try makeTrain(source: b, time: "10:30")
        let merged = initial.adding(additional)
        XCTAssertEqual(merged.id, initial.id)
        XCTAssertEqual(merged.days.first?.events.compactMap(\.time), ["09:30", "10:30"])
        XCTAssertEqual(merged.days.first?.reviewIDs.count, 2)
        XCTAssertEqual(merged.adding(additional).days.first?.events.count, 2)
    }

    func testRealQuoteDoesNotMarkInventedFieldsAsConfirmed() throws {
        let source = TripImportSource(id: "S1", name: "train", text: "Train 09:30 on 2026-12-02; Evening coach 19:30 on 2026-12-02")
        let draft = try TripImportMarkdown.parse("""
        # Trip
        <!-- roamorrow-itinerary:v1 -->
        ## 2026-12-02
        - 09:30 | Train | ? | ? | S1 | Train 09:30 on 2026-12-02
        - 09:30 | Evening coach | ? | ? | S1 | Evening coach 19:30 on 2026-12-02
        - 23:59 | Flight | Airport | Europe/Paris | S1 | Train 09:30 on 2026-12-02
        """, sources: [source])
        XCTAssertEqual(draft.days.first?.events.map(\.sourceDetailsNeedReview), [false, true, true])
    }

    private func makeTrain(source: TripImportSource, time: String) throws -> ImportedTrip {
        try TripImportMarkdown.parse("""
        # Trip
        <!-- roamorrow-itinerary:v1 -->
        ## 2026-12-02
        - \(time) | Train | ? | Asia/Tokyo | S1 | Train \(time)
        """, sources: [source])
    }
}
