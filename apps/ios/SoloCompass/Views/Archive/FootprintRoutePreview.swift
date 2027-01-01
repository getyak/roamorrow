import MapKit
import SwiftUI

struct FootprintPreviewViewport: Equatable {
    static let minimumZoom: CGFloat = 0.2
    static let maximumZoom: CGFloat = 32
    var zoom: CGFloat = 1
    var offset: CGPoint = .zero

    func applying(translation: CGSize = .zero, magnification: CGFloat = 1, anchor: CGPoint = .zero) -> Self {
        let nextZoom = min(Self.maximumZoom, max(Self.minimumZoom, zoom * magnification))
        let ratio = nextZoom / zoom
        return Self(zoom: nextZoom, offset: CGPoint(
            x: anchor.x + (offset.x - anchor.x) * ratio + translation.width,
            y: anchor.y + (offset.y - anchor.y) * ratio + translation.height
        ))
    }
}

struct FootprintRoutePreviewData: Identifiable, Sendable {
    let id = UUID()
    let trails: [FootprintMapDay.Drawing.Trail]
    let bounds: MKMapRect

    private func scale(in plot: CGRect, viewport: FootprintPreviewViewport) -> Double {
        min(max(1, plot.width - 32) / bounds.width, max(1, plot.height - 32) / bounds.height) * viewport.zoom
    }

    func position(for coordinate: CLLocationCoordinate2D, size: CGSize) -> CGPoint {
        position(for: coordinate, in: CGRect(origin: .zero, size: size), viewport: .init())
    }

    func position(for coordinate: CLLocationCoordinate2D, in plot: CGRect, viewport: FootprintPreviewViewport) -> CGPoint {
        position(for: coordinate, center: CGPoint(x: plot.midX + viewport.offset.x, y: plot.midY + viewport.offset.y),
                 scale: scale(in: plot, viewport: viewport))
    }

    private func position(for coordinate: CLLocationCoordinate2D, center: CGPoint, scale: Double) -> CGPoint {
        let point = MKMapPoint(coordinate)
        let world = MKMapRect.world.width
        let x = point.x + ((bounds.midX - point.x) / world).rounded() * world
        return CGPoint(x: center.x + (x - bounds.midX) * scale, y: center.y + (point.y - bounds.midY) * scale)
    }

    func path(for trail: FootprintMapDay.Drawing.Trail, size: CGSize) -> Path {
        path(for: trail, in: CGRect(origin: .zero, size: size), viewport: .init())
    }

    func path(for trail: FootprintMapDay.Drawing.Trail, in plot: CGRect, viewport: FootprintPreviewViewport) -> Path {
        let scale = scale(in: plot, viewport: viewport)
        let halfWorld = MKMapRect.world.width * scale / 2
        let center = CGPoint(x: plot.midX + viewport.offset.x, y: plot.midY + viewport.offset.y)
        var path = Path()
        var previous: CGPoint?
        for coordinate in trail.coordinates {
            let point = position(for: coordinate, center: center, scale: scale)
            // A wrap at the edge of a global frame must not cross the canvas.
            if let previous, abs(point.x - previous.x) <= halfWorld {
                path.addLine(to: point)
            } else {
                path.move(to: point)
            }
            previous = point
        }
        return path
    }
}

/// Draws the saved samples in the sheet's independent viewport.
private struct FootprintRoutePreview: View {
    let data: FootprintRoutePreviewData
    let resetToken: Int
    let accessibilityID: String

    private typealias PreviewGesture = SimultaneousGesture<DragGesture, MagnifyGesture>
    @State private var viewport = FootprintPreviewViewport()
    @GestureState private var gestureValue: PreviewGesture.Value?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let plot = CGRect(origin: .zero, size: size)
            let activeViewport = gestureValue.map { adjusted($0, in: plot, size: size) } ?? viewport
            Canvas { context, _ in
                var context = context
                context.clip(to: Path(plot))
                for trail in data.trails {
                    context.stroke(data.path(for: trail, in: plot, viewport: activeViewport),
                                   with: .color(FootprintStyle.accent.opacity(trail.isLatest ? 1 : 0.58)),
                                   style: StrokeStyle(lineWidth: trail.isLatest ? 3.5 : 2, lineCap: .round, lineJoin: .round))
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(FootprintText.text("routePreview"))
            .accessibilityIdentifier(accessibilityID)
            .gesture(panAndZoom(in: plot, size: size))
            .accessibilityHint(FootprintText.text("routePreviewGestures"))
            .accessibilityValue(Double(viewport.zoom).formatted(.percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction(adjustZoom)
        }
        .clipped()
        .onChange(of: resetToken) { _, _ in viewport = FootprintPreviewViewport() }
    }

    private func adjustZoom(_ direction: AccessibilityAdjustmentDirection) {
        switch direction {
        case .increment: viewport = viewport.applying(magnification: 1.5)
        case .decrement: viewport = viewport.applying(magnification: 1 / 1.5)
        @unknown default: return
        }
    }

    private func panAndZoom(in plot: CGRect, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4).simultaneously(with: MagnifyGesture())
            .updating($gestureValue) { value, state, _ in state = value }
            .onEnded { value in viewport = adjusted(value, in: plot, size: size) }
    }

    private func adjusted(_ value: PreviewGesture.Value, in plot: CGRect, size: CGSize) -> FootprintPreviewViewport {
        let anchor = value.second?.startAnchor ?? .center
        return viewport.applying(translation: value.first?.translation ?? .zero,
                                 magnification: value.second?.magnification ?? 1,
                                 anchor: CGPoint(x: anchor.x * size.width - plot.midX, y: anchor.y * size.height - plot.midY))
    }
}

struct FootprintRoutePreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var resetToken = 0
    @State private var detent: PresentationDetent = .medium
    let data: FootprintRoutePreviewData
    var accessibilityID = "footprints.routePreview"

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(FootprintText.text("routePreviewDetail"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                FootprintRoutePreview(data: data, resetToken: resetToken, accessibilityID: accessibilityID)
                    .clipShape(.rect(cornerRadius: 16))
            }
            .padding(16)
            .navigationTitle(FootprintText.text("routePreview"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.close") { dismiss() }
                        .accessibilityIdentifier("footprints.preview.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(FootprintText.text("filterFit"), systemImage: "arrow.up.left.and.arrow.down.right") {
                        resetToken &+= 1
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("footprints.preview.fit")
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }
}

struct FootprintRoutePreviewButton: View {
    var accessibilityID = "footprints.preview.open"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { label }
                VStack(alignment: .leading, spacing: 2) { label }
            }
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(FootprintText.text("showRoutePreview"))
        .accessibilityHint(FootprintText.text("routesUnaligned"))
        .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder private var label: some View {
        Text(FootprintText.text("routesUnaligned"))
            .foregroundStyle(.secondary)
        Text(FootprintText.text("showRoutePreview"))
            .fontWeight(.semibold)
            .foregroundStyle(FootprintStyle.accent)
    }
}

enum FootprintRoutePreviewFixture {
    static var isEnabled: Bool {
        skipsCalibration || usesLiveCalibration
    }

    static var skipsCalibration: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-uiTestFootprintPreview")
            || ProcessInfo.processInfo.arguments.contains("-uiTestFootprintFilm")
        #else
        false
        #endif
    }

    static var filmEnabled: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-uiTestFootprintFilm")
        #else
        false
        #endif
    }

