import Foundation
import Observation

#if !targetEnvironment(macCatalyst)
import ActivityKit
import os

/// Starts, updates, and ends the four SoloCompass Live Activities (US-026):
/// route / countdown / recording / compile. Pinned companion checks also
/// register an ActivityKit token for server-side updates and dismissal.
///
/// One activity runs at a time (the app never overlaps these scenarios). The
/// service keeps a single `Activity<SoloCompassActivityAttributes>` handle plus
/// its `kind`, so callers can start one and end it without juggling references.
///
/// Each `start*` reads from real app models (Route / RouteCompanion /
/// VoiceService / AIService) and maps them onto `SoloCompassActivityState`. The
/// widget extension renders that state — see `SoloCompassLiveActivity`.
@MainActor
@Observable
public final class LiveActivityService {
    public static let shared = LiveActivityService()

    private static let log = OSLog(subsystem: "com.solocompass.app", category: "LiveActivity")

    /// The currently running activity, if any. Read-only to callers.
    public private(set) var current: Activity<SoloCompassActivityAttributes>?
    var currentActivityID: String? { current?.id }
    /// Which scenario `current` represents (mirrors `current.attributes.kind`).
    public private(set) var currentKind: SoloCompassActivityAttributes.Kind?
    @ObservationIgnored private var companionActivityMonitor: Task<Void, Never>?
    @ObservationIgnored private var companionMonitoredID: String?
    /// Set by the app so a pinned check can register its ActivityKit push token
    /// with the server, and drop the binding when the island goes away. The
    /// network stays out of this service so the lifecycle lives in one place.
    @ObservationIgnored var onCheckToken: (@MainActor (String, String, String) async -> Bool)?
    @ObservationIgnored var onCheckActivityEnded: (@MainActor (String) async -> Void)?
    @ObservationIgnored private var checkTokenMonitor: Task<Void, Never>?
    @ObservationIgnored private var checkTokenActivityID: String?

    private init() {}

    /// Whether the user has Live Activities enabled for the app. Surfaces in UI
    /// so a "show in Dynamic Island" affordance can hide when off.
    public var isEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    // MARK: - Route — 路线进行中

    /// Begin a route Live Activity. `nextStopName` should be a short place name
    /// (Experience.placeNameRomanized ?? placeNameLocal ?? title) — never the
    /// long `title` sentence — so the island reads cleanly.
    @discardableResult
    public func startRoute(
        routeTitle: String,
        nextStopName: String,
        nextStopMeta: String,
        etaText: String,
        currentStopIndex: Int,
        totalStops: Int
    ) -> Bool {
        let state = SoloCompassActivityState(
            routeTitle: routeTitle,
            nextStopName: nextStopName,
            nextStopMeta: nextStopMeta,
            etaText: etaText,
            currentStopIndex: currentStopIndex,
            totalStops: totalStops
        )
        return start(kind: .route, state: state)
    }

    /// Advance the route activity to a new stop / ETA.
    public func updateRoute(
        nextStopName: String,
        nextStopMeta: String,
        etaText: String,
        currentStopIndex: Int,
        totalStops: Int
    ) async {
        guard currentKind == .route, var state = current?.content.state else { return }
        state.nextStopName = nextStopName
        state.nextStopMeta = nextStopMeta
        state.etaText = etaText
        state.currentStopIndex = currentStopIndex
        state.totalStops = totalStops
        await update(state)
    }

    // MARK: - Countdown — 出发倒计时

    /// Begin a companion-group departure countdown. The widget renders a live
    /// timer against `departureDate`, so the OS ticks the seconds for us.
    @discardableResult
    public func startCountdown(
        groupTitle: String,
        meetPointName: String,
        departureDate: Date,
        memberInitials: [String],
        memberSummary: String
    ) -> Bool {
        let state = SoloCompassActivityState(
            departureDate: departureDate,
            meetPointName: meetPointName,
            groupTitle: groupTitle,
            memberInitials: memberInitials,
            memberSummary: memberSummary
        )
        return start(kind: .countdown, state: state)
    }

    // MARK: - Recording — 录制语音 signal

