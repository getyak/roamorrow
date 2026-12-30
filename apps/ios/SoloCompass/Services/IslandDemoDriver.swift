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

    // Keep both previews short enough for a background run from the Home Screen.
    enum Preview {
        case outdoors, travel

        var stages: [FootprintWalkActivityStage] {
            switch self {
            case .outdoors: [.walking, .park, .cafe, .running, .hiking, .cycling]
            case .travel: [.stroll, .stop, .transit, .boat, .flight, .unknown]
            }
        }
    }

    private(set) var isRunning = false
    private(set) var currentStage: FootprintWalkActivityStage?
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var walkID: UUID?

    func start(_ preview: Preview) {
        let service = LiveActivityService.shared
        guard !isRunning, service.isEnabled else { return }
        let id = UUID()
        let stages = preview.stages
        // The service refuses to replace a real walk. Only end this preview's ID.
        guard let first = stages.first, service.startFootprintWalk(
            id: id, startedAt: .now, stage: first, distanceMeters: 175
        ) else { return }
        walkID = id
        isRunning = true
        currentStage = first
        beginBackgroundGrace()
        run = Task { @MainActor [weak self] in
            for (index, stage) in stages.enumerated() {
                guard !Task.isCancelled else { return }
                if index > 0 {
                    self?.currentStage = stage
                    await service.updateFootprintWalk(id: id, stage: stage,
                        distanceMeters: Double(index + 1) * 175, stageStartedAt: .now)
                }
                try? await Task.sleep(for: .milliseconds(4500))
            }
            guard !Task.isCancelled, self?.walkID == id else { return }
            self?.stop()
        }
    }

    func stop() {
        run?.cancel()
        run = nil
        endBackgroundGrace()
        isRunning = false
        currentStage = nil
        guard let id = walkID else { return }
        walkID = nil
        Task { @MainActor in
            await LiveActivityService.shared.endFootprintWalk(id: id)
        }
    }

    private func beginBackgroundGrace() {
        endBackgroundGrace()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "island-demo") { [weak self] in
            Task { @MainActor in self?.stop() }
        }
    }

    private func endBackgroundGrace() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
#endif
