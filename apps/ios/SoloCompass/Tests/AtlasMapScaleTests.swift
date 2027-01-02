import CoreLocation
import MapKit
import XCTest
@testable import SoloCompass

final class AtlasMapScaleTests: XCTestCase {
    private let size = CGSize(width: 393, height: 852)
    private let top: CGFloat = 125
    private let bottom: CGFloat = 213
    private var visibleBand: ClosedRange<CGFloat> { top...(size.height - bottom) }
    private let origin = CLLocationCoordinate2D(latitude: 31.230, longitude: 121.470)

    private func coordinate(x: Double, y: Double) -> CLLocationCoordinate2D {
        let earth = 6_371_008.8
        let latitude = origin.latitude + y / earth * 180 / .pi
        let longitude = origin.longitude + x / (earth * cos(origin.latitude * .pi / 180)) * 180 / .pi
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    private func day(width: Double = 260, points: Int = 4) -> AtlasDay {
        let segment = UUID()
        let entries = (0..<points).map { index -> FootprintEntry in
            let t = points > 1 ? Double(index) / Double(points - 1) : 0
            let here = coordinate(x: width * t, y: 25 * sin(t * .pi))
            return FootprintEntry(kind: .point, at: Int64(index * 300_000), latitude: here.latitude,
                                  longitude: here.longitude, accuracy: 5, segment: segment)
        }
        return AtlasDay(FootprintMapDay(entries: entries))
    }

    func testScalePresetsFrameCityFootprintAndStreet() throws {
        let page = day()
        let footprint = page.viewport(size: size, top: top, bottom: bottom, scale: .footprint)
        let city = page.viewport(size: size, top: top, bottom: bottom, scale: .city)
        let street = page.viewport(size: size, top: top, bottom: bottom, scale: .street,
                                   streetCoordinate: coordinate(x: 130, y: 0))
        XCTAssertGreaterThanOrEqual(footprint.approximateSpanMeters, 1_195)
        XCTAssertLessThan(footprint.approximateSpanMeters, 1_400)
        XCTAssertGreaterThanOrEqual(city.approximateSpanMeters, 7_950)
        XCTAssertEqual(street.approximateSpanMeters, 520, accuracy: 2)
        XCTAssertGreaterThan(city.approximateSpanMeters, footprint.approximateSpanMeters * 4)
        XCTAssertLessThan(street.approximateSpanMeters, footprint.approximateSpanMeters / 2)

        // The whole footprint remains inside the visible band between the top
        // toolbar and the footer, at both context-preserving scales.
        for view in [footprint, city] {
            for entry in page.map.entries {
                let point = view.position(MKMapPoint(try XCTUnwrap(entry.coordinate)), in: size)
                XCTAssertTrue((0...size.width).contains(point.x))
                XCTAssertTrue(visibleBand.contains(point.y), "point \(point.y) outside \(visibleBand)")
            }
        }
    }

    func testStreetScaleCentersItsAnchorInTheVisibleBand() throws {
        let page = day()
        let anchor = coordinate(x: 130, y: 12)
        let view = page.viewport(size: size, top: top, bottom: bottom, scale: .street,
                                 streetCoordinate: anchor)
        let point = view.position(MKMapPoint(anchor), in: size)
        let bandCenter = (top + (size.height - bottom)) / 2
        XCTAssertEqual(point.x, size.width / 2, accuracy: 0.5)
        XCTAssertEqual(point.y, bandCenter, accuracy: 1)
    }

    func testStreetScaleWithoutAnchorStillUsesAStreetSizedViewport() throws {
        let page = day()
        let bounds = try XCTUnwrap(page.bounds)
        let view = page.viewport(size: size, top: top, bottom: bottom, scale: .street)
        XCTAssertEqual(view.approximateSpanMeters, 520, accuracy: 2)
        let center = (top + (size.height - bottom)) / 2
        let mid = view.position(MKMapPoint(x: bounds.midX, y: bounds.midY), in: size)
        XCTAssertEqual(mid.y, center, accuracy: 1)
    }

    func testLongDayCityScaleShowsTheWholeRouteWithContext() throws {
        // About 9 km north-south; the city preset must not crop it.
        let page = day(width: 0, points: 1)
        let segment = UUID()
        let entries = [0.0, 0.07, 0.14].enumerated().map { index, delta -> FootprintEntry in
            let c = CLLocationCoordinate2D(latitude: origin.latitude + delta, longitude: origin.longitude)
            return FootprintEntry(kind: .point, at: Int64(index * 300_000), latitude: c.latitude,
                                  longitude: c.longitude, accuracy: 5, segment: segment)
        }
        let long = AtlasDay(FootprintMapDay(entries: entries))
        XCTAssertNotNil(page.bounds)
        let city = long.viewport(size: size, top: top, bottom: bottom, scale: .city)
        XCTAssertGreaterThan(city.approximateSpanMeters, 12_000)
        for entry in entries {
            let p = city.position(MKMapPoint(try XCTUnwrap(entry.coordinate)), in: size)
            XCTAssertTrue((0...size.width).contains(p.x))
            XCTAssertTrue(visibleBand.contains(p.y))
        }
        XCTAssertLessThan(city.span, MKMapSize.world.width / 10)
    }

    func testApproximateSpanMetersUsesLatitude() {
        let latitude = 31.23
        let span = 1_000 * MKMapPointsPerMeterAtLatitude(latitude)
        let center = MKMapPoint(origin)
        let view = FootprintPostcardViewport(center: center, span: span)
        XCTAssertEqual(view.approximateSpanMeters, 1_000, accuracy: 1)
    }

    func testMiniMapGeometryFitsBoundsClampsViewportAndShowsLocation() {
        let bounds = MKMapRect(x: 1_000, y: 1_000, width: 2_000, height: 1_000)
        let mini = CGSize(width: 104, height: 84)
        let geometry = AtlasMiniMapGeometry(bounds: bounds, size: mini, inset: 7)
        let left = geometry.point(MKMapPoint(x: 1_000, y: 1_500))
        let right = geometry.point(MKMapPoint(x: 3_000, y: 1_500))
        XCTAssertGreaterThanOrEqual(left.x, 7 - 0.001)
        XCTAssertLessThanOrEqual(right.x, mini.width - 7 + 0.001)
        XCTAssertEqual(geometry.point(MKMapPoint(x: 2_000, y: 1_500)).x, mini.width / 2, accuracy: 0.01)
        XCTAssertEqual(geometry.point(MKMapPoint(x: 2_000, y: 1_500)).y, mini.height / 2, accuracy: 0.01)

        let mapSize = CGSize(width: 393, height: 852)
        let inside = FootprintPostcardViewport(center: MKMapPoint(x: 2_000, y: 1_500), span: 400)
        let insideRect = geometry.viewportRect(for: inside, mapSize: mapSize)
        XCTAssertGreaterThan(insideRect.width, 4)
        XCTAssertGreaterThan(insideRect.height, insideRect.width)
        XCTAssertGreaterThanOrEqual(insideRect.minX, 7 - 0.001)
        XCTAssertLessThanOrEqual(insideRect.maxX, mini.width - 7 + 0.001)
        XCTAssertGreaterThanOrEqual(insideRect.minY, 7 - 0.001)
        XCTAssertLessThanOrEqual(insideRect.maxY, mini.height - 7 + 0.001)

        let far = FootprintPostcardViewport(center: MKMapPoint(x: 50_000, y: 1_500), span: 400)
        let farRect = geometry.viewportRect(for: far, mapSize: mapSize)
        XCTAssertGreaterThanOrEqual(farRect.minX, 7 - 0.001)
        XCTAssertLessThanOrEqual(farRect.maxX, mini.width - 7 + 0.001)

        let huge = FootprintPostcardViewport(center: MKMapPoint(x: 2_000, y: 1_500), span: 100_000)
        let hugeRect = geometry.viewportRect(for: huge, mapSize: mapSize)
        XCTAssertEqual(hugeRect.midX, mini.width / 2, accuracy: 1)
        XCTAssertEqual(hugeRect.midY, mini.height / 2, accuracy: 1)
    }
}

final class AtlasLandscapeTests: XCTestCase {
    private let size = CGSize(width: 393, height: 852)
    private let tile = FootprintPostcardTiles.Tile(zoom: 14, x: 13562, y: 6764)

