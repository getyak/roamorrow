import CoreGraphics
import CoreText
import Foundation

struct FilmV3: Equatable {
    var x: Double
    var y: Double
    var z: Double

    static let zero = FilmV3(x: 0, y: 0, z: 0)
    static let up = FilmV3(x: 0, y: 1, z: 0)

    static func + (l: FilmV3, r: FilmV3) -> FilmV3 { .init(x: l.x + r.x, y: l.y + r.y, z: l.z + r.z) }
    static func - (l: FilmV3, r: FilmV3) -> FilmV3 { .init(x: l.x - r.x, y: l.y - r.y, z: l.z - r.z) }
    static func * (l: FilmV3, s: Double) -> FilmV3 { .init(x: l.x * s, y: l.y * s, z: l.z * s) }
    static func * (l: FilmV3, r: FilmV3) -> FilmV3 { .init(x: l.x * r.x, y: l.y * r.y, z: l.z * r.z) }
    static prefix func - (v: FilmV3) -> FilmV3 { .init(x: -v.x, y: -v.y, z: -v.z) }
    func dot(_ o: FilmV3) -> Double { x * o.x + y * o.y + z * o.z }
    func cross(_ o: FilmV3) -> FilmV3 {
        .init(x: y * o.z - z * o.y, y: z * o.x - x * o.z, z: x * o.y - y * o.x)
    }
    var length: Double { (x * x + y * y + z * z).squareRoot() }
    var normalized: FilmV3 {
        let l = length
        return l > 1e-9 ? self * (1 / l) : .zero
    }
    var horizontal: FilmV3 { .init(x: x, y: 0, z: z).normalized }
}

struct FilmProjected {
    let x: CGFloat
    let y: CGFloat
    let scale: Double
    let depth: Double

    var point: CGPoint { CGPoint(x: x, y: y) }
}

/// Resolution-independent layout for the film canvas. The 9:16 portrait
/// canvas (1080x1920 design units) is the delivery default; other aspect
/// ratios extend the canvas instead of letterboxing or stretching, so the
/// camera keeps the same vertical scale and every subject stays undistorted.
struct FootprintFilmViewport: Equatable, Sendable {
    static let portraitWidth = 1080.0
    static let portraitHeight = 1920.0
    static let portraitAspect = portraitWidth / portraitHeight

    let designWidth: Double
    let designHeight: Double
    let scale: Double
    let isReframed: Bool

    init(pixelWidth: Double, pixelHeight: Double) {
        let width = pixelWidth.isFinite && pixelWidth > 0 ? pixelWidth : Self.portraitWidth
        let height = pixelHeight.isFinite && pixelHeight > 0 ? pixelHeight : Self.portraitHeight
        let aspect = width / height
        if aspect <= Self.portraitAspect {
            // Taller than 9:16: keep the horizontal framing and add vertical
            // room (sky above, ground below) instead of cropping the subject.
            designWidth = Self.portraitWidth
            designHeight = Self.portraitWidth / aspect
            scale = width / Self.portraitWidth
        } else {
            // Wider than 9:16: keep the vertical framing and widen the stage
            // so more of the day can be seen beside the subject.
            designWidth = Self.portraitHeight * aspect
            designHeight = Self.portraitHeight
            scale = height / Self.portraitHeight
        }
        isReframed = abs(aspect - Self.portraitAspect) > 0.0001
    }

    var centerX: Double { designWidth / 2 }
    var verticalOffset: Double { (designHeight - Self.portraitHeight) / 2 }
    var widthFactor: Double { designWidth / Self.portraitWidth }
    var heightFactor: Double { designHeight / Self.portraitHeight }
}

struct FilmProjection {
    let position: FilmV3
    let right: FilmV3
    let up: FilmV3
    let forward: FilmV3
    let focal: Double
    let cx: Double
    let cy: Double

    init(position: FilmV3, target: FilmV3, fovY: Double = 0.56, centerY: Double = 960,
         centerX: Double = 540) {
        self.position = position
        let f = (target - position).normalized
        let worldUp = FilmV3.up
        var r = f.cross(worldUp)
        if r.length < 1e-5 { r = FilmV3(x: 1, y: 0, z: 0) }
        r = r.normalized
        let u = r.cross(f).normalized
        forward = f
        right = r
        up = u
        focal = 960.0 / tan(fovY / 2)
        cx = centerX
        cy = centerY
    }

    func depth(_ point: FilmV3) -> Double {
        (point - position).dot(forward)
    }

    func project(_ point: FilmV3) -> FilmProjected? {
        let rel = point - position
        let z = rel.dot(forward)
        guard z > 0.06, z.isFinite else { return nil }
        let sx = cx + rel.dot(right) * focal / z
        let sy = cy - rel.dot(up) * focal / z
        guard sx.isFinite, sy.isFinite else { return nil }
        return FilmProjected(x: CGFloat(sx), y: CGFloat(sy), scale: focal / z, depth: z)
    }

