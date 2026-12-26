import Foundation
#if !targetEnvironment(macCatalyst)
import ActivityKit
#endif

/// Live Activity attributes shared between the main app (which starts and
/// updates activities) and the `SoloCompassWidgets` extension (which renders
/// them on the Lock Screen and in the Dynamic Island).
///
/// The widget uses the fixed `kind` to choose which state to render.
///
/// This file is compiled into BOTH targets. Keep it dependency-free (Foundation
/// + ActivityKit only) so it never pulls SwiftUI or app services into the
/// extension.
public struct SoloCompassActivityAttributes: Codable {
    public typealias ContentState = SoloCompassActivityState

    /// Which scenario this activity represents. Fixed for the lifetime of the
    /// activity — the `kind` never changes once started, so the widget can pick
    /// its layout from `attributes.kind` and read scenario-specific fields off
    /// `ContentState`.
    public let kind: Kind

    public enum Kind: String, Codable, Hashable, Sendable {
        case route          // 路线进行中 — following a route, next stop + walking ETA + progress
        case countdown      // 出发倒计时 — companion group nearing its meet time
        case recording      // 录制语音 signal — capturing a voice signal, live waveform + duration
        case compile        // AI 编排中 — synthesizing today's page from the day's signals
        case soloAgentHint  // Solo Agent 建议 — a proactive one-line hint (Phase 2 P2.2 #220)
        case timeCapsule    // 时空胶囊 — an unopened capsule is nearby, invite to open (Phase 2 P2.2 #220)
        case dailyOmen      // 每日城市签 — one-line omen + micro-task for the day (Phase 2 P2.2 #220)
        case footprintWalk  // A walk explicitly started in the footprint journal
    }

    public init(kind: Kind) {
        self.kind = kind
    }
}

#if !targetEnvironment(macCatalyst)
extension SoloCompassActivityAttributes: ActivityAttributes {}
#endif

public enum FootprintWalkActivityStage: String, Codable, Hashable, Sendable {
    case walking, cafe, park, transit, stroll, boat, flight, stop, unknown
    case running, hiking, cycling
}

/// A public place that can appear on the expanded island. Private places never use this projection.
public struct FootprintWalkStopPresentation: Codable, Hashable, Sendable {
    public let name: String
    public let isConfirmed: Bool
    public let isCafe: Bool

    public init(name: String, isConfirmed: Bool, isCafe: Bool) {
        self.name = String(name.prefix(80))
        self.isConfirmed = isConfirmed
        self.isCafe = isCafe
    }
}

/// The Lock Screen presents coarse progress, without printing the stop name.
public struct FootprintWalkActivityProgress: Codable, Hashable, Sendable {
    public let startedAt: Date
    public private(set) var stage: FootprintWalkActivityStage
    public private(set) var distanceMeters: Double?
    public private(set) var stageStartedAt: Date?
    public internal(set) var stop: FootprintWalkStopPresentation?
    public let neighborhoodName: String?
    public let returnURL: URL?

    public init(startedAt: Date, stage: FootprintWalkActivityStage, distanceMeters: Double? = nil,
                neighborhoodName: String? = nil, returnURL: URL? = nil, stageStartedAt: Date? = nil) {
        self.stageStartedAt = stageStartedAt
        self.startedAt = startedAt
        self.stage = stage
        self.neighborhoodName = neighborhoodName
        self.returnURL = returnURL
        update(stage: stage, distanceMeters: distanceMeters)
    }

    mutating func update(stage: FootprintWalkActivityStage, distanceMeters: Double?, stageStartedAt: Date? = nil) {
        if let stageStartedAt { self.stageStartedAt = stageStartedAt }
        else if self.stage != stage { self.stageStartedAt = nil }
        self.stage = stage
        guard let distanceMeters, distanceMeters.isFinite, distanceMeters >= 25 else { return }
        // Coarse distance avoids a new ActivityKit update for every GPS sample.
        self.distanceMeters = max(self.distanceMeters ?? 0, (distanceMeters / 25).rounded(.down) * 25)
    }
}

/// The mutable per-frame state pushed via `activity.update(...)`.
///
/// Only the fields relevant to the active scenario are populated.
public struct SoloCompassActivityState: Codable, Hashable, Sendable {
    /// Optional for older activities. Identifies the durable task owning this projection.
    public var contextID: String? = nil
    public var footprintWalk: FootprintWalkActivityProgress?

    /// The first pose precedes a single stride. Older activities render the current stop's pose.
    public var routeWalkingStarted: Bool? = nil
    var isCompanionWalk: Bool { contextID?.hasPrefix("companion-route:") == true }

    // MARK: route — 路线进行中