    /// Begin a voice-recording activity. Call `updateRecording(amplitude:)` from
    /// the capture loop (e.g. observing `VoiceService.amplitude`) to feed the
    /// waveform; the duration ticks itself from `startDate`.
    @discardableResult
    public func startRecording(
        startDate: Date = Date(),
        locality: String
    ) -> Bool {
        let state = SoloCompassActivityState(
            recordingStartDate: startDate,
            waveformSamples: [],
            recordingLocality: locality
        )
        return start(kind: .recording, state: state)
    }

    /// Push a new amplitude sample into the rolling waveform window. Keeps the
    /// last `window` samples so the bars scroll without growing the ContentState.
    public func updateRecording(amplitude: Double, window: Int = 26) async {
        guard currentKind == .recording, var state = current?.content.state else { return }
        var samples = state.waveformSamples
        samples.append(min(max(amplitude, 0), 1))
        if samples.count > window { samples.removeFirst(samples.count - window) }
        state.waveformSamples = samples
        await update(state)
    }

    /// Background sampler that polls a live amplitude source a few times a
    /// second and feeds the waveform. `VoiceService.amplitude` updates at ~60fps,
    /// but ActivityKit throttles (and drains battery) if you push every frame —
    /// so we sample at a calm cadence instead of mirroring every tick.
    private var recordingSampler: Task<Void, Never>?

    /// Begin a recording activity AND start sampling its waveform from
    /// `amplitudeProvider` (e.g. `{ voiceService.amplitude }`). Both ChatSheet
    /// and VoiceButton call this single entry so the island/lifecycle logic
    /// lives in one place. The sampler stops when `endRecordingSession()` (or any
    /// other activity start, or `end()`) runs.
    public func beginRecordingSession(
        locality: String,
        amplitudeProvider: @escaping @MainActor () -> Double
    ) {
        guard startRecording(locality: locality) else { return }
        recordingSampler?.cancel()
        recordingSampler = Task { @MainActor [weak self] in
            // ~3 samples/sec keeps the bars lively while staying well under
            // ActivityKit's update budget.
            while !Task.isCancelled, self?.currentKind == .recording {
                await self?.updateRecording(amplitude: amplitudeProvider())
                try? await Task.sleep(nanoseconds: 330_000_000)
            }
        }
    }

    /// End the recording activity and stop the waveform sampler.
    public func endRecordingSession() async {
        recordingSampler?.cancel()
        recordingSampler = nil
        if currentKind == .recording { await end() }
    }

    // MARK: - Compile — AI 编排中

    /// Begin an AI-synthesis activity (evening page/route compile). Pass
    /// `progress` 0–1, or -1 for an indeterminate shimmer.
    @discardableResult
    public func startCompile(
        title: String,
        subtitle: String,
        progress: Double = -1
    ) -> Bool {
        let state = SoloCompassActivityState(
            compileTitle: title,
            compileSubtitle: subtitle,
            compileProgress: progress
        )
        return start(kind: .compile, state: state)
    }

    /// Update compile progress (0–1).
    public func updateCompile(progress: Double) async {
        guard currentKind == .compile, var state = current?.content.state else { return }
        state.compileProgress = progress
        await update(state)
    }

    // MARK: - Footprint Walk

    /// Starts the Live Activity for one recorded walk. A walk that is already
    /// running keeps its activity; a second journey is refused.
    @discardableResult
    public func startFootprintWalk(
        id: UUID,
        startedAt: Date,
        stage: FootprintWalkActivityStage = .walking,
        distanceMeters: Double? = nil,
        neighborhoodName: String? = nil
    ) -> Bool {
        let contextID = Self.footprintWalkContext(id)
        let activities = Activity<SoloCompassActivityAttributes>.activities.filter(Self.isOngoing)
        let journeys = activities.filter { $0.attributes.kind == .footprintWalk }
        if journeys.contains(where: { $0.content.state.contextID == contextID }) { return true }
        let now = Date.now
        guard isEnabled, journeys.isEmpty else { return false }

        var state = SoloCompassActivityState(footprintWalk: .init(
            startedAt: min(startedAt, now), stage: stage, distanceMeters: distanceMeters,
            neighborhoodName: neighborhoodName, returnURL: Self.footprintWalkReturnURL(id: id)
        ))
        state.contextID = contextID
        do {
            _ = try Activity<SoloCompassActivityAttributes>.request(
                attributes: SoloCompassActivityAttributes(kind: .footprintWalk),
                content: .init(state: state, staleDate: now.addingTimeInterval(Self.journeyFreshness),
                               relevanceScore: 1),
                pushType: nil
            )
            return true
        } catch {
            os_log("Journey Live Activity failed: %{public}@", log: Self.log, type: .error,
                   String(describing: error))
            return false
        }
    }

