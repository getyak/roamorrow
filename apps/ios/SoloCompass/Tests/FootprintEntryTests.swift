import CoreLocation
import MapKit
import Photos
import UIKit
import XCTest
@testable import SoloCompass

final class FootprintEntryTests: XCTestCase {
    func testPurposeRequiresExplicitVisitEvidence() throws {
        var entry = FootprintEntry(kind: .visit, at: 100, label: "Cafe")
        XCTAssertNil(try JSONDecoder().decode(FootprintEntry.self, from: JSONEncoder().encode(entry)).confirmedPurpose)
        entry.confirmedPurpose = .meeting
        let data = try JSONEncoder().encode(entry)
        XCTAssertEqual(try JSONDecoder().decode(FootprintEntry.self, from: data).confirmedPurpose, .meeting)
        XCTAssertNil(VisitPurpose.suggestion(for: .work))
        XCTAssertNil(VisitPurpose.suggestion(for: .home))
        XCTAssertNil(VisitPurpose.suggestion(for: .pin))
    }

    func testAdviceRejectsImaginaryChoicesAndUnsupportedPurpose() {
        let places = [FootprintPlaceCandidate(id: "a", name: "Park", address: nil, distance: 30, icon: .outdoors)]
        var advice = VisitAdvice()
        for raw in [#"{"index":-1}"#, #"{"index":1}"#, #"{"index":0,"purpose":"work"}"#, "garbage"] {
            advice.consider(raw, places: places)
            XCTAssertNil(advice.choice)
        }
        advice.consider(#"{"index":0,"purpose":"walk"}"#, places: places)
        XCTAssertEqual(advice.choice, "a")
        XCTAssertEqual(advice.purpose, .walk)
    }

    func testRecordingSyncSuggestionRespectsSavedChoicesAndDoesNotEnablePassiveUpload() {
        XCTAssertTrue(FootprintRecorder.suggestRecordingSync(managedPhone: true, sync: nil, read: nil))
        XCTAssertFalse(FootprintRecorder.suggestRecordingSync(managedPhone: false, sync: nil, read: nil))
        for read in [true, false] {
            XCTAssertFalse(FootprintRecorder.suggestRecordingSync(managedPhone: true, sync: nil, read: read))
            XCTAssertFalse(FootprintRecorder.suggestRecordingSync(managedPhone: true, sync: false, read: read))
            XCTAssertTrue(FootprintRecorder.suggestRecordingSync(managedPhone: false, sync: true, read: read))
        }
        XCTAssertFalse(FootprintRecorder.journalSyncMode(connected: true, isMac: false, sync: nil, read: nil).sync)
    }

    func testJournalDefaultsAndSavedChoices() {
        let cases: [(Bool, Bool, Bool?, Bool?, Bool, Bool)] = [
            // Account, Mac, stored sync and read choices, expected sync and read-only.
            (true, false, nil, nil, false, true),
            (true, false, true, nil, true, false),
            (true, true, nil, nil, false, true),
            (false, false, true, true, false, false),
            (true, false, false, false, false, false),
            (true, false, false, true, false, true),
            (true, false, nil, false, false, false),
            (true, true, true, nil, true, false)
        ]
        for (connected, mac, sync, read, upload, readOnly) in cases {
            let mode = FootprintRecorder.journalSyncMode(connected: connected, isMac: mac, sync: sync, read: read)
            XCTAssertEqual(mode.sync, upload)
            XCTAssertEqual(mode.readOnly, readOnly)
        }
    }

    @MainActor
    func testOnlySavedNameIsPresentedAsThePlace() {
        var visit = FootprintEntry(kind: .visit, at: 0, end: 3_600_000,
                                   latitude: 18.79, longitude: 98.99, accuracy: 12)
        XCTAssertEqual(FootprintText.title(visit), FootprintText.text("visit"))
        visit.label = "Confirmed cafe"
        XCTAssertEqual(FootprintText.title(visit), "Confirmed cafe")
    }

    func testCandidatesRequireACompletedReliableStayAndRemainBounded() {
        var visit = FootprintEntry(kind: .visit, at: 0, end: 2_700_000,
                                   latitude: 18.79, longitude: 98.99, accuracy: 16)
        let nearby = (1...4).map { index in
            Experience.userDraft(uuid: String(index), title: "Cafe \(index)", oneLiner: "", category: .coffee,
                                 coordinates: [98.99, 18.79 + Double(index) / 100_000], cityCode: "cmi")
        }
        let oldVisit = FootprintEntry(kind: .visit, at: -86_400_000, latitude: 18.79, longitude: 98.99,
                                      accuracy: 16, label: "Cafe 4")
        XCTAssertEqual(visit.placeCandidates(from: nearby, previouslyNamed: [oldVisit]).map(\.name),
                       ["Cafe 4", "Cafe 1", "Cafe 2"])
        visit.accuracy = 150
        XCTAssertTrue(visit.placeCandidates(from: nearby, previouslyNamed: []).isEmpty)
        visit.accuracy = 16
        visit.end = nil
        XCTAssertTrue(visit.placeCandidates(from: nearby, previouslyNamed: []).isEmpty)
    }

    func testStopMemoryUsesPrivatePlaceBeforeACafeAndRejectsAmbiguousPublicMatches() throws {
        let cafe = FootprintEntry(kind: .visit, at: 0, latitude: 37.78, longitude: -122.42, accuracy: 8)
        var revisit = FootprintEntry(kind: .visit, at: 86_400_000, latitude: 37.78005, longitude: -122.42, accuracy: 8)
        var memory = FootprintStopMemory()
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: cafe, name: "Cafe", isCafe: true)))
        XCTAssertEqual(memory.matchingPublicPlace(for: revisit)?.name, "Cafe")

        let other = FootprintEntry(kind: .visit, at: 0, latitude: 37.78023, longitude: -122.42, accuracy: 8)
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: other, name: "Bakery")))
        XCTAssertNil(memory.matchingPublicPlace(for: revisit))
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: other, privatePlace: .home)))
        XCTAssertEqual(memory.matchingPrivatePlace(for: revisit)?.privatePlace, .home)
        XCTAssertNil(memory.matchingPublicPlace(for: revisit))

        revisit.accuracy = 85
        XCTAssertNil(memory.matchingPrivatePlace(for: revisit))
        XCTAssertTrue(memory.protects(revisit))
    }

    func testPlaceIconSurvivesReloadAndFollowsAnUnambiguousRevisit() throws {
        let original = FootprintEntry(kind: .visit, at: 0, latitude: 37.78, longitude: -122.42, accuracy: 8)
        let revisit = FootprintEntry(kind: .visit, at: 86_400_000, latitude: 37.78005, longitude: -122.42,
                                     accuracy: 8, label: "Cafe")
        let old = try JSONDecoder().decode(FootprintStopMemory.self, from: Data("{\"anchors\":[],\"skipped\":[]}".utf8))
        XCTAssertNil(old.icon(for: original))
        var memory = old
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: original, name: "Cafe")))
        memory.setIcon(.coffee, for: original)
        let reopened = try JSONDecoder().decode(FootprintStopMemory.self, from: JSONEncoder().encode(memory))
        XCTAssertEqual(reopened.icon(for: revisit), .coffee)

        var edit = reopened
        edit.setIcon(.food, for: revisit)
        XCTAssertEqual(edit.icon(for: original), .food)
    }

    @MainActor
    func testEverySelectableMapIconHasABundledGlyph() {
        for icon in FootprintStopIcon.allCases {
            XCTAssertNotNil(UIImage(named: "Maki/" + icon.asset), "Missing glyph: \(icon.rawValue)")
        }
        XCTAssertNotNil(UIImage(named: "Maki/heart"))
    }

    @MainActor
    func testAutomaticMapIconRespectsPrivateRoleAndClearingTheOverride() throws {
        let hotel = FootprintEntry(kind: .visit, at: 0, latitude: 37.78, longitude: -122.42,
                                  accuracy: 8, label: "Hotel")
        let revisit = FootprintEntry(kind: .visit, at: 86_400_000, latitude: 37.78005, longitude: -122.42,
                                    accuracy: 8, label: "Hotel")
        let other = FootprintEntry(kind: .visit, at: 186_400_000, latitude: 37.78006, longitude: -122.42,
                                   accuracy: 8, label: "Bakery")
        var memory = FootprintStopMemory()
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: hotel, name: "Hotel", suggestedIcon: .lodging)))
        XCTAssertEqual(memory.automaticIcon(for: revisit), .lodging)
        XCTAssertNil(memory.automaticIcon(for: other))
        memory.setIcon(.food, for: revisit)
        var presentation = revisit
        presentation.stopIcon = memory.icon(for: revisit)
        presentation.suggestedStopIcon = memory.automaticIcon(for: revisit)
        XCTAssertEqual(FootprintStopIcon.displayed(for: presentation), .food)
        XCTAssertEqual(memory.icon(for: hotel), .food)

        var restored = try JSONDecoder().decode(FootprintStopMemory.self, from: JSONEncoder().encode(memory))
        restored.setIcon(nil, for: revisit)
        presentation.stopIcon = restored.icon(for: revisit)
        presentation.suggestedStopIcon = restored.automaticIcon(for: revisit)
        XCTAssertEqual(FootprintStopIcon.displayed(for: presentation), .lodging)
        XCTAssertNil(restored.icon(for: hotel))
        restored.remember(try XCTUnwrap(FootprintStopAnchor(entry: other, privatePlace: .home)))
        XCTAssertEqual(restored.automaticIcon(for: revisit), .home)
    }

    func testOlderRememberedCafeStillGetsAnAutomaticCoffeeIcon() throws {
        let cafe = FootprintEntry(kind: .visit, at: 0, latitude: 37.78, longitude: -122.42,
                                 accuracy: 8, label: "Cafe")
        let old = try XCTUnwrap(FootprintStopAnchor(entry: cafe, name: "Cafe", isCafe: true))
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        encoded.removeValue(forKey: "suggestedIcon")
        let decoded = try JSONDecoder().decode(FootprintStopAnchor.self, from: JSONSerialization.data(withJSONObject: encoded))
        let memory = FootprintStopMemory(anchors: [decoded])
        XCTAssertEqual(memory.automaticIcon(for: cafe), .coffee)
    }

    func testNamedPlaceUsesNamedVisitEvenWhenItsLatestVisitHasNoLabel() throws {
        let original = FootprintEntry(kind: .visit, at: 1_000, latitude: 37.78, longitude: -122.42,
                                      accuracy: 8, label: "Cafe")
        let revisit = FootprintEntry(kind: .visit, at: 86_400_000, latitude: 37.78002, longitude: -122.42,
                                     accuracy: 8)
        let places = FootprintReview.mapPlaces([original, revisit])
        let place = try XCTUnwrap(places.first)
        XCTAssertEqual(places.count, 1)
        XCTAssertEqual(place.latest.id, revisit.id)
        XCTAssertEqual(place.namedOrLatest.entry.label, "Cafe")
    }

    func testSavingAPlaceNameUpdatesItsVisitsTogetherAndLeavesAdjacentPlaceAlone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try FootprintDisk(scope: "owner", directory: folder)
        var original = FootprintEntry(kind: .visit, at: 1_000, latitude: 37.78, longitude: -122.42,
                                      accuracy: 8, label: "Old name", version: 1)
        var revisit = FootprintEntry(kind: .visit, at: 86_400_000, latitude: 37.78002, longitude: -122.42,
                                     accuracy: 8, version: 1)
        let bakery = FootprintEntry(kind: .visit, at: 86_500_000, latitude: 37.78037, longitude: -122.42,
                                    accuracy: 8, label: "Bakery", version: 1)
        for entry in [original, revisit, bakery] { try journal.save(entry, pending: false) }
        let before = FootprintReview.mapPlaces([original, revisit, bakery])
        XCTAssertEqual(Set(before.first { $0.name == "Old name" }?.visits.map(\.id) ?? []), [original.id, revisit.id])

        original.label = "New name"
        original.version += 1
        revisit.label = "New name"
        revisit.version += 1
        var memory = FootprintStopMemory()
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: original, name: "New name")))

        var staleRevisit = revisit
        staleRevisit.version = 0
        XCTAssertThrowsError(try journal.saveStopMemory(memory, visit: original, otherVisits: [staleRevisit], pending: true))
        XCTAssertEqual(try journal.visit(id: original.id)?.label, "Old name")
        XCTAssertNil(try journal.visit(id: revisit.id)?.label)
        XCTAssertTrue(try journal.stopMemory().anchors.isEmpty)
        XCTAssertTrue(try journal.outbox().isEmpty)

        try journal.saveStopMemory(memory, visit: original, otherVisits: [revisit], pending: true)
        let reopened = try FootprintDisk(scope: "owner", directory: folder)
        let entries = try FootprintDisk.history(at: reopened.url, includePhotos: false)
        let places = FootprintReview.mapPlaces(entries)
        let renamed = try XCTUnwrap(places.first { $0.name == "New name" })
        XCTAssertEqual(Set(renamed.visits.map(\.id)), [original.id, revisit.id])
        XCTAssertEqual(try reopened.visit(id: bakery.id)?.label, "Bakery")
        XCTAssertEqual(Set(try reopened.outbox().map(\.id)), [original.id, revisit.id])
    }

    func testPrivateStopMemoryIsScopedAndDoesNotEnterTheUploadBody() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try FootprintDisk(scope: "owner", directory: folder)
        let other = try FootprintDisk(scope: "other", directory: folder)
        let visit = FootprintEntry(kind: .visit, at: 1000, latitude: 37.78, longitude: -122.42, accuracy: 8)
        let home = try XCTUnwrap(FootprintStopAnchor(entry: visit, privatePlace: .home))
        var memory = FootprintStopMemory()
        memory.remember(home)
        try journal.saveStopMemory(memory, visit: visit, pending: true)
        XCTAssertEqual(try FootprintDisk(scope: "owner", directory: folder).stopMemory().anchors, [home])
        XCTAssertTrue(try other.stopMemory().anchors.isEmpty)
        XCTAssertNil(try journal.outbox().first?.label)
        XCTAssertTrue(try journal.postcardPrivacy().shareableEntries([visit]).isEmpty)
    }

    func testPrivateMemoryFollowsOnlyTheSealedGuestJournal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = try FootprintDisk(scope: "guest", directory: folder)
        let owner = try FootprintDisk(scope: "owner", directory: folder)
        let home = FootprintEntry(kind: .visit, at: 1000, latitude: 37.78, longitude: -122.42, accuracy: 8)
        let work = FootprintEntry(kind: .visit, at: 2000, latitude: 37.81, longitude: -122.42, accuracy: 8)
        var guestMemory = FootprintStopMemory()
        guestMemory.remember(try XCTUnwrap(FootprintStopAnchor(entry: home, privatePlace: .home)))
        try guest.saveStopMemory(guestMemory, visit: home, pending: true)
        XCTAssertTrue(try guest.sealGuestJournal(for: "owner", mayClaim: true))
        XCTAssertTrue(try guest.stopMemory().anchors.isEmpty)
        guestMemory = FootprintStopMemory()
        guestMemory.remember(try XCTUnwrap(FootprintStopAnchor(entry: work, privatePlace: .work)))
        try guest.saveStopMemory(guestMemory, visit: work, pending: true)

        try owner.importGuestJournal(guest, scope: "owner")
        try owner.importGuestJournal(guest, scope: "owner")
        XCTAssertEqual(try owner.stopMemory().anchors.map(\.privatePlace), [.home])
        XCTAssertEqual(try guest.stopMemory().anchors.map(\.privatePlace), [.work])
        XCTAssertTrue(try owner.postcardPrivacy().shareableEntries([home]).isEmpty)
    }

    func testSimilarCandidatesOnlyCollapseWhenTheLocationsAlsoMatch() {
        let first = FootprintPlaceCandidate(id: "a", name: "Cafe", address: nil, distance: 11,
                                            latitude: 37.78, longitude: -122.42)
        let duplicate = FootprintPlaceCandidate(id: "b", name: "Cafe", address: nil, distance: 12,
                                                latitude: 37.78001, longitude: -122.42)
        let otherBranch = FootprintPlaceCandidate(id: "c", name: "Cafe", address: nil, distance: 14,
                                                  latitude: 37.78024, longitude: -122.42)
        let ranked = FootprintStopSuggestion.ranked([otherBranch, duplicate, first], accuracy: 10)
        XCTAssertEqual(ranked.map(\.id), ["a", "c"])
        XCTAssertNil(FootprintStopSuggestion(places: ranked).leadingPlace)
    }

    func testNightStayNeedsOneClosedVisitInsideTheRequestedLocalWindow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 1, day: 5)))
        let at = FootprintEntry.timestamp(midnight)
        let hour: Int64 = 3_600_000
        var stop = FootprintEntry(kind: .visit, at: at - 2 * hour, end: at + 8 * hour,
                                  latitude: 35, longitude: 135, accuracy: 15)
        let today = try XCTUnwrap(calendar.dateInterval(of: .day, for: midnight))
        let yesterday = try XCTUnwrap(calendar.dateInterval(of: .day, for: midnight.addingTimeInterval(-3600)))
        XCTAssertNil(FootprintNightStay.window(for: stop, within: yesterday, calendar: calendar))
        XCTAssertEqual(FootprintNightStay.window(for: stop, within: today, calendar: calendar)?.duration, 6 * 3600)
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar, now: midnight))
        stop.end = nil
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar))
        stop.end = at + 4 * hour - 1
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar))
        stop.end = at + 4 * hour
        XCTAssertNotNil(FootprintNightStay.window(for: stop, calendar: calendar))
        stop.accuracy = 90
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar))
        stop.accuracy = 8
        stop.deleted = true
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar))
        stop.deleted = nil
        stop.at = at + 6 * hour
        stop.end = at + 19 * hour
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar))
    }

    func testNightStayUsesElapsedHoursAcrossDaylightSavingChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let at = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 3, day: 9)))
        let finish = try XCTUnwrap(calendar.date(bySettingHour: 4, minute: 30, second: 0, of: at))
        var stop = FootprintEntry(kind: .visit, at: FootprintEntry.timestamp(at), end: FootprintEntry.timestamp(finish),
                                  latitude: 41, longitude: -74, accuracy: 15)
        XCTAssertNil(FootprintNightStay.window(for: stop, calendar: calendar))
        stop.end = FootprintEntry.timestamp(at.addingTimeInterval(8 * 3600))
        XCTAssertEqual(FootprintNightStay.window(for: stop, calendar: calendar)?.duration, 5 * 3600)
    }

    @MainActor
    func testNightStopRequiresSeparateLodgingEvidenceAndProtectsCorrections() throws {
        let tag = try XCTUnwrap(MapKitPOIService.osmTag(for: .hotel))
        XCTAssertEqual(FootprintStopIcon.forPOI([tag.key: tag.value]), .lodging)
        let date = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_750_000_000))
        let at = FootprintEntry.timestamp(date)
        var stop = FootprintEntry(kind: .visit, at: at - 7_200_000, end: at + 28_800_000,
                                  latitude: 35, longitude: 135, accuracy: 8)
        let window = try XCTUnwrap(FootprintNightStay.window(for: stop))
        var memory = FootprintStopMemory()
        func result(_ entries: [FootprintEntry] = [], _ corrections: [String: FootprintActivity] = [:],
                    privacy: FootprintPostcardPrivacy? = .init(places: [])) -> FootprintNightStay? {
            FootprintNightStay.evaluate(stop, during: window, memory: memory, privacy: privacy,
                                        entries: entries, corrections: corrections)
        }
        XCTAssertEqual(result(), .night)
        XCTAssertNil(result(privacy: nil))
        let area = try XCTUnwrap(FootprintPostcardPrivacy.Place(id: UUID(), coordinate: XCTUnwrap(stop.coordinate)))
        XCTAssertNil(result(privacy: .init(places: [area])))
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: stop, name: "Inn", suggestedIcon: .lodging)))
        XCTAssertEqual(result(), .lodging)
        memory.setIcon(.work, for: stop)
        XCTAssertNil(result())
        memory.setIcon(nil, for: stop)
        XCTAssertNil(result([], [stop.id.uuidString: .stop]))
        let away = FootprintEntry(kind: .point, at: at + 5000, latitude: 35.1, longitude: 135, accuracy: 5)
        XCTAssertNil(result([away]))
        var other = away
        other.kind = .visit
        other.end = other.at + 100_000
        XCTAssertNil(result([other]))
        memory.skip(stop.id)
        XCTAssertNil(result())
        memory.remember(try XCTUnwrap(FootprintStopAnchor(entry: stop, privatePlace: .home)))
        XCTAssertNil(result())
        stop.nightStay = .lodging
        let data = try JSONEncoder().encode(stop)
        XCTAssertNil(try JSONDecoder().decode(FootprintEntry.self, from: data).nightStay)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("lodging"))
    }

    func testOvernightPromptDoesNotChooseBetweenNearbyBusinesses() {
        let inn = FootprintPlaceCandidate(id: "1", name: "Inn", address: nil, distance: 5, icon: .lodging)
        let cafe = FootprintPlaceCandidate(id: "2", name: "Cafe", address: nil, distance: 2, icon: .coffee)
        XCTAssertNil(FootprintStopSuggestion(places: [inn]).possibleLodging(accuracy: 10))
        XCTAssertNil(FootprintStopSuggestion(nightStay: .night, places: [inn, cafe]).possibleLodging(accuracy: 10))
        XCTAssertNil(FootprintStopSuggestion(nightStay: .night, places: [cafe]).possibleLodging(accuracy: 10))
        XCTAssertNil(FootprintStopSuggestion(nightStay: .night, places: [inn]).possibleLodging(accuracy: 40))
        XCTAssertEqual(FootprintStopSuggestion(nightStay: .night, places: [inn]).possibleLodging(accuracy: 10), inn)
    }

    func testTrackPointsRefineCompletedStayOnlyWithTightTimeSpanningCluster() throws {
        let arrival: Int64 = 0
        let departure: Int64 = 1_200_000
        let original = CLLocationCoordinate2D(latitude: 18.79, longitude: 98.99)
        let points = [480_000, 600_000, 720_000].enumerated().map { index, at in
            FootprintEntry(kind: .point, at: Int64(at), latitude: 18.7903,
                           longitude: 98.99 + Double(index) / 1_000_000, accuracy: 12)
        }
        let result = try XCTUnwrap(FootprintEntry.refineVisit(at: original, accuracy: 65, arrival: arrival,
                                                            departure: departure, points: points))
        XCTAssertEqual(result.coordinate.latitude, 18.7903, accuracy: 0.00001)
        XCTAssertLessThan(result.accuracy, 65)
        XCTAssertNil(FootprintEntry.refineVisit(at: original, accuracy: 65, arrival: arrival,
                                               departure: departure, points: Array(points.prefix(2))))
        let split = Array(points.prefix(2)) + [FootprintEntry(kind: .point, at: 720_000, latitude: 18.7912,
                                                               longitude: 98.99, accuracy: 10)]
        XCTAssertNil(FootprintEntry.refineVisit(at: original, accuracy: 65, arrival: arrival,
                                               departure: departure, points: split))
    }

    @MainActor
    func testNamedVisitHistoryUsesEarlierLabelsAndLookupUsesRecordIdentity() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "test", directory: folder)
        let named = FootprintEntry(kind: .visit, at: 1, label: "Saved cafe")
        let sameTime = FootprintEntry(kind: .visit, at: 1)
        let later = FootprintEntry(kind: .visit, at: 2, label: "Later cafe")
        let tombstone = FootprintEntry(kind: .visit, at: 1, label: "Deleted cafe", deleted: true)
        for entry in [named, sameTime, later, tombstone] { try disk.save(entry) }

        XCTAssertEqual(try FootprintDisk.namedVisits(at: disk.url, before: 2), [named])
        XCTAssertEqual(try disk.visit(id: sameTime.id), sameTime)
        XCTAssertNil(try disk.visit(id: tombstone.id))
    }

    func testClearingRoutesKeepsOtherRecordsAndRejectsDelayedSamples() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try FootprintDisk(scope: "current-owner", directory: directory)
        let other = try FootprintDisk(scope: "other-owner", directory: directory)
        let pending = FootprintEntry(kind: .point, at: 10, segment: UUID())
        let remote = FootprintEntry(kind: .point, at: 20, segment: UUID())
        let fresh = FootprintEntry(kind: .point, at: 21, segment: UUID())
        let visit = FootprintEntry(kind: .visit, at: 11, label: "Named stop")
        let photo = FootprintEntry(kind: .photo, at: 12, preview: Data([1]))
        try disk.save(pending)
        try disk.rejectUpload(pending)
        try disk.save(fresh)
        try disk.save(visit)
        try disk.save(photo)
        try disk.mergeCloud([remote], cursor: "1")
        try other.save(pending)

        XCTAssertTrue(try disk.clearRoutes(through: 20))
        XCTAssertFalse(try disk.clearRoutes(through: 19))
        XCTAssertFalse(try disk.hasRejectedUploads())
        XCTAssertEqual(try disk.cloudCursor(), "1")
        XCTAssertEqual(try disk.trackPoints(in: 0..<100), [fresh])
        XCTAssertEqual(try disk.visit(id: visit.id), visit)
        XCTAssertEqual(try FootprintDisk.photoPreview(at: disk.url, id: photo.id, version: photo.version), photo.preview)
        XCTAssertEqual(try other.trackPoints(in: 0..<100), [pending])

        let reopened = try FootprintDisk(scope: "current-owner", directory: directory)
        XCTAssertFalse(try reopened.save(FootprintEntry(kind: .point, at: 20, segment: UUID())))
        try reopened.mergeCloud([remote], cursor: "2")
        XCTAssertEqual(try reopened.trackPoints(in: 0..<100), [fresh])
        XCTAssertEqual(try reopened.cloudCursor(), "2")
    }

    func testClearedGuestRoutesStayClearedWhenTheJournalIsClaimed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let guest = try FootprintDisk(scope: "guest", directory: directory)
        let point = FootprintEntry(kind: .point, at: 10, segment: UUID())
        let newPoint = FootprintEntry(kind: .point, at: 11, segment: UUID())
        let visit = FootprintEntry(kind: .visit, at: 9, label: "Saved stop")
        try guest.save(point)
        try guest.save(newPoint)
        try guest.save(visit)
        try guest.clearRoutes(through: 10)
        XCTAssertTrue(try guest.sealGuestJournal(for: "account", mayClaim: true))
        let account = try FootprintDisk(scope: "account", directory: directory)
        try account.importGuestJournal(guest, scope: "account")
        XCTAssertEqual(try account.trackPoints(in: 0..<100), [newPoint])
        XCTAssertEqual(try account.visit(id: visit.id), visit)
    }

    func testAnEmptyCloudPageAppliesRouteCleanupToAnExistingJournal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try FootprintDisk(scope: "second-device", directory: directory)
        let point = FootprintEntry(kind: .point, at: 10, segment: UUID())
        try disk.mergeCloud([point], cursor: "9")
        XCTAssertTrue(try disk.mergeCloud([], cursor: "9", routesClearedThrough: 10))
        XCTAssertEqual(try disk.trackPoints(in: 0..<100), [])
        XCTAssertFalse(try disk.mergeCloud([point], cursor: "10", routesClearedThrough: 9))
        XCTAssertEqual(try disk.trackPoints(in: 0..<100), [])
        XCTAssertEqual(try disk.cloudCursor(), "10")
    }

    func testSyncAcknowledgementMustCoverTheWholeBatch() throws {
        try FootprintRecorder.validateAcknowledgement(Data(#"{"received":2}"#.utf8), expected: 2)
        XCTAssertThrowsError(try FootprintRecorder.validateAcknowledgement(Data(#"{"received":1}"#.utf8), expected: 2))
        XCTAssertThrowsError(try FootprintRecorder.validateAcknowledgement(Data(#"{"ok":true}"#.utf8), expected: 2))
    }

    func testDayReceiptChecksYesterdayOnlyIncludingRejectedAndOverlappingUploads() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try FootprintDisk(scope: "current-owner", directory: directory)
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-03-09T13:00:00Z"))
        let day = try XCTUnwrap(FootprintReceiptDay.yesterday(now: date, timeZone: zone))
        XCTAssertEqual(day.date, "2026-03-08")
        XCTAssertEqual(day.window.upperBound - day.window.lowerBound, 23 * 3_600_000)

        let metadataOnly = FootprintEntry(kind: .photo, at: day.window.lowerBound + 30, preview: Data([1]))
        let today = FootprintEntry(kind: .point, at: day.window.upperBound, segment: UUID())
        let past = FootprintEntry(kind: .visit, at: day.window.lowerBound - 1000, end: day.window.lowerBound)
        for entry in [metadataOnly, today, past] { try disk.save(entry) }
        XCTAssertFalse(try disk.hasPendingMovement(in: day.window))

        let overlapping = FootprintEntry(kind: .visit, at: day.window.lowerBound - 1000,
                                         end: day.window.lowerBound + 1000)
        try disk.save(overlapping)
        try disk.rejectUpload(overlapping)
        XCTAssertTrue(try disk.hasPendingMovement(in: day.window))
        try disk.acknowledge([overlapping])
        XCTAssertFalse(try disk.hasPendingMovement(in: day.window))
    }

    func testCompanionVisitHistoryKeepsClosedMidnightOverlapWithinItsWindow() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = try FootprintDisk(scope: "current-owner", directory: directory)
        let previous = FootprintEntry(kind: .visit, at: 100, end: 400)
        let overlap = FootprintEntry(kind: .visit, at: 200, end: 1000)
        let open = FootprintEntry(kind: .visit, at: 750)
        let contained = FootprintEntry(kind: .visit, at: 1500, end: 2000)
        let deleted = FootprintEntry(kind: .visit, at: 1500, end: 2500, deleted: true)
        let outside = FootprintEntry(kind: .visit, at: 3000, end: 5000)
        let photo = FootprintEntry(kind: .photo, at: 1800)
        for entry in [previous, overlap, open, contained, deleted, outside, photo] { try disk.save(entry) }

        XCTAssertEqual(try FootprintDisk.companionVisits(at: disk.url, in: 400..<3000), [overlap, contained])
        XCTAssertEqual(try FootprintDisk.companionVisits(at: disk.url, in: 400..<3000, includeOpen: true),
                       [overlap, open, contained])
    }

    @MainActor
    func testUploadSplitsExplicitRejectionAndPersistsSuccessfulPartsBeforeLaterFailure() async {
        var attempted: [[Int]] = []
        var accepted: [Int] = []
        var rejected: [Int] = []
        do {
            try await FootprintBatchUpload.send([1, 2, 3, 4], upload: { batch in
                attempted.append(batch)
                if batch.contains(2) { throw FootprintUploadRejection.invalidRecord }
                if batch.contains(3) { throw URLError(.notConnectedToInternet) }
            }, acknowledge: { accepted.append(contentsOf: $0) }, reject: { rejected.append($0) })
            XCTFail("The connection error must be retried")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertEqual(attempted, [[1, 2, 3, 4], [1, 2], [1], [2], [3, 4]])
        XCTAssertEqual(accepted, [1])
        XCTAssertEqual(rejected, [2])
    }

    func testOnlyExplicitPerRecordResponseIsIsolated() {
        XCTAssertTrue(FootprintUploadRejection.matches(Data(#"{"error":"invalid footprint"}"#.utf8)))
        XCTAssertFalse(FootprintUploadRejection.matches(Data(#"{"error":"invalid batch"}"#.utf8)))
        XCTAssertFalse(FootprintUploadRejection.matches(Data("proxy request rejected".utf8)))
    }

    @MainActor
    func testValidRecordsAfterRejectedFirstRecordStillUpload() async throws {
        var accepted: [Int] = []
        var rejected: [Int] = []
        try await FootprintBatchUpload.send([1, 2, 3], upload: { batch in
            if batch.contains(1) { throw FootprintUploadRejection.invalidRecord }
        }, acknowledge: { accepted.append(contentsOf: $0) }, reject: { rejected.append($0) })
        XCTAssertEqual(accepted, [2, 3])
        XCTAssertEqual(rejected, [1])
    }

    @MainActor
    func testOutboxPrioritizesMovementAndRetainsRejectedRecordsAcrossReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try FootprintDisk(scope: "account", directory: folder)
        let photo = FootprintEntry(kind: .photo, at: 1, version: 1)
        let firstVisit = FootprintEntry(kind: .visit, at: 2, version: 1)
        let secondVisit = FootprintEntry(kind: .visit, at: 3, version: 1)
        for entry in [photo, firstVisit, secondVisit] { try journal.save(entry) }
        XCTAssertEqual(try journal.outbox(), [firstVisit, secondVisit])
        try journal.rejectUpload(firstVisit)
        try journal.acknowledge([secondVisit])
        XCTAssertEqual(try journal.outbox(), [photo])
        try journal.acknowledge([photo])

        let reopened = try FootprintDisk(scope: "account", directory: folder)
        XCTAssertTrue(try reopened.outbox().isEmpty)
        XCTAssertEqual(try FootprintDisk.localSummary(at: reopened.url).rejected, 1)
        XCTAssertEqual(try FootprintDisk.localSummary(at: reopened.url).pending, 1)
        XCTAssertEqual(try reopened.visit(id: firstVisit.id), firstVisit)

        try reopened.retryRejectedUploads()
        XCTAssertEqual(try reopened.outbox(), [firstVisit])
        try reopened.rejectUpload(firstVisit)
        var edited = firstVisit
        edited.version += 1
        try reopened.save(edited)
        try reopened.rejectUpload(firstVisit)
        try reopened.acknowledge([firstVisit])
        XCTAssertEqual(try reopened.outbox(), [edited])
        XCTAssertEqual(try FootprintDisk.localSummary(at: reopened.url).rejected, 0)
    }

    func testCaptureScopeRejectsPreviousOwnerCallbacksAndQueuedHistoricalLocations() {
        let oldScope = FootprintCaptureScope(since: Date(timeIntervalSince1970: 10))
        let newScope = FootprintCaptureScope(since: Date(timeIntervalSince1970: 20))
        XCTAssertFalse(newScope.accepts(oldScope.id, at: Date(timeIntervalSince1970: 21)))
        XCTAssertFalse(newScope.accepts(newScope.id, at: Date(timeIntervalSince1970: 19)))
        XCTAssertTrue(newScope.accepts(newScope.id, at: Date(timeIntervalSince1970: 20)))
    }

    func testDelayedSamplesKeepTheirOriginalTimeAndDoNotBridgeSeparateSegments() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "test", directory: folder)
        let walkingSegment = UUID()
        let laterSegment = UUID()
        func point(_ at: Int64, _ longitude: Double, segment: UUID = UUID()) -> FootprintEntry {
            FootprintEntry(kind: .point, at: at, latitude: 31.23, longitude: longitude,
                           accuracy: 10, segment: segment)
        }
        try disk.save(point(1_000, 121.4700, segment: walkingSegment))
        try disk.save(point(61_000, 121.4706, segment: walkingSegment))
        try disk.save(point(721_000, 121.4710, segment: laterSegment))

        let delayed = point(31_000, 121.4703)
        let prepared = try XCTUnwrap(disk.trackPointForInsertion(delayed))
        XCTAssertTrue(prepared.hasNewer)
        try disk.save(prepared.entry)
        XCTAssertNil(try disk.trackPointForInsertion(point(31_000, 121.4703)))
        let gapPoint = try XCTUnwrap(disk.trackPointForInsertion(point(391_000, 121.4708)))
        try disk.save(gapPoint.entry)
        XCTAssertNotEqual(gapPoint.entry.segment, walkingSegment)
        XCTAssertNotEqual(gapPoint.entry.segment, laterSegment)
        XCTAssertTrue(gapPoint.isIsolated)
        let nextDelayed = try XCTUnwrap(disk.trackPointForInsertion(
            point(421_000, 121.4709), followingIsolated: gapPoint.entry))
        try disk.save(nextDelayed.entry)
        XCTAssertEqual(nextDelayed.entry.segment, gapPoint.entry.segment)

        let entries = try FootprintDisk.history(at: disk.url, includePhotos: false)
        XCTAssertEqual(entries.map(\.at), [1_000, 31_000, 61_000, 391_000, 421_000, 721_000])
        let expectedSegments: [UUID?] = [walkingSegment, walkingSegment, walkingSegment,
                                         gapPoint.entry.segment, gapPoint.entry.segment, laterSegment]
        XCTAssertEqual(entries.map(\.segment), expectedSegments)
        XCTAssertEqual(try FootprintDisk.localSummary(at: disk.url).pending, 6)
        let window = DateInterval(start: Date(timeIntervalSince1970: 1), end: Date(timeIntervalSince1970: 61))
        XCTAssertEqual(try FootprintDisk.sampleCount(at: disk.url, in: window), 2)
        XCTAssertEqual(try FootprintDisk.localSummary(at: disk.url).visits, 0)
        let map = FootprintMapDay(entries: entries)
        XCTAssertEqual(map.routes.map(\.count), [3, 2])
        XCTAssertEqual(map.isolatedPoints.count, 1)
    }

    func testAValidDelayedLocationMustBelongToTheCurrentCapturePeriod() {
        let capture = FootprintCaptureScope(since: Date(timeIntervalSince1970: 50))
        let activation = Date(timeIntervalSince1970: 100)
        let now = Date(timeIntervalSince1970: 2_000)
        func sample(_ time: TimeInterval, accuracy: Double = 10) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 31.23, longitude: 121.47), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: -1,
                       timestamp: Date(timeIntervalSince1970: time))
        }
        XCTAssertTrue(capture.acceptsTrack(capture.id, sample: sample(200), since: activation, now: now))
        XCTAssertFalse(capture.acceptsTrack(capture.id, sample: sample(99), since: activation, now: now))
        XCTAssertFalse(capture.acceptsTrack(UUID(), sample: sample(200), since: activation, now: now))
        XCTAssertFalse(capture.acceptsTrack(capture.id, sample: sample(2_601), since: activation, now: now))
        XCTAssertFalse(capture.acceptsTrack(capture.id, sample: sample(200, accuracy: 150), since: activation, now: now))
    }

    func testBackgroundTrackWindowOnlyReusesAnEarlierAlwaysCapture() {
        let previous = Date(timeIntervalSince1970: 100)
        let now = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(FootprintCaptureScope.trackWindowStart(background: false, previousAlwaysStart: previous, now: now), now)
        XCTAssertEqual(FootprintCaptureScope.trackWindowStart(background: true, previousAlwaysStart: nil, now: now), now)
        XCTAssertEqual(FootprintCaptureScope.trackWindowStart(background: true, previousAlwaysStart: previous, now: now), previous)
    }

    func testLimitedPhotoAuthorizationDoesNotReconcileMissingAssets() {
        XCTAssertTrue(FootprintRecorder.canRemoveMissingFavorites(startedWith: .authorized, current: .authorized))
        XCTAssertFalse(FootprintRecorder.canRemoveMissingFavorites(startedWith: .limited, current: .authorized))
        XCTAssertFalse(FootprintRecorder.canRemoveMissingFavorites(startedWith: .authorized, current: .limited))
        XCTAssertFalse(FootprintRecorder.canRemoveMissingFavorites(startedWith: .limited, current: .limited))
    }

    func testPhotoSourcesKeepSeparateImportsAndHonorExplicitRemoval() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "photo-sources", directory: folder)
        let favorite = FootprintEntry(kind: .photo, at: 1, preview: Data([1]))
        let albumPhoto = FootprintEntry(kind: .photo, at: 2, preview: Data([2]))
        try disk.savePhotos([favorite])
        try disk.savePhotos([albumPhoto], source: "travel-album")

        XCTAssertEqual(try FootprintDisk.photos(at: disk.url, source: "").map(\.id), [favorite.id])
        XCTAssertEqual(try FootprintDisk.photos(at: disk.url, source: "travel-album").map(\.id), [albumPhoto.id])
        XCTAssertEqual(try disk.outbox(), [favorite])
        try disk.acknowledge([favorite])

        XCTAssertEqual(try disk.removeEntries([albumPhoto.id], kind: .photo, pending: true), 1)
        var reopenedAsset = albumPhoto
        reopenedAsset.version += 1000
        try disk.savePhotos([reopenedAsset], source: "travel-album")
        XCTAssertEqual(try FootprintDisk.photos(at: disk.url).map(\.id), [favorite.id])
        XCTAssertEqual(try FootprintDisk.photoImportExclusions(at: disk.url), [albumPhoto.id])
        XCTAssertTrue(try disk.outbox().isEmpty)
    }

    func testAlbumPhotoStaysLocalAcrossGuestImportAndReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = try FootprintDisk(scope: "guest", directory: folder)
        let favorite = FootprintEntry(kind: .photo, at: 1, preview: Data([1]))
        let local = FootprintEntry(kind: .photo, at: 2, latitude: 1, longitude: 2, preview: Data([2]))
        try guest.savePhotos([favorite])
        try guest.savePhotos([local], source: "album")
        XCTAssertTrue(try guest.sealGuestJournal(for: "account", mayClaim: true))
        let owner = try FootprintDisk(scope: "account", directory: folder)
        try owner.importGuestJournal(guest, scope: "account")
        let reopened = try FootprintDisk(scope: "account", directory: folder)
        XCTAssertEqual(try reopened.outbox(), [favorite])
        XCTAssertEqual(try FootprintDisk.photoPreview(at: reopened.url, id: local.id, version: local.version), local.preview)
        XCTAssertEqual(try FootprintDisk.photos(at: reopened.url, source: "album").map(\.id), [local.id])
        try reopened.acknowledge([favorite])
        var missing = local
        missing.removePhoto()
        try reopened.savePhotos([missing], source: "album")
        XCTAssertTrue(try reopened.outbox().isEmpty)
    }

    func testManualRemovalOnAnotherDeviceBlocksRescansAndLateCloudWrites() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try FootprintDisk(scope: "source", directory: folder)
        let remote = try FootprintDisk(scope: "other-device", directory: folder)
        var photo = FootprintEntry(kind: .photo, at: 1, latitude: 1, longitude: 2, preview: Data([9]), version: 1)
        try original.savePhotos([photo])
        try remote.mergeCloud(original.outbox(), cursor: "1")
        XCTAssertEqual(try remote.removeEntries([photo.id], kind: .photo, pending: true), 1)
        let removal = try XCTUnwrap(remote.outbox().first)
        XCTAssertEqual(removal.manualRemoval, true)
        XCTAssertEqual(removal.deleted, true)
        XCTAssertNil(removal.preview)
        XCTAssertNil(removal.coordinate)
        photo.version = removal.version + 1
        try original.savePhotos([photo])
        try original.mergeCloud([removal], cursor: "2")
        let reopened = try FootprintDisk(scope: "source", directory: folder)
        XCTAssertEqual(try FootprintDisk.photoImportExclusions(at: reopened.url), [photo.id])
        photo.version += 1
        try reopened.savePhotos([photo])
        try reopened.mergeCloud([photo], cursor: "3")
        XCTAssertTrue(try reopened.outbox().isEmpty)
        XCTAssertTrue(try FootprintDisk.history(at: reopened.url, includePhotos: true).isEmpty)
    }

    func testAutomaticFavoriteRemovalStillAllowsReimport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "source", directory: folder)
        var photo = FootprintEntry(kind: .photo, at: 1, preview: Data([1]))
        try disk.savePhotos([photo])
        var missing = photo
        missing.removePhoto()
        XCTAssertNil(missing.manualRemoval)
        try disk.mergeCloud([missing], cursor: "1")
        XCTAssertTrue(try FootprintDisk.photoImportExclusions(at: disk.url).isEmpty)
        photo.version = missing.version + 1
        try disk.savePhotos([photo])
        XCTAssertEqual(try disk.outbox(), [photo])
    }

    func testFootprintLabelPreservesWholeGraphemesWithinTheServerByteLimit() {
        let family = "👩‍👩‍👧‍👦"
        let label = FootprintRecorder.footprintLabel(String(repeating: family, count: 100))
        XCTAssertEqual(label, String(repeating: family, count: 800 / family.utf8.count))
        XCTAssertLessThanOrEqual(label.utf8.count, 800)
        XCTAssertEqual(FootprintRecorder.footprintLabel(String(repeating: "a", count: 120)).count, 100)
    }

    @MainActor
    func testCitySummaryUsesOnlyNearbyCoverageFromTheLocalCatalog() {
        let shyOfFutian = CLLocationCoordinate2D(latitude: 22.5431, longitude: 114.0579)
        XCTAssertNotNil(FootprintRecorder.knownCity(near: shyOfFutian, accuracy: 12))
        XCTAssertNil(FootprintRecorder.knownCity(near: shyOfFutian, accuracy: 2_000))
        let ocean = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        XCTAssertNil(FootprintRecorder.knownCity(near: ocean, accuracy: 12))
    }

    @MainActor
    func testGuestJournalSealsOriginalMembershipAndKeepsTheReceiptAcrossRetries() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = try FootprintDisk(scope: "device", directory: folder)
        let originalVisit = FootprintEntry(kind: .visit, at: 1, end: 700_000,
                                           latitude: 39.90, longitude: 116.39,
                                           label: "Recorded stop", version: 6)
        let laterGuestVisit = FootprintEntry(kind: .visit, at: 2)
        try guest.save(originalVisit)

        XCTAssertTrue(try guest.sealGuestJournal(for: "accountA", mayClaim: true))
        XCTAssertFalse(try guest.hasEntries())
        try guest.save(laterGuestVisit)
        XCTAssertFalse(try guest.sealGuestJournal(for: "accountB", mayClaim: true))

        let reopenedGuest = try FootprintDisk(scope: "device", directory: folder)
        let accountA = try FootprintDisk(scope: "accountA", directory: folder)
        let accountB = try FootprintDisk(scope: "accountB", directory: folder)
        XCTAssertTrue(try reopenedGuest.sealGuestJournal(for: "accountA", mayClaim: false))
        try accountA.importGuestJournal(reopenedGuest, scope: "accountA")
        XCTAssertEqual(try accountA.outbox(), [originalVisit])
        try accountA.acknowledge([originalVisit])
        try accountA.importGuestJournal(reopenedGuest, scope: "accountA")
        XCTAssertTrue(try accountA.outbox().isEmpty)
        XCTAssertEqual(try FootprintDisk.history(at: accountA.url, includePhotos: false), [originalVisit])
        XCTAssertEqual(try FootprintDisk.history(at: guest.url, includePhotos: false), [laterGuestVisit])

        XCTAssertThrowsError(try accountB.importGuestJournal(reopenedGuest, scope: "accountB"))
        XCTAssertTrue(try accountB.outbox().isEmpty)
    }

    @MainActor
    func testAmbiguousGuestHistoryStaysLocalWhenAnAccountJournalAlreadyExists() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = try FootprintDisk(scope: String(repeating: "1", count: 64), directory: folder)
        let previousAccount = try FootprintDisk(scope: String(repeating: "2", count: 64), directory: folder)
        let visit = FootprintEntry(kind: .visit, at: 1)
        try guest.save(visit)

        XCTAssertTrue(guest.hasPriorAccountJournal)
        XCTAssertFalse(try guest.sealGuestJournal(for: "accountB", mayClaim: !guest.hasPriorAccountJournal))
        XCTAssertFalse(try guest.sealGuestJournal(for: "accountA", mayClaim: true))
        XCTAssertEqual(try FootprintDisk.history(at: guest.url, includePhotos: false), [visit])
        XCTAssertTrue(try previousAccount.outbox().isEmpty)
    }

    @MainActor
    func testCloudRestorePreservesLocalPendingChangesAndSkipsRemotePhotosDuringReconciliation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let account = try FootprintDisk(scope: "account", directory: folder)
        let local = FootprintEntry(kind: .visit, at: 1, label: "Local edit", version: 3)
        let remoteVisit = FootprintEntry(kind: .visit, at: 2, version: 4)
        let remotePhoto = FootprintEntry(kind: .photo, at: 3, preview: Data([1, 2, 3]), version: 4)
        var stale = local
        stale.label = nil
        stale.version = 2
        try account.save(local)

        try account.mergeCloud([stale, remoteVisit, remotePhoto], cursor: "42")
        XCTAssertEqual(try account.cloudCursor(), "42")
        XCTAssertEqual(try account.outbox(), [local])
        XCTAssertEqual(try account.visit(id: remoteVisit.id), remoteVisit)
        XCTAssertEqual(try account.openVisit(), local)
        XCTAssertTrue(try FootprintDisk.photos(at: account.url).isEmpty)
        XCTAssertEqual(try FootprintDisk.photoPreview(at: account.url, id: remotePhoto.id, version: remotePhoto.version),
                       remotePhoto.preview)

        var tombstone = remotePhoto
        tombstone.removePhoto()
        try account.mergeCloud([tombstone], cursor: "43")
        XCTAssertEqual(try account.cloudCursor(), "43")
        XCTAssertEqual(try account.outbox(), [local])
        XCTAssertNil(try FootprintDisk.photoPreview(at: account.url, id: remotePhoto.id, version: tombstone.version))
    }

    @MainActor
    func testClearingDownloadedFootprintsPreservesLocalEntriesAndRestartsRestore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "account", directory: folder)
        let other = try FootprintDisk(scope: "other", directory: folder)
        let acknowledged = FootprintEntry(kind: .visit, at: 1, version: 1)
        let downloaded = FootprintEntry(kind: .visit, at: 2, version: 1)
        let remoteBeforeEdit = FootprintEntry(kind: .visit, at: 3, version: 1)
        var edited = remoteBeforeEdit
        edited.label = "My edit"
        edited.version = 2

        try disk.save(acknowledged)
        try disk.acknowledge([acknowledged])
        try disk.mergeCloud([downloaded, remoteBeforeEdit], cursor: "24")
        try disk.save(edited)
        try other.mergeCloud([downloaded], cursor: "27")
        XCTAssertEqual(try FootprintDisk.localSummary(at: disk.url).pending, 1)

        XCTAssertEqual(try disk.clearDownloadedCopies(), 1)
        XCTAssertEqual(try disk.cloudCursor(), "0")
        XCTAssertEqual(try disk.outbox(), [edited])
        XCTAssertEqual(try FootprintDisk.history(at: disk.url, includePhotos: false), [acknowledged, edited])
        XCTAssertEqual(try FootprintDisk.history(at: other.url, includePhotos: false), [downloaded])
        XCTAssertEqual(try disk.clearDownloadedCopies(), 0)

        try disk.mergeCloud([downloaded, remoteBeforeEdit], cursor: "24")
        XCTAssertEqual(try FootprintDisk.history(at: disk.url, includePhotos: false), [acknowledged, downloaded, edited])
        XCTAssertEqual(try disk.outbox(), [edited])
    }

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
    @MainActor
    func testLargePhotoArchiveCanReadRoutesBeforeIndexingPhotos() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = try FootprintDisk(scope: "test", directory: folder)
        let point = FootprintEntry(kind: .point, at: 0, latitude: 18.79, longitude: 98.99)
        try disk.save(point)
        let preview = Data(repeating: 23, count: 4_096)
        let photos = (1...10_000).map { index in
            FootprintEntry(kind: .photo, at: Int64(index), latitude: 18.79, longitude: 98.99, preview: preview, version: 10)
        }
        try disk.savePhotos(photos)
        var removed = try XCTUnwrap(photos.last)
        removed.removePhoto()
        try disk.savePhotos([removed])

        let clock = ContinuousClock()
        let movementStart = clock.now
        XCTAssertEqual(try FootprintDisk.history(at: disk.url, includePhotos: false), [point])
        let movementTime = movementStart.duration(to: clock.now)
        let metadataStart = clock.now
        let metadata = try FootprintDisk.history(at: disk.url, includePhotos: true)
        let metadataTime = metadataStart.duration(to: clock.now)
        print("10k-photo SQLite fixture: movement=\(movementTime), combined metadata=\(metadataTime)")
        XCTAssertEqual(metadata.count, photos.count)
        XCTAssertTrue(metadata.allSatisfy { $0.preview == nil })
        let photo = photos[0]
        XCTAssertEqual(try FootprintDisk.photoPreview(at: disk.url, id: photo.id, version: photo.version), preview)
        XCTAssertNil(try FootprintDisk.photoPreview(at: disk.url, id: removed.id, version: removed.version))
        XCTAssertEqual(try FootprintDisk.history(at: disk.url, includePhotos: true, range: 0..<4).count, 4)
    }

    func testPhotoMapUsesBoundedVisibleMarkersAndPreservesOlderPhotos() throws {
        let old = FootprintEntry(kind: .photo, at: 0, latitude: 35, longitude: 135)
        let newest = (1...10_000).map { index in
            FootprintEntry(kind: .photo, at: Int64(index),
                           latitude: 18.7 + Double(index % 100) / 1000,
                           longitude: 98.9 + Double(index / 100) / 1000)
        }
        let day = FootprintMapDay(entries: [old] + newest)
        XCTAssertEqual(day.rows.count, 10_001)
        XCTAssertLessThanOrEqual(day.photoMarkers(in: .world).count, FootprintMapDay.photoMarkerLimit)
        let point = MKMapPoint(try XCTUnwrap(old.coordinate))
        let focus = MKMapRect(x: point.x - 100, y: point.y - 100, width: 200, height: 200)
        XCTAssertEqual(day.photoMarkers(in: focus).map(\.id), [old.id])
        let edgePhoto = FootprintEntry(kind: .photo, at: 1, latitude: 0, longitude: -179.99)
        let edgeDay = FootprintMapDay(entries: [edgePhoto])
        let y = MKMapPoint(try XCTUnwrap(edgePhoto.coordinate)).y
        let seam = MKMapRect(x: MKMapRect.world.width - 30_000, y: y - 100, width: 60_000, height: 200)
        XCTAssertEqual(edgeDay.photoMarkers(in: seam).map(\.id), [edgePhoto.id])
    }

    func testFavoriteIdentityRemainsCompatibleWithEarlierImports() {
        XCTAssertEqual(FootprintRecorder.favoriteID(scope: "device", localIdentifier: "example").uuidString.lowercased(),
                       "a9681d49-8193-8b37-e914-be4015e177e4")
    }

    func testLongHistoryCapsDrawnTrailsWhileRetainingFullHistory() throws {
        let first = UUID()
        let longRoute = (0..<600).map { index in
            FootprintEntry(kind: .point, at: Int64(index) * 10_000,
                           latitude: 18.78, longitude: 98.98 + Double(index) / 100_000, segment: first)
        }
        let moreRoutes: [FootprintEntry] = (1...100).flatMap { index in
            let segment = UUID()
            let at = 6_000_000 + Int64(index) * 20_000
            return [
                FootprintEntry(kind: .point, at: at, latitude: 18.78, longitude: 98.98, segment: segment),
                FootprintEntry(kind: .point, at: at + 10_000, latitude: 18.781, longitude: 98.98, segment: segment)
            ]
        }
        let isolated = FootprintMapDay(entries: longRoute)
        let line = try XCTUnwrap(isolated.drawing(in: .world).trails.first)
        XCTAssertEqual(line.coordinates.count, FootprintMapDay.routePointLimit)
        XCTAssertEqual(line.coordinates.first?.longitude, longRoute.first?.longitude)
        XCTAssertEqual(line.coordinates.last?.longitude, longRoute.last?.longitude)
        let day = FootprintMapDay(entries: longRoute + moreRoutes)
        let drawing = day.drawing(in: .world)
        XCTAssertEqual(day.routes.count, 101)
        XCTAssertEqual(drawing.trails.count, FootprintMapDay.routeLimit)
        XCTAssertEqual(drawing.trails.filter(\.isLatest).count, 1)
        XCTAssertNotNil(day.latestTrailFrame)
    }

    func testOpeningFootprintsFindsRecordedRouteWhenCurrentLocationIsFarAway() throws {
        let xinyang = CLLocationCoordinate2D(latitude: 32.147, longitude: 114.091)
        let otherCity = CLLocationCoordinate2D(latitude: 31.717, longitude: 113.383)
        let day = FootprintMapDay(entries: [
            .init(kind: .point, at: 0, latitude: xinyang.latitude, longitude: xinyang.longitude),
            .init(kind: .point, at: 60_000, latitude: xinyang.latitude + 0.002, longitude: xinyang.longitude)
        ])

        XCTAssertEqual(day.routes.count, 1)
        let nearby = try XCTUnwrap(day.localRouteRegion(near: xinyang))
        XCTAssertEqual(nearby.center.latitude, xinyang.latitude, accuracy: 0.00001)
        XCTAssertNil(day.localRouteRegion(near: otherCity))
        XCTAssertNotNil(day.latestTrailFrame)
    }

    func testLiveFrameKeepsUserAtCenterAndRejectsBrokenCoordinates() {
        let here = CLLocationCoordinate2D(latitude: 18.78, longitude: 98.98)
        let region = FootprintMapDay().liveRegion(centeredOn: here)
        XCTAssertEqual(region.center.latitude, here.latitude, accuracy: 0.00001)
        XCTAssertEqual(region.center.longitude, here.longitude, accuracy: 0.00001)
        XCTAssertNil(FootprintEntry(kind: .point, at: 0, latitude: -91, longitude: 98).coordinate)
    }

}
