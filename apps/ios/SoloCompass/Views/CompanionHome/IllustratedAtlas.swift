import CoreText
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

    // Draw beyond the screen using only geometry we already have. The
    // loader always receives the unpadded request.
    var buffered: Self {
        guard online, size.width > 0, view.span < MKMapSize.world.width / 2 else { return self }
        let margin = min(104, size.width * 0.24)
        let width = size.width + 2 * margin
        let area = Viewport(center: .init(x: view.x, y: view.y), span: view.span * width / size.width)
        return Self(view: area, size: CGSize(width: width, height: size.height + 2 * margin),
                    online: online, retry: retry)
    }

    // Project a continuous tile, including both visible copies of z0
    // across the date line. Wrapping vertices individually folds polygons.
    func frames(for tile: MKMapRect) -> [CGRect] {
        let world = MKMapSize.world.width
        let pixel = size.width / view.span
        let edge = tile.width * pixel
        let screen = CGRect(origin: .zero, size: size)
        let mid = view.position(MKMapPoint(x: tile.midX, y: tile.midY), in: size)
        let origin = CGPoint(x: mid.x - edge / 2, y: mid.y - edge / 2)
        let nearest = CGRect(origin: origin, size: CGSize(width: edge, height: edge))
        if tile.width + view.span <= world { return nearest.intersects(screen) ? [nearest] : [] }
        return [nearest.offsetBy(dx: -world * pixel, dy: 0), nearest, nearest.offsetBy(dx: world * pixel, dy: 0)]
            .filter { $0.intersects(screen) }
    }

    var rect: MKMapRect {
        let height = view.span * size.height / max(1, size.width)
        return MKMapRect(x: view.x - view.span / 2, y: view.y - height / 2, width: view.span, height: height)
    }
}

/// Text is a final pass across tile boundaries. Use the local name from the
/// provider, give settlements first choice, and keep a quiet halo over roads.
struct AtlasCaption {
    let name: String
    let point: CGPoint
    let rank: Int

    init?(_ feature: FootprintPostcardMapFeature, surface: AtlasRequest, meters: Double) {
        guard let title = feature.name, let anchor = feature.paths.first?.first else { return nil }
        switch feature.category {
        case "country", "state": rank = 0
        case "city", "town": rank = 1
        case "village", "hamlet", "island": rank = 2
        case "park", "garden", "peak", "national_park": rank = 3
        default: rank = feature.layer == .place ? 4 : 5
        }
        guard meters <= [Double.infinity, 800_000, 60_000, 24_000, 12_000, 2_600][rank] else { return nil }
        name = title
        point = surface.view.position(anchor, in: surface.size)
        guard CGRect(origin: .zero, size: surface.size).contains(point) else { return nil }
    }

    /// Shift only the text of an edge label. The dot always stays on the
    /// provider's coordinate, even when the caption has to sit above it.
    static func textRect(at point: CGPoint, width: CGFloat, visible: CGRect) -> CGRect {
        var rect = CGRect(x: point.x - width / 2, y: point.y + 5, width: width, height: 19)
        let safe = visible.insetBy(dx: 4, dy: 4)
        guard safe.contains(point), width <= safe.width else { return rect }
        rect.origin.x = min(max(rect.minX, safe.minX), safe.maxX - width)
        if rect.maxY > safe.maxY { rect.origin.y = point.y - 5 - rect.height }
        return rect
    }