    /// Route title, e.g. "湄公河日落散步". Shown as the expanded header.
    public var routeTitle: String
    /// Short name of the next stop, e.g. "昭阿努翁雕像". Use Experience.shortName,
    /// never the long `title` sentence.
    public var nextStopName: String
    /// Free-form walking-distance meta, e.g. "步行 7 分 · 540 m · 河堤一带".
    public var nextStopMeta: String
    /// Wall-clock arrival estimate as a display string, e.g. "17:49".
    public var etaText: String
    /// 1-based index of the current stop and total stop count (e.g. 2 / 3).
    public var currentStopIndex: Int
    public var totalStops: Int

    // MARK: countdown — 出发倒计时

    /// The absolute instant the group sets off. The widget renders a live
    /// `Text(timerInterval:)` against this, so the OS ticks the countdown for
    /// us without the app pushing every second.
    public var departureDate: Date?
    /// Meet-point short name, e.g. "昭阿努翁雕像".
    public var meetPointName: String
    /// Group title, e.g. "同伴团 · 30 分钟后集合".
    public var groupTitle: String
    /// Up to ~3 member initials for the avatar stack (e.g. ["M", "你", "T"]).
    public var memberInitials: [String]
    /// Human roster line, e.g. "Maya(主理) · 你 · Tomas".
    public var memberSummary: String

    // MARK: recording — 录制语音 signal

    /// The instant recording began. Drives the live duration via
    /// `Text(timerInterval:)`.
    public var recordingStartDate: Date?
    /// Latest normalized amplitude 0–1 from `VoiceService.amplitude`, sampled
    /// for the waveform. A short rolling window keeps the bars lively without
    /// flooding `update(...)`.
    public var waveformSamples: [Double]
    /// Locality hint shown under the title, e.g. "万象 河堤".
    public var recordingLocality: String

    // MARK: compile — AI 编排中

    /// Headline for the synthesis, e.g. "正在编排今日页面".
    public var compileTitle: String
    /// Mono sub-line, e.g. "12 条 signal · 3 个地点".
    public var compileSubtitle: String
    /// 0–1 progress; drives the shimmer skeleton fill. -1 means indeterminate.
    public var compileProgress: Double

    // MARK: soloAgentHint — Solo Agent 建议 (Phase 2 P2.2 #220)

    /// Short proactive hint, e.g. "河堤傍晚人不多，要不要去坐一会".
    public var checkDate: Date? = nil
    /// Whether the pinned task is a fixed reminder or a discretionary check.
    /// A remote update carries this instead of pre-localized wording, so the
    /// widget writes the label in the traveler's own language.
    public var checkReminder: Bool? = nil
    public var hintText: String
    /// Optional anchor Experience shortName, e.g. "湄公河河堤".
    public var hintAnchorName: String

    // MARK: timeCapsule — 时空胶囊 (Phase 2 P2.2 #220)

    /// Preview snippet of the capsule content (max ~40 chars), e.g. "半年前的自己给现在的你留了一句…".
    public var capsulePreview: String
    /// Anchor Experience shortName the capsule was buried at.
    public var capsuleAnchorName: String

    // MARK: dailyOmen — 每日城市签 (Phase 2 P2.2 #220)

    /// One-line omen for the day, e.g. "今天适合走一条你没走过的巷子".
    public var omenLine: String
    /// Micro-task tied to the omen, e.g. "拍下一个招牌".
    public var omenMicroTask: String

    public init(
        routeTitle: String = "",
        nextStopName: String = "",
        nextStopMeta: String = "",
        etaText: String = "",
        currentStopIndex: Int = 0,
        totalStops: Int = 0,
        departureDate: Date? = nil,
        meetPointName: String = "",
        groupTitle: String = "",
        memberInitials: [String] = [],
        memberSummary: String = "",
        recordingStartDate: Date? = nil,
        waveformSamples: [Double] = [],
        recordingLocality: String = "",
        compileTitle: String = "",
        compileSubtitle: String = "",
        compileProgress: Double = -1,
        hintText: String = "",
        hintAnchorName: String = "",
        capsulePreview: String = "",
        capsuleAnchorName: String = "",
        omenLine: String = "",
        omenMicroTask: String = "",
        footprintWalk: FootprintWalkActivityProgress? = nil
    ) {
        self.routeTitle = routeTitle
        self.nextStopName = nextStopName
        self.nextStopMeta = nextStopMeta
        self.etaText = etaText
        self.currentStopIndex = currentStopIndex
        self.totalStops = totalStops
        self.departureDate = departureDate
        self.meetPointName = meetPointName
        self.groupTitle = groupTitle
        self.memberInitials = memberInitials
        self.memberSummary = memberSummary
        self.recordingStartDate = recordingStartDate
        self.waveformSamples = waveformSamples
        self.recordingLocality = recordingLocality
        self.compileTitle = compileTitle
        self.compileSubtitle = compileSubtitle
        self.compileProgress = compileProgress
        self.hintText = hintText
        self.hintAnchorName = hintAnchorName
        self.capsulePreview = capsulePreview
        self.capsuleAnchorName = capsuleAnchorName
        self.omenLine = omenLine
        self.omenMicroTask = omenMicroTask
        self.footprintWalk = footprintWalk
    }
}
