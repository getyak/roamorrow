import Foundation
import UserNotifications

/// Manages local push notifications for geofence-triggered check-in prompts.
/// No APNs server required — all notifications are local.
@MainActor
@Observable
public final class NotificationService {
    public static let shared = NotificationService()

    public private(set) var isAuthorized: Bool = false

    /// Navigation intent from a notification or the app URL handler.
    public enum DeepLink: Equatable {
        /// Open the friend-request inbox (a `friend_request` push arrived).
        /// `requestId` identifies the specific pending request, when known.
        case friendRequestInbox(requestId: String?)
        /// US-024: open the matching ChatView for `conversationId` (a `message`
        /// push arrived). The conversation lives inside the personal hub's
        /// Messages list, which auto-opens the thread once surfaced.
        case chatConversation(conversationId: String)
        /// Open the experience detail sheet for `experienceId`. Routed from
        /// `solocompass://experience/<id>` shared via the iOS share sheet or
        /// pasted into Safari/Messages.
        case experienceDetail(experienceId: String)
        /// Open the route detail / preview for `routeId`. Routed from
        /// `solocompass://route/<id>`.
        case routePreview(routeId: String)
        case companionChecks
        /// Open the exact task that produced an alert, so the traveler can
        /// change its time or drop it. `messageId` identifies the alert.
        case companionCheck(checkId: String, messageId: String?)
        case activeCompanionRoute
        case street(URL)
        case activeFootprintJourney(sessionID: UUID)
        case dailyBrief(reportID: UUID)
    }

    /// The latest deep link awaiting presentation. The UI sets it back to `nil`
    /// after routing, so a re-observation does not re-navigate.
    public private(set) var pendingDeepLink: DeepLink?

    var pendingCalendarCoordinationID: String?
    private(set) var pendingCompanionReminder: CompanionReminderTap?

    struct CompanionReminderTap: Equatable {
        let id: UUID
        let identityGeneration: UInt64
    }

    func takeDeepLink(whenReady ready: Bool) -> DeepLink? {
        guard ready, let link = pendingDeepLink else { return nil }
        pendingDeepLink = nil
        return link
    }

    private let center = UNUserNotificationCenter.current()
    @ObservationIgnored private let companionReminders = CompanionReminderQueue()

    private init() {
        // The companion-event feed is polled by a foreground-safe coordinator.
        // Starting it here keeps the app entry untouched: `NotificationService.shared`
        // is created while the app is being set up, so the first pull happens at
        // launch and the loop resumes whenever the app returns to the front.
        CompanionEventCoordinator.shared.start()
    }

    // MARK: - US-023: Remote (APNs) payload routing

    /// Route an incoming APNs payload to a `pendingDeepLink`.
    ///
    /// Recognizes the `friend-request-notify` payload
    /// (`{ type: "friend_request", requestId, ... }`) → `.friendRequestInbox`,
    /// and the `message-notify` payload
    /// (`{ type: "message", conversationId, senderHandle, preview }`) →
    /// `.chatConversation`. Unknown payloads are ignored.
    /// Route a `solocompass://` URL (custom scheme registered in Info.plist
    /// CFBundleURLTypes) into the same `pendingDeepLink` mechanism that APNs
    /// payloads use. Recognized paths:
    ///   - `experience/<id>` → `.experienceDetail`
    ///   - `route/<id>`      → `.routePreview`
    ///   - `chat/<id>`       → `.chatConversation`
    ///   - `friends`         → `.friendRequestInbox(nil)`
    ///   - companion/walk?session=<id> → active footprint journey
    /// Unknown paths are ignored. Returns true when a link was routed,
    /// false otherwise — handy for tests / telemetry.
    @discardableResult
    public func handleURL(_ url: URL) -> Bool {
        if let id = CalendarCoordinationLink.requestID(url) {
            pendingCalendarCoordinationID = id
            return true
        }
        if url.host?.lowercased() == "companion", url.path == "/walk" {
            guard url.scheme?.lowercased() == LiveActivityService.footprintWalkURLScheme.lowercased(),
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.count == 1, let session = items.first, session.name == "session",
                  let value = session.value, let id = UUID(uuidString: value) else { return false }
            pendingDeepLink = .activeFootprintJourney(sessionID: id)
            return true
        }
        guard url.scheme?.lowercased() == "solocompass" else { return false }
        // URL.host carries the first path segment for opaque-style URLs
        // (solocompass://experience/abc → host="experience", path="/abc").
        let segments = (url.host.map { [$0] } ?? []) + url.pathComponents.filter { $0 != "/" }
        guard let kind = segments.first?.lowercased() else { return false }
        let id = segments.dropFirst().joined(separator: "/")
        switch kind {
        case "street" where FriendStreet.Card.parse(url) != nil:
            pendingDeepLink = .street(url)
            return true
        case "experience" where !id.isEmpty:
            pendingDeepLink = .experienceDetail(experienceId: id)
            return true
        case "route" where !id.isEmpty:
            pendingDeepLink = .routePreview(routeId: id)
            return true
        case "chat" where !id.isEmpty:
            pendingDeepLink = .chatConversation(conversationId: id)
            return true
        case "friends":
            pendingDeepLink = .friendRequestInbox(requestId: nil)
            return true
        case "companion" where id == "checks":
            pendingDeepLink = .companionChecks
            return true
        case "companion" where id == "route":
            pendingDeepLink = .activeCompanionRoute
            return true
        default:
            return false
        }
    }