    static func draw(_ candidates: [Self], in c: CGContext, frame: CGRect, visible: CGRect) {
        var occupied: [CGRect] = []
        var used = Set<String>()
        let ink = CGColor(red: 0.15, green: 0.24, blue: 0.21, alpha: 1)
        let halo = CGColor(red: 1, green: 0.985, blue: 0.88, alpha: 0.96)
        let ordered = candidates.sorted {
            let left = visible.contains($0.point)
            let right = visible.contains($1.point)
            if left != right { return left }
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            let first = hypot($0.point.x - frame.midX, $0.point.y - frame.midY)
            let second = hypot($1.point.x - frame.midX, $1.point.y - frame.midY)
            if first != second { return first < second }
            return $0.point.x < $1.point.x
        }
        for item in ordered.prefix(200) {
            if used.contains(item.name) || occupied.count >= 28 { continue }
            let major = item.rank <= 2
            let font = CTFontCreateWithName((major ? "AvenirNext-Bold" : "AvenirNext-DemiBold") as CFString,
                                            major ? 15 : 12, nil)
            let text = NSAttributedString(string: item.name, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ])
            let line = CTLineCreateWithAttributedString(text)
            let width = ceil(CTLineGetTypographicBounds(line, nil, nil, nil))
            guard width < min(frame.width * 0.50, 156) else { continue }
            let rect = textRect(at: item.point, width: width, visible: visible)
            let box = rect.insetBy(dx: major ? -16 : -10, dy: -13)
            guard frame.contains(rect), !rect.intersects(visible) || visible.insetBy(dx: 4, dy: 4).contains(rect),
                  !occupied.contains(where: { $0.intersects(box) }) else { continue }
            occupied.append(box)
            used.insert(item.name)
            c.saveGState()
            c.setFillColor(halo)
            c.fillEllipse(in: CGRect(x: item.point.x - 4.5, y: item.point.y - 4.5, width: 9, height: 9))
            c.setFillColor(major ? ink : CGColor(red: 0.68, green: 0.29, blue: 0.14, alpha: 1))
            c.fillEllipse(in: CGRect(x: item.point.x - 3, y: item.point.y - 3, width: 6, height: 6))
            c.translateBy(x: rect.minX, y: rect.minY + 14)
            c.scaleBy(x: 1, y: -1)
            c.textMatrix = .identity
            c.textPosition = .zero
            c.setTextDrawingMode(.stroke)
            c.setLineWidth(3.5)
            c.setStrokeColor(halo)
            CTLineDraw(line, c)
            c.textPosition = .zero
            c.setTextDrawingMode(.fill)
            c.setFillColor(ink)
            CTLineDraw(line, c)
            c.restoreGState()
        }
    }
}

/// Rasterize only on a settled camera. Gesture frames transform this surface;
/// GPS fixes, photo loads and shimmer animation never repaint the city.
struct AtlasPainting: Sendable {
    let request: AtlasRequest
    let created = Date()
    let surface: AtlasRequest
    let image: CGImage
    let lights: [CGPoint]

