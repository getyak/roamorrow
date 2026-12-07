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

    func testSparseOrInaccurateMovementIsNotLabelledWalking() {
        let segment = UUID()
        let entries = [sample(0, 135.76, segment), sample(90, 135.761, segment, accuracy: 90)]
        XCTAssertEqual(replay(entries).trails.map(\.kind), [.movement])
        let sparse = [sample(0, 135.76, segment), sample(320, 135.76001, segment), sample(460, 135.76002, segment)]
        XCTAssertFalse(replay(sparse).events.contains { $0.kind == .possibleStop })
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
