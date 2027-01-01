import CoreGraphics
import Foundation

struct FilmActorInput {
    let action: FootprintFilmAction
    let isFinale: Bool
    let gesture: FootprintFilmGesture?
    let root: FilmV3
    let heading: Double
    let phase: Double
    let gaitWeight: Double
    let travelled: Double
    let camera: FilmProjection
    let localTime: Double
    let progress: Double
    let duration: Double
    let seed: UInt64
    let shotIndex: Int
    let overviewFinale: Bool
}

struct FilmActorFrame {
    let input: FilmActorInput
    let root: FilmV3
    let forward: FilmV3
    let right: FilmV3
    let up: FilmV3
    let pelvis: FilmV3
    let shoulderCenter: FilmV3
    let torsoAxis: FilmV3
    let headCenter: FilmV3
    let headF: FilmV3
    let headR: FilmV3
    let headU: FilmV3
    let mouth: FilmV3
    let shoulderL: FilmV3
    let shoulderR: FilmV3
    let elbowL: FilmV3
    let elbowR: FilmV3
    let handL: FilmV3
    let handR: FilmV3
    let hipL: FilmV3
    let hipR: FilmV3
    let kneeL: FilmV3
    let kneeR: FilmV3
    let ankleL: FilmV3
    let ankleR: FilmV3
    let footPitchL: Double
    let footPitchR: Double
    let footLiftL: Double
    let footLiftR: Double
    let lean: Double
    let twist: Double
    let hipHeight: Double
    let eyesClosed: Double
    let smile: Double
    let cupScale: Double
    let cupAxis: FilmV3
    let cupBottom: FilmV3
    let cupRim: FilmV3
    let cupSteam: Double
    let bikeWeight: Double
    let discWeight: Double
    let hover: Double
}

enum FilmActorRig {
    static let hipBase = 0.74
    static let torsoLength = 0.43
    static let neckToHead = 0.275
    static let thigh = 0.345
    static let shin = 0.325
    static let ankleStanding = 0.115
    static let upperArm = 0.25
    static let forearm = 0.235
    static let hipHalfWidth = 0.125
    static let shoulderHalfWidth = 0.29
    static let cupHeight = 0.195

    private static func local(_ root: FilmV3, _ f: FilmV3, _ r: FilmV3, _ up: FilmV3,
                              right: Double, up u: Double, fwd: Double) -> FilmV3 {
        root + r * right + up * u + f * fwd
    }

    private static func frac(_ value: Double) -> Double {
        let x = value - floor(value)
        return x < 0 ? x + 1 : x
    }

    private static func solveSagittal(hipHeight: Double, targetFwd: Double, targetUp: Double,
                                      l1: Double, l2: Double, kneeForward: Bool = true)
        -> (kneeFwd: Double, kneeUp: Double, ankleFwd: Double, ankleUp: Double) {
        let dz = targetFwd
        let dy = targetUp - hipHeight
        let rawD = max(1e-5, hypot(dz, dy))
        let clampedD = min(l1 + l2 - 0.004, max(abs(l1 - l2) + 0.004, rawD))
        let scale = clampedD / rawD
        let az = dz * scale
        let ay = dy * scale
        let phi = atan2(ay, az)
        let cosK = max(-1, min(1, (l1 * l1 + clampedD * clampedD - l2 * l2) / (2 * l1 * clampedD)))
        let kappa = acos(cosK)
        let kneeAngle = phi + (kneeForward ? kappa : -kappa)
        let kneeFwd = l1 * cos(kneeAngle)
        let kneeUp = hipHeight + l1 * sin(kneeAngle)
        return (kneeFwd, kneeUp, targetFwd + az - dz, targetUp + ay - dy)
    }

    private static func solveArm(shoulder: FilmV3, target: FilmV3, pole: FilmV3,
                                 camera: FilmProjection) -> (elbow: FilmV3, hand: FilmV3) {
        let delta = target - shoulder
        let raw = max(1e-5, delta.length)
        let reach = upperArm + forearm - 0.004
        let d = min(reach, max(abs(upperArm - forearm) + 0.004, raw))
        let dir = delta * (1 / raw)
        let hand = shoulder + dir * d
        let cosA = max(-1, min(1, (upperArm * upperArm + d * d - forearm * forearm) / (2 * upperArm * d)))
        let sinA = (max(0, 1 - cosA * cosA)).squareRoot()
        var offset = pole - dir * pole.dot(dir)
        if offset.length < 1e-4 {
            offset = camera.right.cross(dir)
            if offset.length < 1e-4 { offset = FilmV3(x: 0, y: -1, z: 0) }
        }
        let elbow = shoulder + dir * (upperArm * cosA) + offset.normalized * (upperArm * sinA)
        return (elbow, hand)
    }