    static func paint(_ request: AtlasRequest, layers: [FootprintPostcardMapFeature], buffered: Bool = false) throws -> Self {
        let surface = buffered ? request.buffered : request
        let size = surface.size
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
        var treesLeft = 1_600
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
            // The world-grid seed keeps the same silhouette on successive pans.
            let lean = (CGFloat((n >> 8) % 17) - 8) * 0.032
            if (n >> 5) % 4 == 0 {
                for tier in 0..<3 {
                    let base = y + r * (0.94 - CGFloat(tier) * 0.52)
                    let half = r * (0.91 - CGFloat(tier) * 0.19)
                    let tip = CGPoint(x: x + lean * r, y: base - 1.18 * r)
                    let center = CGPoint(x: x, y: base + 0.15 * r)
                    for side in [-1.0, 1.0] {
                        c.setFillColor(color(palette[side < 0 ? 2 : 0]))
                        c.addLines(between: [tip, CGPoint(x: x + side * half, y: base), center])
                        c.fillPath()
                    }
                }
                return
            }
            disk(x, y, r, palette[0])
            let lobes = 6 + (n >> 12) % 4
            for k in 0..<lobes {
                let angle = Double(k) * 2 * .pi / Double(lobes) + Double(n % 7)
                let dy = sin(angle) * r * (0.76 + lean)
                let dx = cos(angle) * r * (0.68 - lean / 2) + dy * lean
                let tone = dx + dy > 0 ? 1 : 2
                disk(x + dx, y + dy - 1, r * 0.49, palette[tone])
                disk(x + dx - 1, y + dy - 2, r * 0.25, palette[tone + 1])
            }
            disk(x - 1, y - 2, r * 0.55, palette[2])
            disk(x - 2, y - 3, r * 0.29, palette[3])
        }
        c.setFillColor(color(0xe8d8b6))
        // Leave missing tiles transparent so a correctly registered older
        // painting can stay visible under a partial network response.
        let view = surface.view
        var tiles: [SIMD2<Double>: [CGRect]] = [:]
        var projected: [(FootprintPostcardMapFeature, CGRect)] = []
        for layer in layers {
            let key = SIMD2(layer.tile.minX, layer.tile.minY)
            if tiles[key] == nil {
                let copies = surface.frames(for: layer.tile)
                tiles[key] = copies
                for copy in copies { c.fill(copy.insetBy(dx: -0.3, dy: -0.3)) }
            }
            for copy in tiles[key] ?? [] { projected.append((layer, copy)) }
        }
        c.setLineCap(.round)
        c.setLineJoin(.round)
        let meters = request.view.approximateSpanMeters
        let detail = meters < 2_200
        var captions: [AtlasCaption] = []
        var lights: [CGPoint] = []
        for (layer, tile) in projected {
            try Task.checkCancellation()
            if layer.layer.isLabel {
                if let label = AtlasCaption(layer, surface: surface, meters: meters) { captions.append(label) }
                continue
            }
            let pixelScale = tile.width / layer.tile.width
            c.saveGState()
            defer { c.restoreGState() }
            // Clip adjacent tiles to the same device pixel. Fractional clip
            // edges leave a fine paper seam through continuous forest.
            let left = (tile.minX * scale).rounded() / scale
            let top = (tile.minY * scale).rounded() / scale
            c.clip(to: CGRect(x: left, y: top, width: (tile.maxX * scale).rounded() / scale - left,
                              height: (tile.maxY * scale).rounded() / scale - top))
            let path = CGMutablePath()
            var outlines: [(seed: Int, bounds: CGRect)] = []
            var banks: [(points: [CGPoint], vertices: [MKMapPoint])] = []
            for ring in layer.paths {
                var bounds = CGRect.null
                var points: [CGPoint] = []
                for vertex in ring {
                    let p = CGPoint(x: tile.minX + (vertex.x - layer.tile.minX) * pixelScale,
                                    y: tile.minY + (vertex.y - layer.tile.minY) * pixelScale)
                    bounds = bounds.union(CGRect(origin: p, size: .zero))
                    points.append(p)
                }
                guard frame.insetBy(dx: -10, dy: -10).intersects(bounds) else { continue }
                path.addLines(between: points)
                if !layer.layer.isLine { path.closeSubpath() }
                if layer.layer == .water { banks.append((points, ring)) }
                if layer.layer == .building, let first = ring.first {
                    let seed = (Int(first.x) &* 31 ^ Int(first.y) &* 73) & 0x7fff_ffff
                    outlines.append((seed, bounds))
                }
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
            // Anchor decoration to a quantized world grid. Panning and a
            // partial tile arriving must not shuffle the foliage or ripples.
            func scatter(spacing: Double, paint: (CGFloat, CGFloat, Int) -> Void) {
                let bounds = path.boundingBox.intersection(frame).intersection(tile).insetBy(dx: -12, dy: -12)
                guard !bounds.isEmpty else { return }
                let pixel = size.width / view.span
                let step = pow(2, ceil(log2(spacing / pixel)))
                let stride = step * pixel
                let x0 = (view.x * pixel - size.width / 2)
                let y0 = (view.y * pixel - size.height / 2)
                let left = Int(floor((bounds.minX + x0) / stride))
                let right = Int(floor((bounds.maxX + x0) / stride))
                let top = Int(floor((bounds.minY + y0) / stride))
                let bottom = Int(floor((bounds.maxY + y0) / stride))
                guard left <= right, top <= bottom else { return }
                for row in top...bottom {
                    for col in left...right {
                        let n = ((col &* 73_856_093) ^ (row &* 19_349_663)) & 0x7fff_ffff
                        let x = (Double(col) + Double(n % 97) / 97) * stride - x0
                        let y = (Double(row) + Double((n / 97) % 89) / 89) * stride - y0
                        paint(x, y, n)
                    }
                }
            }
            switch layer.layer {
            case .place, .landmark: break
            case .settlement:
                fill(0xe8c899)
                stroke(0xc89769, 1.3, 0.65)
            case .sand, .fields, .meadow, .woods, .park, .water:
                let water = layer.layer == .water
                let forest = layer.layer == .woods || layer.layer == .park
                let tint: Int
                switch layer.layer {
                case .woods: tint = 0x83ae72
                case .meadow: tint = layer.category == "wetland" ? 0x9bc4a2 : 0xc2d887
                case .fields: tint = 0xddd277
                case .sand: tint = 0xf6dc9a
                case .water: tint = layer.category == "ocean" ? 0x4daeba : 0x60c5be
                default: tint = 0xa7c970
                }
                if water {
                    stroke(0xb2c678, detail ? 9 : 3)
                    stroke(0xf3ddb2, detail ? 4 : 1)
                }
                fill(tint)
                c.saveGState()
                c.addPath(path)
                c.clip(using: .evenOdd)
                stroke(water ? 0x187e92 : 0x618340, water ? 13 : 6, 0.22)
                stroke(water ? 0x246c79 : 0x5b723e, 2, 0.46)
                if water {
                    scatter(spacing: 9) { x, y, n in
                        disk(x, y, CGFloat(4 + n % 10), n % 3 == 0 ? 0x127887 : 0xd8ffe7, 0.12)
                        c.setFillColor(color(0xfffcd7, n % 4 == 0 ? 0.72 : 0.42))
                        c.fillEllipse(in: CGRect(x: x, y: y, width: CGFloat(n % 7 + 2), height: 1.2))
                        if n % 5 == 0, lights.count < 140, path.contains(CGPoint(x: x, y: y), using: .evenOdd) {
                            lights.append(CGPoint(x: x, y: y))
                        }
                    }
                } else if forest {
                    scatter(spacing: detail ? 21 : 26) { x, y, n in
                        if detail {
                            guard path.contains(CGPoint(x: x, y: y), using: .evenOdd) else { return }
                            tree(x, y, CGFloat(5 + n % 6), n)
                        }
                        else { disk(x, y, CGFloat(3 + n % 6), n % 2 == 0 ? 0x245c47 : 0xe7ee80, 0.21) }
                    }
                } else {
                    scatter(spacing: 13) { x, y, n in
                        c.setFillColor(color(n % 3 == 1 ? 0x708448 : 0xfff9bc, 0.38))
                        c.fillEllipse(in: CGRect(x: x, y: y, width: CGFloat(n % 5 + 2), height: 1.6))
                    }
                }
                c.restoreGState()
                if detail, layer.category != "ocean" {
                    for bank in banks where treesLeft > 0 {
                        for (index, a) in bank.points.dropLast().enumerated() {
                            let b = bank.points[index + 1]
                            let dx = b.x - a.x
                            let dy = b.y - a.y
                            let length = hypot(dx, dy)
                            guard length > 6,
                                CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(dx) + 1, height: abs(dy) + 1)
                                    .intersects(frame)
                            else { continue }
                            let steps = min(200, max(1, Int(length / 12)))
                            // Screen lengths change on zoom and repeat along short banks.
                            // Vary the silhouettes using the original map vertex instead.
                            let vertex = bank.vertices[index]
                            let seed = (Int(vertex.x) &* 73_856_093) ^ (Int(vertex.y) &* 19_349_663)
                            for i in 0..<steps {
                                let f = (Double(i) + 0.5) / Double(steps)
                                let n = (seed ^ (seed >> 16) ^ (i &* 83_492_791)) & 0x7fff_ffff
                                let offset = CGFloat(6 + n % 6) / length
                                // MVT exterior rings wind clockwise in screen coordinates.
                                tree(a.x + dx * f + dy * offset, a.y + dy * f - dx * offset, CGFloat(4 + n % 5), n)
                            }
                        }
                    }
                }
            case .waterway:
                let width: CGFloat = layer.category == "river" || layer.category == "canal" ? 4.6 : 2.4
                stroke(0x7fa45e, detail ? width + 4 : 3.5, 0.7)
                stroke(0x267f93, detail ? width + 1.5 : 2.3)
                stroke(0x72d9dc, detail ? width : 1.2)
            case .roads:
                let minor = ["path", "track", "service", "footway", "cycleway"].contains(layer.category)
                let major = ["trunk", "primary", "motorway", "secondary"].contains(layer.category)
                let width: CGFloat = (minor ? 1.35 : major ? 5.2 : 3.1) * (detail ? 1 : 0.48)
                if layer.category == "ferry" {
                    c.setLineDash(phase: 0, lengths: [4, 6])
                    stroke(0x246f84, 1.2, 0.85)
                } else if layer.category == "rail" || layer.category == "transit" {
                    stroke(0x806c59, width)
                    c.setLineDash(phase: 0, lengths: [4, 4])
                    stroke(0xf5e9d0, width * 0.48)
                } else {
                    stroke(0xb28c60, width + (detail ? 1.4 : 0.6), 0.75)
                    stroke(major ? 0xffdc91 : 0xfff9df, width)
                }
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
                    for (i, r) in outlines where min(r.width, r.height) > 3 {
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
                    for (i, r) in outlines where i % 3 == 1 && min(r.width, r.height) > 5 {
                        tree(r.maxX + 2, r.maxY, CGFloat(3 + i % 5), i)
                    }
                }
            }
        }
        let visible = frame.insetBy(dx: (size.width - request.size.width) / 2, dy: (size.height - request.size.height) / 2)
        AtlasCaption.draw(captions, in: c, frame: frame, visible: visible)
        guard let image = c.makeImage() else { throw URLError(.cannotDecodeContentData) }
        return Self(request: request, surface: surface, image: image, lights: lights)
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
    @State private var moving: FootprintPostcardViewport?
    @State private var glideStart = 0.0
    @State private var glide: AtlasGlide?
    @State private var followsLocation = false
    @State private var locationAttempt = 0
    @State private var liveFix: CLLocation?
    @State private var localCenter: CLLocationCoordinate2D?
    @State private var manualDate: Date?
    @State private var manualViewport: FootprintPostcardViewport?
    @State private var scale: AtlasMapScale = .footprint
    @State private var streetAnchor: CLLocationCoordinate2D?
    @State private var qaScaleApplied = false
    #if DEBUG
    @State private var observedGlide = false
    private static let probingMotion = ProcessInfo.processInfo.arguments.contains("-uiTestAtlasDesign")
    #endif
    @State private var locationService = LocationService.shared
    @State private var retry = 0
    @State private var unavailable = false
    @GestureState private var motion = TripMapMotion()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var locationAllowed: Bool {
        let status = locationService.authorizationStatus
        return (status == .authorizedAlways || status == .authorizedWhenInUse)
            && locationService.accuracyAuthorization == .fullAccuracy
    }