    /// Routes a remote-notification payload to the matching deep link.
    public func handleRemotePayload(_ userInfo: [AnyHashable: Any]) {
        switch userInfo["type"] as? String {
        case "companion_check":
            // A payload that names the task opens that task. An older payload
            // without it still opens the list.
            if let checkId = userInfo["checkId"] as? String, !checkId.isEmpty {
                pendingDeepLink = .companionCheck(checkId: checkId, messageId: userInfo["messageId"] as? String)
            } else {
                pendingDeepLink = .companionChecks
            }
        case "friend_request":
            let requestId = userInfo["requestId"] as? String
            pendingDeepLink = .friendRequestInbox(requestId: requestId)
        case "message":
            // US-024: tapping a message push opens the matching ChatView. A
            // missing conversationId can't be routed, so it's ignored.
            guard let conversationId = userInfo["conversationId"] as? String,
                  !conversationId.isEmpty else { return }
            pendingDeepLink = .chatConversation(conversationId: conversationId)
        case "daily_travel_brief":
            guard let value = userInfo["reportId"] as? String, let id = UUID(uuidString: value) else { return }
            pendingDeepLink = .dailyBrief(reportID: id)
        default:
            if let kind = userInfo["kind"] as? String,
               ["departure", "joinRequest", "groupFormed"].contains(kind),
               let routeId = userInfo["routeId"] as? String, !routeId.isEmpty {
                pendingDeepLink = .routePreview(routeId: routeId)
            }
        }
    }

    // MARK: - Authorization

