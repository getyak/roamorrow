import XCTest
@testable import SoloCompass

final class FootprintEntryTests: XCTestCase {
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
}