    // A tiny synthetic MVT. Attribute dictionaries intentionally follow the
    // features, as in actual OpenMapTiles data. No private location fixtures.
    private func layer(_ source: String, category: String, name: String = "西递村", type: UInt8,
                       indices: [UInt8] = [0, 0, 1, 1], multi: Bool = false) -> [UInt8] {
        func field(_ number: UInt8, _ data: [UInt8]) -> [UInt8] {
            [number * 8 + 2, UInt8(data.count)] + data
        }
        let geometry: [UInt8] = type == 1 ? (multi ? [17, 24, 42, 2, 8] : [9, 24, 42]) :
            type == 2 ? [9, 24, 42, 10, 2, 8] : [9, 24, 42, 18, 32, 0, 31, 32, 15]
        var data = field(1, Array(source.utf8))
        data += field(2, field(2, indices) + [24, type] + field(4, geometry))
        data += field(3, Array("class".utf8)) + field(3, Array("name".utf8))
        data += field(4, field(1, Array(category.utf8)))
        data += field(4, field(1, Array(name.utf8)))
        return field(3, data)
    }

    func testLocalPlaceStreamAndCoverReachAtlasOnly() throws {
        var bytes = layer("place", category: "village", type: 1)
        bytes += layer("waterway", category: "stream", type: 2)
        bytes += layer("landcover", category: "wood", type: 3)
        bytes += layer("landuse", category: "park", type: 3)
        bytes += layer("landcover", category: "farmland", type: 3)
        bytes += layer("poi", category: "garden", name: "庭園", type: 1)
        bytes += layer("transportation", category: "ferry", type: 2)
        let features = try FootprintPostcardTiles.decode(Data(bytes), tile: tile)
        XCTAssertEqual(features.map(\.layer), [.place, .waterway, .woods, .park, .fields, .landmark, .roads])
        XCTAssertEqual(features.first?.name, "西递村")
        XCTAssertEqual(features.first?.paths.first?.count, 1)
        XCTAssertEqual(features.first { $0.layer == .waterway }?.paths.first?.count, 2)
        XCTAssertEqual(features.first { $0.layer == .landmark }?.name, "庭園")
        XCTAssertEqual(features.last?.category, "ferry")
        let printLayers = try FootprintPostcardTiles.decode(Data(bytes), tile: tile, atlas: false)
        XCTAssertEqual(printLayers.map(\.layer), [.roads])
    }

