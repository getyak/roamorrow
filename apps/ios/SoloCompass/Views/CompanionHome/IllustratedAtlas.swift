import MapKit
import SwiftUI

struct AtlasRequest: Equatable, Sendable {
    typealias Viewport = FootprintPostcardViewport
    let view: Viewport
    let size: CGSize
    let online: Bool
    let retry: Int

    static var sample: Viewport {
        let tile = AtlasTiles.kyoto.rect
        return Viewport(
            center: MKMapPoint(
                x: tile.minX + tile.width * 0.125,
                y: tile.minY + tile.height * 0.207), span: tile.width * 0.143)
    }

    var rect: MKMapRect {
        let height = view.span * size.height / max(1, size.width)
        return MKMapRect(x: view.x - view.span / 2, y: view.y - height / 2, width: view.span, height: height)
    }
}

/// Rasterize only on a settled camera. Gesture frames transform this surface;
/// GPS fixes, photo loads and shimmer animation never repaint the city.
struct AtlasPainting: Sendable {
    let request: AtlasRequest
    let image: CGImage
    let lights: [CGPoint]

    static func paint(_ request: AtlasRequest, layers: [FootprintPostcardMapFeature]) throws -> Self {
        let size = request.size
        let scale = min(2, 2400 / max(size.width, size.height))
        guard
            let c = CGContext(
                data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw URLError(.cannotDecodeContentData) }
        let frame = CGRect(origin: .zero, size: size)
        c.scaleBy(x: scale, y: scale)
        c.translateBy(x: 0, y: size.height)
        c.scaleBy(x: 1, y: -1)
        func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(
                red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: alpha)
        }
        func disk(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ rgb: Int, _ opacity: CGFloat = 1) {
            c.setFillColor(color(rgb, opacity))
            c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        // Detail is baked into the bitmap. Bound the cost even for dense city tiles.
        var treesLeft = 580
        let leaves = [
            [0x34594c, 0x5c924f, 0x91b745, 0xd1da61],
            [0x435337, 0x7c9c43, 0xb9c849, 0xf6df65],
            [0x305a49, 0x44886a, 0x7fb557, 0xc4d974],
            [0x8f472d, 0xcc5332, 0xee8439, 0xffca57],
        ]
        func tree(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ n: Int) {
            guard treesLeft > 0, frame.insetBy(dx: -8, dy: -8).contains(CGPoint(x: x, y: y)) else { return }
            treesLeft -= 1
            let palette = leaves[n % 11 == 0 ? 3 : n % 3]
            disk(x + 2, y + 3, r, 0x34412f, 0.32)
            disk(x, y, r, palette[0])
            for k in 0..<9 {
                let angle = Double(k) * 2.4 + Double(n % 7)
                let dx = cos(angle) * r * 0.68
                let dy = sin(angle) * r * 0.76
                let tone = dx + dy > 0 ? 1 : 2
                disk(x + dx, y + dy - 1, r * 0.49, palette[tone])
                disk(x + dx - 1, y + dy - 2, r * 0.25, palette[tone + 1])
            }
            disk(x - 1, y - 2, r * 0.55, palette[2])
            disk(x - 2, y - 3, r * 0.29, palette[3])
        }
        c.setFillColor(color(0xe8d8b6))
        c.fill(frame)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        let view = request.view
        let detail = view.span < 12000
        var lights: [CGPoint] = []
        for layer in layers {
            try Task.checkCancellation()
            let corner = view.position(layer.tile.origin, in: size)
            let w = layer.tile.width * size.width / view.span
            let tile = CGRect(x: corner.x, y: corner.y, width: w, height: w)
            guard frame.intersects(tile) else { continue }
            c.saveGState()
            defer { c.restoreGState() }
            c.clip(to: tile)
            let path = CGMutablePath()
            var outlines: [CGRect] = []
            var banks: [[CGPoint]] = []
            for ring in layer.paths {
                var bounds = CGRect.null
                var points: [CGPoint] = []
                for vertex in ring {
                    let p = view.position(vertex, in: size)
                    bounds = bounds.union(CGRect(origin: p, size: .zero))
                    points.append(p)
                }
                guard frame.insetBy(dx: -10, dy: -10).intersects(bounds) else { continue }
                path.addLines(between: points)
                if layer.layer != .roads { path.closeSubpath() }
                if layer.layer == .water { banks.append(points) }
                if layer.layer == .building { outlines.append(bounds) }
            }
            guard !path.isEmpty else { continue }
            func stroke(_ rgb: Int, _ width: Double, _ opacity: Double = 1) {
                c.addPath(path)
                c.setStrokeColor(color(rgb, opacity))
                c.setLineWidth(width)
                c.strokePath()
            }
            func fill(_ rgb: Int) {
                c.addPath(path)
                c.setFillColor(color(rgb))
                c.fillPath(using: .evenOdd)
            }
            switch layer.layer {
            case .water, .park:
                let water = layer.layer == .water
                if water {
                    stroke(0xb2c678, detail ? 13 : 3)
                    stroke(0xe2d0a2, detail ? 5 : 1)
                }
                fill(water ? 0x43b4bc : 0xb2c873)
                let box = path.boundingBox.intersection(frame)
                guard !box.isEmpty else { continue }
                c.saveGState()
                c.addPath(path)
                c.clip(using: .evenOdd)
                stroke(water ? 0x177886 : 0x739947, 13, 0.55)
                stroke(water ? 0x267e89 : 0x658544, 4, 0.65)
                let count = min(2600, Int(box.width * box.height / (water ? 75 : 130)))
                for i in 0..<count {
                    let x = box.minX + box.width * (Double(i) * 0.75487766).truncatingRemainder(dividingBy: 1)
                    let y = box.minY + box.height * (Double(i) * 0.56984029).truncatingRemainder(dividingBy: 1)
                    if water {
                        disk(x, y, CGFloat(4 + i % 9), i % 3 == 0 ? 0x127887 : 0xd8ffe7, 0.12)
                        c.setFillColor(color(0xfffcd7, i % 4 == 0 ? 0.72 : 0.35))
                        c.fillEllipse(in: CGRect(x: x, y: y, width: CGFloat(i % 7 + 2), height: 1))
                        if i % 5 == 0, lights.count < 140, path.contains(CGPoint(x: x, y: y), using: .evenOdd) {
                            lights.append(CGPoint(x: x, y: y))
                        }
                    } else if detail {
                        tree(x, y, CGFloat(3 + i % 6), i)
                    }
                }
                c.restoreGState()
                if detail {
                    for bank in banks where treesLeft > 0 {
                        for (a, b) in zip(bank, bank.dropFirst()) {
                            let dx = b.x - a.x
                            let dy = b.y - a.y
                            let length = hypot(dx, dy)
                            guard length > 6,
                                CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(dx) + 1, height: abs(dy) + 1)
                                    .intersects(frame)
                            else { continue }
                            let steps = min(200, max(1, Int(length / 12)))
                            for i in 0..<steps {
                                let f = (Double(i) + 0.5) / Double(steps)
                                let n = i + Int(length.rounded()) % 17
                                let offset = CGFloat(6 + n % 6) / length
                                // MVT exterior rings wind clockwise in screen coordinates.
                                tree(a.x + dx * f + dy * offset, a.y + dy * f - dx * offset, CGFloat(4 + n % 5), n)
                            }
                        }
                    }
                }
            case .roads:
                stroke(0xc6ab84, detail ? 6 : 2.2, 0.78)
                stroke(0xfff9de, detail ? 4.6 : 1.5)
            case .building:
                c.saveGState()
                c.translateBy(x: 1.7, y: 3)
                fill(0x99734d)
                c.restoreGState()
                fill(0x9aabae)
                if detail {
                    c.saveGState()
                    c.addPath(path)
                    c.clip(using: .evenOdd)
                    for (i, r) in outlines.enumerated() where min(r.width, r.height) > 3 {
                        let roof = [0x445f78, 0x697c83, 0x324e68, 0xbb673c, 0x597087][i % 5]
                        c.setFillColor(color(roof))
                        c.fill(r)
                        c.setFillColor(color(0xfff2cf, 0.34))
                        c.fill(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height / 2))
                        c.setFillColor(color(0xfff5d9, 0.23))
                        let visible = r.intersection(frame)
                        if !visible.isEmpty {
                            for x in stride(from: visible.minX, through: visible.maxX, by: 2.6) {
                                c.fill(CGRect(x: x, y: visible.minY, width: 0.55, height: visible.height))
                            }
                        }
                        c.setFillColor(color(0x344e60, 0.58))
                        c.fill(CGRect(x: r.minX, y: r.midY, width: r.width, height: 0.8))
                    }
                    c.restoreGState()
                    stroke(0x364452, 0.75, 0.8)
                    for (i, r) in outlines.enumerated() where i % 3 == 1 && min(r.width, r.height) > 5 {
                        tree(r.maxX + 2, r.maxY, CGFloat(3 + i % 5), i)
                    }
                }
            }
        }
        guard let image = c.makeImage() else { throw URLError(.cannotDecodeContentData) }
        return Self(request: request, image: image, lights: lights)
    }
}