    var horizontalForward: FilmV3 {
        let h = FilmV3(x: forward.x, y: 0, z: forward.z).normalized
        return h.length > 0.1 ? h : FilmV3(x: 0, y: 0, z: -1)
    }

    var horizonY: Double {
        let far = position + horizontalForward * 5000
        let rel = far - position
        let z = rel.dot(forward)
        guard abs(z) > 1e-6 else { return -200 }
        return cy - rel.dot(up) * focal / z
    }
}

enum FilmEase {
    static func clamp(_ v: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double { min(hi, max(lo, v)) }
    static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    static func smooth(_ t: Double) -> Double {
        let x = clamp(t)
        return x * x * (3 - 2 * x)
    }
    static func smoother(_ t: Double) -> Double {
        let x = clamp(t)
        return x * x * x * (x * (x * 6 - 15) + 10)
    }
    static func step(_ a: Double, _ b: Double, _ t: Double) -> Double {
        guard b > a else { return t >= b ? 1 : 0 }
        return smooth((t - a) / (b - a))
    }
    static func pulse(_ t: Double, start: Double, attack: Double, hold: Double, release: Double) -> Double {
        let rise = step(start, start + attack, t)
        let fall = 1 - step(start + attack + hold, start + attack + hold + release, t)
        return min(rise, fall)
    }
}

struct FilmRandom {
    let seed: UInt64
    func raw(_ index: UInt64) -> UInt64 {
        var z = seed &+ index &* 0x9E3779B97F4A7C15
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    func unit(_ index: UInt64) -> Double {
        Double(raw(index) >> 11) / Double(UInt64(1) << 53)
    }
    func range(_ index: UInt64, _ lower: Double, _ upper: Double) -> Double {
        lower + (upper - lower) * unit(index)
    }
    func signed(_ index: UInt64) -> Double { unit(index) * 2 - 1 }
}

enum FilmColor {
    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255
        let g = CGFloat((hex >> 8) & 0xFF) / 255
        let b = CGFloat(hex & 0xFF) / 255
        return CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
    static func withAlpha(_ color: CGColor, _ alpha: CGFloat) -> CGColor {
        color.copy(alpha: alpha) ?? color
    }
    static func mix(_ a: CGColor, _ b: CGColor, _ t: CGFloat) -> CGColor {
        let ca = a.components ?? [0, 0, 0, 1]
        let cb = b.components ?? [0, 0, 0, 1]
        let count = min(ca.count, cb.count)
        var out = [CGFloat](repeating: 0, count: count)
        for i in 0..<count { out[i] = ca[i] + (cb[i] - ca[i]) * t }
        return CGColor(colorSpace: a.colorSpace ?? CGColorSpaceCreateDeviceRGB(), components: out) ?? a
    }
}

enum FilmPalette {
    static let ink = FilmColor.rgb(0x123E3B)
    static let deepInk = FilmColor.rgb(0x082B2D)
    static let paper = FilmColor.rgb(0xFCF6E6)
    static let cream = FilmColor.rgb(0xFFF3D6)
    static let gold = FilmColor.rgb(0xFFD27A)
    static let goldDeep = FilmColor.rgb(0xF2A33C)
    static let coral = FilmColor.rgb(0xE95534)
    static let coralDark = FilmColor.rgb(0xBF3C21)
    static let coralLight = FilmColor.rgb(0xFF7E58)
    static let mint = FilmColor.rgb(0x9ADFD5)
    static let skyTop = FilmColor.rgb(0x8FD8D2)
    static let skyMid = FilmColor.rgb(0xD7EAD3)
    static let skyWarm = FilmColor.rgb(0xFFF2D8)
    static let meadowLight = FilmColor.rgb(0xD7E8B4)
    static let meadowMid = FilmColor.rgb(0x9FC77E)
    static let meadowDeep = FilmColor.rgb(0x6EA366)
    static let hillFar = FilmColor.rgb(0xB5DCC7)
    static let hillMid = FilmColor.rgb(0x7FBF9D)
    static let hillNear = FilmColor.rgb(0x4F9B7D)
    static let routeGroundLight = FilmColor.rgb(0xFAEFD4)
    static let routeGroundMid = FilmColor.rgb(0xF0DDB6)
    static let routeGroundDeep = FilmColor.rgb(0xE3C795)
    static let leafDeep = FilmColor.rgb(0x176B55)
    static let leafMid = FilmColor.rgb(0x2E9B70)
    static let leafLight = FilmColor.rgb(0x7FC46A)
    static let leafLime = FilmColor.rgb(0xB8DD77)
    static let trunk = FilmColor.rgb(0x8A5A3C)
    static let trunkDark = FilmColor.rgb(0x6A422C)
    static let skin = FilmColor.rgb(0xFFB37E)
    static let skinShade = FilmColor.rgb(0xE48C5D)
    static let skinLight = FilmColor.rgb(0xFFC79B)
    static let hair = FilmColor.rgb(0x43241D)
    static let hat = FilmColor.rgb(0xEF4528)
    static let hatShade = FilmColor.rgb(0xBF301A)
    static let hatLight = FilmColor.rgb(0xFF6D4C)
    static let jacket = FilmColor.rgb(0xFFC02A)
    static let jacketShade = FilmColor.rgb(0xDC9615)
    static let jacketLight = FilmColor.rgb(0xFFD965)
    static let trousers = FilmColor.rgb(0x1B3142)
    static let trousersShade = FilmColor.rgb(0x101F2B)
    static let backpack = FilmColor.rgb(0x1E6C6F)
    static let backpackDark = FilmColor.rgb(0x144F53)
    static let backpackLight = FilmColor.rgb(0x3D8F8E)
    static let eye = FilmColor.rgb(0x172A31)
    static let blush = FilmColor.rgb(0xFF8B6B)
}

enum FilmDraw {
    static func fillEllipse(_ ctx: CGContext, x: CGFloat, y: CGFloat, rx: CGFloat, ry: CGFloat, color: CGColor) {
        guard rx > 0.01, ry > 0.01 else { return }
        ctx.setFillColor(color)
        ctx.fillEllipse(in: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
    }

    static func path(from a: CGPoint, to b: CGPoint) -> CGPath {
        let p = CGMutablePath()
        p.move(to: a)
        p.addLine(to: b)
        return p
    }

    static func strokeLine(_ ctx: CGContext, from a: CGPoint, to b: CGPoint, width: CGFloat,
                           color: CGColor, cap: CGLineCap = .round) {
        guard width > 0.01 else { return }
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(cap)
        ctx.setLineJoin(.round)
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.strokePath()
    }

    static func strokePolyline(_ ctx: CGContext, points: [CGPoint], width: CGFloat, color: CGColor, closed: Bool = false) {
        guard let first = points.first, points.count > 1 else { return }
        ctx.setStrokeColor(color)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: first)
        for p in points.dropFirst() { ctx.addLine(to: p) }
        if closed { ctx.closePath() }
        ctx.strokePath()
    }

