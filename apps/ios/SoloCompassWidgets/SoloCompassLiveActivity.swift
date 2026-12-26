import SwiftUI
import WidgetKit
import ActivityKit
import AppIntents

/// The Live Activity widget — one `ActivityConfiguration` driving all four
/// scenarios (route / countdown / recording / compile) via `attributes.kind`.
///
/// Layout maps the design's three island states onto ActivityKit's regions:
///   · minimal      → `.minimal` (one glyph)
///   · compact      → `.compactLeading` + `.compactTrailing`
///   · expanded     → the `.expanded` regions (the long-press big card)
///   · lock screen  → the configuration's `content` closure (the banner card)
///
/// Visual language is a direct port of `island_notif.css`: black island glass,
/// cream text, JetBrains-Mono numbers (SF Mono stand-in), sun-gold accents, and
/// the warm-amber DayPage system throughout.
struct SoloCompassLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SoloCompassActivityAttributes.self) { context in
            let kind = context.attributes.kind
            let state = context.state
            let walk = WalkActivityPresentation(progress: state.footprintWalk, isStale: context.isStale)
            let isRoute = kind == .route && state.isCompanionWalk
            LockScreenLiveActivityView(kind: kind, state: state, walk: walk)
                .activityBackgroundTint(kind == .footprintWalk ? WalkActivityPalette.jade
                    : isRoute ? IP.routeBackground : Color.black.opacity(0.92))
                .activitySystemActionForegroundColor(kind == .footprintWalk ? WalkActivityPalette.cream
                    : isRoute ? IP.routeMint : IP.sunGoldSoft)
                .widgetURL(returnURL(for: state))
        } dynamicIsland: { context in
            let kind = context.attributes.kind
            let state = context.state
            let walk = WalkActivityPresentation(progress: state.footprintWalk, isStale: context.isStale)
            return DynamicIsland {
                expandedRegions(kind: kind, state: state, walk: walk, activityID: context.activityID, isStale: context.isStale)
            } compactLeading: {
                CompactLeading(kind: kind, state: state, walk: walk)
            } compactTrailing: {
                CompactTrailing(kind: kind, state: state, walk: walk)
            } minimal: {
                MinimalGlyph(kind: kind, state: state, walk: walk)
            }
            .keylineTint(kind == .footprintWalk ? walk.tint
                : kind == .route && state.isCompanionWalk ? IP.routeMint : IP.sunGold)
            .widgetURL(returnURL(for: state))
        }
    }

    private func returnURL(for state: SoloCompassActivityState) -> URL? {
        if state.checkDate != nil { return URL(string: "solocompass://companion/checks") }
        return state.footprintWalk?.returnURL ?? (state.isCompanionWalk ? URL(string: "solocompass://companion/route") : nil)
    }

    // MARK: - Expanded regions

    /// `DynamicIslandExpandedContentBuilder` is a restricted result builder with
    /// no `buildEither`, so it can't host a `switch` directly. Keep the four
    /// regions fixed and push the per-scenario branching down into ordinary
    /// `@ViewBuilder` views (`ExpandedLeading` / `…Trailing` / `…Center` /
    /// `…Bottom`), which each `switch` on `kind` freely.
    @DynamicIslandExpandedContentBuilder
    private func expandedRegions(
        kind: SoloCompassActivityAttributes.Kind,
        state: SoloCompassActivityState,
        walk: WalkActivityPresentation,
        activityID: String,
        isStale: Bool
    ) -> DynamicIslandExpandedContent<some View> {
        DynamicIslandExpandedRegion(.leading) {
            ExpandedLeading(kind: kind, state: state, walk: walk)
        }
        DynamicIslandExpandedRegion(.trailing) {
            ExpandedTrailing(kind: kind, state: state, walk: walk)
        }
        DynamicIslandExpandedRegion(.center) {
            ExpandedCenter(kind: kind, state: state, walk: walk)
        }
        DynamicIslandExpandedRegion(.bottom) {
            ExpandedBottom(kind: kind, state: state, walk: walk, activityID: activityID, isStale: isStale)
        }
    }
}

// MARK: - Expanded region dispatchers (per-scenario @ViewBuilder switches)