    /// Asks the traveler for permission to send check-in and safety notifications.
    public func requestAuthorization() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            isAuthorized = granted
        } catch {
            isAuthorized = false
        }
    }

    /// Refreshes whether notifications are currently allowed for the app.
    public func checkAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        let authorized = settings.authorizationStatus == .authorized
        if isAuthorized != authorized { isAuthorized = authorized }
    }

    // MARK: - Scheduling

    /// Schedule a local notification prompting a check-in.
    /// Respects `preferences.isQuietHours` — delays to morning if quiet hours are active.
    public func scheduleCheckInPrompt(
        experienceId: String,
        experienceTitle: String,
        preferences: UserPreferences
    ) async {
        guard isAuthorized, preferences.notificationsEnabled else { return }

        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("notification.checkin.title", comment: "Check-in notification title")
        content.body = String(
            format: NSLocalizedString("notification.checkin.body", comment: "Check-in notification body"),
            experienceTitle
        )
        content.sound = .default
        content.userInfo = ["experienceId": experienceId]

        let identifier = "checkin-\(experienceId)"
        await center.removePendingNotificationRequests(withIdentifiers: [identifier])

        let delay: TimeInterval = preferences.isQuietHours
            ? secondsUntilMorning(quietHoursEnd: preferences.quietHoursEnd)
            : 3

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

        do {
            try await center.add(request)
        } catch {
            // Non-critical — the in-app banner is the primary check-in UI.
        }
    }

    /// US-020: notify a friend that the host pulled them straight into a
    /// recruiting route (no approval step). Local notification only — no APNs
    /// server. Fires shortly after the host taps Invite; the invited friend's
    /// device surfaces a "you're in" banner deep-linking the route.
    public func scheduleRouteJoinNotification(
        routeId: String,
        routeTitle: String,
        hostId: String
    ) async {
        guard isAuthorized else { return }

        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString(
            "notification.route.join.title",
            comment: "Route join notification title"
        )
        content.body = String(
            format: NSLocalizedString(
                "notification.route.join.body",
                comment: "Route join notification body — host invited you into a route"
            ),
            hostId,
            routeTitle
        )
        content.sound = .default
        content.userInfo = ["routeId": routeId]

        let identifier = "route-join-\(routeId)"
        await center.removePendingNotificationRequests(withIdentifiers: [identifier])

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

        do {
            try await center.add(request)
        } catch {
            // Non-critical — membership is already persisted; the banner is a nicety.
        }
    }

    /// Remove a pending notification once the user has already acted via the in-app banner.
    public func cancelCheckInNotification(for experienceId: String) async {
        let identifier = "checkin-\(experienceId)"
        await center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    // MARK: - US-026: companion / route lock-screen notifications
    //
    // The five scenarios from the design's lock-screen stack (island_notif.jsx).
    // All local — no APNs. DayPage voice: structured, sentence-case, no emoji,
    // the result stated in one line.

    /// ① AI「此刻」提示 — e.g. "日落将至 · 步行 7 分钟可达 湄公河观景点". Default
    /// interruption level; this is a gentle nudge, not urgent.
    public func scheduleAINowHint(title: String, body: String, deepLinkExperienceId: String? = nil) async {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let id = deepLinkExperienceId { content.userInfo = ["experienceId": id] }
        await deliver(content, id: "ai-now-\(deepLinkExperienceId ?? UUID().uuidString)", after: 2)
    }

    // MARK: - City OS v2: visa-expiry reminder (PRD §5.2)

    /// Schedules the local visa-expiry reminder. Fires when the stay enters
    /// its last 7 days (or within seconds if it already has). Fixed identifier
    /// so re-scheduling replaces the pending request instead of stacking —
    /// call `cancelVisaExpiryReminder()` when the user turns the toggle off.
    public func scheduleVisaExpiryReminder(daysRemaining: Int) async {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("cityos.visa.reminder.title", comment: "Visa expiry reminder title")
        let daysAtFire = min(daysRemaining, 7)
        content.body = String(
            format: NSLocalizedString("cityos.visa.reminder.body", comment: "Visa expiry reminder body with day count"),
            daysAtFire
        )
        content.sound = .default
        content.userInfo = ["kind": "visa-expiry"]
        // Fire at the 7-days-left mark; already inside the window → fire shortly.
        let seconds = daysRemaining > 7 ? TimeInterval(daysRemaining - 7) * 86_400 : 5
        await deliver(content, id: "visa-expiry", after: seconds)
    }

    /// Removes any pending visa-expiry reminder (user disabled the toggle or
    /// cleared their entry date).
    public func cancelVisaExpiryReminder() async {
        await center.removePendingNotificationRequests(withIdentifiers: ["visa-expiry"])
    }

    /// A departure reminder fires at `fireDate` and groups by route.
    /// If the reminder time has already passed, it fires as soon as possible.
    public func scheduleDepartureReminder(
        routeId: String,
        title: String,
        body: String,
        fireDate: Date
    ) async {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = "departure-\(routeId)"
        content.categoryIdentifier = SCNotificationCategory.departure
        content.userInfo = ["routeId": routeId, "kind": "departure"]
        let seconds = max(1, fireDate.timeIntervalSinceNow)
        await deliver(content, id: "departure-\(routeId)", after: seconds)
    }

    /// ③ 加入申请 (host view) — "Yuna 想加入你的路线" with "接受 / 查看申请".
    public func scheduleJoinRequestNotification(
        routeId: String,
        requestId: String,
        title: String,
        body: String
    ) async {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = SCNotificationCategory.joinRequest
        content.userInfo = ["routeId": routeId, "requestId": requestId, "kind": "joinRequest"]
        await deliver(content, id: "join-\(requestId)", after: 2)
    }

    /// ④ 群聊新消息 — "Lin: 中午 11:30 我们转场 Sapa…". Routes to the chat thread.
    public func scheduleGroupMessage(
        conversationId: String,
        senderName: String,
        preview: String
    ) async {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = senderName
        content.body = preview
        content.sound = .default
        // Group by conversation so threads stack on the lock screen (the design's
        // "+2 条" stacked notification).
        content.threadIdentifier = "conv-\(conversationId)"
        content.userInfo = ["type": "message", "conversationId": conversationId]
        await deliver(content, id: "msg-\(conversationId)-\(UUID().uuidString)", after: 1)
    }

    /// ⑤ 已成团 — low-priority result confirmation, one line.
    public func scheduleGroupFormed(routeId: String, title: String, body: String) async {
        guard isAuthorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .passive
        content.userInfo = ["routeId": routeId, "kind": "groupFormed"]
        await deliver(content, id: "formed-\(routeId)", after: 2)
    }

    // MARK: - Companion events

    /// Journey hints live on the active map. Explicit reminders use their own queue.
    private(set) var walkingHint: CompanionFeedEvent?
    private var hintGeneration: UInt64?

    @discardableResult
    func deliverCompanionEvent(_ event: CompanionFeedEvent) async -> Bool {
        guard isAuthorized else { return false }
        let recorder = FootprintRecorder.shared
        guard event.canSuggestRest(during: recorder.walkSession, at: .now, calendar: .current),
              recorder.isAccountReady, recorder.accountID == EmailAccountService.shared.identity?.userID,
              recorder.cloudEnabled, ProactiveNudgeScheduler.shared.companionEventsEnabled else { return true }
        hintGeneration = EmailAccountService.shared.identityGeneration
        walkingHint = event
        return true
    }

    func showsWalkingHint(at now: Date) -> Bool {
        guard isAuthorized, let walkingHint, hintGeneration == EmailAccountService.shared.identityGeneration,
              ProactiveNudgeScheduler.shared.companionEventsEnabled else { return false }
        let recorder = FootprintRecorder.shared
        return recorder.isAccountReady && recorder.cloudEnabled &&
            recorder.accountID == EmailAccountService.shared.identity?.userID &&
            (recorder.authorization == .authorizedAlways || recorder.authorization == .authorizedWhenInUse) &&
            walkingHint.canSuggestRest(during: recorder.walkSession, at: now, calendar: .current)
    }

    func dismissWalkingHint() { walkingHint = nil }

    /// One stable OS request per event, so a re-delivered event replaces its
    /// own banner instead of stacking a second one.
    static func companionEventIdentifier(_ key: String) -> String {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" }
        return "companion-event-" + String(safe.prefix(80))
    }

    /// US-026: route a quick-action tap. "我已出发" is fire-and-forget (no nav);
    /// "查看路线" / "接受" / "查看申请" deep-link into the matching surface via the
    /// existing pendingDeepLink mechanism.
    public func handleActionResponse(actionIdentifier: String, userInfo: [AnyHashable: Any]) {
        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier:
            handleRemotePayload(userInfo)
        case SCNotificationCategory.actionAccept, SCNotificationCategory.actionViewRequest:
            if let routeId = userInfo["routeId"] as? String, !routeId.isEmpty {
                pendingDeepLink = .routePreview(routeId: routeId)
            } else {
                pendingDeepLink = .friendRequestInbox(requestId: userInfo["requestId"] as? String)
            }
        case SCNotificationCategory.actionViewRoute:
            if let routeId = userInfo["routeId"] as? String, !routeId.isEmpty {
                pendingDeepLink = .routePreview(routeId: routeId)
            }
        default:
            break
        }
    }

    /// A fixed reminder the traveler set: one OS request per rule, kept under
    /// its own prefix so reconciling the reminder list can never touch the
    /// banner of a check message.
    nonisolated static let checkReminderPrefix = "companion-check-"
    /// The banner for a message a check just wrote. It lives for a second, so
    /// it must never be mistaken for a reminder that is waiting for its time.
    nonisolated static let checkMessagePrefix = "companion-message-"

    /// Shared scheduling tail — removes any prior request with the same id, then
    /// adds a short-delay one-shot trigger. Errors are non-critical (the in-app
    /// surface is primary).
    func showCheck(id: String, due: Date?, checkId: String? = nil, conversation: String? = nil) async -> Bool {
        await checkAuthorizationStatus()
        guard isAuthorized else { return false }
        let content = UNMutableNotificationContent()
        content.title = "Roamorrow"
        content.body = checkText(due == nil ? "message" : "due")
        content.sound = .default
        content.userInfo = ["type": "companion_check"]
        if let due {
            content.userInfo["checkId"] = id
            content.userInfo["due"] = due.timeIntervalSince1970
            if let conversation { content.userInfo["conversationId"] = conversation }
        } else {
            content.categoryIdentifier = SCNotificationCategory.companionCheck
            content.userInfo["messageId"] = id
            if let checkId, !checkId.isEmpty { content.userInfo["checkId"] = checkId }
        }
        let identifier = (due == nil ? Self.checkMessagePrefix : Self.checkReminderPrefix) + id
        return await deliver(content, id: identifier, after: due?.timeIntervalSinceNow ?? 1)
    }

    @discardableResult
    private func deliver(_ content: UNMutableNotificationContent, id: String, after seconds: TimeInterval) async -> Bool {
        await center.removePendingNotificationRequests(withIdentifiers: [id])
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        do { try await center.add(request); return true } catch { return false }
    }

    // MARK: - Helpers

    private func secondsUntilMorning(quietHoursEnd: Int) -> TimeInterval {
        let cal = Calendar.current
        let now = Date()
        var components = cal.dateComponents([.year, .month, .day], from: now)
        components.hour = quietHoursEnd
        components.minute = 0
        components.second = 0
        if let morning = cal.date(from: components) {
            let diff = morning.timeIntervalSince(now)
            return diff > 0 ? diff : diff + 86_400
        }
        return Double(quietHoursEnd) * 3600
    }
}