    static func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: min(radius, rect.width / 2), cornerHeight: min(radius, rect.height / 2), transform: nil)
    }

    static func fillLinearGradient(_ ctx: CGContext, path: CGPath, colors: [CGColor], locations: [CGFloat],
                                   start: CGPoint, end: CGPoint) {
        guard colors.count >= 2 else { return }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) else {
            ctx.restoreGState()
            return
        }
        ctx.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }

    static func fillRadialGradient(_ ctx: CGContext, center: CGPoint, radius: CGFloat, colors: [CGColor],
                                   locations: [CGFloat], startRadius: CGFloat = 0) {
        guard colors.count >= 2, radius > 0.01 else { return }
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: locations) else { return }
        ctx.drawRadialGradient(gradient, startCenter: center, startRadius: startRadius,
                               endCenter: center, endRadius: radius, options: [])
    }
}

enum FilmText {
    static let serifBold = "STSongti-SC-Bold"
    static let serif = "STSongti-SC-Regular"
    static let sansSemi = "PingFangSC-Semibold"
    static let sansMedium = "PingFangSC-Medium"
    static let sansRegular = "PingFangSC-Regular"
    static let numberSemi = "AvenirNext-DemiBold"

    static func font(_ name: String, _ size: CGFloat) -> CTFont {
        CTFontCreateWithName(name as CFString, size, nil)
    }

    static func line(_ string: String, fontName: String, size: CGFloat, color: CGColor,
                     tracking: CGFloat = 0) -> (CTLine, CGFloat, CGFloat, CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font(fontName, size),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): tracking
        ]
        let attributed = NSAttributedString(string: string, attributes: attrs)
        let ctLine = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))
        return (ctLine, width, ascent, descent)
    }

    /// Draws on a y-down design canvas: baseline is the distance from the top.
    static func draw(_ string: String, fontName: String, size: CGFloat, color: CGColor,
                     in ctx: CGContext, centerX: CGFloat? = nil, leftX: CGFloat? = nil,
                     baseline: CGFloat, maxWidth: CGFloat? = nil, alpha: CGFloat = 1,
                     tracking: CGFloat = 0) {
        guard !string.isEmpty, alpha > 0.004 else { return }
        var drawSize = size
        var built = line(string, fontName: fontName, size: drawSize, color: color, tracking: tracking)
        if let maxWidth, built.1 > maxWidth, built.1 > 0 {
            drawSize = max(12, drawSize * maxWidth / built.1)
            built = line(string, fontName: fontName, size: drawSize, color: color, tracking: tracking * drawSize / size)
        }
        let x: CGFloat
        if let centerX { x = centerX - built.1 / 2 } else { x = leftX ?? 0 }
        ctx.saveGState()
        ctx.setAlpha(alpha)
        ctx.translateBy(x: x, y: baseline)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(built.0, ctx)
        ctx.restoreGState()
    }
}
