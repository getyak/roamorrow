import SwiftUI

enum WalkActivityPalette {
    static let jade = IP.hex(0x1C352B)
    static let cream = IP.hex(0xFFF1D9)
    static let ochre = IP.hex(0xF1BC65)
    static let moss = IP.hex(0xB4C99A)
    static let ember = IP.hex(0xF3A07C)
    static let sky = IP.hex(0x9ACBE0)
    static let latte = IP.hex(0xE8BD95)
    static let mist = IP.hex(0xD9D2C2)
}

extension FootprintWalkActivityStage {
    var statusSymbol: String {
        switch self {
        case .walking: "shoeprints.fill"
        case .stroll: "figure.walk"
        case .cafe: "cup.and.saucer"
        case .park: "leaf.fill"
        case .transit: "car.side.fill"
        case .boat: "ferry.fill"
        case .flight: "airplane"
        case .stop: "sofa.fill"
        case .unknown: "ellipsis"
        case .running: "figure.run"
        case .hiking: "mountain.2.fill"
        case .cycling: "bicycle"
        }
    }

    var islandTitle: LocalizedStringKey {
        switch self {
        case .walking: "walk.activity.walking"
        case .stroll: "walk.activity.stroll"
        case .cafe: "walk.activity.cafe"
        case .park: "walk.activity.park"
        case .transit: "walk.activity.transit"
        case .boat: "walk.activity.boat"
        case .flight: "walk.activity.flight"
        case .stop: "walk.activity.stop"
        case .unknown: "walk.activity.unknown"
        case .running: "walk.activity.running"
        case .hiking: "walk.activity.hiking"
        case .cycling: "walk.activity.cycling"
        }
    }

    // Color supports the silhouette, never the sole cue.
    var accent: Color {
        switch self {
        case .walking, .stroll: WalkActivityPalette.ochre
        case .park, .hiking: WalkActivityPalette.moss
        case .running: WalkActivityPalette.ember
        case .cycling, .transit, .boat, .flight: WalkActivityPalette.sky
        case .cafe: WalkActivityPalette.latte
        case .stop, .unknown: WalkActivityPalette.mist
        }
    }

}

struct WalkActivityPresentation {
    let progress: FootprintWalkActivityProgress?
    let isStale: Bool

    var stage: FootprintWalkActivityStage? {
        guard !isStale, let progress else { return nil }
        if progress.stage == .stop && progress.stop?.isCafe == true { return .cafe }
        return progress.stage
    }

    // Daypart is visual context only. Never expose a lodging inference or a
    // venue in a Live Activity, including when decoding older activity data.
    var nightStop: Bool {
        guard stage == .stop else { return false }
        let hour = Calendar.current.component(.hour, from: .now)
        return hour >= 22 || hour < 6
    }

    var title: LocalizedStringKey {
        if isStale { return "walk.activity.stale" }
        if nightStop { return "walk.activity.night" }
        return stage?.islandTitle ?? "walk.activity.title"
    }

    var symbol: String {
        if isStale { return "pause.fill" }
        return nightStop ? "moon.fill" : stage?.statusSymbol ?? "ellipsis"
    }

    var tint: Color {
        if nightStop { return WalkActivityPalette.cream }
        return stage?.accent ?? WalkActivityPalette.mist
    }

    var milestone: (date: Date, label: LocalizedStringKey)? {
        guard !isStale, let progress else { return nil }
        if let start = progress.stageStartedAt, start >= progress.startedAt, stage != .unknown {
            return (start, stage == .cafe || stage == .stop ? "walk.activity.arrived" : "walk.activity.legStart")
        }
        return (progress.startedAt, "walk.activity.started")
    }
}

/// RAM stays in place. Only the other side changes when the scene changes.
struct IslandCompanion: View {
    var height: CGFloat = 25

    var body: some View {
        Image(decorative: "RouteMascot")
            .resizable()
            .scaledToFit()
            .frame(width: height * 1.24, height: height)
            .accessibilityHidden(true)
    }
}

struct WalkIslandMark: View {
    let walk: WalkActivityPresentation
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed

    var body: some View {
        let still = reduceMotion || dimmed
        ZStack {
            Image(systemName: walk.symbol)
                .font(.system(size: size * 0.64, weight: .medium))
                .offset(y: walk.stage == .cafe ? size * 0.09 : 0)
                .id(walk.symbol)
                .transition(still ? .identity : .opacity)
            if walk.stage == .cafe {
                // Two wisps rise just once on arrival. GPS refreshes keep the same identity.
                HStack(spacing: size * 0.07) {
                    ForEach(0..<2) { _ in
                        Capsule().frame(width: max(1, size * 0.045), height: size * 0.14)
                    }
                }
                .opacity(0.8)
                .offset(x: -size * 0.04, y: -size * 0.27)
                .transition(still ? .identity : .asymmetric(
                    insertion: .offset(y: size * 0.13).combined(with: .opacity), removal: .opacity))
            }
        }
        .frame(width: size, height: size)
        .foregroundStyle(walk.tint)
        .animation(still ? nil : .easeInOut(duration: walk.stage == .cafe ? 1.35 : 0.75), value: walk.symbol)
        .accessibilityRepresentation { Text(walk.title) }
    }
}

struct WalkActivityTitle: View {
    let walk: WalkActivityPresentation
    var size: CGFloat = 15
    @ScaledMetric(relativeTo: .largeTitle) private var titleScale: CGFloat = 1

    var body: some View {
        // Keep the short Chinese labels together so the last character never
        // wraps alone. Longer English labels can break at a word boundary.
        let singleLine = walk.isStale || Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
        Text(walk.title)
            .font(.islandDisplay(size * titleScale))
            .foregroundStyle(WalkActivityPalette.cream)
            .lineLimit(singleLine ? 1 : 2)
            .minimumScaleFactor(0.6)
            .allowsTightening(true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHint(walk.isStale ? Text("walk.activity.waiting") : Text(""))
    }
}

struct WalkActivityMetrics: View {
    let walk: WalkActivityPresentation

    var body: some View {
        if let milestone = walk.milestone {
            VStack(alignment: .trailing, spacing: 2) {
                Text(milestone.label)
                    .font(.islandDisplay(10, .medium))
                    .foregroundStyle(WalkActivityPalette.cream.opacity(0.8))
                Text(milestone.date, style: .time)
                    .font(.islandDisplay(15, .medium))
                    .foregroundStyle(WalkActivityPalette.cream)
                if let distance = walk.progress?.distanceMeters {
                    Text(Self.distanceText(distance))
                        .font(.islandDisplay(11))
                        .foregroundStyle(walk.tint)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .accessibilityElement(children: .combine)
        }
    }

    /// A narrow distance keeps the trailing region readable: whole metres/feet
    /// below a kilometre, one decimal above it.
    private static func distanceText(_ meters: Double) -> String {
        let measurement = Measurement(value: meters, unit: UnitLength.meters)
        if meters >= 1000 {
            return measurement.formatted(.measurement(
                width: .abbreviated, usage: .road,
                numberFormatStyle: .number.precision(.fractionLength(1))))
        }
        return measurement.formatted(.measurement(
            width: .abbreviated, usage: .road,
            numberFormatStyle: .number.precision(.fractionLength(0))))
    }
}

/// Small reusable pieces shared across the Live Activity layouts. Direct ports
/// of the corresponding bits in `island_notif.css` (.wave / .av-stack /
/// .exp-stops / .exp-pill / .compile-dots).

// MARK: - Waveform (录制语音)

/// Amplitude bars for the recording scenario. `samples` are 0–1 magnitudes
/// (newest last). Mirrors `.wave` — amber-red bars, rounded, min 14% height so a
/// silent moment still reads as "live".
struct IslandWaveform: View {
    let samples: [Double]
    var barCount: Int = 22
    var height: CGFloat = 30
    var tint: Color = IP.rec

    var body: some View {
        GeometryReader { geo in
            let bars = normalized()
            let gap: CGFloat = 3
            let barW = max(2, (geo.size.width - gap * CGFloat(bars.count - 1)) / CGFloat(bars.count))
            HStack(alignment: .center, spacing: gap) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, v in
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.55 + 0.45 * v))
                        .frame(width: barW, height: max(height * 0.14, height * CGFloat(v)))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
        }
        .frame(height: height)
    }