extension FootprintMapDay {
    /// A single location is evidence for centering, never for drawing a line.
    var atlasAnchor: FootprintEntry? {
        let candidates = [recordedSegments.last?.last, stops.last { $0.coordinate != nil }, photos.last]
        return candidates.compactMap { $0 }.max { $0.at < $1.at }
    }
}

struct AtlasMap: View {
    let page: AtlasDay?
    let date: Date
    let scope: String
    let top: CGFloat
    let bottom: CGFloat
    let online: Bool
    let recenter: Int
    let active: Bool
    let selection: AtlasSelection
    let open: (AtlasSelection?) -> Void
    let permissions: () -> Void
    private struct DetailKey: Equatable {
        let page: UUID
        let view: AtlasRequest
    }
    @State private var detail: (key: DetailKey, drawing: FootprintMapDay.Drawing)?
    @State private var tiles: AtlasTiles?
    @State private var recent: [AtlasPainting] = []
    @State private var loading = false
    @State private var painting: AtlasPainting?
    @State private var focus: FootprintPostcardViewport?
    @State private var camera = TripPaperCamera()
    @State private var manualDate: Date?
    @State private var manualViewport: FootprintPostcardViewport?
    @State private var scale: AtlasMapScale = .footprint
    @State private var streetAnchor: CLLocationCoordinate2D?
    @State private var qaScaleApplied = false
    @State private var locationService = LocationService.shared
    @State private var retry = 0
    @State private var unavailable = false
    @GestureState private var motion = TripMapMotion()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var example: Bool { page != nil && page?.bounds == nil }

