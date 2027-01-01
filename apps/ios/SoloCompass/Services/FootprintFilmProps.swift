import CoreGraphics
import Foundation

enum FilmPropKind: Equatable {
    case tree(seed: UInt64, size: Double)
    case flower(color: Int, size: Double, sway: Double)
    case grass(size: Double, sway: Double)
    case cafeCup(scale: Double)
    case bench(heading: Double)
    case pin(start: Bool)
    case marker(hasCup: Bool, pulse: Double)
}

struct FilmWorldProp {
    let kind: FilmPropKind
    let position: FilmV3
}

enum FilmPropsDrawing {
    private static func paletteLeaf(_ index: Int) -> CGColor {
        switch index % 4 {
        case 0: FilmPalette.leafDeep
        case 1: FilmPalette.leafMid
        case 2: FilmPalette.leafLight
        default: FilmPalette.leafLime
        }
    }

    private static func paletteFlower(_ index: Int) -> CGColor {
        switch index % 4 {
        case 0: FilmPalette.cream
        case 1: FilmPalette.coralLight
        case 2: FilmPalette.gold
        default: FilmPalette.skinLight
        }
    }

    private static func ringPoints(_ camera: FilmProjection, center: FilmV3, u: FilmV3, v: FilmV3,
                                   radius: Double, segments: Int = 24) -> [CGPoint] {
        var points: [CGPoint] = []
        for i in 0..<segments {
            let a = Double(i) / Double(segments) * 2 * Double.pi
            let p = center + u * (cos(a) * radius) + v * (sin(a) * radius)
            if let q = camera.project(p) { points.append(q.point) }
        }
        return points
    }

    static func draw(_ prop: FilmWorldProp, in ctx: CGContext, camera: FilmProjection, time: Double) {
        switch prop.kind {
        case .tree(let seed, let size):
            drawTree(prop.position, seed: seed, size: size, in: ctx, camera: camera, time: time)
        case .flower(let color, let size, let sway):
            drawFlower(prop.position, color: color, size: size, sway: sway, in: ctx, camera: camera, time: time)
        case .grass(let size, let sway):
            drawGrass(prop.position, size: size, sway: sway, in: ctx, camera: camera, time: time)
        case .cafeCup(let scale):
            drawCafeCup(prop.position, scale: scale, in: ctx, camera: camera, time: time)
        case .bench(let heading):
            drawBench(prop.position, heading: heading, in: ctx, camera: camera)
        case .pin(let start):
            drawPin(prop.position, start: start, in: ctx, camera: camera)
        case .marker(let hasCup, let pulse):
            drawMarker(prop.position, hasCup: hasCup, pulse: pulse, in: ctx, camera: camera, time: time)
        }
    }

    private static func drawTree(_ pos: FilmV3, seed: UInt64, size: Double, in ctx: CGContext,
                                 camera: FilmProjection, time: Double) {
        guard let base = camera.project(pos) else { return }
        let scale = base.scale
        let sway = sin(time * 0.65 + Double(seed % 31) * 0.21) * 0.035
        let height = 2.6 * size
        let trunkTop = pos + FilmV3(x: sway * 0.3, y: height * 0.48, z: 0)
        guard let tp = camera.project(trunkTop) else { return }
        // Soft ground shadow.
        FilmDraw.fillEllipse(ctx, x: base.x + CGFloat(0.18 * scale), y: base.y + CGFloat(0.02 * scale),
                             rx: CGFloat(0.62 * size * scale), ry: CGFloat(0.18 * size * scale),
                             color: FilmColor.rgb(0x1B3A32, alpha: 0.10))
        FilmDraw.strokeLine(ctx, from: base.point, to: tp.point, width: CGFloat(0.15 * size * scale), color: FilmPalette.trunkDark)
        FilmDraw.strokeLine(ctx, from: CGPoint(x: base.x - CGFloat(0.035 * scale), y: base.y),
                            to: CGPoint(x: tp.x - CGFloat(0.035 * scale), y: tp.y),
                            width: CGFloat(0.07 * size * scale), color: FilmPalette.trunk)
        let leafMain = paletteLeaf(Int(seed % 4))
        let leafDark = paletteLeaf(Int(seed % 4) + 1)
        let leafLight = paletteLeaf(Int(seed % 4) + 2)
        let blobs: [(Double, Double, Double, Double)] = [
            (0.0, 0.78, 0.95, 0.74),
            (-0.52, 0.66, 0.66, 0.55),
            (0.56, 0.64, 0.68, 0.54),
            (0.12, 1.02, 0.62, 0.52)
        ]
        for (index, b) in blobs.enumerated() {
            let center = pos + FilmV3(x: (b.0 + sway * (0.4 + b.1)) * size, y: b.1 * height, z: 0)
            guard let cp = camera.project(center) else { continue }
            let rx = CGFloat(b.2 * size * cp.scale)
            let ry = CGFloat(b.3 * size * cp.scale)
            let color = index == 0 ? leafMain : (index == 1 ? leafDark : (index == 2 ? leafMain : leafLight))
            // Soft back shade.
            FilmDraw.fillEllipse(ctx, x: cp.x + rx * 0.10, y: cp.y + ry * 0.16, rx: rx, ry: ry,
                                 color: FilmColor.mix(color, FilmPalette.deepInk, 0.28))
            FilmDraw.fillEllipse(ctx, x: cp.x, y: cp.y, rx: rx, ry: ry, color: color)
            FilmDraw.fillEllipse(ctx, x: cp.x - rx * 0.28, y: cp.y - ry * 0.32, rx: rx * 0.52, ry: ry * 0.4,
                                 color: FilmColor.withAlpha(FilmColor.mix(color, FilmPalette.cream, 0.35), 0.55))
        }
    }