    func testMultiPointLabelDoesNotDiscardTheRestOfTheTile() throws {
        var bytes = layer("place", category: "village", type: 1, multi: true)
        bytes += layer("waterway", category: "stream", type: 2)
        let features = try FootprintPostcardTiles.decode(Data(bytes), tile: tile)
        XCTAssertEqual(features.map(\.layer), [.waterway])
    }

    func testEdgeTextFitsWithoutBringingAnOffscreenVillageIntoView() {
        let screen = CGRect(x: 90, y: 90, width: 393, height: 852)
        for point in [CGPoint(x: 100, y: 240), CGPoint(x: 476, y: 932)] {
            let rect = AtlasCaption.textRect(at: point, width: 76, visible: screen)
            XCTAssertTrue(screen.insetBy(dx: 4, dy: 4).contains(rect))
            XCTAssertTrue((rect.minX...rect.maxX).contains(point.x))
            XCTAssertTrue(rect.maxY == point.y - 5 || rect.minY == point.y + 5)
        }
        let outside = CGPoint(x: 65, y: 250)
        XCTAssertEqual(AtlasCaption.textRect(at: outside, width: 76, visible: screen).midX, outside.x)
    }

    func testDraggingBeforeFirstLocationStillAllowsReturningAndRetrying() {
        let waiting = AtlasLocationMode(available: true, manual: false, hasFootprint: false, following: false, retry: 0)
        let panned = AtlasLocationMode(available: true, manual: true, hasFootprint: false, following: false, retry: 0)
        let located = AtlasLocationMode(available: true, manual: false, hasFootprint: false, following: true, retry: 1)
        let retry = AtlasLocationMode(available: true, manual: false, hasFootprint: false, following: true, retry: 2)
        XCTAssertTrue(waiting.tracking)
        XCTAssertFalse(panned.tracking)
        XCTAssertTrue(panned.showsLocate)
        XCTAssertTrue(located.tracking)
        XCTAssertNotEqual(located, retry)
        XCTAssertFalse(AtlasLocationMode(available: false, manual: false, hasFootprint: false,
                                         following: true, retry: 1).tracking)
        XCTAssertFalse(AtlasLocationMode(available: true, manual: false, hasFootprint: true,
                                         following: false, retry: 1).tracking)
    }

    func testBadIndicesWrongGeometryAndUnknownCoverNeverInventPlaces() throws {
        var bytes = layer("place", category: "village", type: 1, indices: [0, 0, 1, 70])
        bytes += layer("landcover", category: "not-known", type: 3)
        bytes += layer("waterway", category: "stream", type: 3)
        bytes += layer("place", category: "hamlet", name: "bad\nname", type: 1)
        bytes += layer("poi", category: "private", type: 1)
        XCTAssertTrue(try FootprintPostcardTiles.decode(Data(bytes), tile: tile).isEmpty)
        XCTAssertThrowsError(try FootprintPostcardTiles.decode(Data(bytes.dropLast()), tile: tile))
    }

