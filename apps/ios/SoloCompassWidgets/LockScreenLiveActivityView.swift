import SwiftUI
import WidgetKit

/// The Lock Screen / banner presentation of the Live Activity (shown when the
/// device has no Dynamic Island, or below the clock on any device). Reuses the
/// same warm-amber chrome as the expanded island: a black glass card with a
/// gold-tinted icon tile, cream text, and mono numbers.
struct LockScreenLiveActivityView: View {
    let kind: SoloCompassActivityAttributes.Kind
    let state: SoloCompassActivityState
    let walk: WalkActivityPresentation

    var body: some View {
        if kind == .footprintWalk {
            WalkLockScreenActivity(walk: walk)
        } else if kind == .route, state.isCompanionWalk {
            HStack(alignment: .top, spacing: 12) {
                RouteWalkingMascot(stop: state.mascotPose, size: 38, showsTile: true)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    RouteActivityTitle(state: state)
                    RouteActivityContext(state: state)
                    RouteActivityProgress(state: state)
                }
                RouteActivityMetric(state: state, presentation: .lockScreen)
            }
            .padding(14)
        } else {
            HStack(alignment: .top, spacing: 12) {
                leadingTile.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    header
                    detail.privacySensitive()
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(14)
        }
    }

    // MARK: leading icon tile

    @ViewBuilder private var leadingTile: some View {
        switch kind {
        case .recording:
            IslandIconTile(systemName: "mic.fill", fill: IP.recTile, tint: IP.rec, size: 38)
        case .route:
            IslandIconTile(systemName: "point.topleft.down.to.point.bottomright.curvepath", size: 38)
        case .countdown:
            IslandIconTile(systemName: "person.2.fill", size: 38)
        case .compile:
            IslandIconTile(systemName: "sparkles", size: 38)
        case .soloAgentHint:
            IslandIconTile(systemName: "sparkle", size: 38)
        case .timeCapsule:
            IslandIconTile(systemName: "hourglass", size: 38)
        case .dailyOmen:
            IslandIconTile(systemName: "sun.max.fill", size: 38)
        case .footprintWalk:
            EmptyView()
        }
    }

    // MARK: header (app label + title)

    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Roamorrow")
                .font(.islandMono(10, .medium))
                .tracking(1.4)
                .foregroundStyle(IP.cream(0.76))
            Text(state.activityTitle(for: kind))
                .privacySensitive()
                .font(.islandDisplay(15, .semibold))
                .foregroundStyle(IP.cream)
                .lineLimit(1)
        }
    }

    // MARK: detail line(s)

    @ViewBuilder private var detail: some View {
        switch kind {
        case .route:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("activity.route.nextStop")
                        .font(.islandMono(9.5, .medium)).textCase(.uppercase)
                        .foregroundStyle(IP.sunGold)
                    Text(state.nextStopName)
                        .font(.islandDisplay(13, .semibold))
                        .foregroundStyle(IP.cream)
                        .lineLimit(1)
                }
                Text(state.nextStopMeta)
                    .font(.caption)
                    .foregroundStyle(IP.cream(0.76))
                    .lineLimit(1)
                IslandStopProgress(current: state.currentStopIndex, total: state.totalStops)
                    .frame(maxWidth: 160)
            }
        case .countdown:
            VStack(alignment: .leading, spacing: 6) {
                Label(state.meetPointName, systemImage: "mappin.and.ellipse")
                    .font(.caption)
                    .foregroundStyle(IP.cream(0.76))
                    .lineLimit(1)
                HStack(spacing: 8) {
                    IslandAvatarStack(initials: state.memberInitials, size: 22)
                    Text(state.memberSummary)
                        .font(.islandDisplay(11.5))
                        .foregroundStyle(IP.cream(0.76))
                        .lineLimit(1)
                }
            }
        case .recording:
            VStack(alignment: .leading, spacing: 8) {
                if !state.recordingLocality.isEmpty {
                    Text(state.recordingLocality)
                        .font(.caption)
                        .foregroundStyle(IP.cream(0.76))
                        .lineLimit(1)
                        .privacySensitive()
                }
                IslandWaveform(samples: state.waveformSamples, barCount: 22, height: 22)
                    .frame(maxWidth: 180)
            }
        case .compile:
            Text(state.compileSubtitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(IP.cream(0.76))
                .lineLimit(1)
        case .soloAgentHint:
            if let date = state.checkDate {
                HStack {
                    Label(state.checkTimeText, systemImage: "clock")
                    CountdownText(date: date, font: .islandMono(14, .medium)).frame(width: 76)
                }.foregroundStyle(IP.sunGoldSoft)
            } else if !state.hintAnchorName.isEmpty {
                Label(state.hintAnchorName, systemImage: "mappin.and.ellipse")
                    .font(.caption)
                    .foregroundStyle(IP.cream(0.76))
                    .lineLimit(1)
            }
        case .timeCapsule:
            if !state.capsuleAnchorName.isEmpty {
                Label(state.capsuleAnchorName, systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(IP.cream(0.76))
                    .lineLimit(1)
            }
        case .dailyOmen:
            if !state.omenMicroTask.isEmpty {
                Label(state.omenMicroTask, systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(IP.cream(0.76))
                    .lineLimit(1)
            }
        case .footprintWalk:
            EmptyView()
        }
    }

    // MARK: trailing (live number)

    @ViewBuilder private var trailing: some View {
        switch kind {
        case .route:
            if !state.etaText.isEmpty {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(state.etaText)
                        .font(.islandMono(20, .medium))
                        .foregroundStyle(IP.sunGoldSoft)
                    Text("activity.route.arrival")
                        .font(.caption2)
                        .foregroundStyle(IP.cream(0.76))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityElement(children: .combine)
            }
        case .countdown:
            CountdownText(date: state.departureDate, font: .islandMono(22, .medium))
                .foregroundStyle(IP.sunGoldSoft)
        case .recording:
            DurationText(since: state.recordingStartDate, font: .islandMono(18, .medium))
                .foregroundStyle(IP.cream)
        case .compile:
            IslandCompileDots()
        case .soloAgentHint, .timeCapsule, .dailyOmen, .footprintWalk:
            // Passive one-shot activities have no ticking number on the trailing edge.
            EmptyView()
        }
    }
}

private struct WalkLockScreenActivity: View {
    let walk: WalkActivityPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                WalkIslandMark(walk: walk, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    WalkActivityTitle(walk: walk, size: 18)
                    WalkActivityWhisper(walk: walk, size: 12)
                }
                if walk.timer != nil {
                    Rectangle()
                        .fill(WalkActivityPalette.cream.opacity(0.24))
                        .frame(width: 1, height: 28)
                        .accessibilityHidden(true)
                    WalkActivityMetrics(walk: walk)
                }
            }
            WalkTrailMotif(tint: walk.tint)
                .padding(.leading, 7)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