private struct ExpandedLeading: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation
    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkIslandMark(walk: walk, size: 38)
        case .route:
            if state.isCompanionWalk {
                RouteWalkingMascot(stop: state.mascotPose, size: 38, showsTile: true)
                    .accessibilityHidden(true)
            } else {
                IslandIconTile(systemName: "point.topleft.down.to.point.bottomright.curvepath")
            }
        case .countdown:      IslandIconTile(systemName: "person.2.fill")
        case .recording:      IslandIconTile(systemName: "mic.fill", fill: IP.recTile, tint: IP.rec)
        case .compile:        IslandIconTile(systemName: "sparkles")
        case .soloAgentHint:  IslandIconTile(systemName: state.checkDate == nil ? "sparkle" : "clock.badge.checkmark")
        case .timeCapsule:    IslandIconTile(systemName: "hourglass")
        case .dailyOmen:      IslandIconTile(systemName: "sun.max.fill")
        }
    }
}

extension SoloCompassActivityState {
    /// Keep the lock screen and expanded island in the same language even
    /// when a brief update has not supplied its own title yet.
    func activityTitle(for kind: SoloCompassActivityAttributes.Kind) -> String {
        switch kind {
        case .route: return routeTitle
        case .countdown: return groupTitle
        case .recording: return NSLocalizedString("activity.recording", comment: "Live voice recording")
        case .compile: return compileTitle
        case .soloAgentHint:
            guard hintText.isEmpty else { return hintText }
            // A remote update carries no wording; the island writes it here.
            if checkDate != nil {
                return NSLocalizedString(checkReminder == true ? "companion.check.islandReminder" : "companion.check.islandCheck", comment: "Pinned task")
            }
            return NSLocalizedString("activity.hint.title", comment: "Travel tip")
        case .timeCapsule:
            return capsulePreview.isEmpty ? NSLocalizedString("activity.capsule.title", comment: "Time capsule") : capsulePreview
        case .dailyOmen:
            return omenLine.isEmpty ? NSLocalizedString("activity.omen.title", comment: "City fortune") : omenLine
        case .footprintWalk: return ""
        }
    }

    /// The pinned task's wall-clock time, formatted by this device. A remote
    /// update carries only the instant, never a pre-formatted string.
    var checkTimeText: String {
        checkDate?.formatted(date: .omitted, time: .shortened) ?? hintAnchorName
    }
}

private struct ExpandedTrailing: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation
    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkActivityMetrics(walk: walk)
        case .route:
            if state.isCompanionWalk {
                RouteActivityMetric(state: state, presentation: .expanded)
            } else {
                IslandPill(text: "\(state.currentStopIndex)/\(state.totalStops)")
                    .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
        case .countdown:      EmptyView()
        case .recording:      RecPill(start: state.recordingStartDate)
        case .compile:        IslandCompileDots()
        case .soloAgentHint:
            if let date = state.checkDate {
                CountdownText(date: date, font: .islandMono(15, .medium)).foregroundStyle(IP.sunGoldSoft).frame(width: 80)
            } else { IslandPill(text: NSLocalizedString("activity.hint.short", comment: "Island badge")) }
        case .timeCapsule:    IslandPill(text: NSLocalizedString("activity.capsule.short", comment: "Island badge"))
        case .dailyOmen:      IslandPill(text: NSLocalizedString("activity.omen.short", comment: "Island badge"))
        }
    }
}

private struct ExpandedCenter: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation
    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkActivityTitle(walk: walk, showsStop: true)
        case .route:
            if state.isCompanionWalk {
                RouteActivityTitle(state: state)
            } else {
                ExpandedTitle(title: state.routeTitle, sub: NSLocalizedString("activity.route.inProgress", comment: "Active route"))
            }
        case .countdown:
            ExpandedTitle(title: state.groupTitle, sub: state.meetPointName, subIcon: "mappin.and.ellipse")
        case .recording:
            RecordingTitle(locality: state.recordingLocality)
        case .compile:
            ExpandedTitle(title: state.compileTitle, sub: state.compileSubtitle)
        case .soloAgentHint:
            ExpandedTitle(title: state.activityTitle(for: kind),
                          sub: state.checkTimeText,
                          subIcon: "sparkle")
        case .timeCapsule:
            ExpandedTitle(title: state.activityTitle(for: kind),
                          sub: state.capsuleAnchorName,
                          subIcon: "hourglass")
        case .dailyOmen:
            ExpandedTitle(title: state.activityTitle(for: kind),
                          sub: state.omenMicroTask,
                          subIcon: "checkmark.circle")
        }
    }
}