    private var locationMode: AtlasLocationMode {
        AtlasLocationMode(available: online && active && today && locationAllowed,
                          manual: manualViewport != nil, hasFootprint: page?.bounds != nil,
                          following: followsLocation, retry: locationAttempt)
    }

    private var today: Bool {
        Calendar.current.isDateInToday(date) && page?.memory.period == .day
    }

    private var liveArea: CLLocationCoordinate2D? {
        guard locationAllowed, today, online else { return nil }
        return localCenter
    }

    private var example: Bool { page != nil && page?.bounds == nil && liveArea == nil }

    private var showsSample: Bool { example && (!online || manualViewport == nil) }

    private var userLocation: CLLocationCoordinate2D? {
        guard locationAllowed, active else { return nil }
        return liveFix?.coordinate ?? locationService.foregroundFix().flatMap {
            $0.quality == .reliable ? $0.location.coordinate : nil
        }
    }

    // The map owns only this foreground stream. Never start a permission
    // flow or change ongoing chat, background or journal subscriptions.
    private func observeLocation(_ mode: AtlasLocationMode) async {
        guard mode.tracking else { return }
        do {
            for try await update in CLLocationUpdate.liveUpdates() {
                guard !Task.isCancelled, mode == locationMode else { return }
                guard let sample = update.location, AtlasLocation.accepts(sample) else { continue }
                liveFix = sample
                if let center = localCenter {
                    let previous = CLLocation(latitude: center.latitude, longitude: center.longitude)
                    if sample.distance(from: previous) < max(32, sample.horizontalAccuracy) { continue }
                }
                localCenter = sample.coordinate
            }
        } catch { /* Keep the last map center. The locate button starts a new stream. */ }
        guard !Task.isCancelled, mode == locationMode else { return }
        if mode.following, let localCenter { streetAnchor = localCenter }
        followsLocation = false
        liveFix = nil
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
        let street = followsLocation ? liveArea ?? streetAnchor :
            (scale == .street ? (streetAnchor ?? defaultStreetCoordinate(for: page)) : nil)
        if page.bounds == nil, let center = liveArea {
            return AtlasLocation.viewport(center, scale: scale, size: size, top: top, bottom: bottom)
        }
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

    private func mapGesture(_ settled: FootprintPostcardViewport, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 5).simultaneously(with: MagnifyGesture())
            .updating($motion) { value, state, _ in state = TripMapMotion(value.first, value.second) }
            .onChanged { _ in
                guard let frame = moving else { return }
                glide = nil
                moving = nil
                manualDate = date
                manualViewport = frame
            }
            .onEnded { value in
                guard page != nil else { return }
                let movement = TripMapMotion(value.first, value.second)
                let released = settled.moved(by: movement, size: size)
                if !online && example {
                    let region = AtlasRequest(view: released, size: size, online: false, retry: 0)
                    guard AtlasTiles.kyoto.rect.contains(region.rect) else { return }
                }
                var remaining = CGSize.zero
                if let drag = value.first, value.second == nil {
                    remaining.width = drag.predictedEndTranslation.width - drag.translation.width
                    remaining.height = drag.predictedEndTranslation.height - drag.translation.height
                }
                let target = AtlasGlide.destination(released, size: size, remaining: remaining,
                                                    reduceMotion: reduceMotion || !online && example)
                #if DEBUG
                if Self.probingMotion { observedGlide = false }
                #endif
                manualDate = date
                manualViewport = target
                followsLocation = false
                animate(from: released, to: target)
            }
    }