    private var userLocation: CLLocationCoordinate2D? {
        locationService.currentLocation?.coordinate
    }

    private func defaultStreetCoordinate(for page: AtlasDay) -> CLLocationCoordinate2D? {
        if let visit = selection.visit,
           let coordinate = page.map.entries.first(where: { $0.id == visit })?.coordinate {
            return coordinate
        }
        if let photo = selection.photo,
           let coordinate = page.map.entries.first(where: { $0.id == photo })?.coordinate {
            return coordinate
        }
        if let passage = selection.passage, page.map.routes.indices.contains(passage.trail) {
            let route = page.map.routes[passage.trail]
            if route.indices.contains(passage.index) { return route[passage.index] }
        }
        if let anchor = page.map.atlasAnchor?.coordinate { return anchor }
        return page.bounds.map { MKMapPoint(x: $0.midX, y: $0.midY).coordinate }
    }

    private func fittedView(size: CGSize) -> FootprintPostcardViewport {
        guard let page else { return painting?.request.view ?? AtlasRequest.sample }
        let street = scale == .street ? (streetAnchor ?? defaultStreetCoordinate(for: page)) : nil
        let next = page.viewport(size: size, top: top, bottom: bottom, scale: scale,
                                 streetCoordinate: street)
        // Keep the settled framing under small GPS changes. Reproject the
        // track against exactly the same viewport used to render the tiles.
        guard !example, let current = recent.first?.request, current.size == size,
              current.view.span >= next.span, current.view.span <= next.span * 1.06,
              abs(FootprintPostcardViewport.wrapped(next.x - current.view.x)) < next.span * 0.02,
              abs(next.y - current.view.y) < next.span * 0.02 else { return next }
        return current.view
    }