    private static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    private static func clamp(_ v: Double, _ lo: Double = 0, _ hi: Double = 1) -> Double { min(hi, max(lo, v)) }

    static func solve(_ input: FilmActorInput) -> FilmActorFrame {
        let t = input.localTime
        let p = input.progress
        let action = input.action
        let root = input.root
        let heading = input.heading
        let forward = FilmV3(x: cos(heading), y: 0, z: sin(heading))
        let right = FilmV3(x: -sin(heading), y: 0, z: cos(heading))
        let up = FilmV3.up
        let basisYaw = heading

        let actsAsEvent = !input.isFinale && !input.overviewFinale
        let isGait = actsAsEvent && (action == .walk || action == .run || action == .stroll || action == .hike)
        let isCycle = actsAsEvent && action == .cycle
        let isNeutral = actsAsEvent && action.isNeutralTravel
        let gait = isGait && !input.overviewFinale ? input.gaitWeight : 0
        let cycle = isCycle ? 1.0 : 0.0
        let disc = isNeutral ? 1.0 : 0.0

        // Defaults, then action-specific expression and posture.
        var lean = 0.0
        var twist = 0.0
        var headYawExtra = 0.0
        var headPitch = 0.0
        var eyesClosed = 0.0
        var smile = 0.35
        var hipHeight = hipBase + 0.012 * sin(2 * Double.pi * 0.42 * t + Double(input.shotIndex))
        var bob = 0.0
        var stride = 1.0
        var stance = 0.60
        var liftHeight = 0.10
        var armSwingAmp = 0.20
        var armPump = 0.0
        var cupScale = 0.0
        var cupAxis = FilmV3.up
        var cupSteam = 0.0
        var hover = 0.0
        var lookUp = 0.0
        var lookDown = 0.0
        var weightShift = 0.0
        var handsOnStraps = 0.0
        var handsOnHips = 0.0
        var handOnKnee = 0.0
        var wipeBrow = 0.0
        var toast = 0.0

        // Deterministic blink.
        let blinkCycle = 2.6 + Double(input.seed % 5) * 0.11
        let blinkPhase = (t + Double(input.shotIndex) * 0.37 + Double((input.seed >> 8) % 100) * 0.013)
            .truncatingRemainder(dividingBy: blinkCycle)
        let blink = 1 - FilmEase.step(0.0, 0.10, abs(blinkPhase - 0.06))
        eyesClosed = FilmEase.clamp(blink * 0.92)

        if actsAsEvent {
        switch action {
        case .walk:
            stride = 1.02; stance = 0.60; liftHeight = 0.105; bob = 0.022; armSwingAmp = 0.16
            lean = 0.065
            smile = 0.42
        case .run:
            stride = 2.5; stance = 0.36; liftHeight = 0.24; bob = 0.022; armSwingAmp = 0.40; armPump = 1
            lean = 0.42
            smile = 0.22
            eyesClosed = max(eyesClosed, 0.10)
        case .stroll:
            stride = 0.92; stance = 0.62; liftHeight = 0.065; bob = 0.017; armSwingAmp = 0.095
            lean = 0.03
            smile = 0.55
            lookUp = 0.13 * FilmEase.step(0.25, 0.75, p)
        case .hike:
            stride = 1.05; stance = 0.58; liftHeight = 0.135; bob = 0.022; armSwingAmp = 0.17
            lean = 0.12
            smile = 0.42
            lookUp = 0.10 * FilmEase.step(0.35, 0.8, p)
        case .cycle:
            lean = 0.34
            smile = 0.55
            headPitch = 0.02
        case .trace, .transit, .boat, .flight:
            lean = 0.02 + 0.02 * sin(2 * Double.pi * 0.5 * t)
            smile = 0.48
            hover = 0.11 + 0.035 * sin(2 * Double.pi * 0.55 * t + 0.7)
            weightShift = 0.03 * sin(2 * Double.pi * 0.35 * t)
            handsOnStraps = 0.75
            lookUp = 0.15
        case .sip:
            let settle = FilmEase.smooth(FilmEase.clamp(t / 0.55))
            lean = 0.105 * (1 - settle)
            bob = -0.035 * (1 - settle)
            hipHeight += bob
            weightShift = 0.02 * (1 - settle)
            smile = 0.35 + 0.55 * FilmEase.step(2.35, 2.85, t)
            // Eyes close during the sip itself.
            let sipClosed = FilmEase.step(1.20, 1.36, t) * (1 - FilmEase.step(1.76, 1.94, t))
            eyesClosed = max(eyesClosed, sipClosed * 0.96)
            // Head meets the cup, tilts back for the sip, then returns.
            lookDown = FilmEase.step(0.55, 1.1, t) * (1 - FilmEase.step(1.15, 1.35, t)) * 0.10
            let sipTilt = FilmEase.step(1.15, 1.38, t) * (1 - FilmEase.step(1.74, 2.0, t))
            headPitch = -lookDown + sipTilt * 0.17
            // A satisfied little nod after lowering the cup.
            let nod = FilmEase.step(2.55, 2.8, t) * (1 - FilmEase.step(2.95, 3.2, t))
            headPitch -= nod * 0.07
            headYawExtra = -0.06 * FilmEase.step(0.5, 1.3, t) * (1 - FilmEase.step(2.4, 2.9, t))
            cupScale = FilmEase.step(0.06, 0.36, t)
            cupSteam = cupScale
        case .cafePause:
            lean = 0.0
            smile = 0.52
            weightShift = 0.035 * sin(2 * Double.pi * 0.32 * t + 0.5)
            headYawExtra = 0.24 * sin(2 * Double.pi * 0.24 * t + 0.4) * FilmEase.step(0.25, 0.8, t)
            headPitch = 0.04 * sin(2 * Double.pi * 0.28 * t)
            handsOnStraps = 0.65
        case .pause:
            lean = 0.0
            smile = 0.45
            weightShift = 0.04 * sin(2 * Double.pi * 0.3 * t)
            headYawExtra = 0.3 * sin(2 * Double.pi * 0.26 * t + 0.3) * FilmEase.step(0.2, 0.7, t)
            lookUp = 0.08 * FilmEase.step(0.7, 1.4, t)
            handsOnHips = 0.35 * FilmEase.step(0.5, 1.0, t)
        case .still:
            smile = 0.34
            weightShift = 0.025 * sin(2 * Double.pi * 0.35 * t)
            headYawExtra = 0.32 * sin(2 * Double.pi * 0.32 * t)
            headPitch = 0.05 * sin(2 * Double.pi * 0.4 * t + 0.6)
            handsOnStraps = 0.4
        }
        } else {
            smile = 0.55
            handsOnStraps = input.overviewFinale ? 0.25 : 0.0
        }

        // Finale gestures.
        if input.isFinale && !input.overviewFinale, let gesture = input.gesture {
            smile = 0.78
            switch gesture {
            case .raiseCup:
                cupScale = FilmEase.step(0.02, 0.3, t)
                cupSteam = cupScale
                toast = FilmEase.step(0.18, 0.72, t)
                let settle = FilmEase.step(0.0, 0.4, t)
                lean = 0.02
                headPitch = 0.03 + 0.03 * sin(2 * Double.pi * 0.5 * t) * settle
                smile = 0.85 + 0.15 * FilmEase.step(0.6, 1.1, t)
                let nod = FilmEase.step(1.55, 1.82, t) * (1 - FilmEase.step(1.95, 2.2, t))
                headPitch -= nod * 0.09
                weightShift = 0.025 * sin(2 * Double.pi * 0.36 * t + 0.4)
            case .catchBreath:
                let bend = 1 - FilmEase.step(0.55, 1.15, t)
                handOnKnee = bend
                lean = 0.66 * bend + 0.04
                headPitch = -0.30 * bend
                bob = -0.105 * bend
                hipHeight += bob
                let wipe = FilmEase.step(1.05, 1.38, t) * (1 - FilmEase.step(1.48, 1.78, t))
                wipeBrow = wipe
                let breathe = (1 - bend) * 0.035 * sin(2 * Double.pi * 0.75 * t)
                lean += breathe * 0.25
                let nod = FilmEase.step(1.9, 2.15, t) * (1 - FilmEase.step(2.28, 2.5, t))
                headPitch += 0.05 + nod * 0.09
                smile = 0.55 + 0.35 * FilmEase.step(1.25, 1.7, t)
                handsOnHips = FilmEase.step(1.55, 1.95, t) * 0.75
            case .lookBack:
                let look = FilmEase.step(0.05, 0.45, t) * (1 - FilmEase.step(0.55, 1.0, t))
                twist = -0.36 * look
                headYawExtra = -1.05 * look
                lean = 0.03
                headPitch = 0.04 * (1 - look)
                let nod = FilmEase.step(1.65, 1.9, t) * (1 - FilmEase.step(2.02, 2.3, t))
                headPitch -= nod * 0.07
                handsOnStraps = 0.85
                smile = 0.6 + 0.35 * FilmEase.step(0.9, 1.35, t)
                weightShift = 0.03 * sin(2 * Double.pi * 0.4 * t)
            case .handsOnHips:
                handsOnHips = FilmEase.step(0.08, 0.5, t)
                lean = -0.035 * handsOnHips
                smile = 0.85
                let nod = FilmEase.step(1.35, 1.62, t) * (1 - FilmEase.step(1.75, 2.02, t))
                headPitch = 0.03 - nod * 0.09
                weightShift = 0.035 * sin(2 * Double.pi * 0.38 * t)
            case .restOnStraps:
                handsOnStraps = FilmEase.step(0.06, 0.45, t)
                lean = 0.02
                smile = 0.82
                let nod = FilmEase.step(1.1, 1.4, t) * (1 - FilmEase.step(1.55, 1.85, t))
                headPitch = 0.03 - nod * 0.08
                weightShift = 0.03 * sin(2 * Double.pi * 0.36 * t + 0.2)
            }
        }

        // Gait phase driven by actual visual travel so feet never slide.
        let phase = input.phase
        if gait > 0 {
            twist += sin(phase) * (armPump > 0.5 ? 0.14 : 0.08) * gait
        }
        let gaitBob = gait > 0 ? bob * (1 - cos(2 * phase)) * 0.9 : 0
        let breathing = (gait > 0 ? 0.2 : 1) * 0.012 * sin(2 * Double.pi * 0.42 * t + Double(input.shotIndex))
        var hipUp = hipBase + gaitBob + breathing + bob + (isCycle ? 0.11 : 0) + (isNeutral ? hover : 0)
        if action == .sip { hipUp = hipBase + bob + breathing }

        // Pelvis and torso.
        let pelvis = root + up * hipUp + right * weightShift
        let torsoAxis = (forward * sin(lean) + up * cos(lean)).normalized
        let shoulderCenter = pelvis + torsoAxis * torsoLength
        let torsoF = FilmV3(x: cos(basisYaw + twist), y: 0, z: sin(basisYaw + twist))
        let torsoR = FilmV3(x: -sin(basisYaw + twist), y: 0, z: cos(basisYaw + twist))
        let shoulderL = shoulderCenter - torsoR * shoulderHalfWidth
        let shoulderR = shoulderCenter + torsoR * shoulderHalfWidth

        // Head orientation.
        let yaw = basisYaw + twist * 0.75 + headYawExtra
        let pitch = headPitch + lookUp - lookDown
        let headHorizontal = FilmV3(x: cos(yaw), y: 0, z: sin(yaw))
        let headF = (headHorizontal * cos(pitch) + up * sin(pitch)).normalized
        let headRBase = FilmV3(x: -sin(yaw), y: 0, z: cos(yaw))
        let headU = headRBase.cross(headF).normalized
        let headR = headF.cross(headU).normalized
        let headCenter = shoulderCenter + torsoAxis * neckToHead + headHorizontal * 0.025
        let mouth = headCenter + headF * 0.292 + headU * (-0.105)

        // Legs & feet.
        var footPitchL = 0.0
        var footPitchR = 0.0
        var liftL = 0.0
        var liftR = 0.0
        var fwdL = 0.0
        var fwdR = 0.0
        var sideL = -hipHalfWidth
        var sideR = hipHalfWidth
        var ankleUpL = ankleStanding
        var ankleUpR = ankleStanding

        if isCycle {
            let crank = phase
            let radius = 0.125
            let crankFwd = 0.02
            let crankUp = 0.36
            fwdR = crankFwd + radius * cos(crank)
            ankleUpR = crankUp + radius * sin(crank)
            fwdL = crankFwd + radius * cos(crank + Double.pi)
            ankleUpL = crankUp + radius * sin(crank + Double.pi)
            sideR = 0.10; sideL = -0.10
            footPitchR = -0.28 * sin(crank) - 0.1
            footPitchL = -0.28 * sin(crank + Double.pi) - 0.1
            liftR = 0; liftL = 0
        } else if gait > 0 {
            let uL = frac(phase / (2 * Double.pi))
            let uR = frac(phase / (2 * Double.pi) + 0.5)
            let feet: [(Double, Double, Double, Double, Double)] = [(uL, -1, stride, stance, liftHeight), (uR, 1, stride, stance, liftHeight)]
            var results: [(fwd: Double, lift: Double, pitch: Double)] = []
            for (u, _, strideV, stanceV, liftV) in feet {
                if u < stanceV {
                    let z = (stanceV * 0.5 - u) * strideV
                    let st = u / stanceV
                    var pitch = 0.0
                    if st < 0.22 {
                        pitch = 0.26 * (1 - FilmEase.smooth(st / 0.22))
                    } else if st > 0.72 {
                        pitch = -0.48 * FilmEase.smooth((st - 0.72) / 0.28)
                    }
                    results.append((z * gait, 0, pitch * gait))
                } else {
                    let sw = (u - stanceV) / (1 - stanceV)
                    let z = FilmEase.lerp(-stanceV * 0.5, stanceV * 0.5, FilmEase.smooth(sw)) * strideV
                    let lift = liftV * sin(Double.pi * sw) * gait
                    let pitch = FilmEase.lerp(-0.48, 0.26, FilmEase.smooth(sw)) * gait
                    results.append((z * gait, lift, pitch))
                }
            }
            fwdL = results[0].fwd; liftL = results[0].lift; footPitchL = results[0].pitch
            fwdR = results[1].fwd; liftR = results[1].lift; footPitchR = results[1].pitch
            sideL = -hipHalfWidth * (1 - 0.16 * gait)
            sideR = hipHalfWidth * (1 - 0.16 * gait)
            ankleUpL = ankleStanding + liftL
            ankleUpR = ankleStanding + liftR
        } else if isNeutral {
            sideL = -0.13; sideR = 0.13
            fwdL = 0.03; fwdR = -0.02
            footPitchL = 0.0; footPitchR = 0.0
            hipUp += 0.0
        } else if action == .run && input.isFinale {
            // Catch breath stance: feet shoulder width.
        } else {
            sideL = -0.12; sideR = 0.12
            fwdL = 0.015; fwdR = -0.01
        }
        if input.overviewFinale {
            sideL = -0.12; sideR = 0.12; fwdL = 0.01; fwdR = -0.01
            footPitchL = 0; footPitchR = 0; liftL = 0; liftR = 0
            hipUp = hipBase + breathing
        }

        let hipL = root + right * (sideL) + up * hipUp
        let hipR = root + right * (sideR) + up * hipUp
        let legL = solveSagittal(hipHeight: hipUp, targetFwd: fwdL, targetUp: ankleUpL, l1: thigh, l2: shin)
        let legR = solveSagittal(hipHeight: hipUp, targetFwd: fwdR, targetUp: ankleUpR, l1: thigh, l2: shin)
        let kneeL = root + right * sideL + forward * legL.kneeFwd + up * legL.kneeUp
        let kneeR = root + right * sideR + forward * legR.kneeFwd + up * legR.kneeUp
        let ankleL = root + right * sideL + forward * legL.ankleFwd + up * legL.ankleUp
        let ankleR = root + right * sideR + forward * legR.ankleFwd + up * legR.ankleUp

        // Hands & arms default swing.
        var handTargetL = root + torsoR * (-0.34) + torsoF * 0.06 + up * (shoulderCenter.y - 0.36)
        var handTargetR = root + torsoR * 0.34 + torsoF * 0.06 + up * (shoulderCenter.y - 0.36)
        var poleL = (torsoF * -0.6 + torsoR * -0.7 + up * -0.25)
        var poleR = (torsoF * -0.6 + torsoR * 0.7 + up * -0.25)

        if gait > 0 {
            let swing = cos(phase) * gait
            if armPump > 0.5 {
                // Elbows stay bent and tucked, pumping close to the jacket.
                handTargetR = root + torsoR * 0.24 + torsoF * (0.18 + swing * 0.40) + up * (shoulderCenter.y - 0.17 + abs(swing) * 0.04)
                handTargetL = root + torsoR * -0.24 + torsoF * (0.18 - swing * 0.40) + up * (shoulderCenter.y - 0.17 + abs(swing) * 0.04)
                poleR = torsoF * -0.9 + torsoR * 0.25 + up * -0.35
                poleL = torsoF * -0.9 + torsoR * -0.25 + up * -0.35
            } else {
                handTargetR = root + torsoR * 0.37 + torsoF * (swing * armSwingAmp + 0.02) + up * (shoulderCenter.y - 0.42 + abs(swing) * 0.02)
                handTargetL = root + torsoR * -0.37 + torsoF * (-swing * armSwingAmp + 0.02) + up * (shoulderCenter.y - 0.42 + abs(swing) * 0.02)
                poleR = torsoF * -0.4 + torsoR * 0.55 + up * -0.3
                poleL = torsoF * -0.4 + torsoR * -0.55 + up * -0.3
            }
            // Stroll head looks up from the ground and shoulders relax.
            if action == .stroll {
                handTargetL = handTargetL + torsoR * 0.01
            }
        } else if isCycle {
            handTargetR = root + torsoR * 0.21 + torsoF * 0.36 + up * (shoulderCenter.y - 0.06)
            handTargetL = root + torsoR * -0.21 + torsoF * 0.36 + up * (shoulderCenter.y - 0.06)
            poleR = torsoR * 0.8 + torsoF * -0.2 + up * -0.35
            poleL = torsoR * -0.8 + torsoF * -0.2 + up * -0.35
        }

        // Stationary hands: straps / hips / knees / sip / finale gestures.
        if handsOnStraps > 0.001 {
            let targetR = root + torsoR * 0.21 + torsoF * 0.17 + up * (shoulderCenter.y - 0.17)
            let targetL = root + torsoR * -0.21 + torsoF * 0.17 + up * (shoulderCenter.y - 0.17)
            handTargetR = handTargetR + (targetR - handTargetR) * handsOnStraps
            handTargetL = handTargetL + (targetL - handTargetL) * handsOnStraps
            poleR = torsoR * 0.85 + torsoF * -0.15 + up * -0.3
            poleL = torsoR * -0.85 + torsoF * -0.15 + up * -0.3
        }
        if handsOnHips > 0.001 {
            let targetR = root + torsoR * 0.31 + torsoF * 0.02 + up * (hipUp + 0.13)
            let targetL = root + torsoR * -0.31 + torsoF * 0.02 + up * (hipUp + 0.13)
            handTargetR = handTargetR + (targetR - handTargetR) * handsOnHips
            handTargetL = handTargetL + (targetL - handTargetL) * handsOnHips
            poleR = torsoR * 0.95 + torsoF * 0.25 + up * 0.05
            poleL = torsoR * -0.95 + torsoF * 0.25 + up * 0.05
        }
        if handOnKnee > 0.001 {
            let targetR = root + torsoR * 0.22 + torsoF * 0.36 + up * 0.52
            let targetL = root + torsoR * -0.22 + torsoF * 0.36 + up * 0.52
            handTargetR = handTargetR + (targetR - handTargetR) * handOnKnee
            handTargetL = handTargetL + (targetL - handTargetL) * handOnKnee
            poleR = torsoR * 0.8 + torsoF * -0.4 + up * -0.15
            poleL = torsoR * -0.8 + torsoF * -0.4 + up * -0.15
        }
        if wipeBrow > 0.001 {
            let target = headCenter + headF * 0.25 + headU * 0.14 + headR * 0.06 + headR * (0.05 * sin(2 * Double.pi * 1.4 * t))
            handTargetR = handTargetR + (target - handTargetR) * wipeBrow
            poleR = torsoR * 0.85 + up * 0.15 + torsoF * 0.1
        }
        if toast > 0.001 {
            let rest = root + torsoR * 0.33 + torsoF * 0.10 + up * 0.86
            let raised = root + torsoR * 0.31 + torsoF * 0.36 + up * 1.14 + up * (0.025 * sin(2 * Double.pi * 0.85 * t))
            let target = rest + (raised - rest) * toast
            handTargetR = handTargetR + (target - handTargetR) * min(1, toast * 1.4)
            poleR = torsoR * 0.85 + torsoF * 0.05 + up * -0.25
        }

        // Sip arm path is computed after the mouth position is fixed.
        var sipTilt = 0.0
        if action == .sip && !input.isFinale {
            let cupVisible = FilmEase.step(0.06, 0.36, t)
            let lift = FilmEase.step(0.62, 1.28, t)
            let lower = FilmEase.step(1.82, 2.44, t)
            let raised = lift * (1 - lower)
            let restPos = root + torsoR * 0.34 + torsoF * 0.11 + up * 0.86
            let dirToHand = (torsoR * 0.055 + torsoF * 0.12 - up * 0.155).normalized
            let sipPos = mouth + dirToHand * (cupHeight * 0.5 + 0.012)
            var target = restPos + (sipPos - restPos) * raised
            // Small arc out and up during lift.
            target = target + up * (0.05 * sin(Double.pi * raised)) + torsoF * (0.04 * sin(Double.pi * raised))
            if cupVisible < 0.99 {
                let hidden = root + torsoR * 0.34 + torsoF * 0.0 + up * 0.72
                target = hidden + (target - hidden) * cupVisible
            }
            handTargetR = target
            poleR = torsoR * 0.9 + torsoF * -0.1 + up * -0.2
            sipTilt = FilmEase.step(1.04, 1.32, t) * (1 - FilmEase.step(1.80, 2.08, t))
        }

        // Solve arms.
        let armL = solveArm(shoulder: shoulderL, target: handTargetL, pole: poleL, camera: input.camera)
        let armR = solveArm(shoulder: shoulderR, target: handTargetR, pole: poleR, camera: input.camera)
        let elbowL = armL.elbow
        let handL = armL.hand
        let elbowR = armR.elbow
        let handR = armR.hand

        // Cup pose.
        var cupBottom = handR
        var cupRim = handR
        var finalCupScale = cupScale
        if action == .sip && !input.isFinale {
            let upAxis = FilmV3.up
            let toMouth = (mouth - handR).normalized
            let axis = (upAxis * (1 - sipTilt) + toMouth * sipTilt).normalized
            // While raising, keep the cup upright; bring its rim to the mouth at the peak.
            let chosenAxis = sipTilt > 0.02 ? axis : upAxis
            cupRim = handR + chosenAxis * (cupHeight * 0.5)
            cupBottom = handR - chosenAxis * (cupHeight * 0.5)
            cupAxis = chosenAxis
            finalCupScale = cupScale
            // Recoil adjustment so the rim meets the lips exactly at the sip.
            if sipTilt > 0.5 {
                let desiredRim = mouth + headF * -0.004
                let shift = (desiredRim - cupRim) * FilmEase.smooth((sipTilt - 0.5) * 2)
                cupBottom = cupBottom + shift
                cupRim = cupRim + shift
            }
        } else if toast > 0.001 {
            let tilt = toast * 0.22
            let axis = (up * cos(tilt) + torsoF * sin(tilt)).normalized
            cupAxis = axis
            cupBottom = handR - axis * (cupHeight * 0.5)
            cupRim = handR + axis * (cupHeight * 0.5)
            finalCupScale = max(finalCupScale, cupScale)
            cupSteam = max(cupSteam, cupScale)
        } else if cupScale > 0.001 {
            let axis = up
            cupAxis = axis
            cupBottom = handR - axis * (cupHeight * 0.5)
            cupRim = handR + axis * (cupHeight * 0.5)
        }

        if input.overviewFinale {
            finalCupScale = 0
            cupSteam = 0
        }

        return FilmActorFrame(
            input: input, root: root, forward: forward, right: right, up: up,
            pelvis: pelvis, shoulderCenter: shoulderCenter, torsoAxis: torsoAxis,
            headCenter: headCenter, headF: headF, headR: headR, headU: headU, mouth: mouth,
            shoulderL: shoulderL, shoulderR: shoulderR, elbowL: elbowL, elbowR: elbowR,
            handL: handL, handR: handR,
            hipL: hipL, hipR: hipR, kneeL: kneeL, kneeR: kneeR, ankleL: ankleL, ankleR: ankleR,
            footPitchL: footPitchL, footPitchR: footPitchR, footLiftL: liftL, footLiftR: liftR,
            lean: lean, twist: twist, hipHeight: hipUp,
            eyesClosed: FilmEase.clamp(eyesClosed), smile: FilmEase.clamp(smile),
            cupScale: finalCupScale, cupAxis: cupAxis, cupBottom: cupBottom, cupRim: cupRim,
            cupSteam: cupSteam, bikeWeight: cycle, discWeight: disc, hover: hover)
    }
}
