import Foundation

enum FootprintFilmGesture: String, Equatable, Sendable {
    case raiseCup, catchBreath, lookBack, handsOnHips, restOnStraps

    var key: String { "gesture." + rawValue }
}

struct FootprintFilmSource: Sendable {
    let events: [FootprintFilmRawEvent]
    let routeSource: FootprintFilmRouteSource
    let copy: FootprintFilmCopy
}

struct FootprintFilmShot: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable { case event, finale }

    let index: Int
    let kind: Kind
    let eventIndex: Int?
    let action: FootprintFilmAction
    let frames: Range<Int>
    let startTime: Double
    let endTime: Double
    let captionTitle: String
    let captionDetail: String?
    let knownDuration: TimeInterval?
    let isFocus: Bool
    let gesture: FootprintFilmGesture?
    let routeRunIndex: Int?
    let routeStart: Double?
    let routeEnd: Double?
    let routeMarkerRunIndex: Int?
    let routeMarkerFraction: Double?
    let stageStart: Double
    let stageEnd: Double
}

struct FootprintFilmSummary: Equatable, Sendable {
    let clipCount: Int
    let totalSeconds: TimeInterval?
    let text: String
}

struct FootprintFilmPlan: Equatable, Sendable {
    let mode: FootprintFilmMode
    let fps: Int
    let width: Int
    let height: Int
    let totalFrames: Int
    let shots: [FootprintFilmShot]
    let route: FootprintFilmRouteGeometry?
    let summary: FootprintFilmSummary
    let seed: UInt64
    let posterFrame: Int
    let focusEventIndex: Int?
    let finaleGesture: FootprintFilmGesture
    let overviewMarkerRunIndex: Int?
    let overviewMarkerFraction: Double?

    var duration: Double { Double(totalFrames) / Double(fps) }
}

struct FootprintFilmShotBinding: Equatable, Sendable {
    let shotIndex: Int
    let token: String?
    let rawAction: FootprintFilmAction
    let canConfirmSip: Bool
    let isVisit: Bool
    let isCafeVisit: Bool
}

struct FootprintFilmResult: Equatable, Sendable {
    let plan: FootprintFilmPlan
    let bindings: [FootprintFilmShotBinding]
    let routeAvailable: Bool
}

enum FootprintFilmPlanner {
    static let fps = 30
    static let width = 1080
    static let height = 1920

    static func allowedActions(for raw: FootprintFilmRawEvent) -> [FootprintFilmAction] {
        if raw.isVisit {
            if raw.canConfirmSip || raw.isCafeVisit {
                return raw.canConfirmSip ? [.sip, .cafePause] : [.cafePause]
            }
            return [.pause]
        }
        var options = FootprintFilmAction.editOptionsForMove
        if !options.contains(raw.action) { options.append(raw.action) }
        return options
    }

    static func resolvedAction(for raw: FootprintFilmRawEvent, edit: FootprintFilmEdit?) -> (FootprintFilmAction, FootprintFilmEvidence) {
        guard let override = edit?.action, allowedActions(for: raw).contains(override) else {
            return (raw.action, raw.evidence)
        }
        return (override, .confirmed)
    }

    private struct VisibleEvent {
        let rawIndex: Int
        let raw: FootprintFilmRawEvent
        let action: FootprintFilmAction
        let evidence: FootprintFilmEvidence
    }