    func testPinchPreservesAnchorAndOverscanKeepsPixelScale() {
        let view = FootprintPostcardViewport(center: MKMapPoint(x: tile.rect.midX, y: tile.rect.midY), span: 9_000)
        let anchor = CGPoint(x: 113, y: 201)
        let point = MKMapPoint(x: view.x + (anchor.x - size.width / 2) * view.span / size.width,
                               y: view.y + (anchor.y - size.height / 2) * view.span / size.width)
        let zoomed = view.moved(by: TripMapMotion(factor: 2.3, point: anchor), size: size)
        XCTAssertEqual(zoomed.position(point, in: size).x, anchor.x, accuracy: 0.001)
        XCTAssertEqual(zoomed.position(point, in: size).y, anchor.y, accuracy: 0.001)
        let request = AtlasRequest(view: view, size: size, online: true, retry: 0)
        XCTAssertGreaterThan(request.buffered.size.width - size.width, 2 * 86)
        XCTAssertEqual(request.buffered.view.span / request.buffered.size.width, view.span / size.width, accuracy: 0.00001)
        let offline = AtlasRequest(view: view, size: size, online: false, retry: 0)
        XCTAssertEqual(offline.buffered, offline)
    }

    func testWorldTileHasNoGapAtGreenwichOrDateLine() {
        let world = MKMapSize.world.width
        let tile = FootprintPostcardTiles.Tile(zoom: 0, x: 0, y: 0)
        for x in [0.0, world * 0.25, world / 2, world * 0.96] {
            let view = FootprintPostcardViewport(center: .init(x: x, y: world / 2), span: world)
            let request = AtlasRequest(view: view, size: size, online: true, retry: 0)
            let frames = request.frames(for: tile.rect)
            let visible = CGRect(origin: .zero, size: size)
            let width = frames.reduce(0.0) { $0 + $1.intersection(visible).width }
            XCTAssertEqual(width, size.width, accuracy: 0.01)
            XCTAssertTrue(frames.allSatisfy { $0.width == size.width })
        }
    }

    func testFlickDeceleratesAcrossDateLineAndHonorsReduceMotion() {
        let world = MKMapSize.world.width
        let start = FootprintPostcardViewport(center: MKMapPoint(x: world - 10, y: world / 2), span: 9_000)
        let flick = CGSize(width: -2_000, height: 0)
        let end = AtlasGlide.destination(start, size: size, remaining: flick, reduceMotion: false)
        XCTAssertLessThan(end.x, start.span)
        let glide = AtlasGlide(from: start, to: end)
        let halfway = glide.frame(at: 0.5)
        let distance = FootprintPostcardViewport.wrapped(end.x - start.x)
        XCTAssertGreaterThan(FootprintPostcardViewport.wrapped(halfway.x - start.x), distance * 0.5)
        XCTAssertLessThanOrEqual(distance / start.span, 0.221)
        XCTAssertEqual(glide.frame(at: 0), start)
        XCTAssertEqual(glide.frame(at: 1), end)
        XCTAssertEqual(AtlasGlide.destination(start, size: size, remaining: flick, reduceMotion: true), start)
    }

    func testOnlyFreshAccurateLocationsCanReplaceTodaySample() {
        let now = Date()
        func sample(age: Double, accuracy: Double) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 36.2578, longitude: 136.9063), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: -1, timestamp: now.addingTimeInterval(-age))
        }
        let fresh = sample(age: 1, accuracy: 10)
        XCTAssertTrue(AtlasLocation.accepts(fresh, now: now))
        XCTAssertFalse(AtlasLocation.accepts(sample(age: 120, accuracy: 5), now: now))
        XCTAssertFalse(AtlasLocation.accepts(sample(age: 0, accuracy: 5000), now: now))
        XCTAssertFalse(AtlasLocation.accepts(sample(age: -5, accuracy: 1), now: now))
        let centered = AtlasLocation.viewport(fresh.coordinate, scale: .street, size: size, top: 120, bottom: 212)
        XCTAssertEqual(centered.approximateSpanMeters, 520, accuracy: 2)
        XCTAssertEqual(centered.position(MKMapPoint(fresh.coordinate), in: size).y, 380, accuracy: 0.1)
    }

    func testOldTileRefreshAndOfflineFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AtlasTileStore(root: root)
        let old = Data(layer("place", category: "village", name: "Old", type: 1))
        let new = Data(layer("place", category: "village", name: "Current", type: 1))
        await store.write(old, tile: tile, scope: "sample", generation: 0)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -8 * 86_400)], ofItemAtPath: file.path)
        let view = FootprintPostcardViewport(center: .init(x: tile.rect.midX, y: tile.rect.midY), span: 2000)
        let request = AtlasRequest(view: view, size: size, online: true, retry: 0)
        let disconnected = AtlasTiles(scope: "sample", store: store, index: { throw URLError(.notConnectedToInternet) })
        let fallback = try await disconnected.load(request)
        XCTAssertEqual(fallback.first?.name, "Old")
        let loader = AtlasTiles(scope: "sample", store: store, index: { "test" }, fetch: { _, _ in new })
        let result = try await loader.load(request)
        XCTAssertEqual(result.first?.name, "Current")
        let refreshed = await store.read(tile, scope: "sample")
        XCTAssertEqual(refreshed, new)
    }
}