    private static func drawFlower(_ pos: FilmV3, color: Int, size: Double, sway: Double,
                                   in ctx: CGContext, camera: FilmProjection, time: Double) {
        let tipOffset = sin(time * 1.15 + sway * 5.0) * 0.045 * size
        let height = 0.62 * size
        let top = pos + FilmV3(x: tipOffset + sin(sway * 1.7) * 0.04 * size, y: height, z: 0)
        guard let bp = camera.project(pos), let tp = camera.project(top) else { return }
        let scale = tp.scale
        // Stem.
        let stemPath = CGMutablePath()
        stemPath.move(to: bp.point)
        let ctrl = CGPoint(x: (bp.x + tp.x) / 2 + CGFloat(sin(sway * 5.0) * 0.035 * scale),
                           y: (bp.y + tp.y) / 2)
        stemPath.addQuadCurve(to: tp.point, control: ctrl)
        ctx.setStrokeColor(FilmPalette.leafDeep)
        ctx.setLineWidth(CGFloat(0.026 * scale * size))
        ctx.setLineCap(.round)
        ctx.addPath(stemPath)
        ctx.strokePath()
        // Leaves.
        let leafWorld = pos + FilmV3(x: tipOffset * 0.4 + 0.1 * size, y: height * 0.42, z: 0)
        if let lp = camera.project(leafWorld) {
            ctx.saveGState()
            ctx.translateBy(x: lp.x, y: lp.y)
            ctx.rotate(by: -0.55 + CGFloat(sin(sway * 3.0)) * 0.35)
            FilmDraw.fillEllipse(ctx, x: 0, y: 0, rx: CGFloat(0.105 * size * lp.scale), ry: CGFloat(0.045 * size * lp.scale),
                                 color: FilmPalette.leafLight)
            ctx.restoreGState()
        }
        let head = camera.project(top + FilmV3(x: 0, y: 0.02, z: 0)) ?? tp
        let headScale = head.scale
        let petal = paletteFlower(color)
        let radius = CGFloat(0.105 * size * headScale)
        let angleBase = CGFloat(sway * 1.4) + CGFloat(time * 0.25)
        // Petals fan around a head that faces the camera.
        for i in 0..<6 {
            let a = angleBase + CGFloat(i) * CGFloat.pi / 3
            let px = head.x + cos(a) * radius * 0.95
            let py = head.y + sin(a) * radius * 0.8 - radius * 0.18
            FilmDraw.fillEllipse(ctx, x: px, y: py, rx: radius * 0.62, ry: radius * 0.52,
                                 color: FilmColor.mix(petal, FilmPalette.skinShade, 0.08))
            FilmDraw.fillEllipse(ctx, x: px - radius * 0.08, y: py - radius * 0.10, rx: radius * 0.48, ry: radius * 0.38,
                                 color: FilmColor.withAlpha(petal, 0.95))
        }
        FilmDraw.fillEllipse(ctx, x: head.x, y: head.y - radius * 0.18, rx: radius * 0.42, ry: radius * 0.36,
                             color: FilmPalette.goldDeep)
        FilmDraw.fillEllipse(ctx, x: head.x - radius * 0.08, y: head.y - radius * 0.24, rx: radius * 0.22, ry: radius * 0.18,
                             color: FilmPalette.gold)
    }

