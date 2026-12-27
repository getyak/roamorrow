import MapKit
import SwiftUI

/// A real OpenFreeMap tile, stripped of tags and non-rendered layers. The
/// example is never inserted into the traveler's journal or used as a GPS fix.
actor AtlasTiles {
    typealias Tile = FootprintPostcardTiles.Tile
    static let kyoto = Tile(zoom: 14, x: 14371, y: 6489)
    private var cache: [Tile: [FootprintPostcardMapFeature]] = [:]
    private var template: String?

    func load(_ request: AtlasRequest) async throws -> [FootprintPostcardMapFeature] {
        let tiles = FootprintPostcardTiles.covering(request.view, aspect: request.size.height / request.size.width)
        var result: [FootprintPostcardMapFeature] = []
        for tile in tiles {
            try Task.checkCancellation()
            if let stored = cache[tile] {
                result += stored
                continue
            }
            let features: [FootprintPostcardMapFeature]
            if tile == Self.kyoto, let url = Bundle.main.url(forResource: "KamoRiver", withExtension: "mvt") {
                features = try FootprintPostcardTiles.decode(Data(contentsOf: url), tile: tile)
            } else {
                guard request.online else { continue }
                if template == nil { template = try await FootprintPostcardTiles.atlasURL() }
                guard let template else { throw URLError(.badURL) }
                do { features = try await FootprintPostcardTiles.atlasTile(tile, template: template) } catch {
                    self.template = nil
                    throw error
                }
            }
            try Task.checkCancellation()
            if cache.count >= 8 { cache.removeAll() }
            cache[tile] = features
            result += features
        }
        return result.sorted { $0.layer.rawValue < $1.layer.rawValue }
    }
}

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
    let day: FootprintMapDay
    let online: Bool
    let recenter: Int
    let active: Bool
    let open: () -> Void
    let permissions: () -> Void
    @State private var tiles = AtlasTiles()
    @State private var painting: AtlasPainting?
    @State private var focus: FootprintPostcardViewport?
    @State private var camera = TripPaperCamera()
    @State private var moved = false
    @State private var retry = 0
    @State private var unavailable = false
    @GestureState private var motion = TripMapMotion()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var center: CLLocationCoordinate2D? {
        day.atlasAnchor?.coordinate
    }
    private var base: FootprintPostcardViewport {
        guard let center else { return AtlasRequest.sample }
        let point = MKMapPoint(center)
        let span = 520 * MKMapPointsPerMeterAtLatitude(center.latitude)
        guard point.x.isFinite, point.y.isFinite, span.isFinite, span > 0 else { return AtlasRequest.sample }
        return .init(center: point, span: min(span, MKMapSize.world.width))
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if size.width > 0 && size.height > 0 {
                let origin = focus ?? base
                let settled = camera.viewport(origin, size: size)
                let view = camera.applying(motion, size: size).viewport(origin, size: size)
                let request = AtlasRequest(view: settled, size: size, online: online, retry: retry)
                let live = AtlasRequest(view: view, size: size, online: online, retry: retry)
                ZStack {
                    Color(red: 0.96, green: 0.92, blue: 0.83)
                    if let painting, painting.request.online == online {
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
                    AtlasInk(drawing: day.drawing(in: live.rect), view: view, size: size, open: open)
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6).simultaneously(with: MagnifyGesture())
                        .updating($motion) { value, state, _ in state = TripMapMotion(value.first, value.second) }
                        .onEnded { value in
                            let next = camera.applying(TripMapMotion(value.first, value.second), size: size)
                            let nextView = next.viewport(origin, size: size)
                            if !online && center == nil {
                                let region = AtlasRequest(view: nextView, size: size, online: false, retry: 0)
                                guard AtlasTiles.kyoto.rect.contains(region.rect) else { return }
                            }
                            moved = true
                            camera = next
                        }
                )
                .overlay(alignment: .top) {
                    if unavailable || center == nil || !online { badge.padding(.top, 130) }
                }
                .task(id: active ? request : nil) {
                    guard active, request != painting?.request else { return }
                    unavailable = false
                    do {
                        if painting != nil { try await Task.sleep(for: .milliseconds(220)) }
                        guard online || center == nil else {
                            painting = nil
                            return
                        }
                        let layers = try await tiles.load(request)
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
                        painting = output
                    } catch { if !Task.isCancelled { unavailable = true } }
                }
            }
        }
        .onChange(of: center == nil, initial: true) { _, _ in reset() }
        .onChange(of: base) { _, next in
            guard !moved, let focus else { return }
            let offset = hypot(FootprintPostcardViewport.wrapped(next.x - focus.x), next.y - focus.y)
            if offset > focus.span * 0.25 { reset() }
        }
        .onChange(of: recenter) { _, _ in reset() }
        .onChange(of: online) { _, _ in
            tiles = AtlasTiles()
            reset()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private func reset() {
        moved = false
        camera = TripPaperCamera()
        focus = base
    }

    @ViewBuilder private var badge: some View {
        Group {
            if unavailable {
                Button(FootprintText.text("atlas.retry")) { retry += 1 }
            } else if center == nil {
                Text(FootprintText.text("atlas.example"))
                    .accessibilityIdentifier(painting == nil ? "atlas.loading" : "atlas.example")
            } else if !online {
                Button(FootprintText.text("atlas.offline"), action: permissions)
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

private struct AtlasInk: View {
    let drawing: FootprintMapDay.Drawing
    let view: FootprintPostcardViewport
    let size: CGSize
    let open: () -> Void

    private func project(_ point: CLLocationCoordinate2D) -> CGPoint {
        view.position(MKMapPoint(point), in: size)
    }
    private var photos: [FootprintEntry] {
        var boxes: [CGRect] = []
        return drawing.photos.reversed().filter { entry in
            guard boxes.count < 5, let coordinate = entry.coordinate else { return false }
            let p = project(coordinate)
            let box = CGRect(x: p.x - 34, y: p.y - 76, width: 68, height: 76)
            guard CGRect(origin: .zero, size: size).contains(box), !boxes.contains(where: { $0.intersects(box) }) else {
                return false
            }
            boxes.append(box)
            return true
        }
    }
    var body: some View {
        Canvas { c, _ in
            for trail in drawing.trails {
                let path = FootprintPaperMap.trail(
                    trail.coordinates, viewport: view, in: CGRect(origin: .zero, size: size))
                c.stroke(
                    path, with: .color(.white.opacity(0.95)),
                    style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
                c.stroke(
                    path, with: .color(FootprintPaperMap.ink),
                    style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            }
            for coordinate in drawing.isolatedPoints + drawing.stops.compactMap(\.coordinate) {
                let p = project(coordinate)
                let circle = Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
                c.stroke(circle, with: .color(.white), lineWidth: 3)
                c.fill(circle, with: .color(FootprintPaperMap.ink))
            }
            if let end = drawing.endpoint {
                let p = project(end)
                let endpoint = Path(ellipseIn: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14))
                c.stroke(endpoint, with: .color(.white), lineWidth: 5)
                c.fill(endpoint, with: .color(.blue))
            }
        }
        .allowsHitTesting(false)
        ForEach(photos) { entry in
            if let position = entry.coordinate {
                Button(action: open) {
                    FootprintPhotoImage(entry: entry, isThumbnail: true)
                        .frame(width: 56, height: 56).clipShape(.rect(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white, lineWidth: 3))
                        .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
                }
                .accessibilityLabel(FootprintText.text("photo"))
                .position(project(position)).offset(y: -37)
            }
        }
    }
}
