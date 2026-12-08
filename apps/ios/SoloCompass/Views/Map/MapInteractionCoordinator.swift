import MapKit
import OSLog

/// Quantitative gate for viewport-driven data refresh. A tiny finger wobble or
/// MapKit settling correction should not re-filter the entire experience set;
/// a meaningful move or zoom still refreshes immediately when the gesture ends.
enum MapViewportRefreshPolicy {
    /// Refresh after the center moves by 12% of the visible viewport. This is
    /// early enough that new edge content arrives before it feels stale, while
    /// filtering out sub-block jitter at walking/district zoom.
    static let centerTravelFraction = 0.12
    /// Refresh after an 8% zoom change even when the center is unchanged.
    static let zoomChangeFraction = 0.08

    static func shouldRefresh(
        from previous: MKCoordinateRegion?,
        to current: MKCoordinateRegion
    ) -> Bool {
        guard let previous else { return true }

        let latSpan = max(abs(previous.span.latitudeDelta), 0.000_001)
        let lonSpan = max(abs(previous.span.longitudeDelta), 0.000_001)
        let centerTravel = max(
            abs(current.center.latitude - previous.center.latitude) / latSpan,
            abs(current.center.longitude - previous.center.longitude) / lonSpan
        )
        if centerTravel >= centerTravelFraction { return true }

        let latitudeZoomChange = abs(current.span.latitudeDelta - previous.span.latitudeDelta) / latSpan
        let longitudeZoomChange = abs(current.span.longitudeDelta - previous.span.longitudeDelta) / lonSpan
        return max(latitudeZoomChange, longitudeZoomChange) >= zoomChangeFraction
    }
}

/// Coalesces MapKit's high-frequency `.continuous` callbacks into two observed
/// state changes per gesture: active and settled. Timestamps and the fallback
/// task deliberately live outside SwiftUI observation, preventing dozens of
/// root-view invalidations during a single pan.
@MainActor
final class MapInteractionCoordinator {
    private static let performanceLog = OSLog(
        subsystem: "com.solocompass",
        category: .pointsOfInterest
    )

    private let fallbackIdleSeconds: TimeInterval
    private var lastContinuousEventAt: Date = .distantPast
    private var fallbackTask: Task<Void, Never>?
    private var panSignpostID: OSSignpostID?
    private var lastRefreshedRegion: MKCoordinateRegion?

    private(set) var isActive = false
    #if DEBUG
    private(set) var fallbackTaskStartCount = 0
    #endif

    init(fallbackIdleSeconds: TimeInterval = 0.25) {
        self.fallbackIdleSeconds = fallbackIdleSeconds
    }

    func noteContinuous(
        at now: Date = Date(),
        onStateChange: @MainActor @escaping (Bool) -> Void
    ) {
        lastContinuousEventAt = now
        if !isActive {
            isActive = true
            onStateChange(true)
            let signpostID = OSSignpostID(log: Self.performanceLog)
            panSignpostID = signpostID
            os_signpost(.begin, log: Self.performanceLog, name: "Map interaction", signpostID: signpostID)
        }

        guard fallbackTask == nil else { return }
        #if DEBUG
        fallbackTaskStartCount += 1
        #endif
        fallbackTask = Task { @MainActor [weak self] in
            while let self {
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    return
                }
                if self.settleIfIdle(at: Date(), onStateChange: onStateChange) {
                    return
                }
            }
        }
    }

    /// MapKit's `.onEnd` is the primary settle signal. The time-based path is a
    /// safety net for interrupted gestures where `.onEnd` is not delivered.
    @discardableResult
    func noteEnded(onStateChange: @MainActor (Bool) -> Void) -> Bool {
        let wasActive = isActive
        fallbackTask?.cancel()
        fallbackTask = nil
        transitionToSettled(onStateChange: onStateChange)
        return wasActive
    }

    @discardableResult
    func settleIfIdle(
        at now: Date,
        onStateChange: @MainActor (Bool) -> Void
    ) -> Bool {
        guard isActive,
              now.timeIntervalSince(lastContinuousEventAt) >= fallbackIdleSeconds else {
            return false
        }
        fallbackTask = nil
        transitionToSettled(onStateChange: onStateChange)
        return true
    }

    /// Returns true once per meaningfully different viewport and records that
    /// region as the next comparison baseline.
    func consumeRefresh(for region: MKCoordinateRegion) -> Bool {
        guard MapViewportRefreshPolicy.shouldRefresh(from: lastRefreshedRegion, to: region) else {
            return false
        }
        lastRefreshedRegion = region
        return true
    }

    private func transitionToSettled(onStateChange: @MainActor (Bool) -> Void) {
        guard isActive else { return }
        isActive = false
        onStateChange(false)
        if let panSignpostID {
            os_signpost(.end, log: Self.performanceLog, name: "Map interaction", signpostID: panSignpostID)
        }
        panSignpostID = nil
    }
}