    private static func drawGrass(_ pos: FilmV3, size: Double, sway: Double, in ctx: CGContext,
                                  camera: FilmProjection, time: Double) {
        guard let base = camera.project(pos) else { return }
        let scale = base.scale
        let bend = sin(time * 1.0 + sway * 4.0) * 0.06
        for i in 0..<4 {
            let offset = (Double(i) - 1.5) * 0.09 * size
            let height = (0.34 + 0.16 * Double((i * 7) % 3)) * size
            let top = pos + FilmV3(x: offset + bend + Double(i) * 0.02, y: height, z: 0)
            guard let tp = camera.project(top) else { continue }
            let path = CGMutablePath()
            path.move(to: CGPoint(x: base.x + CGFloat(offset * scale), y: base.y))
            path.addQuadCurve(to: tp.point, control: CGPoint(x: (base.x + tp.x) / 2 + CGFloat(bend * 0.8 * scale), y: (base.y + tp.y) / 2))
            ctx.setStrokeColor(i % 2 == 0 ? FilmPalette.leafLight : FilmPalette.leafMid)
            ctx.setLineWidth(CGFloat(0.030 * size * scale))
            ctx.setLineCap(.round)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    private static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 2 else { return points }
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2, cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 { lower.removeLast() }
            lower.append(p)
        }
        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2, cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 { upper.removeLast() }
            upper.append(p)
        }
        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    private static func drawCafeCup(_ pos: FilmV3, scale: Double, in ctx: CGContext,
                                    camera: FilmProjection, time: Double) {
        guard scale > 0.01 else { return }
        // The cup leans gently toward the camera for a friendly silhouette.
        let toCamera = FilmV3(x: camera.position.x - pos.x, y: 0, z: camera.position.z - pos.z).normalized
        let side = camera.right.horizontal
        let tilt = 0.34
        let upAxis = (FilmV3.up * cos(tilt) + toCamera * sin(tilt)).normalized
        let baseCenter = pos + FilmV3(x: 0, y: 0.12 * scale, z: 0)
        let cupHeight = 1.32 * scale
        let ringU = side
        let ringV = upAxis.cross(side).normalized
        let topCenter = baseCenter + upAxis * cupHeight
        guard let baseP = camera.project(baseCenter) else { return }

        func loft(_ from: FilmV3, _ fromRadius: Double, _ to: FilmV3, _ toRadius: Double,
                  colors: [CGColor], start: CGPoint? = nil, end: CGPoint? = nil) -> [CGPoint] {
            let a = ringPoints(camera, center: from, u: ringU, v: ringV, radius: fromRadius, segments: 26)
            let b = ringPoints(camera, center: to, u: ringU, v: ringV, radius: toRadius, segments: 26)
            let hull = convexHull(a + b)
            guard hull.count > 2 else { return [] }
            let path = CGMutablePath()
            path.addLines(between: hull)
            path.closeSubpath()
            let all = hull
            let minX = all.map(\.x).min() ?? baseP.x
            let maxX = all.map(\.x).max() ?? baseP.x
            let minY = all.map(\.y).min() ?? baseP.y
            let maxY = all.map(\.y).max() ?? baseP.y
            FilmDraw.fillLinearGradient(ctx, path: path, colors: colors,
                                        locations: colors.count == 2 ? [0, 1] : [0, 0.55, 1],
                                        start: start ?? CGPoint(x: minX, y: minY),
                                        end: end ?? CGPoint(x: maxX, y: maxY))
            return hull
        }

        // Saucer.
        let saucerCenter = baseCenter - upAxis * (0.02 * scale)
        let saucerRing = ringPoints(camera, center: saucerCenter, u: toCamera, v: side,
                                    radius: 1.12 * scale, segments: 28)
        let saucerLift = ringPoints(camera, center: saucerCenter + upAxis * (0.06 * scale), u: toCamera, v: side,
                                    radius: 1.02 * scale, segments: 28)
        let saucerHull = convexHull(saucerRing + saucerLift)
        if saucerHull.count > 2 {
            let path = CGMutablePath()
            path.addLines(between: saucerHull)
            path.closeSubpath()
            let minX = saucerHull.map(\.x).min() ?? baseP.x
            let maxX = saucerHull.map(\.x).max() ?? baseP.x
            let minY = saucerHull.map(\.y).min() ?? baseP.y
            let maxY = saucerHull.map(\.y).max() ?? baseP.y
            FilmDraw.fillLinearGradient(ctx, path: path,
                                        colors: [FilmPalette.cream, FilmColor.rgb(0xE9D6B4), FilmColor.rgb(0xD9C19B)],
                                        locations: [0, 0.55, 1],
                                        start: CGPoint(x: minX, y: minY), end: CGPoint(x: maxX, y: maxY))
        }

        // Cup body: a convex loft from the narrow base to the wide rim.
        _ = loft(baseCenter + upAxis * (0.10 * scale), 0.62 * scale,
                 topCenter, 0.88 * scale,
                 colors: [FilmPalette.cream, FilmColor.rgb(0xF5E7CA), FilmColor.rgb(0xDCC49D)])
        // Rounded base lip.
        let baseRing = ringPoints(camera, center: baseCenter + upAxis * (0.12 * scale), u: ringU, v: ringV,
                                  radius: 0.64 * scale, segments: 24)
        if baseRing.count > 3 {
            let hull = convexHull(baseRing)
            if hull.count > 2 {
                let path = CGMutablePath()
                path.addLines(between: hull)
                path.closeSubpath()
                ctx.setFillColor(FilmColor.rgb(0xE5D0AC))
                ctx.addPath(path)
                ctx.fillPath()
            }
        }
        // Coral band around the middle.
        let bandLow = baseCenter + upAxis * (cupHeight * 0.46)
        let bandHigh = baseCenter + upAxis * (cupHeight * 0.64)
        _ = loft(bandLow, 0.745 * scale, bandHigh, 0.795 * scale,
                 colors: [FilmPalette.coralDark, FilmPalette.coral])
        // Handle ring on the right side.
        let handleCenter = baseCenter + upAxis * (cupHeight * 0.52) + side * (0.86 * scale)
        let handlePoints = ringPoints(camera, center: handleCenter, u: side, v: upAxis,
                                      radius: 0.36 * scale, segments: 22)
        if handlePoints.count > 3 {
            let pts = handlePoints + [handlePoints[0]]
            FilmDraw.strokePolyline(ctx, points: pts, width: CGFloat(0.16 * scale * baseP.scale),
                                    color: FilmColor.rgb(0xE3CBA4))
            FilmDraw.strokePolyline(ctx, points: pts, width: CGFloat(0.085 * scale * baseP.scale),
                                    color: FilmPalette.cream)
        }

        // Soft vertical highlight on the front of the cup.
        if let h1 = camera.project(baseCenter + toCamera * (0.62 * scale) + upAxis * (0.30 * scale) - side * (0.28 * scale)),
           let h2 = camera.project(topCenter + toCamera * (0.80 * scale) - upAxis * (0.10 * scale) - side * (0.40 * scale)) {
            let w = CGFloat(0.16 * scale * ((h1.scale + h2.scale) * 0.5))
            FilmDraw.strokeLine(ctx, from: h1.point, to: h2.point, width: w,
                                color: FilmColor.rgb(0xFFFBF2, alpha: 0.42))
        }
        // Rim and coffee surface.
        let topRing = ringPoints(camera, center: topCenter, u: ringU, v: ringV, radius: 0.88 * scale, segments: 26)
        if topRing.count > 3 {
            let rimPath = CGMutablePath()
            rimPath.addLines(between: topRing)
            rimPath.closeSubpath()
            ctx.setFillColor(FilmPalette.cream)
            ctx.addPath(rimPath)
            ctx.fillPath()
        }
        let coffeeRing = ringPoints(camera, center: topCenter, u: ringU, v: ringV, radius: 0.73 * scale, segments: 24)
        if coffeeRing.count > 3 {
            let coffee = CGMutablePath()
            coffee.addLines(between: coffeeRing)
            coffee.closeSubpath()
            let minY = coffeeRing.map(\.y).min() ?? baseP.y
            let maxY = coffeeRing.map(\.y).max() ?? baseP.y
            FilmDraw.fillLinearGradient(ctx, path: coffee,
                                        colors: [FilmColor.rgb(0xA3623C), FilmColor.rgb(0x6C391F)],
                                        locations: [0, 1],
                                        start: CGPoint(x: baseP.x, y: minY), end: CGPoint(x: baseP.x, y: maxY))
        }
        // Heart latte art.
        if let topP = camera.project(topCenter) {
            let rpx = CGFloat(0.50 * scale * topP.scale)
            ctx.saveGState()
            ctx.translateBy(x: topP.x, y: topP.y)
            ctx.scaleBy(x: 1.0, y: 0.38)
            let heart = CGMutablePath()
            heart.move(to: CGPoint(x: 0, y: rpx * 0.55))
            heart.addCurve(to: CGPoint(x: -rpx, y: -rpx * 0.10),
                           control1: CGPoint(x: rpx * 0.55, y: rpx * 0.10),
                           control2: CGPoint(x: -rpx * 0.25, y: -rpx * 0.95))
            heart.addCurve(to: CGPoint(x: 0, y: rpx * 0.55),
                           control1: CGPoint(x: rpx * 0.25, y: -rpx * 0.95),
                           control2: CGPoint(x: -rpx * 0.55, y: rpx * 0.10))
            heart.closeSubpath()
            ctx.setFillColor(FilmColor.rgb(0xFFE1A8))
            ctx.addPath(heart)
            ctx.fillPath()
            ctx.restoreGState()
        }
        // Steam puffs rising from the giant cup.
        let steamBase = topCenter + upAxis * 0.06
        for i in 0..<5 {
            let phase = (time * 0.36 + Double(i) * 0.2).truncatingRemainder(dividingBy: 1)
            let rise = Double(phase) * 1.15 * scale
            let sideShift = sin(phase * 5.2 + Double(i) * 1.7) * 0.20 * scale
            let p = steamBase + upAxis * rise + side * sideShift + toCamera * (Double(i % 2) * 0.08)
            guard let pp = camera.project(p) else { continue }
            let alpha = sin(Double.pi * phase) * 0.46
            let r = CGFloat((0.14 + 0.13 * phase) * scale * pp.scale)
            FilmDraw.fillEllipse(ctx, x: pp.x, y: pp.y, rx: r, ry: r * 0.92,
                                 color: FilmColor.rgb(0xFFF8EA, alpha: alpha))
            FilmDraw.fillEllipse(ctx, x: pp.x - r * 0.22, y: pp.y - r * 0.18, rx: r * 0.55, ry: r * 0.5,
                                 color: FilmColor.rgb(0xFFFFFF, alpha: alpha * 0.55))
        }
    }

