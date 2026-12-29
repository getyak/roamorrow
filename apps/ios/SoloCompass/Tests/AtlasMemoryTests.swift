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

extension AtlasMemoryTests {
    func testWalkIsAnExplicitPublicCopyWithNoTrackOrSourceMetadata() throws {
        let visit = FootprintEntry(kind: .visit, at: 0, end: 900_000, latitude: 1, longitude: 1,
                                   accuracy: 10, label: "Cafe")
        var other = visit
        other.id = UUID()
        other.label = "Library"
        other.latitude = 2
        var privateStop = visit
        privateStop.id = UUID()
        privateStop.label = "Private"
        privateStop.stopIcon = .home
        var overnight = other
        overnight.id = UUID()
        overnight.label = "Lodging"
        overnight.end = 32_400_000
        let entries = [visit, privateStop, overnight, other]
        let memory = FootprintStopMemory()
        XCTAssertTrue(WalkRecommendation.candidates(entries, privacy: nil, memory: memory).isEmpty)
        let visible = WalkRecommendation.candidates(entries, privacy: .init(places: []), memory: memory)
        XCTAssertEqual(visible.map(\.id), [visit.id, other.id])
        let hidden = try XCTUnwrap(FootprintPostcardPrivacy.Place(id: visit.id, coordinate: XCTUnwrap(visit.coordinate)))
        let protected = WalkRecommendation.candidates(entries, privacy: .init(places: [hidden]), memory: memory)
        XCTAssertEqual(protected.map(\.id), [other.id])
        let draft = try XCTUnwrap(WalkRecommendation.draft(stops: visible.compactMap(\.label), note: "沿河走"))
        let data = try JSONEncoder().encode(draft)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["v", "stops", "note"])
        let url = try XCTUnwrap(draft.link)
        XCTAssertEqual(url.host, "roamorrow.com")
        XCTAssertNil(url.query)
        XCTAssertFalse(url.absoluteString.contains(visit.id.uuidString))
        XCTAssertNil(WalkRecommendation.draft(stops: ["Cafe", " cafe "], note: ""))
    }

    func testOurStreetOnlyAcceptsTwoFriendsAndFixedSignsInThisThread() throws {
        let id = ConversationId(rawValue: "one")
        let now = "2026-12-01T11:00:00Z"
        let later = "2026-12-08T11:00:00Z"
        let thread = Conversation(id: id, participantIds: ["a", "b"], type: .friendDirect, createdAt: now, updatedAt: later)
        func message(_ sender: String, _ text: String, _ date: String, threadID: ConversationId? = nil) -> ChatMessage {
            ChatMessage(id: .init(rawValue: UUID().uuidString), conversationId: threadID ?? id,
                        senderId: sender, body: text, createdAt: date)
        }
        let cafe = FriendStreet.Shop.cafe.message
        let books = FriendStreet.Shop.books.message
        let rows = [message("a", cafe, now), message("b", books, now), message("a", FriendStreet.Shop.art.message, later),
                    message("b", cafe, later, threadID: ConversationId(rawValue: "other")),
                    message("b", cafe + " 12.34,56.78", later), message("c", books, later)]
        let street = try XCTUnwrap(FriendStreet(conversation: thread, user: "a", messages: rows))
        XCTAssertEqual(street.mine, .art)
        XCTAssertEqual(street.theirs, .books)
        XCTAssertEqual(street.chapters.count, 2)
        XCTAssertEqual(street.chapters.last?.mine, .cafe)
        XCTAssertNil(FriendStreet(conversation: thread, user: "c", messages: rows))
        let group = Conversation(id: id, participantIds: ["a", "b", "c"], type: .groupRoute, createdAt: now, updatedAt: later)
        XCTAssertNil(FriendStreet(conversation: group, user: "a", messages: rows))
    }
}

extension AtlasMemoryTests {
    func testOverlappingStoresCannotBothClaimPhoto() {
        let a = FootprintEntry(kind: .visit, at: 0, end: 3_600_000, latitude: 1, longitude: 1, label: "Cafe")
        var b = a
        b.id = UUID()
        b.latitude = 1.0002
        b.label = "Library"
        let photo = FootprintEntry(kind: .photo, at: 7_000, latitude: 1.0001, longitude: 1)
        let index = FootprintReview.PhotoIndex(places: FootprintReview.mapPlaces([a, b]), photos: [photo])
        XCTAssertTrue(index.byPlace.isEmpty)
        XCTAssertTrue(index.byVisit.isEmpty)
        XCTAssertTrue(index.owner.isEmpty)
    }

    func testPassageRestoresByFixAfterEarlierSegmentSync() {
        let a = FootprintEntry(kind: .point, at: 3_000, latitude: 1, longitude: 1, segment: UUID())
        let b = FootprintEntry(kind: .point, at: 4_000, latitude: 1, longitude: 1.0001, segment: a.segment)
        let pass = AtlasPassage(id: a.id, trail: 0, index: 0, date: a.date)
        let selection = AtlasSelection(passages: [pass], passage: pass)
        var c = a
        c.id = UUID()
        c.segment = UUID()
        c.at = 1_000
        var d = c
        d.id = UUID()
        d.at = 2_000
        let updated = AtlasDay(.init(entries: [c, d, a, b]))
        XCTAssertEqual(updated.restored(selection).passage?.trail, 1)
        XCTAssertEqual(AtlasDay(.init(entries: [c, d])).restored(selection), AtlasSelection())
    }
}
