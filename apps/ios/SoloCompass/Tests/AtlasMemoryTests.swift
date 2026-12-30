import MapKit
import XCTest
@testable import SoloCompass

final class AtlasMemoryTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .gmt
        return value
    }

    func testCompactTalliesKeepTheNumberAndUnitTogether() {
        for (kind, key) in [(AtlasTally.days, "Day"), (.stops, "Stop"), (.photos, "Photo")] {
            let one = kind.label(1)
            XCTAssertFalse(one.contains(" "))
            XCTAssertEqual(one.replacingOccurrences(of: "\u{00a0}", with: " "),
                           String.localizedStringWithFormat(FootprintText.text("atlas.one" + key), 1))
            let many = kind.label(52)
            XCTAssertFalse(many.contains(" "))
            let plural = FootprintText.text("atlas." + key.lowercased() + "s")
            XCTAssertEqual(many.replacingOccurrences(of: "\u{00a0}", with: " "),
                           String.localizedStringWithFormat(plural, 52))
        }
        for count in [1, 3] {
            let visits = AtlasTally.visits.label(count)
            XCTAssertFalse(visits.contains(" "))
            XCTAssertEqual(visits.replacingOccurrences(of: "\u{00a0}", with: " "), FootprintText.arrivals(count))
        }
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
        var early = visit(0)
        early.city = "Kyoto"
        let later = visit(3_600_000)
        let last = visit(86_400_000)
        let photo = FootprintEntry(kind: .photo, at: 1_000, latitude: 1, longitude: 1)
        let day = AtlasDay(.init(entries: [early, photo, later, last]), period: .week, calendar: calendar)
        XCTAssertEqual(day.memory.days.count, 2)
        XCTAssertEqual(day.memory.place(for: early.id)?.visits.count, 3)
        XCTAssertEqual(day.memory.selection(for: photo).visit, early.id)
        XCTAssertTrue(day.memory.includes(photo, in: AtlasSelection(area: "Kyoto")))
        XCTAssertFalse(day.memory.includes(photo, in: AtlasSelection(area: "Tokyo")))
        let ambiguous = AtlasDay(.init(entries: [early, visit(200), photo]), period: .week, calendar: calendar)
        XCTAssertNil(ambiguous.memory.photoVisit[photo.id])
        let open = day.memory.selection(for: photo)
        let changed = ambiguous.restored(open)
        XCTAssertEqual(changed.photo, photo.id)
        XCTAssertNil(changed.visit)
        XCTAssertEqual(day.restored(changed), open)
        XCTAssertEqual(AtlasDay(.init(entries: [early])).restored(open), AtlasSelection())
    }

    func testOvernightAppearsOnBothDaysButCountsOnce() {
        let late = FootprintEntry(kind: .visit, at: 86_000_000, end: 90_000_000, latitude: 1, longitude: 1)
        let before = FootprintEntry(kind: .photo, at: 86_200_000, latitude: 1, longitude: 1)
        let after = FootprintEntry(kind: .photo, at: 87_000_000, latitude: 1, longitude: 1)
        let page = AtlasDay(.init(entries: [late, before, after]), period: .month, calendar: calendar,
                            interval: DateInterval(start: Date(timeIntervalSince1970: 0), duration: 172_800))
        XCTAssertEqual(page.memory.days.count, 2)
        XCTAssertEqual(page.memory.places.count, 1)
        let focus = page.memory.selection(for: after)
        XCTAssertEqual(focus.visit, late.id)
        XCTAssertEqual(focus.day, Date(timeIntervalSince1970: 86_400))
        XCTAssertEqual(page.memory.visitPhotos(late.id, on: focus.day), [after])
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
        other.label = "Cafe"
        let branches = WalkRecommendation.candidates([visit, other], privacy: .init(places: []), memory: memory)
        XCTAssertEqual(branches.count, 2)
        XCTAssertNotNil(WalkRecommendation.draft(stops: ["Cafe North", "Cafe West"], note: ""))
        let data = try JSONEncoder().encode(draft)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["v", "stops", "note"])
        let url = try XCTUnwrap(draft.link)
        XCTAssertEqual(url.host, "roamorrow.com")
        XCTAssertNil(url.query)
        XCTAssertFalse(url.absoluteString.contains(visit.id.uuidString))
        XCTAssertNil(WalkRecommendation.draft(stops: ["Cafe", " cafe "], note: ""))
    }

    func testStreetReloadIsLimitedToTheSameJournal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var street = FriendStreet()
        street.choose(.cafe, now: .now)
        try FootprintDisk(scope: "one", directory: directory).setStreets([street])
        XCTAssertEqual(try FootprintDisk(scope: "one", directory: directory).streets(), [street])
        XCTAssertEqual(try FootprintDisk(scope: "two", directory: directory).streets(), [])
    }

    func testGuestStreetMovesOnlyOnceAndItsReplyStillWorks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let guest = try FootprintDisk(scope: "guest", directory: directory)
        var street = FriendStreet()
        street.choose(.cafe, now: .now)
        try guest.setStreets([street])
        var friend = FriendStreet(id: street.id)
        XCTAssertTrue(friend.accept(try XCTUnwrap(street.outgoing), now: .now))
        friend.choose(.books, now: .now)
        XCTAssertTrue(try guest.sealGuestJournal(for: "first", mayClaim: true))
        XCTAssertTrue(try guest.streets().isEmpty)
        let first = try FootprintDisk(scope: "first", directory: directory)
        let other = try FootprintDisk(scope: "other", directory: directory)
        XCTAssertThrowsError(try other.importGuestJournal(guest, scope: "other"))
        try first.importGuestJournal(guest, scope: "first")
        var imported = try XCTUnwrap(first.streets().first)
        XCTAssertTrue(imported.accept(try XCTUnwrap(friend.outgoing), now: .now))
        try first.setStreets([imported])
        var newStreet = FriendStreet()
        newStreet.choose(.music, now: .now)
        try guest.setStreets([newStreet])
        XCTAssertTrue(try guest.sealGuestJournal(for: "first", mayClaim: false))
        try first.importGuestJournal(guest, scope: "first")
        XCTAssertEqual(try guest.streets(), [newStreet])
        XCTAssertEqual(try first.streets(), [imported])
        XCTAssertTrue(try other.streets().isEmpty)
    }

    func testStreetRoundTripPersistsAndRejectsReplayOrThirdShop() throws {
        let now = Date(timeIntervalSince1970: 1_799_000_000)
        var a = FriendStreet()
        a.choose(.cafe, now: now)
        let url = try XCTUnwrap(a.outgoing?.url)
        let invite = try XCTUnwrap(FriendStreet.Card.parse(url))
        var b = FriendStreet(id: invite.street)
        XCTAssertTrue(b.accept(invite, now: now))
        XCTAssertFalse(b.accept(invite, now: now))
        b.choose(.books, now: now)
        let reply = try XCTUnwrap(b.outgoing)
        XCTAssertTrue(a.accept(reply, now: now))
        XCTAssertEqual(a.theirs, .books)
        XCTAssertEqual(b.theirs, .cafe)
        let restored = try JSONDecoder().decode(FriendStreet.self, from: JSONEncoder().encode(a))
        XCTAssertEqual(restored, a)
        var third = FriendStreet(id: invite.street)
        XCTAssertFalse(third.accept(reply, now: now))
        third.choose(.garden, now: now)
        XCTAssertFalse(a.accept(try XCTUnwrap(third.outgoing), now: now))
        let nextWeek = now.addingTimeInterval(7 * 86_400)
        a.choose(.music, now: nextWeek)
        XCTAssertTrue(b.accept(try XCTUnwrap(a.outgoing), now: nextWeek))
        XCTAssertEqual(b.chapters.count, 2)
        XCTAssertEqual(b.theirs, .music)
        XCTAssertFalse(try XCTUnwrap(a.outgoing?.url?.absoluteString).contains("books"))
        XCTAssertNil(FriendStreet.Card.parse(try XCTUnwrap(URL(string: url.absoluteString + "?lat=1"))))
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