    static func build(source: FootprintFilmSource, draft: FootprintFilmDraftState,
                      requestedRoute: Bool) -> FootprintFilmResult? {
        let copy = source.copy
        var visible: [VisibleEvent] = []
        var hiddenVisits: [FootprintFilmCoordinate] = []
        var hiddenIntervals: [DateInterval] = []
        for (index, raw) in source.events.enumerated() {
            let edit = draft.edits[raw.token]
            if edit?.hidden == true {
                if raw.isVisit, let coordinate = raw.coordinate { hiddenVisits.append(coordinate) }
                if raw.action.isMove, let interval = raw.interval { hiddenIntervals.append(interval) }
                continue
            }
            let (action, evidence) = resolvedAction(for: raw, edit: edit)
            visible.append(VisibleEvent(rawIndex: index, raw: raw, action: action, evidence: evidence))
        }
        guard !visible.isEmpty else { return nil }

        let geometry = source.routeSource.geometry(hiddenVisits: hiddenVisits, hiddenIntervals: hiddenIntervals)
        let routeAvailable = geometry?.isValid == true
        let mode: FootprintFilmMode = requestedRoute && routeAvailable ? .route : .stage

        let focusIndex = focusIndex(visible: visible, requested: draft.focusToken)
        let highlight = visible[focusIndex]
        let finaleGesture = gesture(for: highlight.action)

        let intervals = visible.compactMap { event -> DateInterval? in
            guard let duration = event.raw.knownDuration, duration > 0, let interval = event.raw.interval else { return nil }
            return DateInterval(start: interval.start, duration: min(duration, interval.duration))
        }
        let allTimed = visible.allSatisfy { ($0.raw.knownDuration ?? 0) > 0 && $0.raw.interval != nil }
        let totalSeconds = allTimed ? unionLength(intervals) : nil
        let clipCount = visible.count
        let durationString = totalSeconds.flatMap { copy.duration($0) }
        let summaryText: String
        if let durationString {
            summaryText = copy.format("summary.withDuration", [String(clipCount), durationString])
        } else {
            summaryText = copy.format("summary.clips", [String(clipCount)])
        }
        let summary = FootprintFilmSummary(clipCount: clipCount, totalSeconds: totalSeconds, text: summaryText)

        // Route staging: each move shot advances at a natural toy pace along a
        // visible run. Fractions are shared with the renderer through the plan.
        var moveAssignments: [Int: (run: Int, start: Double, end: Double)] = [:]
        let runs = mode == .route ? (geometry?.runs ?? []) : []
        if mode == .route, !runs.isEmpty, let geometry {
            let scale = routeWorldScale(geometry.bounds)
            var perRun: [Int: [Int]] = [:]
            for (eventOffset, event) in visible.enumerated() where event.action.isMove {
                let runIndex = bestRun(for: event.raw.interval, runs: runs, used: Set(perRun.keys))
                perRun[runIndex, default: []].append(eventOffset)
            }
            for (runIndex, offsets) in perRun {
                let ordered = offsets.sorted()
                let runLengthWorld = max(0.001, runLength(runs[runIndex]) * scale)
                let desired = ordered.map { stageAdvance(for: visible[$0].action) }
                let available = max(0.12, min(0.86, 0.86)) * runLengthWorld
                let totalDesired = max(0.001, desired.reduce(0, +))
                let factor = min(1, available / totalDesired)
                var cursor = 0.08
                for (index, offset) in ordered.enumerated() {
                    let delta = desired[index] * factor / runLengthWorld
                    let start = cursor
                    let end = min(0.94, start + delta)
                    moveAssignments[offset] = (runIndex, start, max(start + 0.004, end))
                    cursor = max(start + 0.004, end)
                }
            }
        }
        var cursorRun = 0
        var cursorFraction = 0.35
        var routeMarkers: [Int: (run: Int, fraction: Double)] = [:]

        var shots: [FootprintFilmShot] = []
        var bindings: [FootprintFilmShotBinding] = []
        var elapsed = 0.0
        var frameCursor = 0
        var anchor = 0.0
        for (offset, event) in visible.enumerated() {
            let seconds = duration(for: event.action)
            let nextElapsed = elapsed + seconds
            let nextFrame = Int((nextElapsed * Double(fps)).rounded())
            let endFrame = max(frameCursor + 1, nextFrame)
            let isFocus = offset == focusIndex
            var runIndex: Int?
            var routeStart: Double?
            var routeEnd: Double?
            var markerRun: Int?
            var markerFraction: Double?
            let stageStart = anchor
            if event.action.isMove { anchor += stageAdvance(for: event.action) }
            let stageEnd = anchor
            if mode == .route, !runs.isEmpty {
                if event.action.isMove, let assignment = moveAssignments[offset] {
                    runIndex = assignment.run
                    routeStart = assignment.start
                    routeEnd = assignment.end
                    cursorRun = assignment.run
                    cursorFraction = assignment.end
                    markerRun = assignment.run
                    markerFraction = (assignment.start + assignment.end) / 2
                } else {
                    let run = min(cursorRun, runs.count - 1)
                    routeMarkers[offset] = (run, cursorFraction)
                    runIndex = run
                    routeStart = cursorFraction
                    routeEnd = cursorFraction
                    markerRun = run
                    markerFraction = cursorFraction
                }
            }
            let title = copy.text(event.action.captionKey)
            let detail = captionDetail(for: event.action, duration: event.raw.knownDuration, copy: copy)
            shots.append(FootprintFilmShot(
                index: shots.count, kind: .event, eventIndex: offset, action: event.action,
                frames: frameCursor..<endFrame, startTime: elapsed, endTime: nextElapsed,
                captionTitle: title, captionDetail: detail, knownDuration: event.raw.knownDuration,
                isFocus: isFocus, gesture: nil,
                routeRunIndex: runIndex, routeStart: routeStart, routeEnd: routeEnd,
                routeMarkerRunIndex: markerRun, routeMarkerFraction: markerFraction,
                stageStart: stageStart, stageEnd: stageEnd))
            bindings.append(FootprintFilmShotBinding(
                shotIndex: shots.count - 1, token: event.raw.token, rawAction: event.raw.action,
                canConfirmSip: event.raw.canConfirmSip, isVisit: event.raw.isVisit,
                isCafeVisit: event.raw.isCafeVisit))
            elapsed = nextElapsed
            frameCursor = endFrame
        }

        // Finale.
        let finaleSeconds = 2.8
        let finaleElapsed = elapsed + finaleSeconds
        let finaleFrame = max(frameCursor + 1, Int((finaleElapsed * Double(fps)).rounded()))
        var overviewRun: Int?
        var overviewFraction: Double?
        var finaleRun: Int?
        var finaleFraction: Double?
        if mode == .route, !runs.isEmpty {
            let highlightOffset = focusIndex
            let highlightEvent = visible[highlightOffset]
            if highlightEvent.action.isMove, let assignment = moveAssignments[highlightOffset] {
                overviewRun = assignment.run
                overviewFraction = (assignment.start + assignment.end) / 2
                finaleRun = assignment.run
                finaleFraction = assignment.end
            } else if let marker = routeMarkers[highlightOffset] {
                overviewRun = marker.run
                overviewFraction = marker.fraction
                finaleRun = marker.run
                finaleFraction = marker.fraction
            } else {
                overviewRun = 0
                overviewFraction = 0.5
                finaleRun = 0
                finaleFraction = 0.5
            }
        }
        shots.append(FootprintFilmShot(
            index: shots.count, kind: .finale, eventIndex: nil, action: highlight.action,
            frames: frameCursor..<finaleFrame, startTime: elapsed, endTime: finaleElapsed,
            captionTitle: copy.text("finale.title"), captionDetail: summary.text,
            knownDuration: nil, isFocus: true, gesture: finaleGesture,
            routeRunIndex: finaleRun, routeStart: finaleFraction, routeEnd: finaleFraction,
            routeMarkerRunIndex: overviewRun, routeMarkerFraction: overviewFraction,
            stageStart: anchor, stageEnd: anchor))
        bindings.append(FootprintFilmShotBinding(
            shotIndex: shots.count - 1, token: nil, rawAction: highlight.action,
            canConfirmSip: false, isVisit: false, isCafeVisit: false))

        let totalFrames = finaleFrame
        let posterShot = shots[focusIndex]
        let representative = representativeFraction(for: highlight.action)
        let posterFrame = min(posterShot.frames.upperBound - 1,
                              posterShot.frames.lowerBound + Int(Double(posterShot.frames.count) * representative))
        let seed = semanticSeed(visible: visible, focusIndex: focusIndex, gesture: finaleGesture)
        let plan = FootprintFilmPlan(
            mode: mode, fps: fps, width: width, height: height, totalFrames: totalFrames,
            shots: shots, route: mode == .route ? geometry : nil, summary: summary,
            seed: seed, posterFrame: posterFrame, focusEventIndex: focusIndex,
            finaleGesture: finaleGesture, overviewMarkerRunIndex: overviewRun,
            overviewMarkerFraction: overviewFraction)
        return FootprintFilmResult(plan: plan, bindings: bindings, routeAvailable: routeAvailable)
    }

