import SwiftUI

enum WalkActivityPalette {
    static let jade = IP.hex(0x1C352B)
    static let cream = IP.hex(0xFFF1D9)
    static let ochre = IP.hex(0xF1BC65)
}

private extension FootprintWalkActivityStage {
    var statusSymbol: String? {
        switch self {
        case .walking: nil
        case .stroll: "figure.walk"
        case .cafe: "cup.and.saucer.fill"
        case .park: "tree.fill"
        case .transit: "car.side.fill"
        case .boat: "ferry.fill"
        case .flight: "airplane"
        case .stop: "pause.circle"
        case .unknown: "location.circle"
        case .running: "figure.run"
        case .hiking: "figure.hiking"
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

    var stageTimerLabel: LocalizedStringKey? {
        switch self {
        case .cafe, .stop: "walk.activity.stop_elapsed"
        case .transit, .boat, .flight: "walk.activity.leg_elapsed"
        case .walking, .stroll, .park, .unknown, .running, .hiking, .cycling: nil
        }
    }
}

struct WalkActivityPresentation {
    let progress: FootprintWalkActivityProgress?
    let isStale: Bool

    var stage: FootprintWalkActivityStage? { isStale ? nil : progress?.stage }
    var title: LocalizedStringKey {
        if isStale { return "walk.activity.stale" }
        return stage?.islandTitle ?? "walk.activity.title"
    }

    var stop: FootprintWalkStopPresentation? { isStale ? nil : progress?.stop }
    var symbol: String? { isStale ? "location.slash" : stop?.isCafe == true ? "cup.and.saucer.fill" : stage?.statusSymbol }
    var neighborhood: String? { isStale ? nil : progress?.neighborhoodName }

    var timer: (start: Date, label: LocalizedStringKey)? {
        guard let progress else { return nil }
        if let label = stage?.stageTimerLabel, let startedAt = progress.stageStartedAt {
            return (max(startedAt, progress.startedAt), label)
        }
        return (progress.startedAt, "walk.activity.elapsed")
    }
}

struct WalkIslandMark: View {
    let walk: WalkActivityPresentation
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Group {
                if let symbol = walk.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.72, weight: .semibold))
                        .foregroundStyle(walk.isStale ? WalkActivityPalette.cream : WalkActivityPalette.ochre)
                } else {
                    WalkCompanionMark(size: size)
                }
            }
            .id(walk.symbol)
            .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.86)))
        }
        .frame(width: size, height: size)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: walk.symbol)
        .accessibilityRepresentation { Text(walk.title) }
    }
}

struct WalkActivityTitle: View {
    let walk: WalkActivityPresentation
    var size: CGFloat = 15
    var showsStop = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ZStack(alignment: .leading) {
                HStack(spacing: 5) {
                    if let symbol = walk.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: size * 0.68, weight: .semibold))
                            .foregroundStyle(WalkActivityPalette.ochre)
                            .accessibilityHidden(true)
                    }
                    Group {
                        if showsStop, let stop = walk.stop { Text(verbatim: stop.name) }
                        else { Text(walk.title) }
                    }
                        .font(.islandDisplay(size))
                        .foregroundStyle(WalkActivityPalette.cream)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                }
                .id(walk.symbol)
                .transition(reduceMotion ? .identity : .opacity)
            }
            if showsStop, walk.stop?.isConfirmed == false {
                Text("walk.activity.confirm_stop")
                    .font(.islandDisplay(size * 0.76, .medium))
                    .foregroundStyle(WalkActivityPalette.cream.opacity(0.82))
                    .lineLimit(1)
            } else if let neighborhood = walk.neighborhood {
                Text(neighborhood)
                    .font(.islandDisplay(size * 0.76, .medium))
                    .foregroundStyle(WalkActivityPalette.cream.opacity(0.82))
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: walk.symbol)
        .accessibilityElement(children: .combine)
    }
}

struct WalkActivityMetrics: View {
    let walk: WalkActivityPresentation
    var compact = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let timer = walk.timer {
            VStack(alignment: .trailing, spacing: 2) {
                let elapsed = Text(timerInterval: timer.start...Date.distantFuture, countsDown: false)
                elapsed
                    .font(.islandMono(compact ? 13 : 18, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(WalkActivityPalette.cream)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: compact ? 50 : 82, alignment: .trailing)
                    .accessibilityLabel(Text(timer.label))
                    .accessibilityValue(elapsed)
                if !compact {
                    Text(timer.label)
                        .font(.islandDisplay(10, .medium))
                        .foregroundStyle(WalkActivityPalette.cream.opacity(0.82))
                        .lineLimit(1)
                        .accessibilityHidden(true)
                    if let distance = walk.progress?.distanceMeters {
                        Text(Measurement(value: distance, unit: UnitLength.meters),
                             format: .measurement(width: .abbreviated, usage: .road,
                                                  numberFormatStyle: .number.precision(.fractionLength(0...2))))
                            .font(.islandMono(11))
                            .foregroundStyle(WalkActivityPalette.ochre)
                            .lineLimit(1)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                    }
                }
            }
        }
    }
}

/// A small trail ornament for the lock screen. The measurement above carries the recorded distance.
struct WalkTrailMotif: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(WalkActivityPalette.ochre)
                .frame(width: 5, height: 5)
                .offset(y: 3)
            WalkTrailLine()
                .stroke(WalkActivityPalette.ochre.opacity(0.84),
                        style: StrokeStyle(lineWidth: 1.45, lineCap: .round, dash: [4, 3.5]))
            Circle()
                .strokeBorder(WalkActivityPalette.ochre, lineWidth: 1.25)
                .frame(width: 6, height: 6)
                .offset(y: -2)
        }
        .frame(width: 126, height: 13)
        .accessibilityHidden(true)
    }
}

private struct WalkTrailLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.midY + 3))
            path.addCurve(to: CGPoint(x: rect.width * 0.43, y: rect.midY - 3),
                          control1: CGPoint(x: rect.width * 0.15, y: rect.midY + 7),
                          control2: CGPoint(x: rect.width * 0.29, y: rect.midY - 6))
            path.addCurve(to: CGPoint(x: rect.maxX, y: rect.midY - 2),
                          control1: CGPoint(x: rect.width * 0.66, y: rect.midY + 1),
                          control2: CGPoint(x: rect.width * 0.69, y: rect.midY + 9))
        }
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