    private func visiblePainting(_ request: AtlasRequest) -> AtlasPainting? {
        if let hit = recent.first(where: { $0.request == request }) { return hit }
        guard let painting, painting.request.online == online else { return nil }
        return painting
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if size.width > 0 && size.height > 0 {
                let base = fittedView(size: size)
                let origin = manualDate == date ? focus ?? base : base
                let transform = manualDate == date ? camera : TripPaperCamera()
                let settled = transform.viewport(origin, size: size)
                let view = transform.applying(motion, size: size).viewport(origin, size: size)
                let request = AtlasRequest(view: settled, size: size, online: online, retry: retry)
                ZStack {
                    Color(red: 0.96, green: 0.92, blue: 0.83)
                    if let painting = visiblePainting(request), online || example || page == nil {
                        let old = painting.request.view
                        let width = size.width * old.span / view.span
                        let point = view.position(.init(x: old.x, y: old.y), in: size)
                        ZStack {
                            Image(decorative: painting.image, scale: 1).resizable()
                            if active && !reduceMotion && !lowPower && !painting.lights.isEmpty && settled == view {
                                RiverLight(points: painting.lights)
                            }
                        }
                        .frame(width: width, height: width * painting.request.size.height / painting.request.size.width)
                        .position(point)
                        .allowsHitTesting(false)
                    }
                    if let page {
                        let key = manualDate == date && transform.zoom > 1.2
                            ? DetailKey(page: page.revisionID, view: request) : nil
                        let drawing = detail?.key == key ? detail?.drawing ?? page.overview : page.overview
                        AtlasInk(drawing: drawing, story: page.story, view: view, size: size, top: top,
                                 bottom: bottom, selection: selection, open: open, page: page,
                                 userLocation: userLocation)
                            .task(id: key) {
                                guard let key else { detail = nil; return }
                                let job = Task.detached(priority: .userInitiated) {
                                    page.map.drawing(in: key.view.rect, sections: page.story.sections)
                                }
                                let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                                if !Task.isCancelled { detail = (key, result) }
                            }
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6).simultaneously(with: MagnifyGesture())
                        .updating($motion) { value, state, _ in state = TripMapMotion(value.first, value.second) }
                        .onEnded { value in
                            guard page != nil else { return }
                            let next = transform.applying(TripMapMotion(value.first, value.second), size: size)
                            let nextView = next.viewport(origin, size: size)
                            if !online && example {
                                let region = AtlasRequest(view: nextView, size: size, online: false, retry: 0)
                                guard AtlasTiles.kyoto.rect.contains(region.rect) else { return }
                            }
                            focus = origin
                            manualDate = date
                            camera = next
                            manualViewport = nextView
                        }
                )
                .overlay(alignment: .top) {
                    if page != nil && (unavailable || example || !online || loading) {
                        badge(partial: painting?.request == request).padding(.top, top)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    mapRail(page: page, view: view, size: size)
                        .padding(.top, top + 40)
                        .padding(.trailing, 12)
                }
                .task(id: active && page != nil ? request : nil) {
                    guard active, page != nil else { return }
                    await render(request)
                }
            }
        }
        .onAppear { applyQAScaleIfNeeded() }
        .onChange(of: date) { _, newDate in
            if manualDate != nil, let manualViewport {
                focus = manualViewport
                camera = TripPaperCamera()
                manualDate = newDate
            } else {
                clearManualCamera()
            }
        }
        .onChange(of: example) { _, _ in resetAll() }
        .onChange(of: recenter) { _, _ in resetToDefaultView() }
        .onChange(of: online) { _, _ in
            tiles = nil
            recent.removeAll()
            painting = nil
            resetAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            recent.removeAll()
            tiles = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private func clearManualCamera() {
        manualDate = nil
        camera = TripPaperCamera()
        focus = nil
        manualViewport = nil
    }

    private func resetAll() {
        scale = .footprint
        streetAnchor = nil
        clearManualCamera()
    }

    private func resetToDefaultView() {
        scale = .footprint
        streetAnchor = nil
        clearManualCamera()
    }

    private func selectScale(_ next: AtlasMapScale) {
        guard let page else { return }
        scale = next
        streetAnchor = next == .street ? defaultStreetCoordinate(for: page) : nil
        clearManualCamera()
    }

    private func locate() {
        guard let coordinate = userLocation, page != nil else { return }
        streetAnchor = coordinate
        scale = .street
        clearManualCamera()
    }

    private func applyQAScaleIfNeeded() {
        #if DEBUG
        guard !qaScaleApplied else { return }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-uiTestAtlasScale"), index + 1 < arguments.count,
              let value = AtlasMapScale(rawValue: arguments[index + 1]) else {
            qaScaleApplied = true
            return
        }
        guard let page else { return }
        qaScaleApplied = true
        selectScale(value)
        #endif
    }

    @ViewBuilder private func mapRail(page: AtlasDay?, view: FootprintPostcardViewport, size: CGSize) -> some View {
        if let page, page.bounds != nil, !example {
            VStack(alignment: .trailing, spacing: 8) {
                Button { resetToDefaultView() } label: {
                    AtlasMiniMap(page: page, view: view, mapSize: size, location: userLocation)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(FootprintText.text("atlas.minimap")))
                .accessibilityHint(Text(FootprintText.text("atlas.minimap.hint")))
                .accessibilityIdentifier("atlas.minimap")

                AtlasScaleControl(selected: manualDate == date ? nil : scale, onSelect: selectScale)

                if userLocation != nil {
                    Button { locate() } label: {
                        Image(systemName: "location.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(CompanionHomeStyle.ink)
                            .frame(width: 44, height: 44)
                            .background(reduceTransparency ? CompanionHomeStyle.paper : CompanionHomeStyle.paper.opacity(0.94), in: Circle())
                            .overlay(Circle().strokeBorder(CompanionHomeStyle.line, lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.1), radius: 8, y: 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(FootprintText.text("atlas.locate")))
                    .accessibilityIdentifier("atlas.locate")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("atlas.mapRail")
        }
    }

    private func paint(_ request: AtlasRequest, _ layers: [FootprintPostcardMapFeature]) async throws -> AtlasPainting {
        try Task.checkCancellation()
        let job = Task.detached(priority: .userInitiated) {
            try AtlasPainting.paint(request, layers: layers)
        }
        let output = try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
        try Task.checkCancellation()
        return output
    }

    private func render(_ request: AtlasRequest) async {
        loading = false
        unavailable = false
        guard online || example else { painting = nil; return }
        if let index = recent.firstIndex(where: { $0.request == request }) {
            let hit = recent.remove(at: index)
            recent.insert(hit, at: 0)
            painting = hit
            return
        }
        let loader = tiles ?? AtlasTiles(scope: scope)
        tiles = loader
        do {
            if manualDate == date { try await Task.sleep(for: .milliseconds(120)) }
            try Task.checkCancellation()
            loading = true
            let layers = try await loader.load(request) { partial in
                if let image = try? await paint(request, partial) {
                    await MainActor.run { if !Task.isCancelled { painting = image } }
                }
            }
            let image = try await paint(request, layers)
            painting = image
            recent = [image] + recent.prefix(2)
            loading = false
        } catch {
            if !Task.isCancelled {
                unavailable = true
                loading = false
            }
        }
    }

    @ViewBuilder private func badge(partial: Bool) -> some View {
        Group {
            if unavailable {
                Button(FootprintText.text(partial ? "atlas.partial" : "atlas.retry")) { retry += 1 }
            } else if example {
                Text(FootprintText.text("atlas.example"))
                    .accessibilityIdentifier(painting == nil ? "atlas.loading" : "atlas.example")
            } else if !online {
                Button(FootprintText.text("atlas.offline"), action: permissions)
            } else if loading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(FootprintText.text("atlas.drawing"))
                }.accessibilityIdentifier("atlas.drawing")
            }
        }
        .font(.caption.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
    }
}

private struct RiverLight: View {
    let points: [CGPoint]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 10)) { tick in
            Canvas { c, _ in
                let time = tick.date.timeIntervalSinceReferenceDate
                for (i, p) in points.enumerated() {
                    let a = pow((sin(Double(i) * 2.4 + time * 2.3) + 1) / 2, 4)
                    if a > 0.1 {
                        let box = CGRect(x: p.x - 3 * a, y: p.y, width: 7 * a, height: 1.3)
                        c.fill(Path(ellipseIn: box), with: .color(.white.opacity(a)))
                    }
                }
            }
        }.allowsHitTesting(false)
    }
}

/// Hit-test the visible dots and endpoints, never an interpolated route.
struct AtlasGapMark {
    let gap: FootprintDayStory.Gap
    let start: CGPoint
    let finish: CGPoint
    let dots: [CGPoint]

    init?(gap: FootprintDayStory.Gap, start: CGPoint, finish: CGPoint, size: CGSize) {
        let dx = finish.x - start.x
        let dy = finish.y - start.y
        let length = hypot(dx, dy)
        let frame = CGRect(origin: .zero, size: size).insetBy(dx: -6, dy: -6)
        guard length.isFinite, length >= 12 else { return nil }
        self.gap = gap
        self.start = start
        self.finish = finish
        func point(_ distance: CGFloat) -> CGPoint {
            CGPoint(x: start.x + dx * distance / length, y: start.y + dy * distance / length)
        }
        if gap.style == .dots {
            // Equal margins at both fixes, even when zoomed out. Clip the
            // iteration itself when zoomed into a small slice of a street.
            let steps = max(2, (length / 7.5).rounded())
            let spacing = length / steps
            let center = ((frame.midX - start.x) * dx + (frame.midY - start.y) * dy) / length
            let radius = hypot(frame.width, frame.height) / 2
            let lower = max(1, ceil((center - radius) / spacing))
            let upper = min(steps - 1, floor((center + radius) / spacing))
            dots = stride(from: lower, through: upper, by: 1).map { point($0 * spacing) }.filter(frame.contains)
        } else {
            let reach = min(40, length * 0.28)
            dots = stride(from: CGFloat(8), through: reach, by: 8)
                .flatMap { [point($0), point(length - $0)] }.filter(frame.contains)
        }
        if dots.isEmpty && !frame.contains(start) && !frame.contains(finish) { return nil }
    }

    func distance(to tap: CGPoint) -> CGFloat {
        ([start, finish] + dots).reduce(CGFloat.infinity) { min($0, hypot(tap.x - $1.x, tap.y - $1.y)) }
    }

    /// A dotted end can run right beside an earlier walk. Give the visible
    /// mark priority only if the user tapped it or no real stroke is closer.
    static func hit(_ tap: CGPoint, in marks: [Self], routeWithin: (CGFloat) -> Bool) -> FootprintDayStory.Gap? {
        let nearest = marks.map { ($0, $0.distance(to: tap)) }.min { $0.1 < $1.1 }
        guard let (mark, distance) = nearest, distance <= 18,
              distance <= 2 || !routeWithin(distance) else { return nil }
        return mark.gap
    }

    func draw(in context: inout GraphicsContext) {
        let tint = gap.moment.tint
        var ink = Path()
        for (i, p) in dots.enumerated() {
            let r = gap.style == .dots ? 1.65 : 1.9 - 0.23 * CGFloat(i / 2)
            ink.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        }
        context.stroke(ink, with: .color(.white.opacity(0.8)), lineWidth: 2)
        context.fill(ink, with: .color(tint.opacity(0.86)))
        for p in [start, finish] {
            let ring = Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7))
            context.fill(ring, with: .color(.white))
            context.stroke(ring, with: .color(tint), lineWidth: 1.6)
        }
    }
}

