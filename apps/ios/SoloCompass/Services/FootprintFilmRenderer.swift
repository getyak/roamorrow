import CoreGraphics
import Foundation

struct FilmRoutePathSampler: Sendable {
    let points: [FilmV3]
    let cumulative: [Double]
    let total: Double

    init?(_ points: [FilmV3]) {
        guard points.count > 1 else { return nil }
        self.points = points
        var acc: [Double] = [0]
        var sum = 0.0
        for i in 1..<points.count {
            let a = points[i - 1], b = points[i]
            sum += hypot(b.x - a.x, b.z - a.z)
            acc.append(sum)
        }
        guard sum > 1e-5 else { return nil }
        cumulative = acc
        total = sum
    }

    func position(_ fraction: Double) -> FilmV3 {
        guard points.count > 1 else { return points.first ?? .zero }
        let f = min(1, max(0, fraction))
        if f <= 0 { return points[0] }
        if f >= 1 { return points[points.count - 1] }
        let target = f * total
        var low = 0, high = cumulative.count - 1
        while low + 1 < high {
            let mid = (low + high) / 2
            if cumulative[mid] <= target { low = mid } else { high = mid }
        }
        let span = max(1e-9, cumulative[high] - cumulative[low])
        let t = (target - cumulative[low]) / span
        let a = points[low], b = points[high]
        return FilmV3(x: a.x + (b.x - a.x) * t, y: 0, z: a.z + (b.z - a.z) * t)
    }

    func heading(_ fraction: Double, window: Double = 0.6) -> Double {
        guard total > 1e-5 else { return 0 }
        let span = min(0.24, window / total)
        let a = position(fraction - span)
        let b = position(fraction + span)
        let dx = b.x - a.x, dz = b.z - a.z
        if hypot(dx, dz) < 1e-6 { return 0 }
        return atan2(dz, dx)
    }

    func points(from start: Double, to end: Double, segments: Int = 28) -> [FilmV3] {
        let s = min(1, max(0, start)), e = min(1, max(0, end))
        let lo = min(s, e), hi = max(s, e)
        var out: [FilmV3] = []
        for i in 0...segments {
            let f = lo + (hi - lo) * Double(i) / Double(segments)
            out.append(position(f))
        }
        return out
    }
}

struct FootprintFilmRenderer: Sendable {
    let plan: FootprintFilmPlan

    private let routeWorldRuns: [[FilmV3]]
    private let routeSamplers: [FilmRoutePathSampler]
    private let routeAllPoints: [FilmV3]
    private let stageMaxX: Double
    private let stageProps: [FilmWorldProp]
    private let routeProps: [FilmWorldProp]
    private let groundPatches: [(position: FilmV3, rx: Double, rz: Double, color: CGColor, alpha: CGFloat)]
    private let routeMarkerWorld: FilmV3?