private struct ExpandedBottom: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation
    let activityID: String
    let isStale: Bool
    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkActivityWhisper(walk: walk, size: 12.5)
                .padding(.top, 2)
        case .route:
            if state.isCompanionWalk {
                CompanionWalkBottom(state: state, activityID: activityID, isStale: isStale)
            } else {
                RouteBottom(state: state)
            }
        case .countdown:
            CountdownBottom(state: state)
        case .recording:
            IslandWaveform(samples: state.waveformSamples, barCount: 26, height: 34)
                .padding(.top, 4)
        case .compile:
            CompileSkeleton(progress: state.compileProgress)
                .padding(.top, 6)
        case .soloAgentHint:
            if state.checkDate != nil {
                Label("Roamorrow", systemImage: isStale ? "arrow.clockwise" : "arrow.up.forward.app")
                    .font(.caption.weight(.medium)).foregroundStyle(IP.sunGoldSoft)
            }
        case .timeCapsule, .dailyOmen:
            // Passive one-shot activities: title + subtitle already carry the payload.
            // No bottom drawer to avoid the island growing taller than needed.
            EmptyView()
        }
    }
}

// MARK: - Shared expanded header

/// Title and secondary context used by route / countdown / compile centers.
struct ExpandedTitle: View {
    let title: String
    let sub: String
    var subIcon: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.islandDisplay(14, .semibold))
                .foregroundStyle(IP.cream)
                .lineLimit(1)
                .privacySensitive()
            if !sub.isEmpty {
                HStack(spacing: 5) {
                    if let subIcon {
                        Image(systemName: subIcon).font(.caption2).accessibilityHidden(true)
                    }
                    Text(sub).lineLimit(1).privacySensitive()
                }
                .font(.caption)
                .foregroundStyle(IP.cream(0.76))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RecordingTitle: View {
    let locality: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("activity.recording")
                .font(.islandDisplay(14, .semibold))
                .foregroundStyle(IP.cream)
                .lineLimit(1)
            if !locality.isEmpty {
                Text(locality)
                    .font(.caption)
                    .foregroundStyle(IP.cream(0.76))
                    .lineLimit(1)
                    .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Compact + minimal accessories

private struct CompactLeading: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation

    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkIslandMark(walk: walk, size: 24)
        case .route:
            if state.isCompanionWalk {
                RouteWalkingMascot(stop: state.mascotPose, size: 19)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("activity.route.inProgress"))
            } else {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(IP.sunGold)
            }
        case .countdown:
            Image(systemName: "person.2.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(IP.sunGold)
        case .recording:
            Image(systemName: "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(IP.rec)
        case .compile:
            Image(systemName: "sparkles")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(IP.sunGold)
        case .soloAgentHint:
            Image(systemName: state.checkDate == nil ? "sparkle" : "clock.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(IP.sunGold)
        case .timeCapsule:
            Image(systemName: "hourglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(IP.sunGoldSoft)
        case .dailyOmen:
            Image(systemName: "sun.max.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(IP.sunGold)
        }
    }
}

private struct CompactTrailing: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation

    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkActivityMetrics(walk: walk, compact: true)
        case .route:
            if state.isCompanionWalk && state.etaText.isEmpty && state.totalStops <= 1 {
                Image(systemName: "shoeprints.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(IP.routeMint)
                    .accessibilityHidden(true)
            } else if state.isCompanionWalk {
                RouteActivityMetric(state: state, presentation: .compact)
            } else {
                HStack(spacing: 3) {
                    Image(systemName: "figure.walk").font(.system(size: 11)).foregroundStyle(IP.cream(0.76))
                    Text(state.etaText.isEmpty ? "\(state.currentStopIndex)/\(state.totalStops)" : state.etaText)
                        .font(.islandMono(13, .medium))
                        .foregroundStyle(IP.cream)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            }
        case .countdown:
            CountdownText(date: state.departureDate, font: .islandMono(13, .medium))
                .foregroundStyle(IP.sunGoldSoft)
        case .recording:
            DurationText(since: state.recordingStartDate, font: .islandMono(13, .medium))
                .foregroundStyle(IP.cream)
        case .compile:
            IslandCompileDots()
        case .soloAgentHint:
            if let date = state.checkDate {
                CountdownText(date: date, font: .islandMono(12, .medium))
                    .foregroundStyle(IP.sunGoldSoft).frame(width: 60).minimumScaleFactor(0.8)
            } else { Text("Roamorrow").font(.islandMono(11, .medium)).foregroundStyle(IP.sunGoldSoft) }
        case .timeCapsule:
            Text("activity.capsule.open").font(.islandMono(11, .medium)).foregroundStyle(IP.sunGoldSoft)
        case .dailyOmen:
            Text("activity.omen.today").font(.islandMono(11, .medium)).foregroundStyle(IP.sunGoldSoft)
        }
    }
}

private struct MinimalGlyph: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation

    var body: some View {
        switch kind {
        case .footprintWalk:
            WalkIslandMark(walk: walk, size: 22)
        case .route:
            if state.isCompanionWalk {
                RouteWalkingMascot(stop: state.mascotPose, size: 15)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("activity.route.inProgress"))
            } else {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(IP.sunGold)
            }
        case .countdown:
            Image(systemName: "person.2.fill").foregroundStyle(IP.sunGold)
        case .recording:
            Circle().fill(IP.rec).frame(width: 9, height: 9)
        case .compile:
            Image(systemName: "sparkles").foregroundStyle(IP.sunGold)
        case .soloAgentHint:
            Image(systemName: state.checkDate == nil ? "sparkle" : "clock.fill").foregroundStyle(IP.sunGold)
        case .timeCapsule:
            Image(systemName: "hourglass").foregroundStyle(IP.sunGoldSoft)
        case .dailyOmen:
            Image(systemName: "sun.max.fill").foregroundStyle(IP.sunGold)
        }
    }
}

// MARK: - Expanded bottoms

private struct RouteBottom: View {
    let state: SoloCompassActivityState

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("activity.route.nextStop")
                        .font(.islandMono(10, .medium)).textCase(.uppercase)
                        .foregroundStyle(IP.sunGold)
                    Text(state.nextStopName)
                        .font(.islandDisplay(16, .semibold))
                        .foregroundStyle(IP.cream)
                        .lineLimit(1)
                    Text(state.nextStopMeta)
                        .font(.islandMono(11.5))
                        .foregroundStyle(IP.cream(0.76))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if !state.etaText.isEmpty { VStack(alignment: .trailing, spacing: 3) {
                    Text(state.etaText)
                        .font(.islandMono(22, .medium))
                        .foregroundStyle(IP.sunGoldSoft)
                    Text("activity.route.arrival")
                        .font(.islandMono(10)).textCase(.uppercase)
                        .foregroundStyle(IP.cream(0.76))
                } }
            }
            IslandStopProgress(current: state.currentStopIndex, total: state.totalStops)
        }
    }
}