    static func duration(for action: FootprintFilmAction) -> Double {
        switch action {
        case .walk, .hike: 3.2
        case .run: 4.0
        case .stroll: 2.8
        case .cycle: 3.4
        case .transit, .boat, .flight, .trace: 2.6
        case .sip: 3.8
        case .cafePause, .pause: 3.0
        case .still: 2.0
        }
    }

    static func stageAdvance(for action: FootprintFilmAction) -> Double {
        switch action {
        case .walk: 4.2
        case .run: 11.0
        case .stroll: 2.4
        case .hike: 4.0
        case .cycle: 9.0
        case .transit, .boat, .flight, .trace: 4.5
        default: 0
        }
    }

    static func toySpeed(for action: FootprintFilmAction) -> Double {
        stageAdvance(for: action) / duration(for: action)
    }

    /// Shared diorama scale: the largest visible extent maps to twenty toy
    /// units, with an eighty metre floor so a short walk still has room.
    static func routeWorldScale(_ bounds: FootprintFilmBounds) -> Double {
        20.0 / max(bounds.width, bounds.height, 80.0)
    }

    private static func representativeFraction(for action: FootprintFilmAction) -> Double {
        switch action {
        case .sip: 0.42
        case .run: 0.48
        case .walk, .hike: 0.4
        case .stroll, .cycle: 0.45
        case .transit, .boat, .flight, .trace, .still: 0.5
        case .cafePause, .pause: 0.45
        }
    }

