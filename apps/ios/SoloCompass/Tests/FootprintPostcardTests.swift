import CoreLocation
import XCTest
@testable import SoloCompass

@MainActor
final class FootprintPostcardTests: XCTestCase {
    func testDraftOnlyIncludesSelectedStopsAndOmitsUnrequestedRoutes() {
        let visible = visit(100, longitude: 135.77)
        let hidden = visit(200, longitude: 135.771)
        let photo = FootprintEntry(kind: .photo, at: 300, latitude: 35, longitude: 135.772)
        let day = FootprintMapDay(entries: [visible, hidden, photo])
        let draft = FootprintPostcardContent(day: day, stopIDs: [visible.id, photo.id], includesRoute: false, privacy: .init(places: []))

        XCTAssertEqual(draft.stops.map(\.id), [visible.id])
        XCTAssertTrue(draft.routes.isEmpty)
    }

    func testSelectedRoutePreservesGapsAndClearsPrivateStopsAndEndpoints() {
        let first = visit(100, longitude: 135.760)
        let hidden = visit(110, longitude: 135.768)
        let last = visit(120, longitude: 135.779)
        let firstSegment = UUID()
        let secondSegment = UUID()
        let entries = [
            point(101, 135.760, firstSegment), point(102, 135.763, firstSegment),
            point(103, 135.764, firstSegment), point(104, 135.766, firstSegment),
            point(105, 135.770, firstSegment), point(106, 135.771, firstSegment),
            point(107, 135.772, firstSegment), point(108, 135.775, secondSegment),
            point(109, 135.776, secondSegment), point(111, 135.779, secondSegment)
        ]
        let allEntries = [first] + entries + [hidden, last]
        let visibleIDs = Set(([first, last] + entries).map(\.id))
        let days = [
            FootprintMapDay(entries: allEntries),
            FootprintMapDay(entries: allEntries, allowedEntryIDs: visibleIDs),
        ]
        for day in days {
            let draft = FootprintPostcardContent(day: day, stopIDs: [first.id, last.id], includesRoute: true, privacy: .init(places: []))
            XCTAssertEqual(draft.routes.map { $0.map(\.longitude) }, [
                [135.763, 135.764, 135.766], [135.770, 135.771, 135.772], [135.775, 135.776],
            ])
        }
    }

    func testOptedInPrivateStopsAndCrossingGeometryNeverReachTheCard() throws {
        let home = visit(45, longitude: 135.768)
        var relocatedHome = home
        relocatedHome.longitude = 135.790
        let first = visit(100, longitude: 135.760)
        let nearOriginal = visit(108, longitude: 135.7682)
        let nearRelocated = visit(114, longitude: 135.7902)
        let last = visit(120, longitude: 135.779)
        let photo = FootprintEntry(kind: .photo, at: nearOriginal.at, latitude: 35, longitude: 135.7683)
        let segment = UUID()
        let points = [
            point(101, 135.760, segment), point(102, 135.763, segment), point(103, 135.765, segment),
            point(104, 135.771, segment), point(105, 135.773, segment), point(119, 135.779, segment),
        ]
        let day = FootprintMapDay(entries: [relocatedHome, first] + points + [nearOriginal, photo, nearRelocated, last])
        let homeArea = try XCTUnwrap(home.coordinate.flatMap { FootprintPostcardPrivacy.Place(id: home.id, coordinate: $0) })
        let privacy = FootprintPostcardPrivacy(places: [homeArea])

        XCTAssertEqual(privacy.shareableEntries(day.rows).map(\.id), [first.id, last.id])

        let requestedIDs = Set(day.stops.map(\.id))
        let draft = FootprintPostcardContent(day: day, stopIDs: requestedIDs, includesRoute: true, privacy: privacy)
        let safeDraft = FootprintPostcardContent(day: day, stopIDs: [first.id, last.id], includesRoute: false, privacy: privacy)
        XCTAssertEqual(draft.stops.map(\.id), [first.id, last.id])
        XCTAssertEqual(draft.routes.map { $0.map(\.longitude) }, [[135.763, 135.765], [135.771, 135.773]])
        XCTAssertEqual(draft.viewport, safeDraft.viewport)
    }

