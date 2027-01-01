import CoreGraphics
import Foundation

enum FilmActorDrawing {
    private static func mixWhite(_ color: CGColor, _ amount: CGFloat) -> CGColor {
        FilmColor.mix(color, FilmColor.rgb(0xFFFFFF), amount)
    }
    private static func mixBlack(_ color: CGColor, _ amount: CGFloat) -> CGColor {
        FilmColor.mix(color, FilmColor.rgb(0x102322), amount)
    }

    private static func limb(_ ctx: CGContext, a: CGPoint, b: CGPoint, width: CGFloat, color: CGColor,
                             highlight: Bool = true) {
        guard width > 0.2 else { return }
        FilmDraw.strokeLine(ctx, from: a, to: b, width: width, color: color)
        if highlight {
            let off = CGPoint(x: -width * 0.14, y: -width * 0.10)
            FilmDraw.strokeLine(ctx, from: CGPoint(x: a.x + off.x, y: a.y + off.y),
                                to: CGPoint(x: b.x + off.x, y: b.y + off.y),
                                width: width * 0.42, color: FilmColor.withAlpha(mixWhite(color, 0.42), 0.55))
        }
    }

    private static func fillStrokedCapsule(_ ctx: CGContext, a: CGPoint, b: CGPoint, width: CGFloat,
                                           colors: [CGColor]) {
        let minX = min(a.x, b.x) - width * 0.6
        let maxX = max(a.x, b.x) + width * 0.6
        let minY = min(a.y, b.y) - width * 0.6
        let maxY = max(a.y, b.y) + width * 0.6
        ctx.saveGState()
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.setLineWidth(width)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: minX, y: minY), end: CGPoint(x: maxX, y: maxY),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx.restoreGState()
    }

    static func drawShadows(_ frame: FilmActorFrame, in ctx: CGContext, camera: FilmProjection) {
        guard let root = camera.project(frame.root) else { return }
        let scale = root.scale
        let horizontalDistance = max(0.1, hypot(camera.position.x - frame.root.x, camera.position.z - frame.root.z))
        let elevation = max(0.18, min(0.85, sin(atan2(max(0.1, camera.position.y), horizontalDistance))))
        let shadowAlpha: CGFloat = frame.hover > 0.001 ? 0.13 : 0.20
        let rx = CGFloat(0.48 * scale) * (frame.hover > 0.001 ? 0.8 : 1.0)
        let ry = rx * 0.40 * elevation + rx * 0.12
        FilmDraw.fillEllipse(ctx, x: root.x, y: root.y, rx: rx * 1.18, ry: ry * 1.35,
                             color: FilmColor.rgb(0x1B3A32, alpha: shadowAlpha * 0.35))
        FilmDraw.fillEllipse(ctx, x: root.x, y: root.y, rx: rx, ry: ry,
                             color: FilmColor.rgb(0x1B3A32, alpha: shadowAlpha))
        // Foot contact shadows, fading as each foot lifts.
        for (ankle, lift) in [(frame.ankleL, frame.footLiftL), (frame.ankleR, frame.footLiftR)] {
            let ground = FilmV3(x: ankle.x, y: 0.012, z: ankle.z)
            guard let p = camera.project(ground) else { continue }
            let alpha = max(0.08, 0.20 - lift * 0.85)
            FilmDraw.fillEllipse(ctx, x: p.x, y: p.y, rx: CGFloat(0.15 * p.scale),
                                 ry: CGFloat(0.06 * p.scale), color: FilmColor.rgb(0x1B3A32, alpha: alpha))
        }
        if frame.bikeWeight > 0.5 {
            FilmDraw.fillEllipse(ctx, x: root.x, y: root.y, rx: CGFloat(0.85 * scale), ry: ry * 1.05,
                                 color: FilmColor.rgb(0x1B3A32, alpha: 0.13))
        }
    }

    static func drawBike(_ frame: FilmActorFrame, in ctx: CGContext, camera: FilmProjection, time: Double) {
        guard frame.bikeWeight > 0.5 else { return }
        let F = frame.forward
        let U = frame.up
        let R = frame.right
        let root = frame.root
        let rearHub = root + F * -0.55 + U * 0.30
        let frontHub = root + F * 0.55 + U * 0.30
        let wheelRadius = 0.29
        let rotation = frame.input.travelled / max(0.12, wheelRadius)
        for hub in [rearHub, frontHub] {
            var rim: [CGPoint] = []
            for i in 0...24 {
                let a = Double(i) / 24 * 2 * Double.pi
                let p = hub + F * (cos(a) * wheelRadius) + U * (sin(a) * wheelRadius)
                if let proj = camera.project(p) { rim.append(proj.point) }
            }
            if let hp = camera.project(hub) {
                let w = CGFloat(0.055 * hp.scale)
                FilmDraw.strokePolyline(ctx, points: rim, width: w + 2, color: FilmPalette.deepInk)
                FilmDraw.strokePolyline(ctx, points: rim, width: w, color: FilmPalette.cream)
                // Spokes rotate with real travel.
                for k in 0..<4 {
                    let a = rotation + Double(k) * Double.pi / 4
                    let a1 = hub + F * (cos(a) * wheelRadius * 0.88) + U * (sin(a) * wheelRadius * 0.88)
                    let a2 = hub - F * (cos(a) * wheelRadius * 0.88) - U * (sin(a) * wheelRadius * 0.88)
                    if let p1 = camera.project(a1), let p2 = camera.project(a2) {
                        FilmDraw.strokeLine(ctx, from: p1.point, to: p2.point, width: CGFloat(0.012 * hp.scale),
                                            color: FilmColor.withAlpha(FilmPalette.ink, 0.55))
                    }
                }
                FilmDraw.fillEllipse(ctx, x: hp.x, y: hp.y, rx: CGFloat(0.05 * hp.scale), ry: CGFloat(0.05 * hp.scale),
                                     color: FilmPalette.coral)
            }
        }
        let seat = root + F * -0.18 + U * 0.88
        let crank = root + F * 0.02 + U * 0.36
        let headTube = root + F * 0.40 + U * 0.80
        let bars = root + F * 0.36 + U * 0.98
        func tube(_ a: FilmV3, _ b: FilmV3, width: Double, color: CGColor) {
            guard let pa = camera.project(a), let pb = camera.project(b) else { return }
            FilmDraw.strokeLine(ctx, from: pa.point, to: pb.point, width: CGFloat(width * (pa.scale + pb.scale) * 0.5), color: color)
        }
        tube(rearHub, seat, width: 0.045, color: FilmPalette.coral)
        tube(rearHub, crank, width: 0.04, color: FilmPalette.coralDark)
        tube(crank, seat, width: 0.045, color: FilmPalette.coral)
        tube(seat, headTube, width: 0.05, color: FilmPalette.coral)
        tube(crank, headTube, width: 0.045, color: FilmPalette.coralDark)
        tube(headTube, frontHub, width: 0.045, color: FilmPalette.coral)
        tube(headTube, bars, width: 0.045, color: FilmPalette.ink)
        if let pb = camera.project(bars) {
            let barHalf = 0.22
            let left = bars + frame.right * -barHalf
            let right = bars + frame.right * barHalf
            if let pl = camera.project(left), let pr = camera.project(right) {
                FilmDraw.strokeLine(ctx, from: pl.point, to: pr.point, width: CGFloat(0.05 * pb.scale), color: FilmPalette.ink)
            }
        }
        if let ps = camera.project(seat) {
            let a = seat + F * -0.16
            let b = seat + F * 0.14
            if let pa = camera.project(a), let pb = camera.project(b) {
                FilmDraw.strokeLine(ctx, from: pa.point, to: pb.point, width: CGFloat(0.095 * ps.scale), color: FilmPalette.deepInk)
            }
        }
        _ = R
        _ = time
    }

    static func drawDisc(_ frame: FilmActorFrame, in ctx: CGContext, camera: FilmProjection, time: Double) {
        guard frame.discWeight > 0.5 else { return }
        let center = frame.root
        let ringRadius = 0.52
        var outer: [CGPoint] = []
        var inner: [CGPoint] = []
        for i in 0...28 {
            let a = Double(i) / 28 * 2 * Double.pi
            let p1 = center + frame.forward * (cos(a) * ringRadius) + frame.right * (sin(a) * ringRadius) + frame.up * 0.015
            let p2 = center + frame.forward * (cos(a) * ringRadius * 0.78) + frame.right * (sin(a) * ringRadius * 0.78) + frame.up * 0.02
            if let q = camera.project(p1) { outer.append(q.point) }
            if let q = camera.project(p2) { inner.append(q.point) }
        }
        guard let cp = camera.project(center + frame.up * 0.02) else { return }
        let w = CGFloat(0.10 * cp.scale)
        if outer.count > 2 {
            // Fill the disc face.
            let path = CGMutablePath()
            path.addLines(between: outer)
            path.closeSubpath()
            FilmDraw.fillLinearGradient(ctx, path: path,
                                        colors: [FilmPalette.cream, FilmPalette.gold],
                                        locations: [0, 1],
                                        start: CGPoint(x: cp.x - w * 4, y: cp.y - w * 2),
                                        end: CGPoint(x: cp.x + w * 4, y: cp.y + w * 2))
            FilmDraw.strokePolyline(ctx, points: outer, width: w * 1.55, color: FilmPalette.coral)
            FilmDraw.strokePolyline(ctx, points: outer, width: w * 0.65, color: FilmColor.withAlpha(FilmPalette.cream, 0.55))
        }
        if inner.count > 2 {
            FilmDraw.strokePolyline(ctx, points: inner, width: w * 0.42, color: FilmColor.withAlpha(FilmPalette.coral, 0.55))
        }
        // Pulse rings for a neutral travelling marker.
        let pulse = (time * 0.75).truncatingRemainder(dividingBy: 1)
        let pulseRadius = ringRadius * (0.85 + 0.55 * pulse)
        var ring: [CGPoint] = []
        for i in 0...24 {
            let a = Double(i) / 24 * 2 * Double.pi
            let p = center + frame.forward * (cos(a) * pulseRadius) + frame.right * (sin(a) * pulseRadius) + frame.up * 0.01
            if let q = camera.project(p) { ring.append(q.point) }
        }
        FilmDraw.strokePolyline(ctx, points: ring, width: w * 0.4,
                                color: FilmColor.withAlpha(FilmPalette.cream, CGFloat(1 - pulse) * 0.75))
    }

    private static func drawShoe(_ ctx: CGContext, ankle: FilmV3, frame: FilmActorFrame,
                                 camera: FilmProjection, pitch: Double, isRight: Bool) {
        let toeDir = frame.forward * cos(pitch) + frame.up * sin(pitch)
        let bodyLift = frame.up * -0.052
        let heel = ankle - toeDir * 0.048 + bodyLift
        let toe = ankle + toeDir * 0.205 + bodyLift
        guard let ph = camera.project(heel), let pt = camera.project(toe) else { return }
        let scale = (ph.scale + pt.scale) * 0.5
        // Sole.
        let soleOffset = CGPoint(x: 0, y: CGFloat(0.040 * scale))
        let p1 = CGPoint(x: ph.x, y: ph.y + soleOffset.y)
        let p2 = CGPoint(x: pt.x, y: pt.y + soleOffset.y)
        FilmDraw.strokeLine(ctx, from: p1, to: p2, width: CGFloat(0.178 * scale), color: FilmPalette.cream)
        FilmDraw.strokeLine(ctx, from: CGPoint(x: p1.x, y: p1.y + CGFloat(0.014 * scale)),
                            to: CGPoint(x: p2.x, y: p2.y + CGFloat(0.014 * scale)),
                            width: CGFloat(0.055 * scale), color: FilmColor.rgb(0xD9C8A6))
        // Upper.
        FilmDraw.strokeLine(ctx, from: ph.point, to: pt.point, width: CGFloat(0.152 * scale), color: FilmPalette.coral)
        FilmDraw.strokeLine(ctx, from: CGPoint(x: ph.x - CGFloat(0.02 * scale), y: ph.y - CGFloat(0.03 * scale)),
                            to: CGPoint(x: pt.x - CGFloat(0.02 * scale), y: pt.y - CGFloat(0.03 * scale)),
                            width: CGFloat(0.065 * scale), color: FilmColor.withAlpha(FilmPalette.coralLight, 0.85))
        // Laces / toe cap.
        if let mid = camera.project(ankle + toeDir * 0.11 + bodyLift + frame.up * 0.05) {
            FilmDraw.fillEllipse(ctx, x: mid.x, y: mid.y, rx: CGFloat(0.032 * mid.scale), ry: CGFloat(0.022 * mid.scale),
                                 color: FilmColor.withAlpha(FilmPalette.cream, 0.9))
        }
        _ = isRight
    }

    private static func drawBackpack(_ ctx: CGContext, frame: FilmActorFrame, camera: FilmProjection) {
        let center = frame.shoulderCenter - frame.torsoAxis * 0.28 - frame.forward * 0.015
        guard let cp = camera.project(center) else { return }
        let scale = cp.scale
        // Project torso direction to get the pack's screen angle.
        let top = frame.shoulderCenter + frame.torsoAxis * 0.12
        let topP = camera.project(top - frame.forward * 0.15) ?? cp
        let bottomP = camera.project(frame.pelvis - frame.forward * 0.15) ?? cp
        let angle = atan2(topP.y - bottomP.y, topP.x - bottomP.x) - CGFloat.pi / 2
        ctx.saveGState()
        ctx.translateBy(x: cp.x, y: cp.y)
        ctx.rotate(by: angle)
        let w = CGFloat(0.48 * scale), h = CGFloat(0.50 * scale)
        let rect = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        let path = FilmDraw.roundedRect(rect, radius: w * 0.34)
        FilmDraw.fillLinearGradient(ctx, path: path,
                                    colors: [FilmPalette.backpackLight, FilmPalette.backpack, FilmPalette.backpackDark],
                                    locations: [0, 0.45, 1],
                                    start: CGPoint(x: -w / 2, y: -h / 2), end: CGPoint(x: w / 2, y: h / 2))
        // Flap.
        let flap = CGRect(x: -w * 0.42, y: -h * 0.42, width: w * 0.84, height: h * 0.3)
        FilmDraw.fillLinearGradient(ctx, path: FilmDraw.roundedRect(flap, radius: h * 0.13),
                                    colors: [FilmPalette.backpackLight, FilmPalette.backpack],
                                    locations: [0, 1], start: CGPoint(x: -w * 0.4, y: -h * 0.4),
                                    end: CGPoint(x: w * 0.4, y: -h * 0.1))
        // Cream patch.
        let patch = CGRect(x: -w * 0.14, y: h * 0.10, width: w * 0.28, height: h * 0.11)
        ctx.setFillColor(FilmPalette.cream)
        ctx.addPath(FilmDraw.roundedRect(patch, radius: h * 0.04))
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawBackpackIfFront(_ ctx: CGContext, frame: FilmActorFrame, camera: FilmProjection) {
        drawBackpack(ctx, frame: frame, camera: camera)
    }

    private static func drawStraps(_ ctx: CGContext, frame: FilmActorFrame, camera: FilmProjection) {
        for side in [-1.0, 1.0] {
            let a = frame.shoulderCenter + frame.right * (side * 0.21) + frame.forward * 0.17 + frame.up * 0.02
            let b = frame.shoulderCenter + frame.right * (side * 0.25) + frame.forward * 0.18 - frame.up * 0.34
            guard let pa = camera.project(a), let pb = camera.project(b) else { continue }
            let w = CGFloat(0.075 * (pa.scale + pb.scale) / 2)
            FilmDraw.strokeLine(ctx, from: pa.point, to: pb.point, width: w, color: FilmPalette.backpackDark)
            FilmDraw.strokeLine(ctx, from: CGPoint(x: pa.x - w * 0.15, y: pa.y), to: CGPoint(x: pb.x - w * 0.15, y: pb.y),
                                width: w * 0.35, color: FilmColor.withAlpha(FilmPalette.backpackLight, 0.5))
        }
    }

    static func drawActor(_ frame: FilmActorFrame, in ctx: CGContext, camera: FilmProjection, time: Double) {
        guard let pelvisP = camera.project(frame.pelvis),
              let shoulderP = camera.project(frame.shoulderCenter),
              let headP = camera.project(frame.headCenter) else { return }
        let torsoScale = (pelvisP.scale + shoulderP.scale) * 0.5
        let dirToCamHead = (camera.position - frame.headCenter).normalized
        let faceFacing = frame.headF.dot(dirToCamHead)
        let dirToCamBody = (camera.position - frame.shoulderCenter).normalized
        let bodyFacing = frame.forward.dot(dirToCamBody)
        let viewFromBack = bodyFacing < -0.05

        // Legs: farther leg first.
        let depthL = camera.depth(frame.kneeL)
        let depthR = camera.depth(frame.kneeR)
        let legOrder: [(Int, FilmV3, FilmV3, FilmV3, Double, Double)] = depthL >= depthR
            ? [(-1, frame.hipL, frame.kneeL, frame.ankleL, frame.footPitchL, frame.footLiftL),
               (1, frame.hipR, frame.kneeR, frame.ankleR, frame.footPitchR, frame.footLiftR)]
            : [(1, frame.hipR, frame.kneeR, frame.ankleR, frame.footPitchR, frame.footLiftR),
               (-1, frame.hipL, frame.kneeL, frame.ankleL, frame.footPitchL, frame.footLiftL)]
        func drawLeg(_ leg: (Int, FilmV3, FilmV3, FilmV3, Double, Double)) {
            let (side, hip, knee, ankle, pitch, _) = leg
            guard let hp = camera.project(hip), let kp = camera.project(knee), let ap = camera.project(ankle) else { return }
            let far = side == -1 && faceFacing > 0 ? 0.88 : 1.0
            let trouser = far < 1 ? mixBlack(FilmPalette.trousers, 0.08) : FilmPalette.trousers
            // Thigh.
            limb(ctx, a: hp.point, b: kp.point, width: CGFloat(0.175 * (hp.scale + kp.scale) * 0.5), color: trouser)
            // Calf.
            limb(ctx, a: kp.point, b: ap.point, width: CGFloat(0.145 * (kp.scale + ap.scale) * 0.5), color: trouser)
            // Cream cuff.
            let cuffA = knee + (ankle - knee) * 0.84
            if let ca = camera.project(cuffA) {
                FilmDraw.strokeLine(ctx, from: ca.point, to: ap.point, width: CGFloat(0.115 * ap.scale), color: FilmPalette.cream)
            }
            drawShoe(ctx, ankle: ankle, frame: frame, camera: camera, pitch: pitch, isRight: side > 0)
        }
        drawLeg(legOrder[0])

        if !viewFromBack {
            drawBackpackIfFront(ctx, frame: frame, camera: camera)
        }

        // Torso as a rounded jacket block aligned with the spine.
        let torsoVector = CGPoint(x: shoulderP.x - pelvisP.x, y: shoulderP.y - pelvisP.y)
        let torsoLength = max(1, hypot(torsoVector.x, torsoVector.y))
        let torsoAngle = atan2(-torsoVector.x, torsoVector.y)
        let torsoWidth = CGFloat(0.58 * torsoScale)
        let torsoHeight = torsoLength + CGFloat(0.10 * torsoScale)
        ctx.saveGState()
        ctx.translateBy(x: (pelvisP.x + shoulderP.x) / 2, y: (pelvisP.y + shoulderP.y) / 2)
        ctx.rotate(by: torsoAngle)
        let torsoRect = CGRect(x: -torsoWidth / 2, y: -torsoHeight / 2, width: torsoWidth, height: torsoHeight)
        let torsoPath = FilmDraw.roundedRect(torsoRect, radius: torsoWidth * 0.34)
        FilmDraw.fillLinearGradient(ctx, path: torsoPath,
                                    colors: [FilmPalette.jacketLight, FilmPalette.jacket, FilmPalette.jacketShade],
                                    locations: [0, 0.52, 1],
                                    start: CGPoint(x: -torsoWidth / 2, y: -torsoHeight / 2),
                                    end: CGPoint(x: torsoWidth / 2, y: torsoHeight / 2))
        // Hem shadow.
        ctx.setFillColor(FilmColor.withAlpha(FilmPalette.jacketShade, 0.75))
        ctx.addPath(FilmDraw.roundedRect(CGRect(x: -torsoWidth * 0.46, y: torsoHeight / 2 - torsoWidth * 0.16,
                                                width: torsoWidth * 0.92, height: torsoWidth * 0.10),
                                         radius: torsoWidth * 0.05))
        ctx.fillPath()
        // Soft shoulder highlight.
        FilmDraw.fillEllipse(ctx, x: -torsoWidth * 0.18, y: -torsoHeight * 0.26,
                             rx: torsoWidth * 0.22, ry: torsoHeight * 0.15,
                             color: FilmColor.withAlpha(FilmPalette.jacketLight, 0.38))
        ctx.restoreGState()
        // Front details.
        if !viewFromBack || abs(bodyFacing) < 0.35 {
            let frontBias = abs(bodyFacing) < 0.1 ? max(0, bodyFacing) : 1
            let top = frame.shoulderCenter + frame.forward * 0.215 - frame.torsoAxis * 0.06
            let bottom = frame.pelvis + frame.forward * 0.245 + frame.torsoAxis * 0.06
            if let pt = camera.project(top), let pb = camera.project(bottom), frontBias > 0.02 {
                FilmDraw.strokeLine(ctx, from: pt.point, to: pb.point, width: CGFloat(0.036 * (pt.scale + pb.scale) * 0.5),
                                    color: FilmPalette.cream)
                // Collar.
                let collar = frame.shoulderCenter + frame.torsoAxis * 0.05 + frame.forward * 0.10
                if let pc = camera.project(collar) {
                    FilmDraw.fillEllipse(ctx, x: pc.x, y: pc.y, rx: CGFloat(0.18 * pc.scale), ry: CGFloat(0.055 * pc.scale),
                                         color: FilmColor.withAlpha(FilmPalette.jacketShade, 0.7))
                }
            }
            drawStraps(ctx, frame: frame, camera: camera)
        }

        if viewFromBack {
            drawBackpack(ctx, frame: frame, camera: camera)
        }

        drawLeg(legOrder[1])

        // Neck.
        let neckBase = frame.shoulderCenter + frame.torsoAxis * 0.02
        let neckTop = frame.headCenter - frame.headU * 0.20
        if let a = camera.project(neckBase), let b = camera.project(neckTop) {
            limb(ctx, a: a.point, b: b.point, width: CGFloat(0.15 * (a.scale + b.scale) * 0.5), color: FilmPalette.skinShade, highlight: false)
        }

        // Ears.
        for side in [-1.0, 1.0] {
            let ear = frame.headCenter + frame.headR * (side * 0.315) + frame.headU * (-0.01) - frame.headF * 0.02
            if let ep = camera.project(ear) {
                FilmDraw.fillEllipse(ctx, x: ep.x, y: ep.y, rx: CGFloat(0.072 * ep.scale), ry: CGFloat(0.092 * ep.scale),
                                     color: FilmPalette.skinShade)
                FilmDraw.fillEllipse(ctx, x: ep.x - CGFloat(0.008 * ep.scale), y: ep.y - CGFloat(0.01 * ep.scale),
                                     rx: CGFloat(0.045 * ep.scale), ry: CGFloat(0.060 * ep.scale),
                                     color: FilmPalette.skin)
            }
        }

        // Head shape with rotation following the projected head right vector.
        let headScale = headP.scale
        let rightPoint = frame.headCenter + frame.headR * 0.2
        let rightP = camera.project(rightPoint) ?? headP
        var headAngle = atan2(rightP.y - headP.y, rightP.x - headP.x)
        headAngle = headAngle.truncatingRemainder(dividingBy: .pi)
        if headAngle > .pi / 2 { headAngle -= .pi }
        if headAngle < -.pi / 2 { headAngle += .pi }
        let rx = CGFloat(0.335 * headScale)
        let ry = CGFloat(0.305 * headScale)
        ctx.saveGState()
        ctx.translateBy(x: headP.x, y: headP.y)
        ctx.rotate(by: headAngle)
        let headRect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
        let headPath = CGPath(ellipseIn: headRect, transform: nil)
        FilmDraw.fillLinearGradient(ctx, path: headPath,
                                    colors: [FilmPalette.skinLight, FilmPalette.skin, FilmPalette.skinShade],
                                    locations: [0, 0.55, 1],
                                    start: CGPoint(x: -rx, y: -ry), end: CGPoint(x: rx, y: ry))
        // Back-of-head hair if the face is hidden.
        if faceFacing < 0.28 {
            let hairAlpha = CGFloat(min(1, max(0, (0.28 - faceFacing) / 0.4)))
            ctx.saveGState()
            ctx.addPath(headPath)
            ctx.clip()
            let hairRect = CGRect(x: -rx * 1.05, y: -ry * 1.05, width: rx * 2.1, height: ry * 1.45)
            ctx.setFillColor(FilmColor.rgb(0x43241D, alpha: hairAlpha * 0.95))
            ctx.fillEllipse(in: hairRect)
            ctx.restoreGState()
        }
        // Bangs peeking under the hat.
        if faceFacing > 0.15 {
            let bang = CGRect(x: -rx * 0.86, y: -ry * 0.82, width: rx * 1.72, height: ry * 0.38)
            ctx.setFillColor(FilmColor.withAlpha(FilmPalette.hair, CGFloat(min(1, faceFacing)) * 0.9))
            ctx.fillEllipse(in: bang)
        }
        ctx.restoreGState()

        // Soft beanie: dome, folded brim and pompom.
        if let pom = camera.project(frame.headCenter + frame.headU * 0.445 - frame.headF * 0.005) {
            if let hatBase = camera.project(frame.headCenter + frame.headU * 0.265 + frame.headF * 0.005) {
                ctx.saveGState()
                ctx.translateBy(x: hatBase.x, y: hatBase.y)
                ctx.rotate(by: headAngle)
                let rx = CGFloat(0.345 * hatBase.scale)
                let ry = CGFloat(0.162 * hatBase.scale)
                let domeRect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
                let domePath = CGPath(ellipseIn: domeRect, transform: nil)
                FilmDraw.fillLinearGradient(ctx, path: domePath,
                                            colors: [FilmPalette.hatLight, FilmPalette.hat, FilmPalette.hatShade],
                                            locations: [0, 0.52, 1],
                                            start: CGPoint(x: -rx, y: -ry), end: CGPoint(x: rx, y: ry))
                ctx.restoreGState()
            }
            // Folded brim band hugging the head.
            if let brimBase = camera.project(frame.headCenter + frame.headU * 0.125 + frame.headF * 0.025) {
                ctx.saveGState()
                ctx.translateBy(x: brimBase.x, y: brimBase.y)
                ctx.rotate(by: headAngle)
                let brx = CGFloat(0.352 * brimBase.scale)
                let bry = CGFloat(0.058 * brimBase.scale)
                let brimRect = CGRect(x: -brx, y: -bry, width: brx * 2, height: bry * 2)
                let brimPath = CGPath(ellipseIn: brimRect, transform: nil)
                FilmDraw.fillLinearGradient(ctx, path: brimPath,
                                            colors: [FilmPalette.hat, FilmPalette.hatShade],
                                            locations: [0, 1],
                                            start: CGPoint(x: -brx, y: -bry), end: CGPoint(x: brx, y: bry))
                ctx.setStrokeColor(FilmColor.withAlpha(FilmPalette.hatLight, 0.72))
                ctx.setLineWidth(CGFloat(0.022 * brimBase.scale))
                ctx.setLineCap(.round)
                ctx.addArc(center: .zero, radius: brx * 0.86, startAngle: CGFloat.pi * 1.08,
                           endAngle: CGFloat.pi * 1.90, clockwise: false)
                ctx.strokePath()
                ctx.restoreGState()
            }
            // Front badge on the folded brim.
            if faceFacing > 0.25 {
                let badge = frame.headCenter + frame.headU * 0.125 + frame.headF * 0.345
                if let bp = camera.project(badge) {
                    let bw = CGFloat(0.095 * bp.scale), bh = CGFloat(0.052 * bp.scale)
                    let rect = CGRect(x: bp.x - bw / 2, y: bp.y - bh / 2, width: bw, height: bh)
                    ctx.setFillColor(FilmColor.withAlpha(FilmPalette.cream, 0.95))
                    ctx.addPath(FilmDraw.roundedRect(rect, radius: bh * 0.25))
                    ctx.fillPath()
                }
            }
            // Pompom.
            FilmDraw.fillEllipse(ctx, x: pom.x, y: pom.y + CGFloat(0.012 * pom.scale), rx: CGFloat(0.105 * pom.scale),
                                 ry: CGFloat(0.098 * pom.scale), color: FilmColor.rgb(0xD9C7A5))
            FilmDraw.fillEllipse(ctx, x: pom.x, y: pom.y, rx: CGFloat(0.10 * pom.scale), ry: CGFloat(0.095 * pom.scale),
                                 color: FilmPalette.cream)
            FilmDraw.fillEllipse(ctx, x: pom.x - CGFloat(0.026 * pom.scale), y: pom.y - CGFloat(0.028 * pom.scale),
                                 rx: CGFloat(0.038 * pom.scale), ry: CGFloat(0.032 * pom.scale),
                                 color: FilmColor.rgb(0xFFFFFF, alpha: 0.55))
        }

        // Face features, visible when the face turns toward the camera.
        let facing = max(0, min(1, faceFacing))
        if faceFacing > 0.06 {
            let faceScale = headScale
            // Cheeks.
            for side in [-1.0, 1.0] {
                let cheek = frame.headCenter + frame.headF * 0.268 + frame.headU * (-0.062) + frame.headR * (side * 0.19)
                if let cp = camera.project(cheek) {
                    FilmDraw.fillEllipse(ctx, x: cp.x, y: cp.y, rx: CGFloat(0.055 * faceScale * (0.55 + 0.45 * facing)),
                                         ry: CGFloat(0.034 * faceScale),
                                         color: FilmColor.withAlpha(FilmPalette.blush, CGFloat(0.28 + 0.22 * frame.smile)))
                }
            }
            // Eyes.
            for side in [-1.0, 1.0] {
                let eye = frame.headCenter + frame.headF * 0.29 + frame.headU * 0.032 + frame.headR * (side * 0.118)
                guard let ep = camera.project(eye) else { continue }
                let ex = CGFloat(0.045 * faceScale * (0.55 + 0.45 * facing))
                let ey = CGFloat(0.068 * faceScale)
                if frame.eyesClosed > 0.55 {
                    // Closed, contented eye arcs.
                    let path = CGMutablePath()
                    path.move(to: CGPoint(x: ep.x - ex * 1.35, y: ep.y + ey * 0.15))
                    path.addQuadCurve(to: CGPoint(x: ep.x + ex * 1.35, y: ep.y + ey * 0.15),
                                      control: CGPoint(x: ep.x, y: ep.y - ey * 0.9))
                    ctx.setStrokeColor(FilmPalette.eye)
                    ctx.setLineWidth(CGFloat(0.024 * faceScale))
                    ctx.setLineCap(.round)
                    ctx.addPath(path)
                    ctx.strokePath()
                } else {
                    let openness = max(0.08, 1 - frame.eyesClosed * 1.15)
                    FilmDraw.fillEllipse(ctx, x: ep.x, y: ep.y, rx: ex, ry: ey * CGFloat(openness), color: FilmPalette.eye)
                    // Sparkle.
                    FilmDraw.fillEllipse(ctx, x: ep.x - ex * 0.32, y: ep.y - ey * openness * 0.38,
                                         rx: ex * 0.36, ry: ey * openness * 0.26,
                                         color: FilmColor.rgb(0xFFFFFF, alpha: 0.9))
                }
                // Brow: relaxed and slightly raised with a smile, angled only while running.
                let brow = frame.headCenter + frame.headF * 0.283 + frame.headU * (0.125 + 0.026 * frame.smile) + frame.headR * (side * 0.12)
                if let bp = camera.project(brow) {
                    let tilt: CGFloat = frame.smile > 0.65 ? 0.0 : (frame.input.action == .run ? 0.8 : 0.15)
                    let w = CGFloat(0.06 * faceScale)
                    FilmDraw.strokeLine(ctx,
                                        from: CGPoint(x: bp.x - w, y: bp.y + tilt * w * 0.18),
                                        to: CGPoint(x: bp.x + w, y: bp.y - tilt * w * 0.18),
                                        width: CGFloat(0.018 * faceScale),
                                        color: FilmColor.withAlpha(FilmPalette.hair, 0.8))
                }
            }
            // Nose.
            let nose = frame.headCenter + frame.headF * 0.335 + frame.headU * (-0.024)
            if let np = camera.project(nose) {
                FilmDraw.fillEllipse(ctx, x: np.x, y: np.y, rx: CGFloat(0.026 * faceScale * (0.7 + 0.3 * facing)),
                                     ry: CGFloat(0.022 * faceScale), color: FilmColor.withAlpha(FilmPalette.skinShade, 0.8))
            }
            // Mouth.
            let mouthMid = frame.headCenter + frame.headF * 0.304 + frame.headU * (-0.112)
            let mouthL = mouthMid - frame.headR * 0.074
            let mouthR = mouthMid + frame.headR * 0.074
            let mouthC = mouthMid + frame.headU * (-(0.012 + 0.055 * frame.smile))
            if let ml = camera.project(mouthL), let mr = camera.project(mouthR), let mc = camera.project(mouthC),
               let mm = camera.project(mouthMid) {
                if frame.smile > 0.78 {
                    // A small open happy smile.
                    let w = CGFloat(0.068 * faceScale * (0.7 + 0.3 * facing))
                    let h = CGFloat(0.038 * faceScale * frame.smile)
                    let open = CGMutablePath()
                    open.move(to: CGPoint(x: mm.x - w, y: mm.y))
                    open.addQuadCurve(to: CGPoint(x: mm.x + w, y: mm.y), control: CGPoint(x: mm.x, y: mm.y - h * 0.25))
                    open.addQuadCurve(to: CGPoint(x: mm.x - w, y: mm.y), control: CGPoint(x: mm.x, y: mm.y + h * 2.1))
                    open.closeSubpath()
                    ctx.setFillColor(FilmPalette.eye)
                    ctx.addPath(open)
                    ctx.fillPath()
                    // Tongue hint.
                    FilmDraw.fillEllipse(ctx, x: mm.x, y: mm.y + h * 0.75, rx: w * 0.55, ry: h * 0.45,
                                         color: FilmColor.withAlpha(FilmPalette.blush, 0.9))
                } else {
                    let path = CGMutablePath()
                    path.move(to: ml.point)
                    path.addQuadCurve(to: mr.point, control: mc.point)
                    ctx.setStrokeColor(FilmColor.rgb(0x5A2A22))
                    ctx.setLineWidth(CGFloat(0.022 * faceScale))
                    ctx.setLineCap(.round)
                    ctx.addPath(path)
                    ctx.strokePath()
                }
            }
        }

        // Arms: far arm first, then near arm. Each consists of sleeve and hand.
        let armOrder: [(Int, FilmV3, FilmV3, FilmV3)] = camera.depth(frame.shoulderL) >= camera.depth(frame.shoulderR)
            ? [(-1, frame.shoulderL, frame.elbowL, frame.handL), (1, frame.shoulderR, frame.elbowR, frame.handR)]
            : [(1, frame.shoulderR, frame.elbowR, frame.handR), (-1, frame.shoulderL, frame.elbowL, frame.handL)]
        for (side, shoulder, elbow, hand) in armOrder {
            guard let sp = camera.project(shoulder), let ep = camera.project(elbow), let hp = camera.project(hand) else { continue }
            let far = side == -1 && faceFacing > 0 ? 0.9 : 1.0
            let sleeve = far < 1 ? mixBlack(FilmPalette.jacket, 0.06) : FilmPalette.jacket
            limb(ctx, a: sp.point, b: ep.point, width: CGFloat(0.165 * (sp.scale + ep.scale) * 0.5), color: sleeve)
            limb(ctx, a: ep.point, b: hp.point, width: CGFloat(0.145 * (ep.scale + hp.scale) * 0.5), color: sleeve)
            // Cuff.
            let cuffA = elbow + (hand - elbow) * 0.82
            if let ca = camera.project(cuffA) {
                FilmDraw.strokeLine(ctx, from: ca.point, to: hp.point, width: CGFloat(0.125 * hp.scale),
                                    color: far < 1 ? FilmPalette.jacketShade : FilmPalette.goldDeep)
            }
            // Hand.
            FilmDraw.fillEllipse(ctx, x: hp.x, y: hp.y, rx: CGFloat(0.082 * hp.scale), ry: CGFloat(0.078 * hp.scale),
                                 color: FilmPalette.skin)
            FilmDraw.fillEllipse(ctx, x: hp.x - CGFloat(0.025 * hp.scale), y: hp.y - CGFloat(0.025 * hp.scale),
                                 rx: CGFloat(0.036 * hp.scale), ry: CGFloat(0.032 * hp.scale),
                                 color: FilmColor.withAlpha(FilmPalette.skinLight, 0.75))
        }

        // Cup in the right hand.
        if frame.cupScale > 0.02 {
            drawCup(frame, in: ctx, camera: camera, time: time)
        }
    }

    private static func drawCup(_ frame: FilmActorFrame, in ctx: CGContext, camera: FilmProjection, time: Double) {
        let bottom = frame.cupBottom
        let top = frame.cupRim
        guard let bp = camera.project(bottom), let tp = camera.project(top) else { return }
        let scale = (bp.scale + tp.scale) * 0.5 * CGFloat(frame.cupScale)
        let axis = (top - bottom)
        let axisP = CGPoint(x: tp.x - bp.x, y: tp.y - bp.y)
        let length = max(1, hypot(axisP.x, axisP.y))
        let nx = CGFloat(-axisP.y / length)
        let ny = CGFloat(axisP.x / length)
        let bottomR = CGFloat(0.072 * scale)
        let topR = CGFloat(0.092 * scale)
        // Handle on the side.
        let handleCenter = CGPoint(x: (bp.x + tp.x) / 2 + nx * topR * 1.18, y: (bp.y + tp.y) / 2 + ny * topR * 1.18)
        ctx.saveGState()
        ctx.setStrokeColor(FilmPalette.cream)
        ctx.setLineWidth(CGFloat(0.05 * scale))
        ctx.setLineCap(.round)
        ctx.addArc(center: handleCenter, radius: CGFloat(0.072 * scale), startAngle: 0, endAngle: 2 * Double.pi, clockwise: false)
        ctx.strokePath()
        ctx.restoreGState()
        // Cup body tapered polygon with rounded bottom.
        let path = CGMutablePath()
        let p1 = CGPoint(x: bp.x + nx * bottomR, y: bp.y + ny * bottomR)
        let p2 = CGPoint(x: tp.x + nx * topR, y: tp.y + ny * topR)
        let p3 = CGPoint(x: tp.x - nx * topR, y: tp.y - ny * topR)
        let p4 = CGPoint(x: bp.x - nx * bottomR, y: bp.y - ny * bottomR)
        path.move(to: p1)
        path.addLine(to: p2)
        path.addQuadCurve(to: p3, control: CGPoint(x: tp.x + axisP.x / length * topR * 0.5, y: tp.y + axisP.y / length * topR * 0.5))
        path.addLine(to: p4)
        path.addQuadCurve(to: p1, control: CGPoint(x: bp.x - axisP.x / length * bottomR * 0.75, y: bp.y - axisP.y / length * bottomR * 0.75))
        path.closeSubpath()
        FilmDraw.fillLinearGradient(ctx, path: path,
                                    colors: [FilmPalette.cream, FilmColor.rgb(0xF4E4C5), FilmColor.rgb(0xE3CEAA)],
                                    locations: [0, 0.55, 1],
                                    start: CGPoint(x: bp.x - bottomR, y: bp.y), end: CGPoint(x: tp.x + topR, y: tp.y))
        // Coral band.
        let bandT: CGFloat = 0.58
        let bandCenter = CGPoint(x: bp.x + (tp.x - bp.x) * bandT, y: bp.y + (tp.y - bp.y) * bandT)
        let bandR = bottomR + (topR - bottomR) * bandT
        let bandPath = CGMutablePath()
        bandPath.move(to: CGPoint(x: bandCenter.x + nx * bandR, y: bandCenter.y + ny * bandR))
        bandPath.addLine(to: CGPoint(x: bandCenter.x - nx * bandR, y: bandCenter.y - ny * bandR))
        ctx.saveGState()
        ctx.setStrokeColor(FilmPalette.coral)
        ctx.setLineWidth(CGFloat(0.055 * scale))
        ctx.setLineCap(.butt)
        ctx.move(to: CGPoint(x: bandCenter.x + nx * bandR, y: bandCenter.y + ny * bandR))
        ctx.addLine(to: CGPoint(x: bandCenter.x - nx * bandR, y: bandCenter.y - ny * bandR))
        ctx.strokePath()
        ctx.restoreGState()
        // Rim ellipse.
        let rimCenter = tp.point
        let rimTilt = atan2(axisP.y, axisP.x) + CGFloat.pi / 2
        ctx.saveGState()
        ctx.translateBy(x: rimCenter.x, y: rimCenter.y)
        ctx.rotate(by: rimTilt)
        let rimRect = CGRect(x: -topR, y: -topR * 0.28, width: topR * 2, height: topR * 0.56)
        ctx.setFillColor(FilmPalette.cream)
        ctx.fillEllipse(in: rimRect)
        ctx.setFillColor(FilmColor.rgb(0x8A4A2C))
        ctx.fillEllipse(in: rimRect.insetBy(dx: topR * 0.18, dy: topR * 0.09))
        ctx.restoreGState()
        // Steam.
        if frame.cupSteam > 0.02 {
            let steamAlpha = CGFloat(frame.cupSteam)
            let base = tp.point
            for i in 0..<3 {
                let phase = (time * 0.85 + Double(i) * 0.33).truncatingRemainder(dividingBy: 1)
                let rise = CGFloat(phase) * 0.55 * topR * 2.2
                let sway = CGFloat(sin(phase * 6 + Double(i))) * topR * 0.22
                let alpha = sin(Double.pi * phase) * 0.55 * steamAlpha
                FilmDraw.fillEllipse(ctx, x: base.x + nx * CGFloat(i - 1) * topR * 0.45 + sway,
                                     y: base.y + ny * CGFloat(i - 1) * topR * 0.3 - rise,
                                     rx: topR * 0.25 * (1 + CGFloat(phase) * 0.6),
                                     ry: topR * 0.32 * (1 + CGFloat(phase) * 0.6),
                                     color: FilmColor.rgb(0xFFF8EA, alpha: alpha))
            }
        }
        _ = axis
    }
}

private extension CGFloat {
    var cg: Double { Double(self) }
}