    private static func gesture(for action: FootprintFilmAction) -> FootprintFilmGesture {
        switch action {
        case .sip: .raiseCup
        case .run: .catchBreath
        case .stroll: .lookBack
        case .cafePause, .pause, .still: .handsOnHips
        default: .restOnStraps
        }
    }

    static func captionDetail(for action: FootprintFilmAction, duration: TimeInterval?,
                              copy: FootprintFilmCopy) -> String? {
        guard action != .still, let duration, duration > 0, let value = copy.duration(duration) else { return nil }
        if action.isVisit { return copy.format("detail.stayed", [value]) }
        return value
    }

    private static func focusIndex(visible: [VisibleEvent], requested: String?) -> Int {
        if let requested, let index = visible.firstIndex(where: { $0.raw.token == requested }) {
            return index
        }
        var bestIndex = 0
        var bestPriority = -1
        var bestDuration = -1.0
        for (index, event) in visible.enumerated() {
            let priority = priority(for: event.action)
            let duration = event.raw.knownDuration ?? -1
            if priority > bestPriority || (priority == bestPriority && duration > bestDuration) {
                bestIndex = index
                bestPriority = priority
                bestDuration = duration
            }
        }
        return bestIndex
    }

    private static func priority(for action: FootprintFilmAction) -> Int {
        switch action {
        case .sip: 100
        case .cafePause: 90
        case .pause: 85
        case .run: 80
        case .stroll: 72
        case .hike: 71
        case .cycle: 70
        case .walk: 60
        case .transit, .boat, .flight: 45
        case .trace: 40
        case .still: 20
        }
    }

    private static func unionLength(_ intervals: [DateInterval]) -> TimeInterval? {
        let sorted = intervals.filter { $0.duration > 0 }.sorted { $0.start < $1.start }
        guard var current = sorted.first else { return nil }
        var total = 0.0
        for interval in sorted.dropFirst() {
            if interval.start <= current.end {
                if interval.end > current.end {
                    current = DateInterval(start: current.start, end: interval.end)
                }
            } else {
                total += current.duration
                current = interval
            }
        }
        total += current.duration
        return total
    }

    private static func bestRun(for interval: DateInterval?, runs: [FootprintFilmRouteGeometry.Run],
                                used: Set<Int>) -> Int {
        if let interval {
            let start = Int64((interval.start.timeIntervalSince1970 * 1000).rounded())
            let end = Int64((interval.end.timeIntervalSince1970 * 1000).rounded())
            var best = -1
            var bestOverlap = 0.0
            for (index, run) in runs.enumerated() {
                guard let runStart = run.startAt, let runEnd = run.endAt, runEnd > runStart else { continue }
                let a = max(start, runStart)
                let b = min(end, runEnd)
                let overlap = Double(max(0, b - a))
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    best = index
                }
            }
            if best >= 0 { return best }
        }
        if let unused = runs.indices.filter({ !used.contains($0) }).max(by: { runLength(runs[$0]) < runLength(runs[$1]) }) {
            return unused
        }
        return runs.indices.max(by: { runLength(runs[$0]) < runLength(runs[$1]) }) ?? 0
    }

    private static func runLength(_ run: FootprintFilmRouteGeometry.Run) -> Double {
        zip(run.points, run.points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    private static func semanticSeed(visible: [VisibleEvent], focusIndex: Int,
                                     gesture: FootprintFilmGesture) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        func mix(_ value: UInt64) {
            hash ^= value
            hash = hash &* 1_099_511_628_211
        }
        func mixString(_ string: String) {
            for byte in string.utf8 { mix(UInt64(byte)) }
            mix(0xFF)
        }
        for (index, event) in visible.enumerated() {
            mixString(event.action.rawValue)
            let bucket = event.raw.knownDuration.map { UInt64(max(0, Int(($0 / 60).rounded()))) } ?? UInt64.max
            mix(bucket)
            mix(index == focusIndex ? 1 : 0)
        }
        mixString(gesture.rawValue)
        return hash
    }
}
