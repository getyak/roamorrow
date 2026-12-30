
// Used only by island-render.sh. Region placement approximates the system
// container. The compact, expanded and lock views come from the extension.
import UIKit

@main
struct IslandRenderCheck {
    @MainActor static func main() throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["QA_PATH"]!)
        let language = UserDefaults.standard.string(forKey: "ExpectedLanguage")!
        let night = UserDefaults.standard.string(forKey: "Phase") == "night"
        precondition(Bundle.main.preferredLocalizations.first == language)

        // A process-local offset keeps the check deterministic without changing
        // the simulator clock, the host or any user's timezone.
        let utcHour = Calendar.current.dateComponents(in: TimeZone(secondsFromGMT: 0)!, from: .now).hour!
        let delta = ((night ? 1 : 12) - utcHour + 36) % 24 - 12
        NSTimeZone.default = TimeZone(secondsFromGMT: delta * 3600)!
        var parts = DateComponents()
        parts.year = 2025
        parts.month = 10
        parts.day = 1
        parts.hour = night ? 22 : 14
        parts.minute = 10
        let started = Calendar.current.date(from: parts)!
        var passes = 0

        var normalHeight: CGFloat?
        @MainActor func example(_ stage: FootprintWalkActivityStage, stale: Bool = false,
                                privateStop: Bool = false, name: String? = nil, large: Bool = false) throws -> Data {
            var progress = FootprintWalkActivityProgress(startedAt: started, stage: stage, distanceMeters: 2250,
                                                         stageStartedAt: started.addingTimeInterval(600))
            if privateStop {
                progress.stop = .init(name: "PRIVATE_AREA_TEST", isConfirmed: true, isCafe: false)
            }
            let walk = WalkActivityPresentation(progress: progress, isStale: stale)
            let state = SoloCompassActivityState(footprintWalk: progress)
            precondition(walk.nightStop == (night && stage == .stop && !stale))
            precondition(UIImage(systemName: walk.symbol) != nil, walk.symbol)
            if stale {
                precondition(walk.milestone == nil && walk.symbol == "pause.fill")
            }

            let width: CGFloat = large ? 320 : 375
            let components = VStack(spacing: 12) {
                HStack {
                    IslandCompanion()
                    Spacer()
                    IslandCue(kind: .footprintWalk, state: state, walk: walk)
                }
                .padding(.horizontal, 10).frame(width: 199, height: 38).background(.black, in: Capsule())
                HStack(spacing: 10) {
                    ExpandedLeading(kind: .footprintWalk, state: state, walk: walk)
                    ExpandedCenter(kind: .footprintWalk, state: state, walk: walk)
                    ExpandedTrailing(kind: .footprintWalk, state: state, walk: walk)
                }.padding(14).background(.black, in: RoundedRectangle(cornerRadius: 26))
                LockScreenLiveActivityView(kind: .footprintWalk, state: state, walk: walk)
                    .background(WalkActivityPalette.jade, in: RoundedRectangle(cornerRadius: 20))
            }
            .padding(12).background(IP.hex(0xf6f4ec)).frame(width: width)
            .environment(\.dynamicTypeSize, large ? .accessibility5 : .large)
            .environment(\.colorScheme, .dark)
            .environment(\.timeZone, Calendar.current.timeZone)

            let renderer = ImageRenderer(content: components)
            renderer.scale = 3
            let image = renderer.uiImage!
            precondition(image.size.width == width && image.size.height > 0)
            if stage == .walking && large { normalHeight = image.size.height }
            if stale && large {
                // Waiting has no metrics. It must fit the same space as a normal
                // scene, even at the largest accessibility text size.
                precondition(image.size.height <= normalHeight!, "Stale explanation overflowed the two surfaces")
            }
            let data = image.pngData()!
            if let name { try data.write(to: output.appendingPathComponent(name + ".png")) }
            passes += 1
            return data
        }

        let stages: [FootprintWalkActivityStage] = [.walking, .stroll, .cafe, .park, .transit, .boat, .flight,
                                                   .stop, .unknown, .running, .hiking, .cycling]
        for stage in stages {
            _ = try example(stage, name: stage.rawValue)
            _ = try example(stage, name: stage.rawValue + "-large", large: true)
        }
        let anonymous = try example(.stop)
        let named = try example(.stop, privateStop: true)
        precondition(anonymous == named, "A sensitive stop name changed the rendering")
        _ = try example(.stop, stale: true, name: "stale")
        _ = try example(.stop, stale: true, name: "stale-large", large: true)
        let start = try example(.cafe)
        Thread.sleep(forTimeInterval: 1.4)
        let end = try example(.cafe)
        precondition(start == end, "Stationary scene changed")
        print("PASS", passes, "renderings", language, night ? "night" : "day")
    }
}