extension NotificationService {
    private static let companionReminderPrefix = "companion-reminder-"

    static func companionReminderIdentifier(_ id: UUID) -> String {
        companionReminderPrefix + id.uuidString.lowercased()
    }

    private static func companionReminderID(from identifier: String) -> UUID? {
        guard identifier.hasPrefix(companionReminderPrefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(companionReminderPrefix.count)))
    }

    @discardableResult
    func routeCompanionReminderTap(action: String, identifier: String, isCalendarTrigger: Bool,
                                   identityGeneration: UInt64) -> Bool {
        guard action == UNNotificationDefaultActionIdentifier, isCalendarTrigger,
              let id = Self.companionReminderID(from: identifier) else { return false }
        pendingCompanionReminder = .init(id: id, identityGeneration: identityGeneration)
        return true
    }

    func takeCompanionReminderID(for store: CompanionHomeStore, identityGeneration: UInt64) -> UUID? {
        guard pendingDeepLink == nil, store.canResolveCompanionReminder,
              let tap = pendingCompanionReminder else { return nil }
        pendingCompanionReminder = nil
        guard tap.identityGeneration == identityGeneration,
              store.activeCommitments.contains(where: {
                  $0.id == tap.id && $0.reminderEnabled == true && $0.dueAt != nil
              }) else { return nil }
        return tap.id
    }

    /// A single stable OS request replaces the previous time when the user edits it.
    /// UTC components preserve the instant even when the traveler changes time zones.
    static func companionReminderTrigger(at due: Date) -> UNCalendarNotificationTrigger {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: due)
        components.timeZone = calendar.timeZone
        return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    }

    @discardableResult
    func removeCompanionReminder(_ id: UUID,
                                 isCurrent: @escaping @MainActor () -> Bool = { true }) -> Task<CompanionReminderStatus, Never> {
        companionReminders.enqueue(id) {
            guard isCurrent() else { return .superseded }
            let identifiers = [Self.companionReminderIdentifier(id)]
            self.center.removePendingNotificationRequests(withIdentifiers: identifiers)
            self.center.removeDeliveredNotifications(withIdentifiers: identifiers)
            return .removed
        }
    }

    /// Reconcile OS state after a cold launch that interrupted account retirement.
    func removeCompanionRemindersOutsideScope(contains: @escaping @MainActor (UUID) -> Bool,
                                               isCurrent: @escaping @MainActor () -> Bool) async {
        let pending = await center.pendingNotificationRequests()
        guard isCurrent() else { return }
        let delivered = await center.deliveredNotifications()
        guard isCurrent() else { return }
        let identifiers = pending.map(\.identifier) + delivered.map(\.request.identifier)
        let ids = Set(identifiers.compactMap(Self.companionReminderID(from:)))
        let removals = ids.filter { !contains($0) }.map { id in
            removeCompanionReminder(id) { isCurrent() && !contains(id) }
        }
        for removal in removals { _ = await removal.value }
    }

    @discardableResult
    func syncCompanionReminder(_ item: CompanionHomeCommitment, askPermission: Bool,
                               isCurrent: @escaping @MainActor () -> Bool) -> Task<CompanionReminderStatus, Never> {
        companionReminders.enqueue(item.id) {
            await self.applyCompanionReminder(item, askPermission: askPermission, isCurrent: isCurrent)
        }
    }

    private func removePendingCompanionReminder(_ id: UUID) {
        center.removePendingNotificationRequests(withIdentifiers: [Self.companionReminderIdentifier(id)])
    }

    private func applyCompanionReminder(_ item: CompanionHomeCommitment, askPermission: Bool,
                                        isCurrent: @MainActor () -> Bool) async -> CompanionReminderStatus {
        guard isCurrent() else { return .superseded }
        guard item.status == .active, let due = item.dueAt, due > Date() else {
            removePendingCompanionReminder(item.id)
            return .removed
        }

        var settings = await center.notificationSettings()
        guard isCurrent() else { return .superseded }
        if settings.authorizationStatus == .notDetermined, askPermission {
            do { _ = try await center.requestAuthorization(options: [.alert, .sound]) }
            catch {
                guard isCurrent() else { return .superseded }
                removePendingCompanionReminder(item.id)
                return .unavailable
            }
            settings = await center.notificationSettings()
        }
        guard isCurrent() else { return .superseded }
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            removePendingCompanionReminder(item.id)
            return .permissionRequired
        }
        let trigger = Self.companionReminderTrigger(at: due)
        guard due > Date(), trigger.nextTriggerDate() != nil else {
            removePendingCompanionReminder(item.id)
            return .unavailable
        }
        let id = Self.companionReminderIdentifier(item.id)
        let content = UNMutableNotificationContent()
        content.title = item.title
        content.sound = .default
        content.threadIdentifier = "companion-reminders"
        // This request may be superseded while the OS is handling add. Remove
        // that stale request before the next update for this ID starts.
        defer {
            if !isCurrent() {
                removePendingCompanionReminder(item.id)
                center.removeDeliveredNotifications(withIdentifiers: [id])
            }
        }
        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
            let requested = await center.pendingNotificationRequests().first { $0.identifier == id }
            guard isCurrent() else { return .superseded }
            guard let next = (requested?.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate(),
                  abs(next.timeIntervalSince(due)) < 1 else {
                removePendingCompanionReminder(item.id)
                return .unavailable
            }
            return .scheduled
        } catch {
            if isCurrent() { removePendingCompanionReminder(item.id) }
            return .unavailable
        }
    }
}

/// Main-actor methods can interleave at an await. Keep OS mutations for one
/// reminder in order, without making other reminders wait behind it.
@MainActor
final class CompanionReminderQueue {
    private var operations: [UUID: (token: UUID, task: Task<CompanionReminderStatus, Never>)] = [:]

    @discardableResult
    func enqueue(_ id: UUID, _ work: @escaping @MainActor () async -> CompanionReminderStatus) -> Task<CompanionReminderStatus, Never> {
        let previous = operations[id]?.task
        let token = UUID()
        let task = Task { [weak self] in
            _ = await previous?.value
            let status = await work()
            if self?.operations[id]?.token == token { self?.operations[id] = nil }
            return status
        }
        operations[id] = (token, task)
        return task
    }
}

/// The notification service is the production seam of the companion-event
/// feed: it is the only thing that may show an event.
extension NotificationService: CompanionEventNotifying {}