    private static func topCenterPoint(_ camera: FilmProjection, _ center: FilmV3, fallback: CGPoint) -> CGPoint {
        camera.project(center)?.point ?? fallback
    }

    private static func drawBench(_ pos: FilmV3, heading: Double, in ctx: CGContext, camera: FilmProjection) {
        let f = FilmV3(x: cos(heading), y: 0, z: sin(heading))
        let r = FilmV3(x: -sin(heading), y: 0, z: cos(heading))
        let seatHeight = 0.50
        let halfWidth = 0.75
        let halfDepth = 0.24
        func p(_ x: Double, _ y: Double, _ z: Double) -> CGPoint? {
            camera.project(pos + r * x + f * z + FilmV3.up * y)?.point
        }
        // Legs.
        for (x, z) in [(-halfWidth * 0.82, -halfDepth), (halfWidth * 0.82, -halfDepth),
                       (-halfWidth * 0.82, halfDepth), (halfWidth * 0.82, halfDepth)] {
            if let a = p(x, 0, z), let b = p(x, seatHeight, z) {
                FilmDraw.strokeLine(ctx, from: a, to: b, width: CGFloat(0.075 * (camera.project(pos + r * x + f * z)?.scale ?? 100)),
                                    color: FilmPalette.trunkDark)
            }
        }
        // Seat slats.
        for z in [-halfDepth, 0, halfDepth] {
            if let a = p(-halfWidth, seatHeight, z), let b = p(halfWidth, seatHeight, z) {
                let scale = camera.project(pos + f * z + FilmV3.up * seatHeight)?.scale ?? 100
                FilmDraw.strokeLine(ctx, from: a, to: b, width: CGFloat(0.10 * scale), color: FilmPalette.trunk)
                FilmDraw.strokeLine(ctx, from: CGPoint(x: a.x, y: a.y - CGFloat(0.02 * scale)),
                                    to: CGPoint(x: b.x, y: b.y - CGFloat(0.02 * scale)),
                                    width: CGFloat(0.035 * scale), color: FilmColor.withAlpha(FilmPalette.gold, 0.55))
            }
        }
        // Backrest.
        for x in [-halfWidth * 0.82, halfWidth * 0.82] {
            if let a = p(x, seatHeight, -halfDepth), let b = p(x, 1.02, -halfDepth) {
                FilmDraw.strokeLine(ctx, from: a, to: b, width: CGFloat(0.075 * (camera.project(pos + r * x)?.scale ?? 100)),
                                    color: FilmPalette.trunkDark)
            }
        }
        for y in [0.78, 0.96] {
            if let a = p(-halfWidth, y, -halfDepth), let b = p(halfWidth, y, -halfDepth) {
                let scale = camera.project(pos + FilmV3.up * y)?.scale ?? 100
                FilmDraw.strokeLine(ctx, from: a, to: b, width: CGFloat(0.095 * scale), color: FilmPalette.trunk)
                FilmDraw.strokeLine(ctx, from: CGPoint(x: a.x, y: a.y - CGFloat(0.02 * scale)),
                                    to: CGPoint(x: b.x, y: b.y - CGFloat(0.02 * scale)),
                                    width: CGFloat(0.035 * scale), color: FilmColor.withAlpha(FilmPalette.gold, 0.5))
            }
        }
    }

