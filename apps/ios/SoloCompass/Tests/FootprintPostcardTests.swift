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
        let draft = FootprintPostcardContent(day: day, stopIDs: [visible.id, photo.id], includesRoute: false)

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
            let draft = FootprintPostcardContent(day: day, stopIDs: [first.id, last.id], includesRoute: true)
            XCTAssertEqual(draft.routes.map { $0.map(\.longitude) }, [
                [135.763, 135.764, 135.766], [135.770, 135.771, 135.772], [135.775, 135.776],
            ])
        }
    }

    func testRasterUsesPortraitDimensions() throws {
        let card = FootprintPostcard(
            title: "Kyoto", dateLabel: "Dec 5, 2026", note: "",
            content: FootprintPostcardContent(day: .init(), stopIDs: [], includesRoute: false),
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