    private func animate(from start: FootprintPostcardViewport, to end: FootprintPostcardViewport) {
        guard !reduceMotion, start != end, active else { moving = nil; glide = nil; return }
        moving = start
        glideStart = CACurrentMediaTime()
        glide = AtlasGlide(from: start, to: end)
    }

    /// All overlays and hit targets share this camera. Only the destination
    /// drives network requests, even when the motion is interrupted.
    @ViewBuilder private var motionClock: some View {
        if let flight = glide {
            TimelineView(.animation) { tick in
                Color.clear.onChange(of: tick.date) { _, _ in
                    guard flight == glide else { return }
                    let t = (CACurrentMediaTime() - glideStart) / 0.24
                    if t >= 1 || reduceMotion || !active {
                        moving = nil
                        glide = nil
                    } else {
                        let current = flight.frame(at: t)
                        #if DEBUG
                        if Self.probingMotion, manualViewport != nil, current != flight.from, current != flight.to {
                            observedGlide = true
                        }
                        #endif
                        moving = current
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func backdrop(_ drawing: AtlasPainting, view: FootprintPostcardViewport,
                                       size: CGSize, shimmer: Bool) -> some View {
        let old = drawing.surface.view
        let width = size.width * old.span / view.span
        let point = view.position(.init(x: old.x, y: old.y), in: size)
        let height = width * drawing.surface.size.height / drawing.surface.size.width
        if width < size.width * 32, abs(point.x - size.width / 2) < (width + size.width) / 2,
           abs(point.y - size.height / 2) < (height + size.height) / 2 {
            ZStack {
                Image(decorative: drawing.image, scale: 1).resizable()
                if shimmer && active && !reduceMotion && !lowPower && !drawing.lights.isEmpty {
                    RiverLight(points: drawing.lights)
                }
            }
            .frame(width: width, height: height)
            .position(point)
            .allowsHitTesting(false)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if size.width > 0 && size.height > 0 {
                let base = fittedView(size: size)
                let settled = manualDate == date ? manualViewport ?? base : base
                let view = (moving ?? settled).moved(by: motion, size: size)
                let request = AtlasRequest(view: settled, size: size, online: online, retry: retry)
                ZStack {
                    Color(red: 0.96, green: 0.92, blue: 0.83)
                    if let painting = visiblePainting(request), online || example || page == nil {
                        if online, let last = recent.first, last.request != painting.request {
                            backdrop(last, view: view, size: size, shimmer: false)
                        }
                        backdrop(painting, view: view, size: size, shimmer: settled == view)
                    }
                    if let page {
                        let key = manualDate == date && settled.span * 1.2 < base.span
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
                .simultaneousGesture(mapGesture(settled, size: size))
                .onChange(of: settled) { old, next in
                    guard manualDate == nil, !example, old != AtlasRequest.sample,
                          abs(FootprintPostcardViewport.wrapped(next.x - old.x)) < max(old.span, next.span),
                          abs(next.y - old.y) < max(old.span, next.span) else { return }
                    animate(from: moving ?? old, to: next)
                }
                .overlay(alignment: .top) {
                    if page != nil && (unavailable || showsSample || !online || loading) {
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
        .background { motionClock }
        .task(id: locationMode) { await observeLocation(locationMode) }
        .task(id: liveFix?.timestamp) {
            guard let fix = liveFix else { return }
            let interval = LocationService.maxFixAge + fix.timestamp.timeIntervalSinceNow
            do { try await Task.sleep(for: .seconds(max(0, interval))) } catch { return }
            if liveFix == fix { liveFix = nil }
        }
        .onChange(of: active) { _, visible in
            if !visible { liveFix = nil; glide = nil; moving = nil }
        }
        .onChange(of: locationAllowed) { _, allowed in
            if !allowed { liveFix = nil; localCenter = nil; resetAll() }
        }
        .onChange(of: date) { _, newDate in
            if manualDate != nil { manualDate = newDate }
            else { resetAll() }
            liveFix = nil
            localCenter = nil
        }
        .onChange(of: example) { _, sample in
            if sample || !followsLocation { resetAll() }
        }
        .onChange(of: recenter) { _, _ in resetAll() }
        .onChange(of: online) { _, _ in
            tiles = nil
            liveFix = nil
            localCenter = nil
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
        moving = nil
        glide = nil
        followsLocation = false
        manualViewport = nil
    }

    private func resetAll() {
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
        guard page != nil else { return }
        let coordinate = userLocation
        clearManualCamera()
        streetAnchor = coordinate
        scale = .street
        if online && today {
            if let coordinate { localCenter = coordinate }
            locationAttempt &+= 1
            followsLocation = true
        }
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
        guard page != nil else { return }
        qaScaleApplied = true
        selectScale(value)
        #endif
    }

    #if DEBUG
    /// UI tests read only motion states for the synthetic day, never coordinates.
    private func cameraProbe(_ view: FootprintPostcardViewport, size: CGSize) -> Text {
        guard Self.probingMotion else { return Text(verbatim: "") }
        if moving != nil { return Text(verbatim: "moving") }
        let fitted = fittedView(size: size)
        if abs(FootprintPostcardViewport.wrapped(view.x - fitted.x)) > fitted.span * 0.1 {
            return Text(verbatim: observedGlide ? "panned-glide" : "panned")
        }
        return Text(verbatim: view == fitted ? "centered" : "offset")
    }
    #endif

    @ViewBuilder private func mapRail(page: AtlasDay?, view: FootprintPostcardViewport, size: CGSize) -> some View {
        if let page, !example || locationMode.showsLocate {
            VStack(alignment: .trailing, spacing: 8) {
                if page.bounds != nil {
                    Button { resetAll() } label: {
                        AtlasMiniMap(page: page, view: view, mapSize: size, location: userLocation)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(FootprintText.text("atlas.minimap")))
                    .accessibilityHint(Text(FootprintText.text("atlas.minimap.hint")))
                    .accessibilityIdentifier("atlas.minimap")
                    #if DEBUG
                    .accessibilityValue(cameraProbe(view, size: size))
                    #endif
                }

                if !example {
                    AtlasScaleControl(selected: manualDate == date ? nil : scale, onSelect: selectScale)
                }

                if userLocation != nil || locationMode.showsLocate {
                    Button { locate() } label: {
                        Image(systemName: followsLocation ? "location.north.line.fill" : "location.fill")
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
                    .accessibilityAddTraits(followsLocation ? .isSelected : [])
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
            try AtlasPainting.paint(request, layers: layers, buffered: true)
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
        recent.removeAll { Date().timeIntervalSince($0.created) > 3_600 }
        if let index = recent.firstIndex(where: { $0.request == request }) {
            let hit = recent.remove(at: index)
            recent.insert(hit, at: 0)
            painting = hit
            return
        }
        let loader = tiles ?? AtlasTiles(scope: scope)
        tiles = loader
        do {
            if manualDate == date { try await Task.sleep(for: .milliseconds(45)) }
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
            } else if showsSample {
                HStack {
                    Text(FootprintText.text("atlas.example"))
                        .accessibilityIdentifier(painting == nil ? "atlas.loading" : "atlas.example")
                    if !online {
                        Button(FootprintText.text("atlas.online"), action: permissions)
                            .accessibilityIdentifier("atlas.enableStreets")
                    }
                }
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
