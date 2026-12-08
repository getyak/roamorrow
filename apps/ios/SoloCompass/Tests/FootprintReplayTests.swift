import XCTest
@testable import SoloCompass

@MainActor
final class FootprintReplayTests: XCTestCase {
    private let dayStart: Int64 = 1_786_579_200_000

    func testPlaybackReadsSavedSamplesAndDoesNotInterpolateBetweenSegments() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try FootprintDisk(scope: "replay", directory: folder)
        let walk = UUID(), later = UUID()
        let entries = [
            sample(0, 135.7600, walk), sample(75, 135.7610, walk), sample(150, 135.7620, walk),
            sample(1_000, 135.7680, later),
            FootprintEntry(kind: .visit, at: at(1_010), end: at(1_700), latitude: 35, longitude: 135.7680),
        ]
        for entry in entries { try journal.save(entry) }
        let reopened = try FootprintDisk(scope: "replay", directory: folder)
        let samples = try reopened.trackPoints(in: at(0)..<at(2_000))
        let visit = try XCTUnwrap(reopened.visit(id: entries[4].id))
        let replay = replay(samples + [visit])

        XCTAssertEqual(replay.pointCount, 4)
        XCTAssertEqual(replay.trails.map(\.kind), [.walk, .sample])
        XCTAssertEqual(replay.events.map(\.kind), [.walk, .gap, .sample, .visit])
        XCTAssertEqual(try XCTUnwrap(replay.position(at: at(112))).longitude, 135.76149, accuracy: 0.00002)
        XCTAssertNil(replay.position(at: at(450)))
        XCTAssertEqual(replay.event(at: at(450))?.kind, .gap)
        XCTAssertEqual(replay.event(at: at(1_500))?.entry?.id, visit.id)
        XCTAssertEqual(replay.trails[1].travelled(at: at(450)).count, 0)
    }

    func testNearbyObservationsStayUnconfirmedAndKnownVisitWins() {
        let segment = UUID()
        let entries = [
            sample(0, 135.76000, segment), sample(160, 135.76003, segment), sample(360, 135.76002, segment),
        ]
        let view = replay(entries)
        XCTAssertEqual(view.event(at: at(180))?.kind, .possibleStop)
        XCTAssertTrue(view.stops.isEmpty)
        let visit = FootprintEntry(kind: .visit, at: at(20), end: at(600), latitude: 35, longitude: 135.76)
        let confirmed = replay(entries + [visit])
        XCTAssertEqual(confirmed.event(at: at(180))?.kind, .visit)
        XCTAssertFalse(confirmed.events.contains { $0.kind == .possibleStop })
    }

    func testConfirmedProvisionalCafeKeepsItsCorrectionWhenVisitArrivesLate() throws {
        let segment = UUID()
        let entries = [
            sample(0, 135.76000, segment), sample(160, 135.76003, segment), sample(360, 135.76002, segment),
        ]
        let possible = try XCTUnwrap(replay(entries).events.first { $0.kind == .possibleStop })
        let visit = FootprintEntry(kind: .visit, at: at(20), end: at(600), latitude: 35, longitude: 135.76)
        let date = Date(timeIntervalSince1970: Double(dayStart) / 1_000)
        let day = FootprintMapDay(entries: entries + [visit])
        let result = FootprintReplay(day: day, date: date, corrections: [possible.id: .cafe])
        let event = try XCTUnwrap(result.event(at: at(180)))
        XCTAssertEqual(event.kind, .visit)
        XCTAssertEqual(event.entry?.id, visit.id)
        XCTAssertEqual(event.id, possible.id)
        XCTAssertEqual(event.activity, .cafe)
        XCTAssertTrue(event.corrected)
        XCTAssertEqual(FootprintReplay(day: day, date: date).event(at: at(180))?.activity, .stop)
    }

    func testSparseOrInaccurateMovementIsNotLabelledWalking() {
        let segment = UUID()
        let entries = [sample(0, 135.76, segment), sample(90, 135.761, segment, accuracy: 90)]
        XCTAssertEqual(replay(entries).trails.map(\.kind), [.movement])
        let sparse = [sample(0, 135.76, segment), sample(320, 135.76001, segment), sample(460, 135.76002, segment)]
        XCTAssertFalse(replay(sparse).events.contains { $0.kind == .possibleStop })
    }

    func testModeTransitionSharesBoundaryWithoutDuplicatingRecordedPointCount() throws {
        let segment = UUID()
        let entries = [
            sample(0, 135.760, segment), sample(75, 135.761, segment), sample(150, 135.762, segment),
            sample(165, 135.764, segment), sample(180, 135.766, segment),
        ]
        let result = replay(entries)
        XCTAssertEqual(result.pointCount, entries.count)
        XCTAssertEqual(result.trails.map(\.activity), [.walking, .transit])
        XCTAssertEqual(result.trails.map(\.samples.count), [3, 3])
        XCTAssertEqual(result.trails.first?.end, result.trails.last?.start)
        XCTAssertEqual(result.event(at: at(150))?.activity, .transit)
        XCTAssertFalse(result.events.contains { $0.kind == .gap })
    }

    func testTravelAndStopCorrectionsSurviveReopenAndCanRestoreInference() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try FootprintDisk(scope: "activity-replay", directory: folder)
        let first = UUID(), second = UUID()
        let visit = FootprintEntry(kind: .visit, at: at(200), end: at(900), latitude: 35, longitude: 135.762)
        let entries = [
            sample(0, 135.760, first), sample(75, 135.761, first), sample(150, 135.762, first),
            visit,
            sample(950, 135.762, second), sample(1_025, 135.763, second), sample(1_100, 135.764, second),
            sample(1_115, 135.766, second), sample(1_130, 135.768, second),
        ]
        for entry in entries { try journal.save(entry) }
        try journal.setActivityCorrection(.cafe, eventID: visit.id.uuidString)
        let parkID = entries[4].id.uuidString
        try journal.setActivityCorrection(.park, eventID: parkID)
        let reopened = try FootprintDisk(scope: "activity-replay", directory: folder)
        let day = FootprintMapDay(entries: entries)
        let date = Date(timeIntervalSince1970: Double(dayStart) / 1_000)
        let result = FootprintReplay(day: day, date: date, corrections: try reopened.activityCorrections())
        XCTAssertEqual(result.events.compactMap(\.activity), [.walking, .cafe, .park, .transit])
        XCTAssertEqual(result.events.filter(\.corrected).map(\.id), [visit.id.uuidString, parkID])
        try reopened.setActivityCorrection(nil, eventID: parkID)
        let restored = FootprintReplay(day: day, date: date, corrections: try reopened.activityCorrections())
        XCTAssertEqual(restored.events.compactMap(\.activity), [.walking, .cafe, .walking, .transit])
        try reopened.clearRoutes(through: at(1_130))
        XCTAssertEqual(try reopened.activityCorrections(), [visit.id.uuidString: .cafe])
    }

    func testJourneyEvidenceStaysOnDeviceAndSurvivesReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let storage = try FootprintDisk(scope: "journey-evidence", directory: folder)
        let segment = UUID()
        let points = [sample(0, 135.760, segment), sample(55, 135.764, segment),
                      sample(110, 135.768, segment)]
        for point in points { try storage.save(point) }
        try storage.saveJourneyEvidence(.boat, from: points[0].date, through: points[2].date)
        let restored = try FootprintDisk(scope: "journey-evidence", directory: folder)
        let history = try FootprintDisk.history(at: restored.url, includePhotos: false)
        XCTAssertEqual(history.compactMap(\.journeyActivity), [.boat, .boat, .boat])
        XCTAssertEqual(try restored.outbox().compactMap(\.journeyActivity), [])
        let day = FootprintMapDay(entries: history)
        XCTAssertEqual(FootprintReplay(day: day, date: points[0].date).events.compactMap(\.activity), [.boat])
        try restored.clearRoutes(through: points[2].at)
        XCTAssertTrue(try FootprintDisk.history(at: restored.url, includePhotos: false).isEmpty)
    }

    func testJourneyEvidenceAndCorrectionsFollowOnlyTheirSealedGuestHistory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guest = try FootprintDisk(scope: "guest", directory: folder)
        let original = sample(0, 135.760, UUID())
        try guest.save(original)
        try guest.setActivityCorrection(.park, eventID: original.id.uuidString)
        try guest.saveJourneyEvidence(.stroll, from: original.date, through: original.date)
        XCTAssertTrue(try guest.sealGuestJournal(for: "account", mayClaim: true))
        let later = sample(75, 135.761, UUID())
        try guest.save(later)
        try guest.setActivityCorrection(.walking, eventID: later.id.uuidString)
        try guest.saveJourneyEvidence(.walking, from: later.date, through: later.date)
        let account = try FootprintDisk(scope: "account", directory: folder)
        try account.importGuestJournal(guest, scope: "account")
        XCTAssertEqual(try account.activityCorrections(), [original.id.uuidString: .park])
        XCTAssertEqual(try guest.activityCorrections(), [later.id.uuidString: .walking])
        XCTAssertEqual(try FootprintDisk.history(at: account.url, includePhotos: false).map(\.journeyActivity), [.stroll])
        XCTAssertEqual(try FootprintDisk.history(at: guest.url, includePhotos: false).map(\.journeyActivity), [.walking])
        try guest.clearRoutes(through: later.at)
        XCTAssertTrue(try guest.activityCorrections().isEmpty)
        XCTAssertTrue(try FootprintDisk.history(at: guest.url, includePhotos: false).isEmpty)
    }

    func testInterleavedCaptureDoesNotBreakARecordedSegment() throws {
        let phone = UUID(), anotherDevice = UUID()
        let first = sample(0, 135.760, phone)
        let isolated = sample(50, 135.771, anotherDevice)
        let second = sample(100, 135.761, phone)
        let view = replay([first, isolated, second])
        XCTAssertEqual(view.trails.map { $0.samples.count }, [2, 1])
        XCTAssertFalse(view.events.contains { $0.kind == .gap })
        XCTAssertEqual(try XCTUnwrap(view.position(at: at(75))).longitude, 135.76075, accuracy: 0.00001)
        let filtered = FootprintMapDay(entries: [first, isolated, second], breakBefore: [second.id])
        XCTAssertEqual(filtered.recordedSegments.map(\.count), [1, 1, 1])
    }

    func testClosedVisitOverlappingMidnightIsLoadedAndClippedInReplay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let selectedDay = Date(timeIntervalSince1970: 1_786_579_200)
        let midnight = FootprintEntry.timestamp(calendar.startOfDay(for: selectedDay))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try FootprintDisk(scope: "overnight", directory: folder)
        let overnight = FootprintEntry(kind: .visit, at: midnight - 300_000, end: midnight + 420_000,
                                       latitude: 35, longitude: 135.76)
        let finished = FootprintEntry(kind: .visit, at: midnight - 600_000, end: midnight,
                                      latitude: 35, longitude: 135.76)
        let open = FootprintEntry(kind: .visit, at: midnight - 420_000, latitude: 35, longitude: 135.76)
        for entry in [overnight, finished, open] { try journal.save(entry) }
        let dayEntries = try FootprintDisk.history(at: journal.url, includePhotos: true, range: midnight..<(midnight + 86_400_000))
        XCTAssertEqual(dayEntries.map(\.id), [overnight.id])
        let view = FootprintReplay(day: .init(entries: dayEntries), date: selectedDay, calendar: calendar)
        XCTAssertEqual(view.start, midnight)
        XCTAssertEqual(view.end, midnight + 420_000)
    }

    private func at(_ offset: Int64) -> Int64 { dayStart + offset * 1_000 }

    private func sample(_ offset: Int64, _ longitude: Double, _ segment: UUID, accuracy: Double = 8) -> FootprintEntry {
        .init(kind: .point, at: at(offset), latitude: 35, longitude: longitude, accuracy: accuracy, segment: segment)
    }

    private func replay(_ entries: [FootprintEntry]) -> FootprintReplay {
        FootprintReplay(day: .init(entries: entries), date: Date(timeIntervalSince1970: Double(dayStart) / 1_000))
    }
}