private struct AtlasGapDetail: View {
    let moment: FootprintDayStory.Moment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(moment.title).font(.title3.bold())
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }.accessibilityLabel(Text("common.close"))
                }
                if let end = moment.end {
                    HStack {
                        Text(moment.start, style: .time)
                        Image(systemName: "ellipsis").foregroundStyle(moment.tint)
                        Text(end, style: .time)
                    }.font(.headline.monospacedDigit())
                }
                Text(moment.subtitle).font(.subheadline.weight(.medium))
                Text(moment.evidence).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(250), .large])
        .presentationDragIndicator(.visible)
    }
}

private struct AtlasInk: View {
    let drawing: FootprintMapDay.Drawing
    let story: FootprintDayStory
    let view: FootprintPostcardViewport
    let size: CGSize
    let top: CGFloat
    let bottom: CGFloat
    let selection: AtlasSelection
    let open: (AtlasSelection?) -> Void

    let page: AtlasDay
    let userLocation: CLLocationCoordinate2D?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func project(_ point: CLLocationCoordinate2D) -> CGPoint {
        view.position(MKMapPoint(point), in: size)
    }
    private var photoLimit: Int {
        if view.approximateSpanMeters > 4_000 { return 0 }
        return page.memory.period == .month ? 2 : 5
    }
    private var markerLimit: Int {
        view.approximateSpanMeters > 6_000 ? 4 : 7
    }
    private var photos: [FootprintEntry] {
        var boxes: [CGRect] = []
        let source = selection.day != nil || selection.area != nil ? page.map.photos : drawing.photos
        return source.reversed().filter { entry in
            guard boxes.count < photoLimit, let coordinate = entry.coordinate,
                  page.memory.includes(entry, in: selection) else { return false }
            let p = project(coordinate)
            let box = CGRect(x: p.x - 72, y: p.y - 104, width: 68, height: 68)
            guard CGRect(x: 0, y: top, width: size.width, height: max(0, size.height - top - bottom)).contains(box), !boxes.contains(where: { $0.intersects(box) }) else {
                return false
            }
            boxes.append(box)
            return true
        }
    }
    private var visibleMarkers: [FootprintDayStory.Moment] {
        var frames: [CGRect] = []
        let bounds = CGRect(x: 4, y: top, width: size.width - 8, height: max(0, size.height - top - bottom))
        var markers: [FootprintDayStory.Moment] = []
        var ordered = Array(story.markers.reversed())
        if let visit = selection.visit, let index = ordered.firstIndex(where: { $0.anchor == visit }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        for marker in ordered {
            if let visit = marker.visit {
                if !page.memory.includes(visit, in: selection) && marker.anchor != selection.visit { continue }
            } else if selection.area != nil || selection.day.map({ !page.memory.calendar.isDate(marker.start, inSameDayAs: $0) }) == true {
                continue
            }
            let p = project(marker.location)
            let frame = CGRect(x: p.x - 22, y: p.y - 44, width: 44, height: 44)
            guard bounds.contains(frame), !frames.contains(where: { $0.intersects(frame) }) else { continue }
            frames.append(frame)
            markers.append(marker)
            if markers.count == markerLimit { break }
        }
        return markers
    }

    @State private var inspectedGap: FootprintDayStory.Gap?

    private var gapMarks: [AtlasGapMark] {
        guard page.memory.period == .day, selection.day == nil, selection.area == nil,
              selection.passage == nil else { return [] }
        var marks: [AtlasGapMark] = []
        for gap in story.gaps.reversed() {
            for (a, b) in view.edges(project(gap.from), project(gap.to), width: size.width) {
                if let mark = AtlasGapMark(gap: gap, start: a, finish: b, size: size) {
                    marks.append(mark)
                }
            }
            if marks.count >= 96 { break }
        }
        return marks
    }

    private func routes(_ context: inout GraphicsContext) {
        let memory = page.memory
        for trail in drawing.trails {
            let rect = CGRect(origin: .zero, size: size)
            if selection.day == nil, selection.area == nil, memory.period == .day {
                let path = FootprintPaperMap.trail(trail.coordinates, viewport: view, in: rect)
                context.stroke(path, with: .color(.white.opacity(0.95)),
                               style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                for (mode, points) in story.strokes(trail) {
                    let line = points.count == trail.coordinates.count ? path :
                        FootprintPaperMap.trail(points, viewport: view, in: rect)
                    context.stroke(line, with: .color(mode.atlasColor),
                                   style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                }
                continue
            }
            var lines = [Int: Path]()
            for i in trail.coordinates.indices.dropLast() {
                let index = trail.sourceIndices?[i] ?? i
                let end = trail.sourceIndices?[i + 1] ?? (i + 1)
                var level = 1
                if let pass = selection.passage {
                    level = pass.trail == trail.id && (index...end).contains(pass.index) ? 4 : 0
                } else if selection.day != nil || selection.area != nil {
                    let matchesDate = selection.day.map { memory.routeDays[trail.id][index] == $0 } ?? true
                    let matchesArea = selection.area.map { AtlasMemory.areaName(page.map.routeSamples[trail.id][index]) == $0 } ?? true
                    level = matchesDate && matchesArea ? 4 : 0
                } else if memory.period != .day {
                    let count = memory.frequency[trail.id][index]
                    level = count >= 4 ? 3 : count > 1 ? 2 : 1
                }
                let a = project(trail.coordinates[i])
                let b = project(trail.coordinates[i + 1])
                for (start, finish) in view.edges(a, b, width: size.width) {
                    lines[level, default: Path()].move(to: start)
                    lines[level, default: Path()].addLine(to: finish)
                }
            }
            for level in lines.keys.sorted() {
                guard let path = lines[level] else { continue }
                let color = level == 4 ? Color(red: 0.8, green: 0.28, blue: 0.12) : FootprintPaperMap.ink
                let opacity = [0.14, memory.period == .month ? 0.26 : 0.52, 0.72, 0.95, 1][level]
                context.stroke(path, with: .color(color.opacity(opacity)),
                               style: StrokeStyle(lineWidth: level == 4 ? 5 : CGFloat(level) + 1.4, lineCap: .round))
            }
        }
        if let pass = selection.passage, page.map.routes.indices.contains(pass.trail),
           page.map.routes[pass.trail].indices.contains(pass.index) {
            let p = project(page.map.routes[pass.trail][pass.index])
            context.fill(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(.orange))
        }
    }

    var body: some View {
        let marks = gapMarks
        Color.clear.contentShape(Rectangle()).onTapGesture { point in
            let hits = page.passages(near: point, drawing: drawing, view: view, size: size)
            let gap = AtlasGapMark.hit(point, in: marks) { radius in
                let style = StrokeStyle(lineWidth: 2 * radius, lineCap: .round, lineJoin: .round)
                return !hits.isEmpty && drawing.trails.contains { trail in
                    let path = FootprintPaperMap.trail(trail.coordinates, viewport: view, in: CGRect(origin: .zero, size: size))
                    return path.strokedPath(style).contains(point)
                }
            }
            if let gap {
                inspectedGap = gap
                return
            }
            let first = hits.count == 1 ? hits.first : nil
            open(hits.isEmpty ? nil : AtlasSelection(passages: hits, passage: first,
                                                      day: first.map { page.memory.calendar.startOfDay(for: $0.date) }))
        }
        .accessibilityRepresentation {
            ZStack {
                ForEach(marks.indices, id: \.self) { index in
                    let mark = marks[index]
                    let item = mark.gap.moment
                    Button { inspectedGap = mark.gap } label: {
                        Text(item.title + " · " + item.start.formatted(date: .omitted, time: .shortened) + " · " + item.subtitle)
                    }
                    .frame(width: 44, height: 44)
                    .position(mark.dots.isEmpty ? mark.start : mark.dots[mark.dots.count / 2])
                }
            }.frame(width: size.width, height: size.height)
        }
        .sheet(item: $inspectedGap) { gap in AtlasGapDetail(moment: gap.moment) }
        .onChange(of: page.revisionID) { _, _ in
            if let gap = inspectedGap, !story.gaps.contains(where: {
                $0.id == gap.id && $0.moment.anchor == gap.moment.anchor
            }) { inspectedGap = nil }
        }
        Canvas { c, _ in
            routes(&c)
            guard selection.day == nil, selection.area == nil else { return }
            let frame = CGRect(origin: .zero, size: size).insetBy(dx: -5, dy: -5)
            for p in drawing.isolatedPoints.reversed().lazy.map(project).filter({ frame.contains($0) }).prefix(192) {
                c.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)),
                       with: .color(FootprintPaperMap.ink.opacity(0.65)))
            }
            for mark in marks { mark.draw(in: &c) }
            let pins = story.markers.reversed().lazy.map { project($0.location) }
            for p in pins.filter({ frame.contains($0) }).prefix(96) {
                let circle = Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
                c.stroke(circle, with: .color(.white), lineWidth: 3)
                c.fill(circle, with: .color(FootprintPaperMap.ink))
            }
            if let end = drawing.endpoint {
                let p = project(end)
                let endpoint = Path(ellipseIn: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14))
                c.stroke(endpoint, with: .color(.white), lineWidth: 5)
                c.fill(endpoint, with: .color(Color(red: 0.91, green: 0.36, blue: 0.18)))
            }
            if let userLocation {
                let p = project(userLocation)
                let visible = CGRect(origin: .zero, size: size).insetBy(dx: -8, dy: -8)
                if visible.contains(p) {
                    let tint = Color(red: 0.16, green: 0.43, blue: 0.86)
                    c.fill(Path(ellipseIn: CGRect(x: p.x - 17, y: p.y - 17, width: 34, height: 34)),
                           with: .color(tint.opacity(0.16)))
                    c.fill(Path(ellipseIn: CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18)),
                           with: .color(.white.opacity(0.96)))
                    c.fill(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)),
                           with: .color(tint))
                }
            }
        }
        .allowsHitTesting(false)
        .id(selection.day)
        .transition(.opacity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: selection.day)
        ForEach(visibleMarkers) { marker in
            let p = project(marker.location)
            Button {
                if let visit = marker.visit { open(page.memory.selection(for: visit, within: selection)) }
                else { open(AtlasSelection(visit: marker.anchor, day: page.memory.calendar.startOfDay(for: marker.start))) }
            } label: {
                Image(systemName: marker.symbol).font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(marker.tint, in: Circle())
                    .background {
                        if selection.visit == marker.anchor {
                            Circle().fill(marker.tint.opacity(0.3)).padding(-7)
                        }
                    }
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 2)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(marker.title + " · " + marker.subtitle)
            .accessibilityIdentifier("atlas.stop")
            .overlay(alignment: .topTrailing) {
                if let count = page.memory.place(for: marker.anchor)?.visits.count, count > 1 {
                    Text(verbatim: String(count)).font(.caption2.bold()).foregroundStyle(.white)
                        .padding(4).background(.brown, in: Circle()).allowsHitTesting(false)
                }
            }
            .position(x: p.x, y: p.y - 22)
        }
        ForEach(photos) { entry in
            if let position = entry.coordinate {
                Button { open(page.memory.selection(for: entry, within: selection)) } label: {
                    FootprintPhotoImage(entry: entry, isThumbnail: true)
                        .frame(width: 56, height: 56).clipShape(.rect(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                }
                .accessibilityLabel(FootprintText.text("photo"))
                .accessibilityIdentifier("atlas.photo")
                .position(project(position)).offset(x: -38, y: -70)
            }
        }
    }
}
