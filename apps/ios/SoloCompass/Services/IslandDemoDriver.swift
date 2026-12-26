#if DEBUG && !targetEnvironment(macCatalyst)
import Foundation
import Observation
import UIKit

/// Local walkthrough for the Dynamic Island journey presentation.
///
/// It drives the same `LiveActivityService` the recorder uses, so the island
/// renders exactly what a real journey produces — without waiting for GPS,
/// motion and altitude to cooperate. Nothing is written to the footprint log.
@MainActor
@Observable
final class IslandDemoDriver {
    static let shared = IslandDemoDriver()

    struct Beat {
        let stage: FootprintWalkActivityStage
        let distanceMeters: Double
        let neighborhood: String?
        let stop: FootprintWalkStopPresentation?
        let seconds: Double
    }

    /// One neighbourhood for the whole walk: the activity carries it for the
    /// journey's lifetime, so it must not contradict a later stage.
    private static let neighborhood = "Chiang Mai"

    static let beats: [Beat] = [
        .init(stage: .walking, distanceMeters: 175, neighborhood: neighborhood,
              stop: nil, seconds: 4.5),
        .init(stage: .park, distanceMeters: 425, neighborhood: neighborhood,
              stop: nil, seconds: 4.5),
        .init(stage: .cafe, distanceMeters: 700, neighborhood: neighborhood,
              stop: .init(name: "Ristr8to", isConfirmed: true, isCafe: true), seconds: 4.5),
        .init(stage: .running, distanceMeters: 1900, neighborhood: neighborhood,
              stop: nil, seconds: 4.5),
        .init(stage: .hiking, distanceMeters: 3600, neighborhood: neighborhood,
              stop: nil, seconds: 4.5),
        .init(stage: .cycling, distanceMeters: 7200, neighborhood: neighborhood,
              stop: nil, seconds: 4.5),
    ]

    private(set) var isRunning = false
    private(set) var currentStage: FootprintWalkActivityStage?
    private(set) var remainingBeats = 0

    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private static let walkID = UUID()

    func toggle() {
        if isRunning { stop() } else { start() }
    }

    func start() {
        guard !isRunning, LiveActivityService.shared.isEnabled else { return }
        isRunning = true
        currentStage = nil
        remainingBeats = Self.beats.count
        beginBackgroundGrace()
        run = Task { @MainActor [weak self] in
            await self?.play()
        }
    }

    func stop() {
        run?.cancel()
        run = nil
        endBackgroundGrace()
        isRunning = false
        currentStage = nil
        remainingBeats = 0
        Task { @MainActor in
            await LiveActivityService.shared.endFootprintWalk(id: Self.walkID)
        }
    }

    private func play() async {
        await LiveActivityService.shared.end()
        await LiveActivityService.shared.removeOrphanedFootprintWalks(keeping: nil)
        let startedAt = Date()
        for beat in Self.beats {
            guard !Task.isCancelled else { return }
            currentStage = beat.stage
            if beat.stage == .walking {
                let started = LiveActivityService.shared.startFootprintWalk(
                    id: Self.walkID, startedAt: startedAt, stage: beat.stage,
                    distanceMeters: beat.distanceMeters, neighborhoodName: beat.neighborhood
                )
                guard started else { break }
            } else {
                await LiveActivityService.shared.updateFootprintWalk(
                    id: Self.walkID, stage: beat.stage, distanceMeters: beat.distanceMeters,
                    stageStartedAt: Date(), stop: beat.stop
                )
            }
            remainingBeats = max(remainingBeats - 1, 0)
            try? await Task.sleep(nanoseconds: UInt64(beat.seconds * 1_000_000_000))
        }
        guard !Task.isCancelled else { return }
        await LiveActivityService.shared.endFootprintWalk(id: Self.walkID)
        endBackgroundGrace()
        isRunning = false
        currentStage = nil
    }

    /// Keeps the sequence alive long enough to watch it from the Home Screen.
    /// When the system reclaims the time, the last stage stays on the island
    /// (until its freshness window) instead of blinking away.
    private func beginBackgroundGrace() {
        endBackgroundGrace()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "island-demo") { [weak self] in
            Task { @MainActor in self?.expireBackgroundGrace() }
        }
    }

    private func expireBackgroundGrace() {
        run?.cancel()
        run = nil
        endBackgroundGrace()
        isRunning = false
        currentStage = nil
        remainingBeats = 0
    }

    private func endBackgroundGrace() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
#endif