    init(plan: FootprintFilmPlan) {
        self.plan = plan
        let random = FilmRandom(seed: plan.seed ^ 0xC6A4A7935BD1E995)
        var furthestStage = 12.0
        for shot in plan.shots { furthestStage = max(furthestStage, shot.stageEnd) }
        stageMaxX = furthestStage
        var mappedRuns: [[FilmV3]] = []
        var samplers: [FilmRoutePathSampler] = []
        var markerWorld: FilmV3?
        if let route = plan.route {
            let scale = FootprintFilmPlanner.routeWorldScale(route.bounds)
            let center = route.bounds.center
            func world(_ p: FootprintFilmPoint) -> FilmV3 {
                FilmV3(x: (p.x - center.x) * scale, y: 0, z: -(p.y - center.y) * scale)
            }
            for run in route.runs {
                let pts = run.points.map(world)
                mappedRuns.append(pts)
                if let sampler = FilmRoutePathSampler(pts) { samplers.append(sampler) }
            }
            if let runIndex = plan.overviewMarkerRunIndex, let fraction = plan.overviewMarkerFraction,
               samplers.indices.contains(runIndex) {
                markerWorld = samplers[runIndex].position(fraction)
            }
        }
        routeWorldRuns = mappedRuns
        routeSamplers = samplers
        routeAllPoints = mappedRuns.flatMap { $0 }
        routeMarkerWorld = markerWorld

        // Stage props: a long lane with flowers, trees and grass seeded by visible facts.
        var props: [FilmWorldProp] = []
        let xMin = -8.0, xMax = max(20, stageMaxX + 12)
        for i in 0..<24 {
            let x = random.range(UInt64(1000 + i * 11), xMin, xMax)
            let z: Double = i % 4 == 0 ? random.range(UInt64(1010 + i), -6.6, -5.6)
                : random.range(UInt64(1030 + i), -18.5, -7.2)
            let size = random.range(UInt64(1040 + i), 0.60, 0.96)
            props.append(.init(kind: .tree(seed: random.raw(UInt64(1050 + i)), size: size),
                               position: FilmV3(x: x, y: 0, z: z)))
        }
        for i in 0..<110 {
            let clusterX = -6.0 + Double(i) * 0.44 + random.range(UInt64(2000 + i * 13), -0.16, 0.16)
            let side: Double = i % 2 == 0 ? -1 : 1
            let z = side * (1.28 + Double(i % 3) * 0.36 + random.range(UInt64(2010 + i), -0.12, 0.12))
            let size = random.range(UInt64(2030 + i), 0.48, 0.86)
            props.append(.init(kind: .flower(color: i, size: size, sway: Double(i) * 0.73),
                               position: FilmV3(x: clusterX, y: 0, z: z)))
        }
        for i in 0..<20 {
            let x = random.range(UInt64(3000 + i * 17), xMin, xMax)
            let z = random.range(UInt64(3010 + i), 1.9, 2.3)
            let size = random.range(UInt64(3020 + i), 0.45, 0.7)
            props.append(.init(kind: .flower(color: i + 1, size: size, sway: Double(i) * 1.1),
                               position: FilmV3(x: x, y: 0, z: z)))
        }
        for i in 0..<88 {
            let x = random.range(UInt64(4000 + i * 19), xMin, xMax)
            let sign: Double = i % 2 == 0 ? -1 : 1
            let z = sign * random.range(UInt64(4010 + i), 0.72, 2.55)
            let size = random.range(UInt64(4020 + i), 0.42, 0.9)
            props.append(.init(kind: .grass(size: size, sway: Double(i) * 0.57),
                               position: FilmV3(x: x, y: 0, z: z)))
        }
        stageProps = props

        // Route props: scattered around visible runs without touching any visible line.
        var rprops: [FilmWorldProp] = []
        if !mappedRuns.isEmpty {
            var rng = FilmRandom(seed: plan.seed ^ 0x9E3779B97F4A7C15)
            func distanceToRoute(_ p: FilmV3) -> Double {
                var best = Double.infinity
                for run in mappedRuns {
                    for i in 1..<max(1, run.count) {
                        let a = run[i - 1], b = run[i]
                        let dx = b.x - a.x, dz = b.z - a.z
                        let len = dx * dx + dz * dz
                        let t = len > 1e-9 ? min(1, max(0, ((p.x - a.x) * dx + (p.z - a.z) * dz) / len)) : 0
                        let d = hypot(p.x - (a.x + t * dx), p.z - (a.z + t * dz))
                        if d < best { best = d }
                    }
                }
                return best
            }
            func randomNearRoute(_ rng: inout FilmRandom, salt: UInt64, minDist: Double, maxDist: Double) -> FilmV3? {
                guard let run = mappedRuns.randomElementStable(rng: &rng), run.count > 2 else { return nil }
                let index = Int(rng.unit(salt) * Double(run.count - 1))
                let p = run[min(run.count - 1, index)]
                let angle = rng.unit(salt + 1) * 2 * Double.pi
                let dist = minDist + (maxDist - minDist) * rng.unit(salt + 2)
                return FilmV3(x: p.x + cos(angle) * dist, y: 0, z: p.z + sin(angle) * dist)
            }
            var treeCount = 0
            var tries = 0
            while treeCount < 30 && tries < 320 {
                tries += 1
                let x = rng.range(UInt64(8000 + tries * 7), -14, 14)
                let z = rng.range(UInt64(8010 + tries * 7), -14, 14)
                let p = FilmV3(x: x, y: 0, z: z)
                guard distanceToRoute(p) > 2.1 else { continue }
                if let marker = markerWorld, hypot(marker.x - p.x, marker.z - p.z) < 1.6 { continue }
                let size = rng.range(UInt64(8020 + tries), 0.72, 1.2)
                rprops.append(.init(kind: .tree(seed: rng.raw(UInt64(8030 + tries)), size: size), position: p))
                treeCount += 1
            }
            var flowerCount = 0
            tries = 0
            while flowerCount < 48 && tries < 260 {
                tries += 1
                guard let p = randomNearRoute(&rng, salt: UInt64(9000 + tries * 5), minDist: 0.75, maxDist: 2.4) else { continue }
                if distanceToRoute(p) < 0.7 { continue }
                let size = rng.range(UInt64(9010 + tries), 0.4, 0.82)
                rprops.append(.init(kind: .flower(color: flowerCount, size: size, sway: Double(flowerCount) * 0.8), position: p))
                flowerCount += 1
            }
            var grassCount = 0
            tries = 0
            while grassCount < 44 && tries < 200 {
                tries += 1
                guard let p = randomNearRoute(&rng, salt: UInt64(9500 + tries * 5), minDist: 0.45, maxDist: 2.2) else { continue }
                if distanceToRoute(p) < 0.4 { continue }
                let size = rng.range(UInt64(9510 + tries), 0.42, 0.85)
                rprops.append(.init(kind: .grass(size: size, sway: Double(grassCount) * 0.6), position: p))
                grassCount += 1
            }
        }
        routeProps = rprops

        // Soft ground patches.
        var patches: [(FilmV3, Double, Double, CGColor, CGFloat)] = []
        let patchColors = [FilmPalette.meadowDeep, FilmPalette.meadowLight, FilmPalette.meadowMid]
        for i in 0..<10 {
            if plan.mode == .route {
                let angle = Double(i) * 2.4
                let radius = 5.0 + Double(i % 3) * 2.4
                let p = FilmV3(x: cos(angle) * radius, y: 0, z: sin(angle) * radius)
                patches.append((p, 2.2 + Double(i % 3) * 0.9, 1.3 + Double(i % 2) * 0.6,
                                FilmPalette.routeGroundDeep, 0.22))
            } else {
                let x = -4 + Double(i) * max(2.4, (stageMaxX + 12) / 10)
                let z = (i % 2 == 0 ? -1 : 1) * (2.4 + Double(i % 3) * 1.1)
                patches.append((FilmV3(x: x, y: 0, z: z), 2.6 + Double(i % 3) * 0.8, 1.2 + Double(i % 2) * 0.5,
                                patchColors[i % patchColors.count], 0.18))
            }
        }
        groundPatches = patches
    }