/// The destination remains the most prominent value as the route advances.
struct RouteActivityTitle: View {
    let state: SoloCompassActivityState
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("activity.route.nextStop")
                .font(.caption2.weight(.medium))
                .foregroundStyle(IP.routeMint)
            Text(state.nextStopName.isEmpty ? state.routeTitle : state.nextStopName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(IP.cream)
                .lineLimit(2)
                .privacySensitive()
                .contentTransition(.opacity)
                .animation(dimmed || reduceMotion ? nil : .easeInOut(duration: 0.2), value: state.nextStopName)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RouteActivityMetric: View {
    enum Presentation { case compact, expanded, lockScreen }

    let state: SoloCompassActivityState
    let presentation: Presentation
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var position: String { "\(min(max(state.currentStopIndex, 1), state.totalStops))/\(state.totalStops)" }

    @ViewBuilder var body: some View {
        if presentation != .expanded && !state.etaText.isEmpty {
            VStack(alignment: .trailing, spacing: 2) {
                metric(state.etaText)
                if presentation == .lockScreen {
                    Text("activity.route.arrival")
                        .font(.caption2)
                        .foregroundStyle(IP.cream(0.73))
                }
            }
        } else if state.totalStops > 1 {
            metric(position)
                .accessibilityLabel(Text("activity.route.stopProgress \(min(max(state.currentStopIndex, 1), state.totalStops)) \(state.totalStops)"))
        }
    }

    private func metric(_ value: String) -> some View {
        Text(value)
            .font((presentation == .lockScreen ? Font.headline : .caption).weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(IP.routeMint)
            .contentTransition(dimmed || reduceMotion ? .identity : .numericText())
            .animation(dimmed || reduceMotion ? nil : .easeInOut(duration: 0.24), value: value)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
    }
}

private struct CompanionWalkBottom: View {
    let state: SoloCompassActivityState
    let activityID: String
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url = URL(string: "solocompass://companion/route") {
                RouteActivityProgress(state: state)
                HStack(spacing: 8) {
                    Link(destination: url) {
                        actionLabel("activity.route.view", icon: "map", prominent: false)
                    }
                    if !isStale {
                        Button(intent: CompanionRouteArrivalIntent(activityID: activityID, stop: state.currentStopIndex)) {
                            actionLabel("activity.route.markArrived", icon: "checkmark", prominent: true)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 4)
    }

    private func actionLabel(_ title: LocalizedStringKey, icon: String, prominent: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(prominent ? IP.routeBackground : IP.routeMint)
            .lineLimit(1)
            .minimumScaleFactor(0.78)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 35)
            .background(prominent ? IP.routeMint : IP.routeTile, in: Capsule())
    }
}

extension SoloCompassActivityState {
    var mascotPose: Int { routeWalkingStarted == false ? 0 : currentStopIndex }
}

struct RouteActivityContext: View {
    let state: SoloCompassActivityState

    var body: some View {
        HStack {
            if !state.routeTitle.isEmpty && state.routeTitle != state.nextStopName && !state.nextStopName.isEmpty {
                Text(state.routeTitle).lineLimit(1).privacySensitive()
            } else if !state.nextStopMeta.isEmpty {
                Text(state.nextStopMeta).lineLimit(1).privacySensitive()
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(IP.cream(0.73))
    }
}

struct RouteActivityProgress: View {
    let state: SoloCompassActivityState
    @Environment(\.isLuminanceReduced) private var dimmed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var completed: Int { min(max(state.currentStopIndex - 1, 0), state.totalStops) }

    var body: some View {
        if state.totalStops > 1 {
            ProgressView(value: Double(completed), total: Double(state.totalStops))
                .tint(IP.routeMint)
                .animation(dimmed || reduceMotion ? nil : .easeInOut(duration: 0.24), value: completed)
                .accessibilityLabel(Text("activity.route.completedProgress \(completed) \(state.totalStops)"))
        }
    }
}

private struct CountdownBottom: View {
    let state: SoloCompassActivityState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The activity carries a meeting time, not an arrival receipt.
            HStack(alignment: .firstTextBaseline) {
                Text("activity.countdown.until")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(IP.sunGold)
                Spacer(minLength: 6)
                CountdownText(date: state.departureDate, font: .islandMono(26, .semibold))
                    .foregroundStyle(IP.cream)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .accessibilityElement(children: .combine)
            if !state.memberSummary.isEmpty || !state.memberInitials.isEmpty {
                HStack(spacing: 9) {
                    IslandAvatarStack(initials: state.memberInitials)
                        .accessibilityHidden(!state.memberSummary.isEmpty)
                    Text(state.memberSummary)
                        .font(.caption)
                        .foregroundStyle(IP.cream(0.76))
                        .lineLimit(1)
                }
                .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Shimmer skeleton rows for the compile scenario. Three rows of decreasing
/// width; when `progress >= 0` a gold fill shows how far synthesis has reached.
private struct CompileSkeleton: View {
    let progress: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ShimmerRow(widthFraction: 0.9, progress: progress)
            ShimmerRow(widthFraction: 0.7, progress: progress)
            ShimmerRow(widthFraction: 0.5, progress: progress)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ShimmerRow: View {
    let widthFraction: CGFloat
    let progress: Double

    var body: some View {
        GeometryReader { geo in
            let trackW = geo.size.width * widthFraction
            ZStack(alignment: .leading) {
                Capsule().fill(IP.cream(0.1)).frame(width: trackW)
                if progress >= 0 {
                    Capsule().fill(IP.sunGold.opacity(0.55))
                        .frame(width: trackW * CGFloat(min(max(progress, 0), 1)))
                }
            }
        }
        .frame(height: 8)
    }
}

// MARK: - Live timer helpers

/// Live count-DOWN to a future date, rendered as a mono mm:ss the OS ticks for us.
struct CountdownText: View {
    let date: Date?
    let font: Font

    var body: some View {
        if let date {
            Text(timerInterval: Date.now...max(date, Date.now.addingTimeInterval(1)),
                 countsDown: true)
                .font(font)
                .monospacedDigit()
        } else {
            Text("--:--").font(font)
        }
    }
}

/// Live count-UP from a start date (recording duration).
struct DurationText: View {
    let since: Date?
    let font: Font

    var body: some View {
        if let since {
            Text(timerInterval: since...Date.distantFuture, countsDown: false)
                .font(font)
                .monospacedDigit()
        } else {
            Text("0:00").font(font)
        }
    }
}

private struct RecPill: View {
    let start: Date?
    var body: some View {
        DurationText(since: start, font: .islandMono(11, .medium))
            .foregroundStyle(IP.sunGoldSoft)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(Capsule().fill(IP.rec.opacity(0.18)))
            .overlay(Capsule().stroke(IP.rec.opacity(0.3), lineWidth: 1))
    }
}