    /// Resample / pad the incoming samples to a fixed bar count so the bar width
    /// stays stable as the rolling window fills.
    private func normalized() -> [Double] {
        guard !samples.isEmpty else { return Array(repeating: 0.12, count: barCount) }
        if samples.count == barCount { return samples }
        if samples.count > barCount {
            return Array(samples.suffix(barCount))
        }
        // Left-pad with low bars so new audio scrolls in from the right.
        return Array(repeating: 0.12, count: barCount - samples.count) + samples
    }
}

// MARK: - Avatar stack (出发倒计时 members)

/// Overlapping initial-circles, capped, with a black ring like the spec
/// (`.av-stack .av { box-shadow: 0 0 0 2px #000 }`).
struct IslandAvatarStack: View {
    let initials: [String]
    var size: CGFloat = 26
    var cap: Int = 3

    private static let palette: [Color] = [IP.avatarAmber, IP.accent, IP.avatarBlue]

    var body: some View {
        HStack(spacing: -size * 0.31) {
            ForEach(Array(initials.prefix(cap).enumerated()), id: \.offset) { idx, name in
                Text(name)
                    .font(.islandDisplay(size * 0.46, .semibold))
                    .foregroundStyle(IP.cream)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Self.palette[idx % Self.palette.count]))
                    .overlay(Circle().stroke(.black, lineWidth: 2))
            }
        }
    }
}

// MARK: - Stop progress (路线进度)

/// The dotted progress rail under the route's next-stop block
/// (`.exp-stops` — done dots gold, the current dot a haloed cream).
struct IslandStopProgress: View {
    let current: Int   // 1-based current stop
    let total: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<safeTotal, id: \.self) { i in
                dot(for: i)
                if i < safeTotal - 1 {
                    Rectangle()
                        .fill(i < current - 1 ? IP.sunGold : IP.cream(0.16))
                        .frame(height: 2)
                }
            }
        }
        .frame(height: 11)
    }

    private var safeTotal: Int { Swift.max(total, 1) }

    @ViewBuilder private func dot(for i: Int) -> some View {
        let stop = i + 1
        if stop < current {
            Circle().fill(IP.sunGold).frame(width: 11, height: 11)
        } else if stop == current {
            Circle().fill(IP.sunGoldSoft).frame(width: 11, height: 11)
                .overlay(Circle().stroke(IP.sunGold.opacity(0.25), lineWidth: 4))
        } else {
            Circle().fill(IP.cream(0.2)).frame(width: 11, height: 11)
        }
    }
}

// MARK: - Pill (status / count chip)

/// The gold mono pill in expanded headers (`.exp-pill`).
struct IslandPill: View {
    let text: String
    var tint: Color = IP.sunGoldSoft
    var fill: Color = IP.goldPill
    var stroke: Color = IP.goldBorder

    var body: some View {
        Text(text)
            .font(.islandMono(11, .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(fill))
            .overlay(Capsule().stroke(stroke, lineWidth: 1))
    }
}

// MARK: - Compile dots (AI 编排)

/// The three gold dots used as the compact trailing accessory for the compile
/// scenario (`.compile-dots`). Static here (Live Activities can't run keyframe
/// loops), so it reads as a settled three-dot glyph.
struct IslandCompileDots: View {
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(IP.sunGold.opacity(i == 1 ? 1 : 0.5))
                    .frame(width: 4, height: 4)
            }
        }
    }
}

// MARK: - Icon tile

/// Rounded amber-tinted square that hosts an SF Symbol in expanded headers
/// (`.exp-ic`). `recording` swaps to the red tint.
struct IslandIconTile: View {
    let systemName: String
    var fill: Color = IP.goldTile
    var tint: Color = IP.sunGold
    var size: CGFloat = 30

    var body: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(fill)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: systemName)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(tint)
            )
    }
}
