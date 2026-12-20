import XCTest
import MapKit
import SwiftUI
@testable import SoloCompass

@MainActor
final class MapKitCoordinateSpaceTests: XCTestCase {
    private let haodian = CLLocationCoordinate2D(latitude: 31.789369, longitude: 113.753576)

    private func sample(_ anchor: MapKitCoordinateSpace.Anchor, search: MapKitCoordinateSpace.Datum = .gcj02,
                        render: MapKitCoordinateSpace.Datum = .gcj02) -> MapKitCoordinateSpace.Sample {
        func value(_ datum: MapKitCoordinateSpace.Datum) -> CLLocationCoordinate2D? {
            switch datum {
            case .wgs84: return anchor.coordinate
            case .gcj02: return CoordinateConverter.applyingGCJ02Offset(anchor.coordinate)
            case .unknown: return nil
            }
        }
        return .init(anchorID: anchor.id, search: value(search) ?? .init(latitude: 0, longitude: 0), nativeAnnotation: value(render))
    }

    func testIndependentInterfacesAndIOS17SearchFallback() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0, render: .unknown) })
        try await space.prepare(near: haodian)
        XCTAssertEqual(space.profile(for: haodian).searchOutput, .gcj02)
        XCTAssertEqual(space.profile(for: haodian).renderInput, .unknown)
        XCTAssertNotNil(space.searchCoordinate(haodian), "No render witness must not disable search")
        XCTAssertNil(space.mapCoordinate(haodian))
        let raw = CoordinateConverter.applyingGCJ02Offset(haodian)
        let canonical = try XCTUnwrap(space.canonicalSearchCoordinate(raw, countryCode: "CN"))
        XCTAssertEqual(canonical.latitude, haodian.latitude, accuracy: 0.000001)
    }

    func testRenderingRetriesWhenSearchIsAlreadyVerified() async throws {
        var clock = Date()
        var hasRenderSample = false
        var requests = 0
        let space = MapKitCoordinateSpace(now: { clock }, renderStyles: [.standard], fetchSample: { anchor in
            requests += 1
            return self.sample(anchor, search: hasRenderSample ? .unknown : .gcj02,
                               render: hasRenderSample ? .gcj02 : .unknown)
        })
        do {
            try await space.prepare(near: haodian, for: .rendering)
            XCTFail("Search agreement alone cannot complete a renderer calibration")
        } catch MapKitCoordinateSpace.CalibrationError.unavailable { }
        try await space.prepare(near: haodian)
        XCTAssertNotNil(space.searchCoordinate(haodian))
        XCTAssertNil(space.mapCoordinate(haodian))

        hasRenderSample = true
        do {
            try await space.prepare(near: haodian, for: .rendering)
            XCTFail("The failed renderer probe should respect its backoff")
        } catch MapKitCoordinateSpace.CalibrationError.unavailable { }
        XCTAssertEqual(requests, 2)

        clock = clock.addingTimeInterval(31)
        try await space.prepare(near: haodian, for: .rendering)
        XCTAssertEqual(requests, 4)
        XCTAssertNotNil(space.mapCoordinate(haodian))
        XCTAssertNotNil(space.searchCoordinate(haodian), "Missing search evidence cannot erase a fresh search calibration")

        clock = clock.addingTimeInterval(270)
        XCTAssertNil(space.searchCoordinate(haodian), "A render-only probe cannot extend the old search timestamp")
        XCTAssertNotNil(space.mapCoordinate(haodian))
    }

    func testStandardMapEligibilityFollowsNativeAnnotationAvailability() {
        let space = MapKitCoordinateSpace()
        if #available(iOS 18.0, *) {
            XCTAssertTrue(space.supportsRenderStyle(.standard, at: haodian))
            XCTAssertNil(space.mapCoordinate(haodian), "API availability alone cannot verify the drawing datum")
        } else {
            XCTAssertFalse(space.supportsRenderStyle(.standard, at: haodian))
        }
    }

    func testSearchAndRendererCanUseDifferentDatums() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0, render: .wgs84) })
        try await space.prepare(near: haodian)
        XCTAssertEqual(space.profile(for: haodian).searchOutput, .gcj02)
        XCTAssertEqual(space.profile(for: haodian).renderInput, .wgs84)
        XCTAssertEqual(try XCTUnwrap(space.mapCoordinate(haodian)).longitude, haodian.longitude)
        XCTAssertNil(space.mapCoordinate(haodian, style: .imagery), "Unverified style must fail closed")
    }

    func testCoastIsUnresolvedUntilCountryRoutesCalibration() async throws {
        let coast = CLLocationCoordinate2D(latitude: 24.539495, longitude: 118.13709)
        XCTAssertEqual(MapKitCoordinateSpace.area(for: coast), .unresolved)
        let space = MapKitCoordinateSpace(renderStyles: [.standard], resolveCountry: { _ in "CN" }, fetchSample: { self.sample($0) })
        XCTAssertNil(space.canonicalSearchCoordinate(coast))
        try await space.prepare(near: coast, countryCode: "CN")
        let canonical = try XCTUnwrap(space.canonicalSearchCoordinate(coast, countryCode: "CN"))
        XCTAssertNotEqual(canonical.longitude, coast.longitude)
        XCTAssertNotNil(space.mapCoordinate(canonical), "Country routing survives canonical conversion on reclaimed land")
        for c in [CLLocationCoordinate2D(latitude: 37.5665, longitude: 126.978),
                  .init(latitude: 27.7172, longitude: 85.324), .init(latitude: 47.918, longitude: 106.917)] {
            XCTAssertEqual(MapKitCoordinateSpace.area(for: c), .wgs84)
        }
        XCTAssertEqual(MapKitCoordinateSpace.area(for: .init(latitude: 22.28, longitude: 114.16), countryCode: "CN"), .calibrated(.hongKong))
    }

    func testAmapCoastRoutingStillRequiresIndependentDatum() async throws {
        let coast = CLLocationCoordinate2D(latitude: 24.539495, longitude: 118.13709)
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        XCTAssertEqual(MapKitCoordinateSpace.area(for: coast), .unresolved)
        space.registerMainlandProviderCoordinate(coast)
        XCTAssertNil(space.mapCoordinate(coast))
        try await space.prepare(near: haodian)
        XCTAssertNotNil(space.mapCoordinate(coast))
        let seoul = CLLocationCoordinate2D(latitude: 37.5665, longitude: 126.978)
        space.registerMainlandProviderCoordinate(seoul)
        XCTAssertEqual(try XCTUnwrap(space.mapCoordinate(seoul)).longitude, seoul.longitude)
    }

    func testFujianAndShenzhenDoNotFallInsideSpecialRegionRectangles() {
        for c in [CLLocationCoordinate2D(latitude: 25.498, longitude: 119.79),
                  .init(latitude: 25.408, longitude: 119.597), .init(latitude: 22.51, longitude: 114.05)] {
            XCTAssertEqual(MapKitCoordinateSpace.area(for: c), .calibrated(.mainland))
            XCTAssertTrue(CoordinateConverter.isInsideChinaMainland(c, countryCode: "CN"))
        }
        let macau = MapKitCoordinateSpace.anchors(for: .macau)[0].coordinate
        XCTAssertEqual(MapKitCoordinateSpace.area(for: macau), .calibrated(.macau))
        XCTAssertFalse(CoordinateConverter.isInsideChinaMainland(macau, countryCode: "CN"))
        let taipei = CLLocationCoordinate2D(latitude: 25.033, longitude: 121.5654)
        XCTAssertEqual(MapKitCoordinateSpace.area(for: taipei, countryCode: "CN"), .wgs84)
        XCTAssertFalse(CoordinateConverter.isInsideChinaMainland(taipei, countryCode: "CN"))
    }

    func testConflictingOrDuplicateAnchorsDoNotActivateProfile() {
        let anchors = MapKitCoordinateSpace.anchors(for: .mainland)
        let conflict = MapKitCoordinateSpace.classify(anchors: anchors,
            samples: [sample(anchors[0]), sample(anchors[1], search: .wgs84)], at: Date())
        XCTAssertEqual(conflict.searchOutput, .unknown)
        let duplicate = MapKitCoordinateSpace.classify(anchors: anchors,
            samples: [sample(anchors[0]), sample(anchors[0])], at: Date())
        XCTAssertEqual(duplicate.searchOutput, .unknown)
        XCTAssertEqual(duplicate.renderInput, .unknown)
    }

    func testCancellingOneWaiterDoesNotEraseSharedSuccess() async throws {
        var calls = 0
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { anchor in
            calls += 1
            try await Task.sleep(for: .milliseconds(20))
            return self.sample(anchor)
        })
        let cancelled = Task { try await space.prepare(near: haodian) }
        await Task.yield()
        let remaining = Task { try await space.prepare(near: haodian) }
        cancelled.cancel()
        try await remaining.value
        _ = try? await cancelled.value
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(space.profile(for: haodian).searchOutput, .gcj02)
        XCTAssertNotNil(space.mapCoordinate(haodian))
    }

    func testCancelledWaiterReturnsWhileSharedProbeRemainsSuspended() async throws {
        var probes: [(MapKitCoordinateSpace.Anchor, CheckedContinuation<MapKitCoordinateSpace.Sample, Error>)] = []
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { anchor in
            try await withCheckedThrowingContinuation { probes.append((anchor, $0)) }
        })
        let cancelled = Task { try await space.prepare(near: haodian, countryCode: "CN") }
        while probes.isEmpty { await Task.yield() }
        var remainingStarted = false
        var remainingFinished = false
        let remaining = Task {
            remainingStarted = true
            try await space.prepare(near: haodian, countryCode: "CN")
            remainingFinished = true
        }
        while !remainingStarted { await Task.yield() }

        let cancelledReturned = expectation(description: "Canceled waiter returns without releasing shared probe")
        let observer = Task {
            do {
                try await cancelled.value
                XCTFail("Canceled waiter must throw CancellationError")
            } catch is CancellationError {
                // The caller's cancellation is independent of the producer.
            } catch {
                XCTFail("Unexpected cancellation error: \(error)")
            }
            cancelledReturned.fulfill()
        }
        cancelled.cancel()
        await fulfillment(of: [cancelledReturned], timeout: 1)
        XCTAssertFalse(remainingFinished, "The other caller still waits for the probe")
        XCTAssertEqual(probes.count, 1, "Cancellation must not restart or duplicate calibration")

        probes[0].1.resume(returning: sample(probes[0].0))
        while probes.count < 2 { await Task.yield() }
        probes[1].1.resume(returning: sample(probes[1].0))
        try await remaining.value
        await observer.value
        XCTAssertEqual(probes.count, 2)
        XCTAssertTrue(remainingFinished)
        XCTAssertEqual(space.profile(for: haodian, countryCode: "CN").searchOutput, .gcj02)
    }

    func testCameraEchoDoesNotBecomeAnotherProgrammaticMove() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        try await space.prepare(near: haodian)
        let presentation = MapCoordinatePresentation()
        presentation.request(.region(.init(center: haodian, span: .init(latitudeDelta: 0.1, longitudeDelta: 0.1))), fallback: haodian, space: space)
        let panned = CoordinateConverter.applyingGCJ02Offset(.init(latitude: 31.79, longitude: 113.76))
        let raw = MapCameraPosition.region(.init(center: panned, span: .init(latitudeDelta: 0.02, longitudeDelta: 0.02)))
        let canonical = try XCTUnwrap(presentation.receive(raw, space: space))
        presentation.request(canonical, fallback: haodian, space: space)
        XCTAssertEqual(presentation.position, raw)
        XCTAssertEqual(presentation.target?.longitude, haodian.longitude, "Echo must not reset the gesture's preparation target")
    }

    func testUnrelatedCalibrationDoesNotResetMapKitsSettledCamera() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        let tokyo = CLLocationCoordinate2D(latitude: 35.68, longitude: 139.75)
        let frame = MKCoordinateRegion(center: tokyo, latitudinalMeters: 1_280, longitudinalMeters: 1_280)
        let presentation = MapCoordinatePresentation(allowUnalignedFraming: true)
        presentation.request(.region(frame), fallback: tokyo, space: space)

        let settled = MapCameraPosition.camera(.init(centerCoordinate: tokyo, distance: 1_600))
        presentation.updateDisplayedPosition(settled)
        try await space.prepare(near: haodian)
        _ = presentation.recover(.region(frame), fallback: tokyo, space: space)
        XCTAssertEqual(presentation.position, settled)
    }

    func testCalibrationDoesNotPullAnInteractiveMapBackToItsInitialFrame() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        let frame = MKCoordinateRegion(center: haodian, latitudinalMeters: 1_280, longitudinalMeters: 1_280)
        let presentation = MapCoordinatePresentation(allowUnalignedFraming: true)
        presentation.request(.region(frame), fallback: haodian, space: space)
        let panned = MKCoordinateRegion(center: .init(latitude: 31.795, longitude: 113.76), span: frame.span)
        presentation.noteGesture()
        presentation.updateDisplayedPosition(.region(panned))
        XCTAssertNil(presentation.finish(panned, space: space))

        try await space.prepare(near: haodian)
        let viewport = presentation.recover(.region(frame), fallback: haodian, space: space)
        XCTAssertNotNil(viewport)
        XCTAssertEqual(presentation.position, .region(panned))
        XCTAssertTrue(presentation.isGestureCamera)
    }

    func testFootprintFramingKeepsTheRequestedAreaWhenAlignmentIsUnknown() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        let point = MKMapPoint(haodian)
        let camera = MapCameraPosition.rect(.init(x: point.x - 1200, y: point.y - 800, width: 2400, height: 1600))
        let presentation = MapCoordinatePresentation(allowUnalignedFraming: true)

        presentation.request(camera, fallback: haodian, space: space)
        XCTAssertEqual(presentation.position, camera)
        XCTAssertNil(space.mapCoordinate(haodian), "An approximate viewport does not authorize drawing a pin")

        try await space.prepare(near: haodian)
        _ = presentation.recover(camera, fallback: haodian, space: space)
        XCTAssertEqual(presentation.position, try XCTUnwrap(space.mapPosition(camera)))
        XCTAssertNotEqual(presentation.position, camera)
    }

    func testMixedCityFootprintProjectionKeepsVerifiedRouteAndFullPreview() throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard])
        let tokyo = CLLocationCoordinate2D(latitude: 35.68, longitude: 139.75)
        let drawing = FootprintMapDay.Drawing(
            trails: [
                .init(id: 1, coordinates: [tokyo, .init(latitude: 35.681, longitude: 139.75)], isLatest: false),
                .init(id: 2, coordinates: [haodian, .init(latitude: 31.790, longitude: 113.753576)], isLatest: true)
            ], isolatedPoints: [], stops: [], photos: [], endpoint: nil
        )
        let projected = ProjectedFootprintDrawing(drawing, projection: space.renderProjection())
        XCTAssertEqual(projected.trails.count, 1)
        XCTAssertEqual(projected.trails.first?.coordinates.first?.longitude, tokyo.longitude)
        let preview = try XCTUnwrap(projected.routePreview(for: drawing.trails, in: .world))
        XCTAssertEqual(preview.trails.count, 2)
    }

    func testFootprintRectReframesInNativeDatumAndPreservesCanonicalViewport() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        let point = MKMapPoint(haodian)
        let rect = MKMapRect(x: point.x - 1800, y: point.y - 1000, width: 3600, height: 2000)
        let camera = MapCameraPosition.rect(rect)
        XCTAssertNil(space.mapPosition(camera))
        try await space.prepare(near: haodian)

        let native = try XCTUnwrap(space.mapPosition(camera)?.rect)
        XCTAssertNotEqual(native.midX, rect.midX)
        XCTAssertEqual(native.width, rect.width)
        XCTAssertEqual(native.height, rect.height)
        let canonical = try XCTUnwrap(space.canonicalRect(native))
        XCTAssertEqual(canonical.midX, rect.midX, accuracy: 0.001)
        XCTAssertEqual(canonical.midY, rect.midY, accuracy: 0.001)
    }

    func testCalibrationTargetsDeduplicatePublicRegionsAndOmitUnresolvedPoints() {
        let otherMainland = CLLocationCoordinate2D(latitude: 30.5, longitude: 114.3)
        let tokyo = CLLocationCoordinate2D(latitude: 35.68, longitude: 139.75)
        let unresolved = CLLocationCoordinate2D(latitude: 20, longitude: 120)
        XCTAssertEqual(MapKitCoordinateSpace.area(for: unresolved), .unresolved)
        XCTAssertEqual(MapCalibrationTarget.targets(for: [haodian, otherMainland, tokyo, unresolved]),
                       MapCalibrationTarget.targets(for: [otherMainland]))
    }

    func testCalibratedCitySelectionSupersedesPreviousGestureCamera() async throws {
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })
        let tokyo = CLLocationCoordinate2D(latitude: 35.68, longitude: 139.75)
        let presentation = MapCoordinatePresentation()
        let span = MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        let oldCamera = MapCameraPosition.region(.init(center: tokyo, span: span))
        presentation.request(oldCamera, fallback: tokyo, space: space)
        presentation.noteGesture()
        let destination = MapCameraPosition.region(.init(center: haodian, span: span))
        presentation.request(destination, fallback: haodian, space: space)
        XCTAssertNil(presentation.finish(.init(center: tokyo, span: span), space: space))
        XCTAssertEqual(presentation.position, oldCamera)

        try await space.prepare(near: haodian)
        _ = presentation.recover(destination, fallback: haodian, space: space)
        XCTAssertEqual(presentation.position.region?.center.longitude, space.mapCoordinate(haodian)?.longitude)
    }

    func testFootprintProjectionSplitsATrailAtAnUnverifiedPoint() {
        let space = MapKitCoordinateSpace(renderStyles: [.standard])
        let tokyo = CLLocationCoordinate2D(latitude: 35.68, longitude: 139.75)
        let west = CLLocationCoordinate2D(latitude: 35.68, longitude: 139.74)
        let drawing = FootprintMapDay.Drawing(
            trails: [.init(id: 5, coordinates: [west, tokyo, haodian, tokyo, west], isLatest: true)],
            isolatedPoints: [haodian], stops: [], photos: [], endpoint: haodian)
        let projected = ProjectedFootprintDrawing(drawing, projection: space.renderProjection())
        XCTAssertEqual(projected.trails.map { $0.coordinates.count }, [2, 2])
        XCTAssertEqual(Set(projected.trails.map(\.id)).count, 2)
        XCTAssertTrue(projected.isolatedPoints.isEmpty)
        XCTAssertNil(projected.endpoint)
    }

    func testRecordedRoutesStayAvailableInPreviewWithoutChinaRenderCalibration() async throws {
        let xinyang = CLLocationCoordinate2D(latitude: 32.147, longitude: 114.091)
        let day = FootprintMapDay(entries: [
            .init(kind: .point, at: 0, latitude: xinyang.latitude, longitude: xinyang.longitude),
            .init(kind: .point, at: 60_000, latitude: xinyang.latitude + 0.002, longitude: xinyang.longitude)
        ])
        let frame = try XCTUnwrap(day.latestTrailFrame?.position.rect)
        let drawing = day.drawing(in: frame)
        let space = MapKitCoordinateSpace(renderStyles: [.standard], fetchSample: { self.sample($0) })

        let unavailable = ProjectedFootprintDrawing(drawing, projection: space.renderProjection())
        XCTAssertTrue(unavailable.trails.isEmpty)
        let preview = try XCTUnwrap(unavailable.routePreview(for: drawing.trails, in: frame))
        XCTAssertEqual(preview.trails.count, 1)
        let route = try XCTUnwrap(preview.trails.first)
        XCTAssertEqual(route.coordinates.count, 2)
        XCTAssertEqual(try XCTUnwrap(route.coordinates.first).latitude, xinyang.latitude, accuracy: 0.00001)
        let size = CGSize(width: 240, height: 160)
        let first = preview.position(for: route.coordinates[0], size: size)
        let last = preview.position(for: route.coordinates[1], size: size)
        XCTAssertGreaterThan(first.y, last.y, "North renders above south")
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(first))
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(last))

        try await space.prepare(near: xinyang)
        let calibrated = ProjectedFootprintDrawing(drawing, projection: space.renderProjection())
        XCTAssertEqual(calibrated.trails.count, 1)
        XCTAssertNil(calibrated.routePreview(for: drawing.trails, in: frame))

        let unsupported = MapKitCoordinateSpace(renderStyles: [], fetchSample: { self.sample($0) })
        try await unsupported.prepare(near: xinyang)
        let unsupportedProjection = ProjectedFootprintDrawing(drawing, projection: unsupported.renderProjection())
        XCTAssertTrue(unsupportedProjection.trails.isEmpty)
        XCTAssertNotNil(unsupportedProjection.routePreview(for: drawing.trails, in: frame))
    }

    func testRoutePreviewPansAndZoomsWithoutMovingThePinchAnchor() {
        let original = FootprintPreviewViewport().applying(translation: CGSize(width: 80, height: -30))
        let anchor = CGPoint(x: 55, y: 42)
        let zoomed = original.applying(magnification: 2, anchor: anchor)
        XCTAssertEqual(zoomed.zoom, 2)
        XCTAssertEqual(zoomed.offset.x, 105, accuracy: 0.0001)
        XCTAssertEqual(zoomed.offset.y, -102, accuracy: 0.0001)
        XCTAssertEqual(zoomed.applying(magnification: 1_000).zoom, FootprintPreviewViewport.maximumZoom)
        XCTAssertEqual(zoomed.applying(magnification: 0.0001).zoom, FootprintPreviewViewport.minimumZoom)
    }

    func testRoutePreviewCentersInItsCanvasAndKeepsScaleWhilePanning() {
        let point = CLLocationCoordinate2D(latitude: 32.14, longitude: 114.09)
        let projected = MKMapPoint(point)
        let data = FootprintRoutePreviewData(trails: [], bounds: .init(
            x: projected.x - 2_000, y: projected.y - 2_000, width: 4_000, height: 4_000))
        let plot = CGRect(x: 0, y: 0, width: 320, height: 600)
        let center = data.position(for: point, in: plot, viewport: .init())
        XCTAssertEqual(center.x, plot.midX, accuracy: 0.0001)
        XCTAssertEqual(center.y, plot.midY, accuracy: 0.0001)
        let moved = data.position(for: point, in: plot,
                                  viewport: .init().applying(translation: CGSize(width: 60, height: -40)))
        XCTAssertEqual(moved.x, center.x + 60, accuracy: 0.0001)
        XCTAssertEqual(moved.y, center.y - 40, accuracy: 0.0001)
    }

    func testRoutePreviewDoesNotDrawAcrossTheWorldAtTheDateLine() {
        let trail = FootprintMapDay.Drawing.Trail(id: 0, coordinates: [
            .init(latitude: 0, longitude: 179.999),
            .init(latitude: 0, longitude: -179.999)
        ], isLatest: true)
        let size = CGSize(width: 240, height: 160)
        let overview = FootprintRoutePreviewData(trails: [trail], bounds: .world)
        let seam = FootprintRoutePreviewData(trails: [trail], bounds: .init(
            x: MKMapRect.world.width - 3_000, y: MKMapRect.world.midY - 3_000,
            width: 6_000, height: 6_000))
        var overviewLines = 0
        overview.path(for: trail, size: size).forEach { if case .line = $0 { overviewLines += 1 } }
        var seamLines = 0
        seam.path(for: trail, size: size).forEach { if case .line = $0 { seamLines += 1 } }
        XCTAssertEqual(overviewLines, 0)
        XCTAssertEqual(seamLines, 1)
    }

    func testExpiryAndInvalidationFreezePresentedCamera() async throws {
        var clock = Date()
        let space = MapKitCoordinateSpace(now: { clock }, renderStyles: [.standard], fetchSample: { self.sample($0) })
        try await space.prepare(near: haodian)
        let camera = MapCameraPosition.region(.init(center: haodian, span: .init(latitudeDelta: 0.02, longitudeDelta: 0.02)))
        let presentation = MapCoordinatePresentation()
        presentation.request(camera, fallback: haodian, space: space)
        let rendered = try XCTUnwrap(presentation.position.region?.center)
        XCTAssertNotEqual(rendered.longitude, haodian.longitude)
        clock = clock.addingTimeInterval(301)
        XCTAssertNil(space.mapCoordinate(haodian))
        _ = presentation.recover(camera, fallback: haodian, space: space)
        XCTAssertEqual(presentation.position.region?.center.longitude, rendered.longitude)
        space.invalidate()
        _ = presentation.recover(camera, fallback: haodian, space: space)
        XCTAssertEqual(presentation.position.region?.center.longitude, rendered.longitude)
        let other = CLLocationCoordinate2D(latitude: 22.282, longitude: 114.16128)
        presentation.request(.region(.init(center: other, span: .init(latitudeDelta: 0.1, longitudeDelta: 0.1))), fallback: other, space: space)
        XCTAssertNil(presentation.pendingUserRegion, "A newer programmatic selection invalidates old pending pans")
        XCTAssertEqual(presentation.target?.latitude, other.latitude)
        XCTAssertEqual(presentation.position.region?.center.longitude, rendered.longitude, "Unknown target cannot jump the raw camera")
    }
}
