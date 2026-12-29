import MapKit

/// Rendering only. All indices refer to the original, uninterrupted segment.
enum FootprintTrailGeometry {
    private struct Split {
        let left: Int
        let right: Int
        let index: Int
        let error: Double
    }

    static func trail(id: Int, in day: FootprintMapDay, range: ClosedRange<Int>, limit: Int,
                      sections: [FootprintDayStory.Section] = []) -> FootprintMapDay.Drawing.Trail {
        let route = day.routes[id]
        let samples = day.routeSamples[id]
        var anchors = Set(sections.map(\.offset).filter(range.contains))
        // Keep observed entry/exit points and the fixes bracketing a photo.
        let times = day.anchorTimes
        var cursor = 0
        var upper = times.count
        while cursor < upper {
            let mid = (cursor + upper) / 2
            if times[mid] < samples[range.lowerBound].at { cursor = mid + 1 } else { upper = mid }
        }
        while cursor < times.count, times[cursor] <= samples[range.upperBound].at {
            let instant = times[cursor]
            var low = range.lowerBound
            var high = range.upperBound
            while low < high {
                let mid = (low + high) / 2
                if samples[mid].at < instant { low = mid + 1 } else { high = mid }
            }
            anchors.insert(low)
            if low > range.lowerBound, samples[low].at != instant { anchors.insert(low - 1) }
            cursor += 1
        }
        var candidates = [Int]()
        for i in range {
            if i == range.lowerBound || i == range.upperBound || anchors.contains(i) {
                candidates.append(i)
                continue
            }
            if samples[i].journeyActivity != samples[i - 1].journeyActivity {
                anchors.insert(i)
            } else if drift(samples, i) {
                continue
            }
            candidates.append(i)
        }
        let indices = simplify(route, candidates, anchors: anchors, limit: limit)
        return .init(id: id, coordinates: indices.map { route[$0] }, isLatest: id == day.routes.indices.last,
                     sourceRange: range, sourceIndices: indices)
    }

    /// Suppress only an imprecise excursion between two close, reliable fixes.
    /// A sustained departure or a precise out-and-back keeps its original shape.
    private static func drift(_ samples: [FootprintEntry], _ i: Int) -> Bool {
        let b = samples[i]
        guard let error = b.accuracy, error >= 25 else { return false }
        let a = samples[i - 1]
        let c = samples[i + 1]
        guard (1...15).contains(a.accuracy ?? 0), (1...15).contains(c.accuracy ?? 0),
              a.journeyActivity == c.journeyActivity, a.at < b.at, b.at < c.at,
              c.date.timeIntervalSince(a.date) <= 60, (a.distance(to: c) ?? .infinity) <= 8,
              let distance = a.distance(to: b) else { return false }
        return distance > 12 && distance <= 2 * error
    }

    /// Budgeted Douglas–Peucker. Distance to the finite segment protects reversals.
    /// Split straight stretches at their middle so a long straight line stays balanced.
    private static func simplify(_ route: [CLLocationCoordinate2D], _ candidates: [Int],
                                 anchors: Set<Int>, limit: Int) -> [Int] {
        guard candidates.count > limit else { return candidates }
        let points = candidates.map { MKMapPoint(route[$0]) }
        func split(_ left: Int, _ right: Int) -> Split? {
            guard right - left > 1 else { return nil }
            let a = points[left]
            let b = points[right]
            let dx = (b.x - a.x).remainder(dividingBy: MKMapSize.world.width)
            let dy = b.y - a.y
            let squared = max(1e-12, dx * dx + dy * dy)
            var best = (left + right) / 2
            var error = 0.0
            var pinned: Int?
            for i in (left + 1)..<right {
                if anchors.contains(candidates[i]) {
                    if pinned == nil || abs(2 * i - left - right) < abs(2 * (pinned ?? i) - left - right) { pinned = i }
                    continue
                }
                let x = (points[i].x - a.x).remainder(dividingBy: MKMapSize.world.width)
                let y = points[i].y - a.y
                let t = max(0, min(1, (x * dx + y * dy) / squared))
                let ex = x - t * dx
                let ey = y - t * dy
                let d = ex * ex + ey * ey
                if d > error + 1e-8 { error = d; best = i }
            }
            return Split(left: left, right: right, index: pinned ?? best, error: pinned == nil ? error : .infinity)
        }
        var result = [0, candidates.count - 1]
        var queue = [split(0, candidates.count - 1)].compactMap { $0 }
        while result.count < limit, !Task.isCancelled, let i = queue.indices.max(by: {
            let a = queue[$0]
            let b = queue[$1]
            return a.error == b.error ? a.right - a.left < b.right - b.left : a.error < b.error
        }) {
            let next = queue.remove(at: i)
            result.append(next.index)
            if let first = split(next.left, next.index) { queue.append(first) }
            if let last = split(next.index, next.right) { queue.append(last) }
        }
        return result.sorted().map { candidates[$0] }
    }
}