    private static var usesLiveCalibration: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-uiTestFootprintLiveAlignment")
        #else
        false
        #endif
    }

    #if DEBUG
    /// Synthetic QA day for the day-film flow: walk, confirmed café stop,
    /// run and confirmed stroll, all local to the fixture day.
    static func filmEntries(today: Date) -> [FootprintEntry] {
        let calendar = Calendar.current
        let base = calendar.startOfDay(for: today)
        func timestamp(_ hour: Int, _ minute: Int) -> Int64 {
            let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
            return FootprintEntry.timestamp(date)
        }
        let originLat = 31.2304, originLon = 121.4737
        func coordinate(_ x: Double, _ y: Double) -> (Double, Double) {
            let earth = 6_371_008.8
            let lat = originLat + y / earth * 180 / .pi
            let lon = originLon + x / (earth * cos(originLat * .pi / 180)) * 180 / .pi
            return (lat, lon)
        }
        var entries: [FootprintEntry] = []
        let walkSegment = UUID()
        for i in 0..<25 {
            let t = Double(i) / 24
            let (lat, lon) = coordinate(t * 720, 90 * sin(t * .pi * 1.3))
            entries.append(FootprintEntry(kind: .point, at: timestamp(8, 0) + Int64(i) * 30_000,
                                          latitude: lat, longitude: lon, accuracy: 6,
                                          segment: walkSegment, journeyActivity: .walking))
        }
        let cafeX = 650.0, cafeY = 60.0
        let (cafeLat, cafeLon) = coordinate(cafeX, cafeY)
        entries.append(FootprintEntry(kind: .visit, at: timestamp(8, 20),
                                      end: timestamp(9, 2), latitude: cafeLat, longitude: cafeLon,
                                      accuracy: 12, stopIcon: .coffee))
        let runSegment = UUID()
        let runStartX = 720.0, runStartY = 35.0
        for i in 0..<25 {
            let t = Double(i) / 24
            let x = runStartX + 300 * t
            let y = runStartY + 300 * t + 240 * sin(t * .pi)
            let (lat, lon) = coordinate(x, y)
            entries.append(FootprintEntry(kind: .point, at: timestamp(9, 10) + Int64(i) * 30_000,
                                          latitude: lat, longitude: lon, accuracy: 5,
                                          segment: runSegment, journeyActivity: .running))
        }
        let strollSegment = UUID()
        let strollStartX = 1020.0, strollStartY = 635.0
        for i in 0..<29 {
            let t = Double(i) / 28
            let x = strollStartX - 340 * t
            let y = strollStartY - 90 * t + 70 * sin(t * .pi * 2)
            let (lat, lon) = coordinate(x, y)
            entries.append(FootprintEntry(kind: .point, at: timestamp(9, 30) + Int64(i) * 30_000,
                                          latitude: lat, longitude: lon, accuracy: 6,
                                          segment: strollSegment, journeyActivity: .stroll))
        }
        return entries
    }

    static func entries(today: Date) -> [FootprintEntry] {
        let cities: [(latitude: Double, longitude: Double)] = [(31.231, 121.475), (32.145, 114.083), (35.680, 139.750)]
        let routeCities = usesLiveCalibration ? cities.prefix(2) : cities[...]
        var entries: [FootprintEntry] = []
        for (index, center) in routeCities.enumerated() {
            guard let date = Calendar.current.date(byAdding: .day, value: index - 2, to: today) else { continue }
            let segment = UUID()
            let start = FootprintEntry.timestamp(date)
            for sample in 0..<8 {
                let timestamp = start + Int64(sample + 1) * 60_000
                let latitude = center.latitude + Double(sample) * 0.001
                let longitude = center.longitude + Double(sample % 4) * 0.0015
                entries.append(FootprintEntry(kind: .point, at: timestamp, latitude: latitude,
                                              longitude: longitude, segment: segment))
            }
        }
        return entries
    }
    #endif
}
