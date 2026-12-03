import Foundation
import XCTest
@testable import SoloCompass

final class CalendarCoordinationTests: XCTestCase {
    private let id = "calcoord_0123456789abcdef0123456789abcdef"

    func testLinkContainsOnlyAnOpaqueRequestID() throws {
        let url = try XCTUnwrap(CalendarCoordinationLink.requestURL(id))
        XCTAssertEqual(CalendarCoordinationLink.requestID(url), id)
        XCTAssertEqual(CalendarCoordinationLink.requestURL(in: "已写入。\n" + url.absoluteString), url)
        XCTAssertNil(CalendarCoordinationLink.requestURL(in: url.absoluteString + " " + url.absoluteString))
        for bad in [
            "https://calendar-coordination/\(id)",
            "solocompass://calendar-coordination/\(id)?owner=other",
            "solocompass://calendar-coordination/\(id)#fragment",
            "solocompass://person@calendar-coordination/\(id)",
            "solocompass://calendar-coordination/\(id)/approve",
            "solocompass://calendar-coordination/%63\(id.dropFirst())",
        ] {
            XCTAssertNil(CalendarCoordinationLink.requestID(try XCTUnwrap(URL(string: bad))))
        }
    }

    func testChatIntentOpensAnEditableDraft() {
        XCTAssertTrue(CalendarCoordinationIntent.canOpenDraft(for: "让我们的 Agent 找下周共同空闲的 30 分钟，并安排日程。"))
        XCTAssertTrue(CalendarCoordinationIntent.canOpenDraft(for: "Find when we are both free next week"))
        XCTAssertFalse(CalendarCoordinationIntent.canOpenDraft(for: "不要找共同空闲的时间"))
        XCTAssertFalse(CalendarCoordinationIntent.canOpenDraft(for: "你能做什么？"))
        let address = "ca1_" + String(repeating: "a", count: 72)
        XCTAssertEqual(CalendarCoordinationLink.address(in: "找共同空闲，这是地址 \(address)。"), address)
        XCTAssertNil(CalendarCoordinationLink.address(in: "\(address) \(address)"))
    }

    func testNextWeekUsesRequestTimeZoneAndSurvivesDaylightSaving() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(TravelIdentity.instant("2026-10-31T18:00:00Z"))
        let draft = CalendarCoordinationRange.followingWeek(from: now, zone: zone)
        let body = CalendarCoordinationRange(start: draft.start, end: draft.end, zone: zone)
        XCTAssertEqual(body.start, "2026-11-02T14:00:00Z")
        XCTAssertEqual(body.timezone, zone.identifier)
    }

    func testPartialStatusDoesNotClaimBothBookingsAndRejectsStaleSlots() throws {
        let range = #""range":{"start":"2026-12-07T01:00:00Z","end":"2026-12-07T03:00:00Z","timezone":"Asia/Singapore"}"#
        let slot = #""slot":{"start":"2026-12-07T01:45:00Z","end":"2026-12-07T02:15:00Z"}"#
        let body = """
            {"id":"\(id)",\(range),\(slot),"state":"slot_found","yourBooking":"booked","peerBooking":"failed","organizer":true}
            """
        let value = try JSONDecoder().decode(CalendarCoordinationStatus.self, from: Data(body.utf8))
        XCTAssertTrue(value.valid)
        XCTAssertFalse(value.bothBooked)
        let spoofed = body.replacingOccurrences(of: "slot_found", with: "revoked")
        XCTAssertFalse(try JSONDecoder().decode(CalendarCoordinationStatus.self, from: Data(spoofed.utf8)).valid)
    }
}