    func testPriorDayProtectionAndUnavailablePrivacyBothFailClosed() throws {
        let home = visit(10, longitude: 135.768)
        let nearby = visit(100, longitude: 135.769)
        let day = FootprintMapDay(entries: [nearby])
        let homeArea = try XCTUnwrap(home.coordinate.flatMap { FootprintPostcardPrivacy.Place(id: home.id, coordinate: $0) })
        for privacy: FootprintPostcardPrivacy? in [.init(places: [homeArea]), nil] {
            let draft = FootprintPostcardContent(day: day, stopIDs: [nearby.id], includesRoute: true, privacy: privacy)
            XCTAssertTrue(draft.stops.isEmpty)
            XCTAssertTrue(draft.routes.isEmpty)
            XCTAssertNil(draft.viewport)
        }
    }

    func testProtectionStaysLocalAcrossReopenAndIsolatesGuestMigration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let guest = try FootprintDisk(scope: "guest", directory: directory)
        let home = visit(10, longitude: 135.768)
        try guest.save(home)
        try guest.acknowledge([home])
        try guest.setPostcardProtection(true, for: home.id)

        let reopened = try FootprintDisk(scope: "guest", directory: directory)
        XCTAssertTrue(try reopened.postcardPrivacy().protects(home.id))
        XCTAssertTrue(try reopened.outbox().isEmpty)
        XCTAssertTrue(try reopened.sealGuestJournal(for: "owner", mayClaim: true))
        XCTAssertFalse(try reopened.postcardPrivacy().protects(home.id))

        let laterGuest = visit(20, longitude: 135.658)
        try reopened.save(laterGuest)
        try reopened.setPostcardProtection(true, for: laterGuest.id)
        let other = try FootprintDisk(scope: "other", directory: directory)
        XCTAssertThrowsError(try other.importGuestJournal(reopened, scope: "other"))
        XCTAssertTrue(try other.postcardPrivacy().places.isEmpty)
        let owner = try FootprintDisk(scope: "owner", directory: directory)
        try owner.importGuestJournal(reopened, scope: "owner")
        try owner.importGuestJournal(reopened, scope: "owner")
        XCTAssertEqual(try owner.postcardPrivacy().places.map(\.id), [home.id])
        XCTAssertEqual(try reopened.postcardPrivacy().places.map(\.id), [laterGuest.id])
        XCTAssertEqual(try owner.outbox(), [home])

        try owner.setPostcardProtection(false, for: home.id)
        XCTAssertTrue(try owner.postcardPrivacy().places.isEmpty)
        XCTAssertEqual(try owner.outbox(), [home])
    }

    func testRasterUsesPortraitDimensions() throws {
        let card = FootprintPostcard(
            title: "Kyoto", dateLabel: "Dec 5, 2026", note: "",
            content: FootprintPostcardContent(day: .init(), stopIDs: [], includesRoute: false, privacy: .init(places: [])),
            photo: nil, basemap: []
        )
        let image = try XCTUnwrap(card.image())
        XCTAssertEqual(image.cgImage?.width, 1080)
        XCTAssertEqual(image.cgImage?.height, 1350)
    }

    func testVectorTileReadsPublicWaterPolygon() throws {
        let bytes: [UInt8] = [
            26, 25,                             // Tile.layer
            10, 5, 119, 97, 116, 101, 114,       // Layer.name = water
            18, 13, 24, 3, 34, 9,               // Feature.type = polygon, packed geometry
            9, 0, 0, 18, 32, 0, 31, 32, 15,     // Move, two line vertices, close
            40, 128, 32,                        // Layer.extent = 4096
        ]
        let tile = FootprintPostcardTiles.Tile(zoom: 14, x: 200, y: 300)
        let feature = try XCTUnwrap(FootprintPostcardTiles.decode(Data(bytes), tile: tile).first)
        XCTAssertEqual(feature.layer, .water)
        XCTAssertEqual(feature.paths.first?.count, 3)
        XCTAssertEqual(feature.paths.first?.first?.x, tile.rect.minX)
        XCTAssertEqual(feature.paths.first?.first?.y, tile.rect.minY)
    }

    private func visit(_ seconds: Int64, longitude: Double) -> FootprintEntry {
        .init(kind: .visit, at: seconds * 31_000, latitude: 35, longitude: longitude, label: "Public stop")
    }

    private func point(_ seconds: Int64, _ longitude: Double, _ segment: UUID) -> FootprintEntry {
        let time = seconds * 1000 + seconds * 30_000
        return .init(kind: .point, at: time, latitude: 35, longitude: longitude, segment: segment)
    }
}