    func draw(frame index: Int, into ctx: CGContext, pixelSize: CGSize) {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return }
        let viewport = FootprintFilmViewport(pixelWidth: Double(pixelSize.width),
                                             pixelHeight: Double(pixelSize.height))
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(viewport.designHeight * viewport.scale))
        ctx.scaleBy(x: CGFloat(viewport.scale), y: -CGFloat(viewport.scale))
        ctx.setFillColor(FilmPalette.paper)
        ctx.fill(CGRect(x: 0, y: 0, width: viewport.designWidth, height: viewport.designHeight))
        drawDesign(frame: index, in: ctx, viewport: viewport)
        ctx.restoreGState()
    }

    func image(frame index: Int, width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        draw(frame: index, into: ctx, pixelSize: CGSize(width: width, height: height))
        return ctx.makeImage()
    }

    private struct Scene {
        let frameIndex: Int
        let clampedFrame: Int
        let shot: FootprintFilmShot
        let shotIndex: Int
        let t: Double
        let p: Double
        let duration: Double
        let camera: FilmProjection
        let actorRoot: FilmV3
        let actorHeading: Double
        let actorPhase: Double
        let gaitWeight: Double
        let travelled: Double
        let overviewFinale: Bool
        let overviewProgress: Double
        let runIndex: Int
        let runFraction: Double
        let runStartFraction: Double
        let hasCupProp: Bool
        let cupPop: Double
        let cupPosition: FilmV3
        let hasBench: Bool
        let benchPosition: FilmV3
        let benchHeading: Double
        let actorFrame: FilmActorFrame
    }

    private func scene(at rawIndex: Int, viewport: FootprintFilmViewport) -> Scene? {
        let index = max(0, min(plan.totalFrames - 1, rawIndex))
        guard let shotIndex = plan.shots.firstIndex(where: { $0.frames.contains(index) }) else { return nil }
        let shot = plan.shots[shotIndex]
        let t = Double(index - shot.frames.lowerBound) / Double(plan.fps)
        let duration = max(0.001, Double(shot.frames.count) / Double(plan.fps))
        let p = min(0.9999, max(0, t / duration))
        let isFinale = shot.kind == .finale
        let overviewFinale = isFinale && plan.mode == .route && plan.route != nil
        let action = shot.action
        let isMove = shot.kind == .event && action.isMove

        var runIndex = max(0, shot.routeRunIndex ?? 0)
        var runStart = shot.routeStart ?? 0.1
        var runEnd = shot.routeEnd ?? 0.9
        var runFraction = runStart + (runEnd - runStart) * p
        if overviewFinale {
            runIndex = shot.routeMarkerRunIndex ?? runIndex
            runStart = shot.routeMarkerFraction ?? runStart
            runEnd = runStart
            runFraction = runStart
        }
        if plan.mode == .route, !routeSamplers.isEmpty {
            runIndex = min(runIndex, routeSamplers.count - 1)
        }
        let sampler: FilmRoutePathSampler? = plan.mode == .route && routeSamplers.indices.contains(runIndex)
            ? routeSamplers[runIndex] : nil

        var actorRoot: FilmV3 = .zero
        var actorHeading = 0.0
        var cameraHeading = 0.0
        var travelled = 0.0
        if plan.mode == .route, let sampler {
            actorRoot = sampler.position(runFraction)
            actorHeading = sampler.heading(runFraction, window: 0.45)
            cameraHeading = sampler.heading(runFraction, window: 1.05)
            if isMove {
                travelled = abs(runFraction - runStart) * sampler.total
            }
        } else {
            let x: Double
            if isMove {
                x = shot.stageStart + (shot.stageEnd - shot.stageStart) * p
                travelled = abs(shot.stageEnd - shot.stageStart) * p
            } else {
                x = shot.stageStart
            }
            actorRoot = FilmV3(x: x, y: 0, z: 0)
            actorHeading = 0
            cameraHeading = 0
        }

        // Camera selection.
        var camera: FilmProjection
        var overviewProgress = 0.0
        if overviewFinale, plan.route != nil, let markerRun = plan.overviewMarkerRunIndex,
           routeSamplers.indices.contains(markerRun), let markerFraction = plan.overviewMarkerFraction {
            let markerRoot = routeSamplers[markerRun].position(markerFraction)
            let markerHeading = routeSamplers[markerRun].heading(markerFraction, window: 0.8)
            let arrival = followCamera(aim: markerRoot + upVector * 0.95 + forwardVector(markerHeading) * 0.15,
                                       heading: markerHeading, relAz: 0.82, el: 0.34, dist: 7.4,
                                       viewport: viewport)
            let overview = fitOverviewCamera(routeWorldRuns: routeWorldRuns,
                                             centerY: 780 + viewport.verticalOffset, viewport: viewport)
            let q = FilmEase.smoother(FilmEase.clamp(p / 0.62))
            overviewProgress = q
            let pos = arrival.position + (overview.position - arrival.position) * q
            let target = arrival.targetPoint + (overview.targetPoint - arrival.targetPoint) * q
            let cy = FilmEase.lerp(860 + viewport.verticalOffset, 780 + viewport.verticalOffset, q)
            camera = FilmProjection(position: pos, target: target, fovY: 0.56, centerY: cy,
                                    centerX: viewport.centerX)
        } else if isFinale {
            // Stage finale: camera near the actor, actor turns to meet it.
            let anchorX = shot.stageStart
            let aim = FilmV3(x: anchorX + 0.04, y: 0.92, z: 0)
            let relAz = 0.42
            let el = 0.08
            let dist = FilmEase.lerp(6.1, 5.5, FilmEase.smooth(p))
            camera = followCamera(aim: aim, heading: 0, relAz: relAz, el: el, dist: dist, viewport: viewport)
            let toCam = camera.position - actorRoot
            actorHeading = atan2(toCam.z, toCam.x) - 0.14
            let current = actorRoot
            actorRoot = current
            actorHeading = normalizedAngle(actorHeading)
        } else if plan.mode == .route, sampler != nil {
            let f = forwardVector(cameraHeading)
            let aim: FilmV3
            var relAz: Double
            var el: Double
            var dist: Double
            var lead = 0.1
            var aimY = 1.1
            switch action {
            case .walk:
                relAz = 1.06 + 0.04 * sin(Double.pi * p); el = 0.15 + 0.02 * FilmEase.smooth(p)
                dist = 6.9 - 0.6 * FilmEase.smooth(p); lead = 0.55; aimY = 1.02
            case .run:
                relAz = FilmEase.lerp(0.92, 1.06, FilmEase.smooth(p)) + 0.04 * sin(2 * Double.pi * p)
                el = FilmEase.lerp(0.09, 0.17, FilmEase.step(0.12, 0.75, p))
                dist = 6.5 + 1.2 * FilmEase.step(0.10, 0.60, p) - 0.35 * FilmEase.step(0.75, 1.0, p)
                lead = 1.0; aimY = 0.96
            case .stroll:
                relAz = 1.04 - 0.06 * FilmEase.smooth(p); el = 0.16 - 0.04 * FilmEase.smooth(p)
                dist = 6.6 - 0.75 * FilmEase.smooth(p); lead = 0.4; aimY = 1.04 + 0.04 * FilmEase.smooth(p)
            case .hike:
                relAz = 0.94; el = 0.16; dist = 7.2 - 0.55 * FilmEase.smooth(p); lead = 0.5; aimY = 1.02
            case .cycle:
                relAz = 0.86 - 0.10 * FilmEase.smooth(p); el = 0.12; dist = 7.4 - 0.5 * FilmEase.smooth(p)
                lead = 0.5; aimY = 1.02
            case .sip:
                let sipPush = FilmEase.pulse(t, start: 1.15, attack: 0.3, hold: 0.5, release: 0.45)
                relAz = 0.86 - 0.05 * FilmEase.smooth(p); el = 0.09
                dist = 6.25 - 0.35 * FilmEase.smooth(p) - 0.22 * sipPush; lead = 0.06; aimY = 1.04
            case .cafePause, .pause:
                relAz = 0.98 - 0.12 * FilmEase.smooth(p); el = 0.12
                dist = 6.8 - 0.55 * FilmEase.smooth(p); lead = 0.06; aimY = 1.02
            case .still:
                relAz = 0.92; el = 0.14; dist = 7.1 - 0.6 * FilmEase.smooth(p); lead = 0.05; aimY = 1.0
            default:
                relAz = 0.90 + 0.12 * sin(Double.pi * p); el = 0.16; dist = 7.5 - 0.8 * FilmEase.smooth(p)
                lead = 0.5; aimY = 1.02
            }
            let front = forwardVector(actorHeading)
            aim = actorRoot + f * lead + front * 0.0 + upVector * aimY
            camera = followCamera(aim: aim, heading: cameraHeading, relAz: relAz, el: el, dist: dist,
                                  viewport: viewport)
        } else {
            // Stage cameras.
            let front = forwardVector(0)
            var relAz: Double
            var el: Double
            var dist: Double
            let lead: Double
            let aimY: Double
            switch action {
            case .walk:
                relAz = 0.97 + 0.08 * sin(Double.pi * p); el = 0.15 + 0.02 * FilmEase.smooth(p)
                dist = 6.9 - 0.6 * FilmEase.smooth(p); lead = 0.55; aimY = 1.02
            case .run:
                relAz = FilmEase.lerp(0.98, 1.22, FilmEase.smooth(p)) + 0.05 * sin(2 * Double.pi * p)
                el = FilmEase.lerp(0.09, 0.17, FilmEase.step(0.12, 0.75, p))
                dist = 6.5 + 1.2 * FilmEase.step(0.10, 0.60, p) - 0.35 * FilmEase.step(0.75, 1.0, p)
                lead = 1.0; aimY = 0.96
            case .stroll:
                relAz = 0.94 - 0.10 * FilmEase.smooth(p); el = 0.16 - 0.04 * FilmEase.smooth(p)
                dist = 6.6 - 0.75 * FilmEase.smooth(p); lead = 0.4; aimY = 1.04 + 0.04 * FilmEase.smooth(p)
            case .hike:
                relAz = 0.94; el = 0.16; dist = 7.2 - 0.55 * FilmEase.smooth(p); lead = 0.5; aimY = 1.02
            case .cycle:
                relAz = 0.86 - 0.10 * FilmEase.smooth(p); el = 0.12; dist = 7.4 - 0.5 * FilmEase.smooth(p)
                lead = 0.5; aimY = 1.02
            case .sip:
                let sipPush = FilmEase.pulse(t, start: 1.15, attack: 0.3, hold: 0.5, release: 0.45)
                relAz = 0.86 - 0.05 * FilmEase.smooth(p); el = 0.09
                dist = 6.25 - 0.35 * FilmEase.smooth(p) - 0.22 * sipPush; lead = 0.06; aimY = 1.04
            case .cafePause:
                relAz = 0.98 - 0.12 * FilmEase.smooth(p); el = 0.12
                dist = 6.8 - 0.55 * FilmEase.smooth(p); lead = 0.06; aimY = 1.02
            case .pause:
                relAz = 0.94 - 0.10 * FilmEase.smooth(p); el = 0.13
                dist = 6.8 - 0.55 * FilmEase.smooth(p); lead = 0.06; aimY = 1.02
            case .still:
                relAz = 0.92; el = 0.14; dist = 7.1 - 0.6 * FilmEase.smooth(p); lead = 0.05; aimY = 1.0
            default:
                relAz = 0.90 + 0.12 * sin(Double.pi * p); el = 0.16; dist = 7.5 - 0.8 * FilmEase.smooth(p)
                lead = 0.5; aimY = 1.02
            }
            let aim = actorRoot + front * lead + upVector * aimY
            camera = followCamera(aim: aim, heading: 0, relAz: relAz, el: el, dist: dist, viewport: viewport)
        }

        // Gait phase from visual travel.
        var phase = 0.0
        var gaitWeight = 0.0
        if isMove && action == .cycle {
            phase = 2 * Double.pi * t / 0.95
        } else if isMove && (action == .walk || action == .run || action == .stroll || action == .hike) {
            let stride: Double
            switch action {
            case .walk: stride = 1.02
            case .run: stride = 2.5
            case .stroll: stride = 0.92
            default: stride = 1.05
            }
            let offset: Double
            switch action {
            case .walk: offset = 1.45
            case .stroll: offset = 1.5
            case .hike: offset = 1.4
            default: offset = 0.6
            }
            phase = 2 * Double.pi * travelled / stride + offset
            gaitWeight = 1
        }

        // Giant café prop.
        var hasCupProp = false
        var cupPop = 0.0
        var cupPosition = actorRoot
        let wantsCup = action == .sip || action == .cafePause
            || (isFinale && shot.gesture == .raiseCup && !overviewFinale)
        if wantsCup && !overviewFinale {
            if let foot = camera.project(actorRoot) {
                let targetX = max(160.0, Double(foot.x) - 230.0)
                let targetY = Double(foot.y) - 170.0
                if let placed = groundPoint(screenX: targetX, screenY: targetY, camera: camera) {
                    cupPosition = placed
                }
            }
            cupPop = FilmEase.smooth(FilmEase.clamp(t / 0.60))
            hasCupProp = cupPop > 0.01
        }
        // Bench for quiet stays/finale.
        let wantsBench = (!overviewFinale && !isMove && (action == .pause || action == .still
            || (isFinale && (shot.gesture == .handsOnHips || shot.gesture == .lookBack))))
        let f = forwardVector(actorHeading)
        let r = rightVector(actorHeading)
        let benchPosition = actorRoot - f * 0.45 - r * 1.45
        let benchHeading = actorHeading + 0.12

        let input = FilmActorInput(
            action: action, isFinale: isFinale, gesture: shot.gesture, root: actorRoot,
            heading: actorHeading, phase: phase, gaitWeight: gaitWeight, travelled: travelled,
            camera: camera, localTime: t, progress: p, duration: duration, seed: plan.seed,
            shotIndex: shotIndex, overviewFinale: overviewFinale)
        let actorFrame = FilmActorRig.solve(input)

        return Scene(frameIndex: index, clampedFrame: index, shot: shot, shotIndex: shotIndex,
                     t: t, p: p, duration: duration, camera: camera, actorRoot: actorRoot,
                     actorHeading: actorHeading, actorPhase: phase, gaitWeight: gaitWeight,
                     travelled: travelled, overviewFinale: overviewFinale,
                     overviewProgress: overviewProgress, runIndex: runIndex,
                     runFraction: runFraction, runStartFraction: runStart,
                     hasCupProp: hasCupProp, cupPop: cupPop, cupPosition: cupPosition,
                     hasBench: wantsBench, benchPosition: benchPosition, benchHeading: benchHeading,
                     actorFrame: actorFrame)
    }

    private func drawDesign(frame index: Int, in ctx: CGContext, viewport: FootprintFilmViewport) {
        guard let s = scene(at: index, viewport: viewport) else { return }
        let camera = s.camera
        let mode = plan.mode
        let shot = s.shot
        let action = shot.action
        let designW = viewport.designWidth
        let designH = viewport.designHeight
        let centerX = viewport.centerX

        // MARK: Sky & horizon
        let horizon = camera.horizonY
        let groundTop = max(-40, min(designH, horizon))
        let skyRect = CGRect(x: 0, y: 0, width: designW, height: designH)
        FilmDraw.fillLinearGradient(
            ctx, path: CGPath(rect: skyRect, transform: nil),
            colors: [FilmPalette.skyTop, FilmPalette.skyMid, FilmPalette.skyWarm],
            locations: [0, 0.45, 1],
            start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: CGFloat(max(400, groundTop + 120))))

        // Sun glow.
        let sunX = designW - 290.0 + sin(Double(plan.seed % 17)) * 40
        let sunY = 250.0
        FilmDraw.fillRadialGradient(ctx, center: CGPoint(x: sunX, y: sunY), radius: 430,
                                    colors: [FilmColor.rgb(0xFFF7DC, alpha: 0.82),
                                             FilmColor.rgb(0xFFF2D3, alpha: 0.30),
                                             FilmColor.rgb(0xFFF2D3, alpha: 0)],
                                    locations: [0, 0.42, 1])
        FilmDraw.fillEllipse(ctx, x: CGFloat(sunX), y: CGFloat(sunY), rx: 68, ry: 68,
                             color: FilmColor.rgb(0xFFF9E7, alpha: 0.9))

        // Clouds.
        if groundTop > 130 {
            let random = FilmRandom(seed: plan.seed ^ 0x55AA55)
            for i in 0..<5 {
                let baseX = CGFloat(random.range(UInt64(10 + i), -120, designW + 120))
                let baseY = CGFloat(160 + Double(i) * 86 + random.range(UInt64(20 + i), -30, 30))
                let drift = CGFloat((s.t * 8 + Double(i) * 13).truncatingRemainder(dividingBy: designW + 180))
                let x = baseX + drift * (i % 2 == 0 ? 1 : -0.4)
                let scale = CGFloat(0.7 + random.unit(UInt64(30 + i)) * 0.55)
                let alpha = 0.52 + 0.18 * random.unit(UInt64(40 + i))
                drawCloud(ctx, x: x, y: baseY, scale: scale, alpha: alpha)
            }
        }

        // Distant layered hills behind the horizon.
        if groundTop > 120 {
            let parallax = CGFloat(camera.position.x * 0.018)
            let hillColors = [FilmPalette.hillFar, FilmPalette.hillMid, FilmPalette.hillNear]
            for layer in 0..<3 {
                let baseY = CGFloat(groundTop) - CGFloat(60 - Double(layer) * 28)
                let amplitude = CGFloat(56 - Double(layer) * 14)
                let wavelength = CGFloat(520 - Double(layer) * 110)
                let path = CGMutablePath()
                path.move(to: CGPoint(x: -80, y: groundTop + 60))
                var x: CGFloat = -80
                while x <= CGFloat(designW) + 80 {
                    let phase = (x / wavelength) * 2 * .pi + parallax * CGFloat(layer + 1) * 0.13 + CGFloat(Double(layer) * 1.8 + Double(plan.seed % 5) * 0.7)
                    let y = baseY - amplitude * (0.55 + 0.45 * sin(phase)) - amplitude * 0.3 * sin(phase * 2.3 + 1.1)
                    path.addLine(to: CGPoint(x: x, y: y))
                    x += 16
                }
                path.addLine(to: CGPoint(x: CGFloat(designW) + 80, y: groundTop + 80))
                path.closeSubpath()
                ctx.setFillColor(FilmColor.withAlpha(hillColors[layer], 0.92))
                ctx.addPath(path)
                ctx.fillPath()
            }
        }

        // MARK: Ground
        let groundRect = CGRect(x: 0, y: groundTop, width: designW, height: designH - groundTop)
        let groundColors: [CGColor]
        if mode == .route {
            groundColors = [FilmPalette.routeGroundLight, FilmPalette.routeGroundMid, FilmPalette.routeGroundDeep]
        } else {
            groundColors = [FilmPalette.meadowLight, FilmPalette.meadowMid, FilmPalette.meadowDeep]
        }
        FilmDraw.fillLinearGradient(ctx, path: CGPath(rect: groundRect, transform: nil),
                                    colors: groundColors, locations: [0, 0.45, 1],
                                    start: CGPoint(x: centerX, y: CGFloat(groundTop)),
                                    end: CGPoint(x: centerX, y: designH))
        if groundTop > 0 && groundTop < designH - 20 {
            let haze = CGRect(x: 0, y: CGFloat(groundTop) - 12, width: designW, height: 70)
            FilmDraw.fillLinearGradient(ctx, path: CGPath(rect: haze, transform: nil),
                                        colors: [FilmColor.rgb(0xFFF7E2, alpha: 0.5), FilmColor.rgb(0xFFF7E2, alpha: 0)],
                                        locations: [0, 1], start: CGPoint(x: centerX, y: haze.minY),
                                        end: CGPoint(x: centerX, y: haze.maxY))
        }

        // Ground patches.
        for patch in groundPatches {
            guard let center = camera.project(patch.position) else { continue }
            var ring: [CGPoint] = []
            for i in 0..<16 {
                let a = Double(i) / 16 * 2 * Double.pi
                let p = patch.position + FilmV3(x: cos(a) * patch.rx, y: 0, z: sin(a) * patch.rz)
                if let q = camera.project(p) { ring.append(q.point) }
            }
            if ring.count > 4 {
                let path = CGMutablePath()
                path.addLines(between: ring)
                path.closeSubpath()
                ctx.setFillColor(FilmColor.withAlpha(patch.color, patch.alpha))
                ctx.addPath(path)
                ctx.fillPath()
            }
            _ = center
        }

        // Stage lane or route ribbon.
        if mode == .route {
            drawRouteRibbons(ctx, scene: s)
        } else {
            drawStageLane(ctx, camera: camera)
        }

        // Giant cup & actor contact shadows on the ground.
        if s.hasCupProp, let cp = camera.project(s.cupPosition) {
            let cupScale = s.shot.kind == .finale ? 0.72 : 0.80
            let scale = cp.scale * cupScale * s.cupPop
            FilmDraw.fillEllipse(ctx, x: cp.x + CGFloat(0.12 * scale), y: cp.y + CGFloat(0.02 * scale),
                                 rx: CGFloat(1.15 * scale), ry: CGFloat(0.36 * scale),
                                 color: FilmColor.rgb(0x1B3A32, alpha: 0.14))
        }
        FilmActorDrawing.drawShadows(s.actorFrame, in: ctx, camera: camera)

        // MARK: Depth-sorted props + actor
        struct Entry {
            let depth: Double
            let kind: Kind
            let alpha: CGFloat
            enum Kind { case prop(FilmWorldProp); case actor }
        }
        var entries: [Entry] = []
        func addProp(_ prop: FilmWorldProp, alpha: CGFloat = 1) {
            let depth = camera.depth(prop.position)
            guard depth > 2.7 else { return }
            guard let proj = camera.project(prop.position + FilmV3(x: 0, y: 0.35, z: 0)) else { return }
            guard proj.scale < 1650 else { return }
            if case .tree = prop.kind {
                // Distant trees stay scenery; a tree between the lens and the
                // actor would cover the scene.
                guard depth > 4.6, proj.scale < 980 else { return }
            }
            let sx = Double(proj.x), sy = Double(proj.y)
            let margin = 300.0
            if sx < -margin || sx > designW + margin || sy < -360 || sy > designH + 240 + margin { return }
            entries.append(Entry(depth: depth, kind: .prop(prop), alpha: alpha))
        }
        let sourceProps = mode == .route ? routeProps : stageProps
        for prop in sourceProps { addProp(prop) }
        if s.hasCupProp {
            let cupScale = s.shot.kind == .finale ? 0.72 : 0.80
            addProp(.init(kind: .cafeCup(scale: s.cupPop * cupScale), position: s.cupPosition))
        }
        if s.hasBench {
            addProp(.init(kind: .bench(heading: s.benchHeading), position: s.benchPosition))
        }
        if s.overviewFinale && s.overviewProgress > 0.22 {
            let alpha = CGFloat(FilmEase.smooth(FilmEase.clamp((s.overviewProgress - 0.22) / 0.45)))
            for (runIdx, run) in routeWorldRuns.enumerated() {
                guard let first = run.first, let last = run.last else { continue }
                addProp(.init(kind: .pin(start: runIdx == 0), position: first + FilmV3(x: 0, y: 0.015, z: 0)), alpha: alpha)
                addProp(.init(kind: .pin(start: false), position: last + FilmV3(x: 0, y: 0.015, z: 0)), alpha: alpha)
            }
            if let marker = routeMarkerWorld {
                let hasCup = action == .sip || action == .cafePause || s.shot.gesture == .raiseCup
                let pulse = (s.t * 0.55).truncatingRemainder(dividingBy: 1)
                addProp(.init(kind: .marker(hasCup: hasCup, pulse: pulse), position: marker + FilmV3(x: 0, y: 0.02, z: 0)), alpha: alpha)
            }
        }
        if let rootProj = camera.project(s.actorRoot + FilmV3(x: 0, y: 0.9, z: 0)) {
            _ = rootProj
            entries.append(Entry(depth: camera.depth(s.actorRoot), kind: .actor, alpha: 1))
        }
        entries.sort { $0.depth > $1.depth }
        for entry in entries {
            switch entry.kind {
            case .prop(let prop):
                if entry.alpha < 0.995 { ctx.saveGState(); ctx.setAlpha(entry.alpha) }
                FilmPropsDrawing.draw(prop, in: ctx, camera: camera, time: s.t)
                if entry.alpha < 0.995 { ctx.restoreGState() }
            case .actor:
                if s.actorFrame.discWeight > 0.5 {
                    FilmActorDrawing.drawDisc(s.actorFrame, in: ctx, camera: camera, time: s.t)
                }
                if s.actorFrame.bikeWeight > 0.5 {
                    FilmActorDrawing.drawBike(s.actorFrame, in: ctx, camera: camera, time: s.t)
                }
                FilmActorDrawing.drawActor(s.actorFrame, in: ctx, camera: camera, time: s.t)
            }
        }

        // MARK: Atmosphere & captions
        drawPetals(ctx, scene: s, viewport: viewport)
        drawVignette(ctx, viewport: viewport)
        drawCaptions(ctx, scene: s, viewport: viewport)
    }

    private func drawCloud(_ ctx: CGContext, x: CGFloat, y: CGFloat, scale: CGFloat, alpha: CGFloat) {
        let color = FilmColor.rgb(0xFFFBF0, alpha: alpha)
        FilmDraw.fillEllipse(ctx, x: x, y: y, rx: 78 * scale, ry: 30 * scale, color: color)
        FilmDraw.fillEllipse(ctx, x: x - 62 * scale, y: y + 12 * scale, rx: 54 * scale, ry: 24 * scale, color: color)
        FilmDraw.fillEllipse(ctx, x: x + 66 * scale, y: y + 10 * scale, rx: 62 * scale, ry: 25 * scale, color: color)
        FilmDraw.fillEllipse(ctx, x: x - 10 * scale, y: y - 22 * scale, rx: 48 * scale, ry: 28 * scale, color: color)
    }

    private func drawStageLane(_ ctx: CGContext, camera: FilmProjection) {
        let startX = -16.0
        let endX = max(30, stageMaxX + 18)
        var bottom: [CGPoint] = []
        var top: [CGPoint] = []
        var mid: [CGPoint] = []
        var x = startX
        while x <= endX {
            if let p = camera.project(FilmV3(x: x, y: 0.02, z: 0)) {
                mid.append(p.point)
                if let l = camera.project(FilmV3(x: x, y: 0.02, z: 0.48)) { top.append(l.point) }
                if let r = camera.project(FilmV3(x: x, y: 0.02, z: -0.48)) { bottom.append(r.point) }
            }
            x += 0.6
        }
        guard mid.count > 2 else { return }
        let scale = camera.project(FilmV3(x: 0, y: 0, z: 0))?.scale ?? 200
        let w = CGFloat(0.95 * scale)
        // Soft shadow edge.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(0.035 * scale))
        FilmDraw.strokePolyline(ctx, points: mid, width: w, color: FilmColor.rgb(0x183B2C, alpha: 0.14))
        ctx.restoreGState()
        FilmDraw.strokePolyline(ctx, points: mid, width: w, color: FilmColor.rgb(0xEADBB8))
        FilmDraw.strokePolyline(ctx, points: mid, width: w * 0.86, color: FilmColor.rgb(0xFFF4DA))
        // Little stepping stones down the lane.
        var cx = ceil(startX)
        while cx <= endX {
            if let p = camera.project(FilmV3(x: cx, y: 0.025, z: 0)) {
                let rx = CGFloat(0.11 * p.scale), ry = CGFloat(0.045 * p.scale)
                FilmDraw.fillEllipse(ctx, x: p.x, y: p.y, rx: rx, ry: ry, color: FilmColor.rgb(0xE8D6B4, alpha: 0.6))
            }
            cx += 0.72
        }
        _ = top
        _ = bottom
    }

    private func drawRouteRibbons(_ ctx: CGContext, scene s: Scene) {
        guard !routeWorldRuns.isEmpty else { return }
        let overview = s.overviewFinale
        func strokeWidth(_ color: CGColor, run: [FilmV3], outer: Bool, alpha: CGFloat = 1) {
            guard let p = cameraProjectCenter(run, camera: s.camera) else { return }
            let scale = s.camera.project(p)?.scale ?? 100
            let worldWidth: Double
            if overview {
                worldWidth = outer ? 0.48 : 0.22
            } else {
                worldWidth = outer ? 0.22 : 0.10
            }
            let width = max(2, CGFloat(worldWidth * scale))
            let path = CGMutablePath()
            var hasPoint = false
            for point in run {
                if let q = s.camera.project(point) {
                    if hasPoint { path.addLine(to: q.point) } else { path.move(to: q.point); hasPoint = true }
                } else {
                    hasPoint = false
                }
            }
            ctx.setStrokeColor(FilmColor.withAlpha(color, alpha))
            ctx.setLineWidth(width)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addPath(path)
            ctx.strokePath()
        }
        for (index, run) in routeWorldRuns.enumerated() {
            // Shadow.
            let shadowOffset = CGFloat(0.035 * (s.camera.project(FilmV3.zero)?.scale ?? 100))
            ctx.saveGState()
            ctx.translateBy(x: 2, y: shadowOffset)
            strokeWidth(FilmColor.rgb(0x1B3A32, alpha: 0.13), run: run, outer: true)
            ctx.restoreGState()
            strokeWidth(FilmPalette.cream, run: run, outer: true)
            if overview {
                strokeWidth(FilmPalette.coral, run: run, outer: false)
            } else {
                strokeWidth(FilmPalette.coralLight, run: run, outer: false, alpha: 0.85)
            }
            _ = index
        }
        if !overview, routeSamplers.indices.contains(s.runIndex), let sampler = routeSamplers[s.runIndex] as FilmRoutePathSampler? {
            let from = min(s.runStartFraction, s.runFraction)
            let to = max(s.runStartFraction, s.runFraction)
            if to - from > 0.0005 {
                let pts = sampler.points(from: from, to: to, segments: 24)
                guard let center = cameraProjectCenter(pts, camera: s.camera), let proj = s.camera.project(center) else { return }
                let width = max(2, CGFloat(0.16 * proj.scale))
                let path = CGMutablePath()
                var has = false
                for p in pts {
                    if let q = s.camera.project(p) {
                        if has { path.addLine(to: q.point) } else { path.move(to: q.point); has = true }
                    } else { has = false }
                }
                ctx.setStrokeColor(FilmPalette.coral)
                ctx.setLineWidth(width)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.addPath(path)
                ctx.strokePath()
                // Leading dot.
                if let q = s.camera.project(sampler.position(s.runFraction)) {
                    FilmDraw.fillEllipse(ctx, x: q.x, y: q.y, rx: CGFloat(0.07 * q.scale), ry: CGFloat(0.07 * q.scale),
                                         color: FilmPalette.cream)
                }
            }
        }
    }

    private func cameraProjectCenter(_ points: [FilmV3], camera: FilmProjection) -> FilmV3? {
        guard !points.isEmpty else { return nil }
        var sum = FilmV3.zero
        for p in points { sum = sum + p }
        return sum * (1.0 / Double(points.count))
    }

    private func drawPetals(_ ctx: CGContext, scene s: Scene, viewport: FootprintFilmViewport) {
        let intensity: Double
        switch s.shot.action {
        case .stroll: intensity = 0.9
        case .sip, .cafePause: intensity = 0.55
        case .run: intensity = 0.5
        case .pause, .still: intensity = 0.5
        default: intensity = s.shot.kind == .finale ? 0.85 : 0.35
        }
        if s.overviewFinale { return }
        let random = FilmRandom(seed: plan.seed ^ 0x1234567)
        let count = 12
        for i in 0..<count {
            let speed = 26 + random.unit(UInt64(700 + i)) * 42
            let drift = 30 + random.unit(UInt64(720 + i)) * 80
            let time = s.t * speed + Double(i) * 97
            let x = CGFloat((time.truncatingRemainder(dividingBy: viewport.designWidth + 180)) - 90
                + random.unit(UInt64(740 + i)) * 260)
            let y = CGFloat(200 + (Double(i) * 131 + s.t * drift).truncatingRemainder(dividingBy: viewport.designHeight - 620))
            let size = CGFloat(5 + random.unit(UInt64(760 + i)) * 8)
            let alpha = CGFloat((0.35 + 0.35 * random.unit(UInt64(780 + i))) * intensity)
            ctx.saveGState()
            ctx.translateBy(x: x, y: y)
            ctx.rotate(by: CGFloat(time * 0.012 + Double(i)))
            let color = i % 3 == 0 ? FilmPalette.coralLight : FilmPalette.cream
            ctx.setFillColor(FilmColor.withAlpha(color, alpha))
            ctx.fillEllipse(in: CGRect(x: -size, y: -size * 0.42, width: size * 2, height: size * 0.84))
            ctx.restoreGState()
        }
    }

    private func drawVignette(_ ctx: CGContext, viewport: FootprintFilmViewport) {
        FilmDraw.fillRadialGradient(ctx, center: CGPoint(x: viewport.centerX, y: 860 + viewport.verticalOffset),
                                    radius: 1180 * max(1, viewport.designWidth / 1080 * 0.75),
                                    colors: [FilmColor.rgb(0x082B2D, alpha: 0),
                                             FilmColor.rgb(0x082B2D, alpha: 0.04),
                                             FilmColor.rgb(0x082B2D, alpha: 0.26)],
                                    locations: [0, 0.58, 1])
    }

    private func drawCaptions(_ ctx: CGContext, scene s: Scene, viewport: FootprintFilmViewport) {
        let shot = s.shot
        let isFinale = shot.kind == .finale
        var alphaIn: Double
        var alphaOut = 1.0
        var detailAlpha: Double
        if isFinale {
            alphaIn = s.shotIndex == 0 ? 1 : FilmEase.smooth(FilmEase.clamp(s.t / 0.28))
            if s.overviewFinale {
                detailAlpha = FilmEase.smooth(FilmEase.clamp((s.p - 0.30) / 0.30))
            } else {
                detailAlpha = FilmEase.smooth(FilmEase.clamp((s.t - 0.20) / 0.35))
            }
        } else {
            alphaIn = s.shotIndex == 0 ? 1 : FilmEase.smooth(FilmEase.clamp(s.t / 0.24))
            let outStart = max(0, s.duration - 0.18)
            alphaOut = 1 - FilmEase.smooth(FilmEase.clamp((s.t - outStart) / 0.18))
            detailAlpha = alphaIn * alphaOut
        }
        let alpha = alphaIn * alphaOut
        if alpha < 0.006 && detailAlpha < 0.006 { return }

        // Bottom scrim.
        let scrimTop = viewport.designHeight - 680
        let scrim = CGRect(x: 0, y: scrimTop, width: viewport.designWidth, height: 680)
        FilmDraw.fillLinearGradient(ctx, path: CGPath(rect: scrim, transform: nil),
                                    colors: [FilmColor.rgb(0x06282A, alpha: 0),
                                             FilmColor.rgb(0x06282A, alpha: 0.46),
                                             FilmColor.rgb(0x06282A, alpha: 0.86),
                                             FilmColor.rgb(0x06282A, alpha: 0.92)],
                                    locations: [0, 0.34, 0.72, 1],
                                    start: CGPoint(x: viewport.centerX, y: scrimTop),
                                    end: CGPoint(x: viewport.centerX, y: viewport.designHeight))

        let rise = CGFloat((1 - alphaIn) * 18)
        let titleSize: CGFloat = 86
        let detailSize: CGFloat = 46
        let titleColor = FilmColor.rgb(0xFFF8E7)
        let detailColor = FilmColor.rgb(0xFFD27A)
        let centerX = CGFloat(viewport.centerX)
        let titleBaseline = CGFloat(viewport.designHeight - 408) + rise
        let detailBaseline = CGFloat(viewport.designHeight - 328) + rise
        // Soft shadows for legibility.
        FilmText.draw(shot.captionTitle, fontName: FilmText.serifBold, size: titleSize,
                      color: FilmColor.rgb(0x031A1C, alpha: 0.45), in: ctx, centerX: centerX,
                      baseline: titleBaseline + 4, maxWidth: 840, alpha: CGFloat(alpha), tracking: 2)
        FilmText.draw(shot.captionTitle, fontName: FilmText.serifBold, size: titleSize,
                      color: titleColor, in: ctx, centerX: centerX, baseline: titleBaseline,
                      maxWidth: 840, alpha: CGFloat(alpha), tracking: 2)
        if let detail = shot.captionDetail, !detail.isEmpty {
            FilmText.draw(detail, fontName: FilmText.sansSemi, size: detailSize,
                          color: FilmColor.rgb(0x031A1C, alpha: 0.4), in: ctx, centerX: centerX,
                          baseline: detailBaseline + 3, maxWidth: 820, alpha: CGFloat(detailAlpha), tracking: 1)
            FilmText.draw(detail, fontName: FilmText.sansSemi, size: detailSize,
                          color: detailColor, in: ctx, centerX: centerX, baseline: detailBaseline,
                          maxWidth: 820, alpha: CGFloat(detailAlpha), tracking: 1)
        }
    }

    // MARK: - Camera math helpers

    private var upVector: FilmV3 { FilmV3(x: 0, y: 1, z: 0) }

    private func forwardVector(_ heading: Double) -> FilmV3 {
        FilmV3(x: cos(heading), y: 0, z: sin(heading))
    }

    private func rightVector(_ heading: Double) -> FilmV3 {
        FilmV3(x: -sin(heading), y: 0, z: cos(heading))
    }

    private func normalizedAngle(_ angle: Double) -> Double {
        var a = angle.truncatingRemainder(dividingBy: 2 * Double.pi)
        if a > Double.pi { a -= 2 * Double.pi }
        if a < -Double.pi { a += 2 * Double.pi }
        return a
    }

    private func groundPoint(screenX: Double, screenY: Double, camera: FilmProjection) -> FilmV3? {
        let dx = (screenX - camera.cx) / camera.focal
        let dy = (camera.cy - screenY) / camera.focal
        let direction = camera.forward + camera.right * dx + camera.up * dy
        guard direction.y < -1e-4 else { return nil }
        let t = -camera.position.y / direction.y
        guard t > 0.2, t.isFinite else { return nil }
        let p = camera.position + direction * t
        return FilmV3(x: p.x, y: 0, z: p.z)
    }

    private func followCamera(aim: FilmV3, heading: Double, relAz: Double, el: Double, dist: Double,
                              viewport: FootprintFilmViewport) -> FilmProjection {
        let f = forwardVector(heading)
        let r = rightVector(heading)
        let offset = (f * cos(relAz) + r * sin(relAz)).normalized
        let position = aim + offset * (cos(el) * dist) + upVector * (sin(el) * dist)
        return FilmProjection(position: position, target: aim, fovY: 0.56,
                              centerY: 860 + viewport.verticalOffset, centerX: viewport.centerX)
    }

    private func fitOverviewCamera(routeWorldRuns: [[FilmV3]], centerY: Double,
                                   viewport: FootprintFilmViewport) -> FilmProjection {
        let el = 0.98
        let direction = FilmV3(x: 0, y: sin(el), z: cos(el))
        let target = FilmV3.zero
        let rxWindow = 430.0 * viewport.widthFactor
        let ryWindow = 350.0 * viewport.heightFactor
        var dist = 26.0
        for _ in 0..<8 {
            let camera = FilmProjection(position: target + direction * dist, target: target, fovY: 0.56,
                                        centerY: centerY, centerX: viewport.centerX)
            var maxRatio = 0.0
            for run in routeWorldRuns {
                let step = max(1, run.count / 64)
                for (i, p) in run.enumerated() where i % step == 0 {
                    if let q = camera.project(p) {
                        let rx = abs(Double(q.x) - viewport.centerX) / rxWindow
                        let ry = abs(Double(q.y) - centerY) / ryWindow
                        maxRatio = max(maxRatio, max(rx, ry))
                    }
                }
            }
            if maxRatio < 0.01 { break }
            let factor = max(0.45, min(2.2, maxRatio))
            dist *= factor
            if abs(factor - 1) < 0.02 { break }
        }
        return FilmProjection(position: target + direction * dist, target: target, fovY: 0.56,
                              centerY: centerY, centerX: viewport.centerX)
    }
}

private extension FilmProjection {
    var targetPoint: FilmV3 { position + forward * 8 }
}

private extension Array {
    func randomElementStable(rng: inout FilmRandom) -> Element? {
        guard !isEmpty else { return nil }
        let index = Int(rng.unit(UInt64(count)) * Double(count)) % count
        return self[index]
    }
}