    private static func drawPin(_ pos: FilmV3, start: Bool, in ctx: CGContext, camera: FilmProjection) {
        guard let base = camera.project(pos) else { return }
        let scale = base.scale
        let height = 0.42
        let topPos = pos + FilmV3(x: 0, y: height, z: 0)
        guard let top = camera.project(topPos) else { return }
        FilmDraw.strokeLine(ctx, from: base.point, to: top.point, width: CGFloat(0.045 * scale), color: FilmPalette.cream)
        let r = CGFloat(0.185 * top.scale)
        FilmDraw.fillEllipse(ctx, x: top.x + r * 0.1, y: top.y + r * 0.22, rx: r, ry: r, color: FilmColor.rgb(0x1B3A32, alpha: 0.18))
        FilmDraw.fillEllipse(ctx, x: top.x, y: top.y, rx: r, ry: r, color: FilmPalette.cream)
        FilmDraw.fillEllipse(ctx, x: top.x, y: top.y, rx: r * 0.62, ry: r * 0.62, color: start ? FilmPalette.coral : FilmPalette.ink)
        FilmDraw.fillEllipse(ctx, x: top.x - r * 0.15, y: top.y - r * 0.18, rx: r * 0.2, ry: r * 0.2,
                             color: FilmColor.rgb(0xFFFFFF, alpha: 0.65))
    }