    private static let journeyFreshness: TimeInterval = 180

    /// Moves the running walk's activity to a new stage. An observation that
    /// is older than the activity's freshness window never shortens it.
    public func updateFootprintWalk(
        id: UUID,
        stage: FootprintWalkActivityStage,
        distanceMeters: Double? = nil,
        stageStartedAt: Date? = nil,
        observedAt: Date = .now,
        stop: FootprintWalkStopPresentation? = nil
    ) async {
        let contextID = Self.footprintWalkContext(id)
        guard let activity = activeFootprintWalk, activity.content.state.contextID == contextID else { return }
        var state = activity.content.state
        guard var progress = state.footprintWalk else { return }
        progress.update(stage: stage, distanceMeters: distanceMeters, stageStartedAt: stageStartedAt)
        progress.stop = stage == .stop || stage == .cafe ? stop : nil
        let staleDate = observedAt.addingTimeInterval(Self.journeyFreshness)
        guard staleDate >= (activity.content.staleDate ?? .distantPast) else { return }
        state.footprintWalk = progress
        await activity.update(.init(state: state, staleDate: staleDate, relevanceScore: 1))
    }

    /// Ends and dismisses every Live Activity that belongs to this walk.
    public func endFootprintWalk(id: UUID) async {
        let contextID = Self.footprintWalkContext(id)
        for activity in Activity<SoloCompassActivityAttributes>.activities
        where activity.attributes.kind == .footprintWalk && activity.content.state.contextID == contextID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    func removeOrphanedFootprintWalks(keeping id: UUID?) async {
        let contextID = id.map(Self.footprintWalkContext)
        for activity in Activity<SoloCompassActivityAttributes>.activities
        where activity.attributes.kind == .footprintWalk && activity.content.state.contextID != contextID {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private var activeFootprintWalk: Activity<SoloCompassActivityAttributes>? {
        return Activity<SoloCompassActivityAttributes>.activities.first {
            $0.attributes.kind == .footprintWalk && Self.isOngoing($0)
        }
    }

    func hasFootprintWalk(id: UUID) -> Bool {
        activeFootprintWalk?.content.state.contextID == Self.footprintWalkContext(id)
    }

    private static func footprintWalkReturnURL(id: UUID) -> URL? {
        var link = URLComponents()
        link.scheme = footprintWalkURLScheme
        link.host = "companion"
        link.path = "/walk"
        link.queryItems = [URLQueryItem(name: "session", value: id.uuidString)]
        return link.url
    }

    private nonisolated static func footprintWalkContext(_ id: UUID) -> String {
        "footprint-walk:" + id.uuidString
    }

    private static func isOngoing(_ activity: Activity<SoloCompassActivityAttributes>) -> Bool {
        activity.activityState == .active || activity.activityState == .stale
    }

    private var lastCheckProjection: String?

    /// The foreground app reconciles an explicitly pinned check. Never displace a walk, route or recording.
    func syncCheck(id: String?, date: Date?, reminder: Bool,
                   onEnd: (@MainActor (String) async -> Void)? = nil) async {
        let running = Activity<SoloCompassActivityAttributes>.activities.filter(Self.isOngoing)
        let tracked = current.flatMap { $0.content.state.checkDate != nil && Self.isOngoing($0) ? $0 : nil }
        var pinned = tracked ?? running.first { $0.content.state.checkDate != nil }
        // A token belongs to one task. Reusing it for a different pin lets
        // a late update from the previous task overwrite the new countdown.
        let wanted = id.map { "check-" + $0 }
        let inRange = date.map { $0 > .now && $0.timeIntervalSinceNow <= 8 * 3600 } ?? false
        if let old = pinned, !inRange || wanted == nil || old.content.state.contextID != wanted {
            cancelCheckTokenMonitor()
            if current?.id == old.id { current = nil; currentKind = nil }
            pinned = nil
            await old.end(nil, dismissalPolicy: .immediate)
            await (onEnd ?? onCheckActivityEnded)?(old.id)
        }
        guard let id, let date, inRange, !Task.isCancelled else {
            if id == nil { lastCheckProjection = nil }
            return
        }
        guard isEnabled, !running.contains(where: { $0.content.state.checkDate == nil }),
              current == nil || current?.content.state.checkDate != nil else { return }
        var state = SoloCompassActivityState(hintText: checkText(reminder ? "islandReminder" : "islandCheck"),
                                            hintAnchorName: date.formatted(date: .omitted, time: .shortened))
        state.contextID = "check-" + id
        state.checkDate = date
        state.checkReminder = reminder
        let content = ActivityContent(state: state, staleDate: date)
        let signature = id + String(date.timeIntervalSince1970)
        if let pinned {
            current = pinned
            currentKind = .soloAgentHint
            lastCheckProjection = signature
            if pinned.content.state != state { await pinned.update(content) }
            observeCheckToken(pinned, checkID: id)
        } else if lastCheckProjection != signature {
            // A push token is what lets the server move or end this island once
            // the app stops running; without it the countdown would go stale.
            if let activity = try? Activity.request(attributes: SoloCompassActivityAttributes(kind: .soloAgentHint),
                                                    content: content, pushType: .token) {
                current = activity
                currentKind = .soloAgentHint
                lastCheckProjection = signature
                observeCheckToken(activity, checkID: id)
            }
        }
    }

    /// Forward the pinned island's own token to the app, including every
    /// rotation, so the server never pushes to a token that has been replaced.
    private func observeCheckToken(_ activity: Activity<SoloCompassActivityAttributes>, checkID: String) {
        guard checkTokenActivityID != activity.id else { return }
        checkTokenMonitor?.cancel()
        checkTokenActivityID = activity.id
        checkTokenMonitor = Task { [weak self] in
            var sent: Data?
            @MainActor func register(_ token: Data) async -> Bool {
                guard !Task.isCancelled, let handler = self?.onCheckToken else { return false }
                if token == sent { return true }
                let ok = await handler(activity.id, checkID, token.map { String(format: "%02x", $0) }.joined())
                if ok { sent = token }
                return ok
            }
            // On relaunch the initial token may already be available. A
            // failed upload becomes eligible again on the next foreground sync.
            defer {
                if !Task.isCancelled, self?.checkTokenActivityID == activity.id { self?.checkTokenActivityID = nil }
            }
            if let token = activity.pushToken, !(await register(token)) { return }
            for await token in activity.pushTokenUpdates {
                if !(await register(token)) { return }
            }
        }
    }

    private func cancelCheckTokenMonitor() {
        checkTokenMonitor?.cancel()
        checkTokenMonitor = nil
        checkTokenActivityID = nil
    }

    // MARK: - Solo Agent Hint — 主动一句话建议 (Phase 2 P2.2 #222)

    /// Begin a proactive Solo Agent hint activity. Rate-limited to `maxPerDay`
    /// invocations per calendar day (defaults to 3 — over-nudging burns trust).
    ///
    /// Returns `false` when the daily budget is spent OR Live Activities are off.
    /// Shares the UserDefaults ring with #223/#224 so all passive proactive
    /// kinds compete for the same daily quota.
    @discardableResult
    public func startSoloAgentHint(
        hint: String,
        anchorName: String = "",
        maxPerDay: Int = 3
    ) -> Bool {
        guard consumeDailyBudget(for: .soloAgentHint, max: maxPerDay) else {
            os_log("LiveActivity start(soloAgentHint) skipped — daily budget spent",
                   log: Self.log, type: .info)
            return false
        }
        let state = SoloCompassActivityState(
            hintText: hint,
            hintAnchorName: anchorName
        )
        return start(kind: .soloAgentHint, state: state)
    }

    // MARK: - Time Capsule — 时空胶囊 (Phase 2 P2.2 #223)

    /// Begin a "you have a buried capsule nearby" activity. Wired from
    /// `VisitTrackingService` on geofence enter matching a capsule anchor.
    ///
    /// Not rate-limited by day: capsule discovery is a hard-earned moment.
    /// Still competes for the "one activity at a time" slot via `start(...)`.
    @discardableResult
    public func startTimeCapsule(
        capsuleId: UUID,
        preview: String,
        anchorName: String = ""
    ) -> Bool {
        let state = SoloCompassActivityState(
            capsulePreview: preview,
            capsuleAnchorName: anchorName
        )
        os_log("LiveActivity start(timeCapsule) id=%{public}@",
               log: Self.log, type: .info, capsuleId.uuidString)
        return start(kind: .timeCapsule, state: state)
    }

    // MARK: - Daily Omen — 每日城市签 (Phase 2 P2.2 #224)

    /// Begin the daily city-omen activity. Scheduled at 7am local by
    /// `NotificationService`; this method presents the Live Activity when the
    /// notification tap (or app foregrounding) triggers it. Rate-limited to
    /// once per day (`maxPerDay: 1`) — the omen is the day's fixed ritual.
    @discardableResult
    public func startDailyOmen(
        line: String,
        microTask: String = "",
        maxPerDay: Int = 1
    ) -> Bool {
        guard consumeDailyBudget(for: .dailyOmen, max: maxPerDay) else {
            os_log("LiveActivity start(dailyOmen) skipped — already delivered today",
                   log: Self.log, type: .info)
            return false
        }
        let state = SoloCompassActivityState(
            omenLine: line,
            omenMicroTask: microTask
        )
        return start(kind: .dailyOmen, state: state)
    }

    // MARK: - Daily budget (UserDefaults ring)

    /// UserDefaults key layout: `"solo.liveactivity.count.<kind>.<yyyy-MM-dd>"`.
    /// Old-day keys are left to expire cheaply (they self-scrub via date match
    /// on the next same-kind read).
    private static let budgetKeyPrefix = "solo.liveactivity.count"

    /// Consume one unit of today's budget for `kind`. Returns true if the
    /// activity may fire; false when the day's `max` is already spent.
    /// Internal (not fileprivate) so `@testable` unit tests can drive the
    /// counter without going through Activity.request.
    func consumeDailyBudget(
        for kind: SoloCompassActivityAttributes.Kind,
        max: Int,
        now: Date = Date()
    ) -> Bool {
        let key = Self.budgetKey(for: kind, on: now)
        let current = UserDefaults.standard.integer(forKey: key)
        guard current < max else { return false }
        UserDefaults.standard.set(current + 1, forKey: key)
        return true
    }

    private static func budgetKey(
        for kind: SoloCompassActivityAttributes.Kind,
        on date: Date
    ) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return "\(budgetKeyPrefix).\(kind.rawValue).\(fmt.string(from: date))"
    }

    #if DEBUG
    /// Test-only escape hatch to reset today's counters for a kind. Not exposed
    /// in production paths; scoped to DEBUG so the release binary is unchanged.
    func _resetDailyBudget(for kind: SoloCompassActivityAttributes.Kind, on date: Date = Date()) {
        UserDefaults.standard.removeObject(forKey: Self.budgetKey(for: kind, on: date))
    }
    #endif

    // MARK: - End

    /// Recover the system activity after process death; never replace another task's activity.
    func synchronizeCompanionRoute(_ value: CompanionRouteProgress) async -> Bool {
        guard !Task.isCancelled else { return false }
        if let current, current.activityState != .active && current.activityState != .stale {
            self.current = nil
            currentKind = nil
        }
        if current == nil {
            current = Activity<SoloCompassActivityAttributes>.activities.first {
                $0.content.state.contextID == value.contextID && ($0.activityState == .active || $0.activityState == .stale)
            }
            currentKind = current?.attributes.kind
        }
        guard current == nil || current?.content.state.contextID == value.contextID else { return false }
        // A missing previously requested activity may have been dismissed by the
        // user. Keep the in-app route instead of recreating it on every foreground.
        if current == nil, UserDefaults.standard.string(forKey: "companion.route.lastActivityContext") == value.contextID {
            return false
        }
        var state = SoloCompassActivityState(
            routeTitle: value.title, nextStopName: value.placeName,
            nextStopMeta: NSLocalizedString("companion.route.markOnMap", value: "到达后可在地图上确认", comment: "Route progress"),
            etaText: value.etaText, currentStopIndex: value.stopIndex + 1, totalStops: value.totalStops)
        state.contextID = value.contextID
        state.routeWalkingStarted = true
        var firstPose = state
        firstPose.routeWalkingStarted = false
        if let current {
            let recovered = companionMonitoredID != current.id
            observeCompanionRoute(current)
            if current.content.state == firstPose {
                if recovered { completeFirstStride(of: current, from: firstPose, to: state) }
            } else if current.content.state != state {
                await update(state)
            }
            return current.activityState == .active || current.activityState == .stale
        }
        let started = start(kind: .route, state: firstPose)
        if started {
            UserDefaults.standard.set(value.contextID, forKey: "companion.route.lastActivityContext")
            if let current {
                observeCompanionRoute(current)
                completeFirstStride(of: current, from: firstPose, to: state)
            }
        }
        return started
    }

    private func completeFirstStride(of activity: Activity<SoloCompassActivityAttributes>,
                                     from firstPose: SoloCompassActivityState, to state: SoloCompassActivityState) {
        // Refreshing the same stop must leave the first pose visible until this update.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self, self.current?.id == activity.id,
                  activity.activityState == .active, activity.content.state == firstPose else { return }
            await self.update(state)
        }
    }

    private func observeCompanionRoute(_ activity: Activity<SoloCompassActivityAttributes>) {
        guard companionMonitoredID != activity.id else { return }
        companionActivityMonitor?.cancel()
        companionMonitoredID = activity.id
        companionActivityMonitor = Task { [weak self] in
            for await value in activity.activityStateUpdates {
                guard !Task.isCancelled, let self, self.current?.id == activity.id else { return }
                if value == .dismissed || value == .ended {
                    self.current = nil
                    self.currentKind = nil
                    return
                }
            }
        }
    }

    func endCompanionRoute(contextID: String) async {
        if UserDefaults.standard.string(forKey: "companion.route.lastActivityContext") == contextID {
            UserDefaults.standard.removeObject(forKey: "companion.route.lastActivityContext")
        }
        for activity in Activity<SoloCompassActivityAttributes>.activities
        where activity.content.state.contextID == contextID {
            if current?.id == activity.id { current = nil; currentKind = nil }
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    func removeOrphanedCompanionRoutes(keeping contextID: String?) async {
        if UserDefaults.standard.string(forKey: "companion.route.lastActivityContext") != contextID {
            UserDefaults.standard.removeObject(forKey: "companion.route.lastActivityContext")
        }
        for activity in Activity<SoloCompassActivityAttributes>.activities {
            guard let id = activity.content.state.contextID, id.hasPrefix("companion-route:"), id != contextID else { continue }
            await endCompanionRoute(contextID: id)
        }
    }

    /// End the running activity immediately and drop the handle.
    public func end() async {
        guard let activity = current else { return }
        current = nil
        currentKind = nil
        let unregister = activity.content.state.checkDate != nil ? onCheckActivityEnded : nil
        if activity.id == checkTokenActivityID { cancelCheckTokenMonitor() }
        await activity.end(nil, dismissalPolicy: .immediate)
        await unregister?(activity.id)
    }

    // MARK: - Core start / update

    /// Request a new activity, ending any prior one first (one-at-a-time). Returns
    /// false when Live Activities are disabled or the request throws.
    @discardableResult
    private func start(
        kind: SoloCompassActivityAttributes.Kind,
        state: SoloCompassActivityState
    ) -> Bool {
        guard isEnabled else {
            os_log("LiveActivity start(%{public}@) skipped — activities disabled by user/system",
                   log: Self.log, type: .info, kind.rawValue)
            return false
        }

        // Tear down any prior activity so we never stack two — fire-and-forget
        // the async end, then request the new one.
        if let prior = current {
            current = nil
            currentKind = nil
            let unregister = prior.content.state.checkDate != nil ? onCheckActivityEnded : nil
            if prior.id == checkTokenActivityID { cancelCheckTokenMonitor() }
            Task {
                await prior.end(nil, dismissalPolicy: .immediate)
                await unregister?(prior.id)
            }
        }

        do {
            let activity = try Activity.request(
                attributes: SoloCompassActivityAttributes(kind: kind),
                content: .init(state: state, staleDate: nil),
                pushType: nil   // local-only; no APNs
            )
            current = activity
            currentKind = kind
            os_log("LiveActivity start(%{public}@) ok — id=%{public}@",
                   log: Self.log, type: .info, kind.rawValue, activity.id)
            return true
        } catch {
            // Non-critical — the in-app UI is the primary surface; the island is
            // an enhancement. Log the reason instead of swallowing silently, so a
            // failed request (entitlement, budget, throttle) is diagnosable.
            os_log("LiveActivity start(%{public}@) failed: %{public}@",
                   log: Self.log, type: .error, kind.rawValue, String(describing: error))
            current = nil
            currentKind = nil
            return false
        }
    }

    private func update(_ state: SoloCompassActivityState) async {
        guard let activity = current else { return }
        await activity.update(.init(state: state, staleDate: nil))
    }
}
#else
/// Mac Catalyst keeps the route and recording UI without system Live Activities.
@MainActor
@Observable
public final class LiveActivityService {
    public static let shared = LiveActivityService()
    var currentActivityID: String? { nil }

    private init() {}

    /// Reports that a route Live Activity cannot start on Mac Catalyst.
    @discardableResult
    public func startRoute(routeTitle: String, nextStopName: String, nextStopMeta: String,
                           etaText: String, currentStopIndex: Int, totalStops: Int) -> Bool { false }

    /// Accepts route progress updates from the shared UI on Mac Catalyst.
    public func updateRoute(nextStopName: String, nextStopMeta: String, etaText: String,
                            currentStopIndex: Int, totalStops: Int) async {}

    /// Reports that a departure countdown cannot start as a Live Activity on Mac Catalyst.
    @discardableResult
    public func startCountdown(groupTitle: String, meetPointName: String, departureDate: Date,
                               memberInitials: [String], memberSummary: String) -> Bool { false }

    /// Accepts recording start notifications without sampling for a Live Activity.
    public func beginRecordingSession(locality: String, amplitudeProvider: @escaping @MainActor () -> Double) {}

    /// Accepts recording end notifications from the shared UI on Mac Catalyst.
    public func endRecordingSession() async {}

    /// Reports that synthesis progress cannot start as a Live Activity on Mac Catalyst.
    @discardableResult
    public func startCompile(title: String, subtitle: String, progress: Double = -1) -> Bool { false }

    /// Reports that the daily prompt cannot start as a Live Activity on Mac Catalyst.
    @discardableResult
    public func startDailyOmen(line: String, microTask: String = "", maxPerDay: Int = 1) -> Bool { false }

    /// Reports that a walk cannot start as a Live Activity on Mac Catalyst.
    @discardableResult
    public func startFootprintWalk(id: UUID, startedAt: Date, stage: FootprintWalkActivityStage = .walking,
                                   distanceMeters: Double? = nil, neighborhoodName: String? = nil) -> Bool { false }
    /// Accepts walk progress updates when Mac Catalyst has no Live Activity.
    public func updateFootprintWalk(id: UUID, stage: FootprintWalkActivityStage, distanceMeters: Double? = nil,
                                    stageStartedAt: Date? = nil, observedAt: Date = .now,
                                    stop: FootprintWalkStopPresentation? = nil) async {}
    /// Accepts walk end requests when Mac Catalyst has no Live Activity.
    public func endFootprintWalk(id: UUID) async {}
    func removeOrphanedFootprintWalks(keeping id: UUID?) async {}
    func hasFootprintWalk(id: UUID) -> Bool { false }

    func synchronizeCompanionRoute(_ value: CompanionRouteProgress) async -> Bool { false }
    func endCompanionRoute(contextID: String) async {}
    func removeOrphanedCompanionRoutes(keeping contextID: String?) async {}

    /// Accepts cleanup requests when Mac Catalyst has no active Live Activity.
    public func end() async {}
}
#endif

extension LiveActivityService {
    static var footprintWalkURLScheme: String {
        let registrations = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let registration = registrations?.first { $0["CFBundleURLName"] as? String == "com.daypage.solocompass" }
        return (registration?["CFBundleURLSchemes"] as? [String])?.first ?? "solocompass"
    }
}