    private static func drawMarker(_ pos: FilmV3, hasCup: Bool, pulse: Double, in ctx: CGContext,
                                   camera: FilmProjection, time: Double) {
        let ring = ringPoints(camera, center: pos + FilmV3(x: 0, y: 0.025, z: 0),
                              u: FilmV3(x: 1, y: 0, z: 0), v: FilmV3(x: 0, y: 0, z: 1),
                              radius: 0.42, segments: 28)
        if ring.count > 3 {
            let path = CGMutablePath()
            path.addLines(between: ring)
            path.closeSubpath()
            FilmDraw.fillLinearGradient(ctx, path: path,
                                        colors: [FilmPalette.cream, FilmPalette.gold],
                                        locations: [0, 1],
                                        start: CGPoint(x: ring[0].x - 20, y: ring[0].y - 20),
                                        end: CGPoint(x: ring[0].x + 30, y: ring[0].y + 30))
            FilmDraw.strokePolyline(ctx, points: ring + [ring[0]], width: 7, color: FilmPalette.coral)
        }
        let pulseRadius = 0.42 + 0.42 * Double(pulse)
        let pulseRing = ringPoints(camera, center: pos + FilmV3(x: 0, y: 0.02, z: 0),
                                   u: FilmV3(x: 1, y: 0, z: 0), v: FilmV3(x: 0, y: 0, z: 1),
                                   radius: pulseRadius, segments: 28)
        if pulseRing.count > 3 {
            FilmDraw.strokePolyline(ctx, points: pulseRing + [pulseRing[0]], width: 3,
                                    color: FilmColor.withAlpha(FilmPalette.coralLight, CGFloat(1 - pulse) * 0.6))
        }
        // A little signpost rising from the ring.
        guard let base = camera.project(pos + FilmV3(x: 0, y: 0.1, z: 0)) else { return }
        let signTop = pos + FilmV3(x: 0, y: 1.15, z: 0)
        guard let top = camera.project(signTop) else { return }
        let scale = top.scale
        FilmDraw.strokeLine(ctx, from: base.point, to: top.point, width: CGFloat(0.065 * scale), color: FilmPalette.ink)
        let boardW = CGFloat(0.82 * scale), boardH = CGFloat(0.58 * scale)
        let board = CGRect(x: top.x - boardW / 2, y: top.y - boardH * 0.9, width: boardW, height: boardH)
        let boardPath = FilmDraw.roundedRect(board, radius: boardH * 0.3)
        FilmDraw.fillLinearGradient(ctx, path: boardPath,
                                    colors: [FilmPalette.cream, FilmColor.rgb(0xF7E6BF)],
                                    locations: [0, 1],
                                    start: CGPoint(x: board.minX, y: board.minY),
                                    end: CGPoint(x: board.maxX, y: board.maxY))
        FilmDraw.strokePolyline(ctx, points: [
            CGPoint(x: board.minX + boardH * 0.3, y: board.minY),
            CGPoint(x: board.maxX - boardH * 0.3, y: board.minY),
            CGPoint(x: board.maxX, y: board.minY + boardH * 0.3),
            CGPoint(x: board.maxX, y: board.maxY - boardH * 0.3),
            CGPoint(x: board.maxX - boardH * 0.3, y: board.maxY),
            CGPoint(x: board.minX + boardH * 0.3, y: board.maxY),
            CGPoint(x: board.minX, y: board.maxY - boardH * 0.3),
            CGPoint(x: board.minX, y: board.minY + boardH * 0.3),
            CGPoint(x: board.minX + boardH * 0.3, y: board.minY)
        ], width: 4, color: FilmPalette.coral)
        if hasCup {
            // A tiny cup icon: saucer, bowl and steam strokes.
            let cx = board.midX, cy = board.midY + boardH * 0.05
            let w = boardW * 0.34
            FilmDraw.fillEllipse(ctx, x: cx, y: cy + w * 0.26, rx: w * 0.62, ry: w * 0.15, color: FilmPalette.coral)
            let bowl = CGMutablePath()
            bowl.move(to: CGPoint(x: cx - w * 0.42, y: cy - w * 0.08))
            bowl.addLine(to: CGPoint(x: cx + w * 0.42, y: cy - w * 0.08))
            bowl.addQuadCurve(to: CGPoint(x: cx - w * 0.30, y: cy + w * 0.26), control: CGPoint(x: cx + w * 0.26, y: cy + w * 0.26))
            bowl.addQuadCurve(to: CGPoint(x: cx - w * 0.42, y: cy - w * 0.08), control: CGPoint(x: cx - w * 0.30, y: cy + w * 0.26))
            ctx.setFillColor(FilmPalette.ink)
            ctx.addPath(bowl)
            ctx.fillPath()
            let handle = CGMutablePath()
            handle.addEllipse(in: CGRect(x: cx + w * 0.32, y: cy - w * 0.02, width: w * 0.28, height: w * 0.24))
            ctx.setStrokeColor(FilmPalette.ink)
            ctx.setLineWidth(4)
            ctx.addPath(handle)
            ctx.strokePath()
            for i in -1...1 {
                let steam = CGMutablePath()
                let x = cx + CGFloat(i) * w * 0.20
                steam.move(to: CGPoint(x: x, y: cy - w * 0.18))
                steam.addQuadCurve(to: CGPoint(x: x + CGFloat(i) * 2, y: cy - w * 0.44),
                                   control: CGPoint(x: x - 4, y: cy - w * 0.32))
                ctx.setStrokeColor(FilmColor.withAlpha(FilmPalette.ink, 0.7))
                ctx.setLineWidth(3)
                ctx.addPath(steam)
                ctx.strokePath()
            }
        } else {
            let cx = board.midX, cy = board.midY
            FilmDraw.fillEllipse(ctx, x: cx, y: cy, rx: boardH * 0.22, ry: boardH * 0.22, color: FilmPalette.coral)
            FilmDraw.fillEllipse(ctx, x: cx - boardH * 0.06, y: cy - boardH * 0.07, rx: boardH * 0.07, ry: boardH * 0.07,
                                 color: FilmColor.rgb(0xFFFFFF, alpha: 0.7))
        }
    }
}
