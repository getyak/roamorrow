import CoreLocation
import Foundation
import UserNotifications

struct CompanionCheckRule: Codable, Identifiable, Equatable {
    var id = UUID().uuidString.lowercased()
    var conversation: String
    var revision: Int64 = 0
    var goal = ""
    var mode = "daily"
    var zone = TimeZone.current.identifier
    var clock = "09:00"
    var minutes = 60
    var at: Date?
    var enabled = true
    var notify = false
    var routes = false
    var nearby = false
    var regions: Bool? = false
    var calendar = false
    // Missing means no grant. Omit unset fields for older strict servers.
    var web: Bool?
    var travelTime: Bool?
    var reminder = false
    var locale = Locale.preferredLanguages.first ?? "en"

    var localZone: TimeZone { TimeZone(identifier: zone) ?? .current }
    var clockDate: Date {
        get {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = localZone
            let parts = clock.split(separator: ":").compactMap { Int($0) }
            guard parts.count == 2 else { return .now }
            return calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: .now) ?? .now
        }
        set {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = localZone
            clock = String(format: "%02d:%02d", calendar.component(.hour, from: newValue), calendar.component(.minute, from: newValue))
        }
    }
}

struct CompanionCheckItem: Decodable, Identifiable {
    let rule: CompanionCheckRule
    let granted: Date?
    let next: Date?
    let last: String?
    /// The traveler's own "not today": while it holds, this task may still
    /// write to the conversation but raises no alert.
    let mutedUntil: Date?
    let observation: Observation?
    var id: String { rule.id }
    struct Observation: Decodable {
        let region: CheckRegion?
        let stage: String
        let start: Date
        let observed: Date
    }
    enum Keys: String, CodingKey { case next, last, observation, granted, mutedUntil }
    init(from decoder: Decoder) throws {
        rule = try CompanionCheckRule(from: decoder)
        let fields = try decoder.container(keyedBy: Keys.self)
        granted = try fields.decodeIfPresent(Date.self, forKey: .granted)
        next = try fields.decodeIfPresent(Date.self, forKey: .next)
        last = try fields.decodeIfPresent(String.self, forKey: .last)
        mutedUntil = try fields.decodeIfPresent(Date.self, forKey: .mutedUntil)
        observation = try fields.decodeIfPresent(Observation.self, forKey: .observation)
    }
}

struct CompanionCheckMessage: Decodable {
    let id: UUID
    let at: Date
    let text: String
    let notify: Bool
    /// The task that produced this message, when the server knows it.
    let checkId: String?
    /// Why an alert did or did not reach a device, when the server recorded it.
    let delivery: String?
}

/// One recorded alert attempt, kept so a missing alert can explain itself.
struct CheckDeliveryAttempt: Decodable {
    let at: Date
    let outcome: String
    let reason: String
    let status: Int?
}

/// The server's own answer to "will an alert reach this account". A local
/// upload that succeeded says nothing about a lease that lapsed two days ago.
struct CheckDeliveryState: Decodable {
    let state: String
    let deviceId: String?
    let environment: String?
    let expiresAt: Date?
    let leaseHours: Int?
    let lastAlert: CheckDeliveryAttempt?
}

/// The traveler-facing sentence for one delivery reason.
func checkDeliveryReasonText(_ reason: String) -> String {
    switch reason {
    case "queued": return checkText("reasonQueued")
    case "accepted": return checkText("reasonAccepted")
    case "no_device": return checkText("reasonNoDevice")
    case "lease_expired": return checkText("reasonLeaseExpired")
    case "revoked": return checkText("reasonRevoked")
    case "already_seen": return checkText("reasonAlreadySeen")
    case "superseded": return checkText("reasonSuperseded")
    case "stale": return checkText("reasonStale")
    case "not_authorized": return checkText("reasonNotAuthorized")
    case "muted_today": return checkText("reasonMutedToday")
    case "sender_unavailable": return checkText("reasonSenderOff")
    case "token_invalid": return checkText("reasonTokenInvalid")
    case "rejected": return checkText("reasonRejected")
    default: return checkText("reasonUnknown")
    }
}

struct CheckRegion: Codable, Equatable {
    let city: String?
    let country: String?
    let zone: String
}

struct CheckFeedback: Codable, Equatable {
    let choice: String
    var note: String?
}

struct CheckHistory: Decodable, Identifiable {
    let id: UUID
    let text: String
    let at: Date
    let feedback: CheckFeedback?
}

struct CompanionCheckFeed: Decodable {
    var history: [CheckHistory]?
    var items: [CompanionCheckItem]
    var messages: [CompanionCheckMessage]

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { source in
            let value = try source.singleValueContainer().decode(String.self)
            let iso = ISO8601DateFormatter()
            if let date = iso.date(from: value) { return date }
            iso.formatOptions.insert(.withFractionalSeconds)
            if let date = iso.date(from: value) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: source.codingPath, debugDescription: "Invalid date"))
        }
        return try decoder.decode(T.self, from: data)
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }
}

/// What one device must change about its pending reminder notifications so
/// they match what the server says the traveler's fixed reminders are.
struct CompanionReminderSync: Equatable {
    struct Pending: Equatable {
        let id: String
        let due: Date
    }
    /// Requests to schedule or replace, in feed order.
    let schedule: [Pending]
    /// Identifiers to drop: reminders this device still carries that the
    /// server no longer has, or no longer wants to ring.
    let cancel: [String]
}

@MainActor @Observable
final class CompanionChecks {
    struct Draft: Encodable { let text: String; let rule: CompanionCheckRule }
    struct Sample: Encodable {
        let revision: Int64
        let stage: String
        let start: Date
        let observed: Date
        let suggestions: [String]
        var region: CheckRegion?
        var source = "activity"
    }
    private(set) var history: [CheckHistory] = []
    private(set) var items: [CompanionCheckItem] = []
    private(set) var failure: String?
    private var revision = UUID()
    private var owner: UInt64?
    private var conversation = ""
    private let client = DailyBriefClient()
    private let account = EmailAccountService.shared
    private let notices = NotificationService.shared
    private static let prefix = NotificationService.checkReminderPrefix
    private static let messagePrefix = NotificationService.checkMessagePrefix
    private static let islandKey = "companion-check-island"
    /// The moment this device asked the system for, per notification
    /// identifier. The system does not say when an interval request will fire,
    /// so this is what makes a drifted request visible.
    private var scheduledDue: [String: Date] = [:]
    var activeIsland: String? { UserDefaults.standard.string(forKey: Self.islandKey) }

    private(set) var restoring = false
    private(set) var restoreFailed = false
    private var syncTicket = UUID()
    private var hasRestored = false

    func pullHistory(_ store: CompanionHomeStore) async {
        guard valid(store), !store.isWorking else { return }
        let ticket = UUID()
        syncTicket = ticket
        restoring = !hasRestored
        defer { if ticket == syncTicket { restoring = false } }
        let remote = CompanionRunClient()
        do {
            while valid(store), !store.isWorking, ticket == syncTicket {
                let cursor = store.accountCursor
                let page = try await remote.accountPage(after: cursor)
                guard valid(store), !store.isWorking, ticket == syncTicket else { return }
                restoreFailed = !store.applyAccountPage(page, after: cursor, expectedConversation: conversation)
                if restoreFailed { return }
                if !page.more {
                    hasRestored = true
                    return
                }
                await Task.yield()
            }
        } catch {
            if valid(store), ticket == syncTicket { restoreFailed = true }
        }
    }

    func monitor(_ store: CompanionHomeStore, active: Bool) async {
        if owner != account.identityGeneration || conversation != store.conversationID {
            revision = UUID()
            syncTicket = UUID()
            hasRestored = false
            restoring = false
            restoreFailed = false
            items = []
            history = []
            failure = nil
            owner = account.identityGeneration
            conversation = store.conversationID
        }
        guard active, account.identity != nil, !Secrets.usesLocalOnlyRuntime else { return }
        // Do not queue first login behind potentially slow scheduling or notification calls.
        if !hasRestored { await pullHistory(store) }
        var nextCheck = Date.distantPast
        while valid(store) {
            if !store.isWorking && Date() >= nextCheck {
                await refresh(store)
                nextCheck = Date().addingTimeInterval(30)
                DeviceAgentMemoryStore.shared.refresh()
            }
            if !store.isWorking { await pullHistory(store) }
            let imminent = items.contains { $0.rule.enabled && ($0.rule.mode == "journey" || ($0.next?.timeIntervalSinceNow ?? .infinity) < 60) }
            if imminent { nextCheck = .distantPast }
            do { try await Task.sleep(for: .seconds(store.remoteActive > 0 ? 3 : 10)) } catch { return }
        }
    }

    private func valid(_ store: CompanionHomeStore) -> Bool {
        owner == account.identityGeneration && account.identity != nil && store.canResolveCompanionReminder &&
            store.conversationID == conversation && !Task.isCancelled
    }

    func refresh(_ store: CompanionHomeStore) async {
        guard valid(store) else { return }
        let version = UUID()
        revision = version
        do {
            let data = try await client.checkRequest([], query: [URLQueryItem(name: "conversation", value: conversation), .init(name: "scope", value: "account")])
            let feed: CompanionCheckFeed = try CompanionCheckFeed.decode(data)
            guard version == revision, valid(store) else { return }
            items = feed.items
            history = feed.history ?? []
            CompanionTravelSignals.shared.configure(items, conversation: conversation)
            failure = nil
            await syncIsland()
            await syncReminders(store, version: version)
            for message in feed.messages {
                guard version == revision, valid(store), !store.isWorking else { return }
                let fresh = !store.entries.contains { $0.id == message.id }
                let origin = items.first { $0.id == message.checkId }.flatMap { UUID(uuidString: $0.rule.conversation) }
                guard store.acceptScheduledMessage(message, origin: origin) else { return }
                if fresh && message.notify { _ = await notices.showCheck(id: message.id.uuidString, due: nil, checkId: message.checkId) }
                guard valid(store) else { return }
                _ = try await client.checkRequest(["seen", message.id.uuidString], method: "POST")
            }
            FootprintRecorder.shared.refreshTravelEvidence()
            let journal = FootprintRecorder.shared
            for item in items where item.rule.enabled && item.rule.mode == "journey" && item.rule.regions != true {
                guard valid(store), version == revision,
                      Self.mayObserveJourney(ready: journal.isAccountReady, enabled: journal.isEnabled,
                                             ownerMatches: journal.accountID == account.identity?.userID,
                                             status: journal.locationAuthorizationNow,
                                             hasWalk: journal.walkSession != nil,
                                             observed: journal.walkSession?.lastObservedAt, now: .now),
                      let walk = journal.walkSession, let observed = walk.lastObservedAt else { return }
                let start = max(walk.stageStartedAt, item.granted ?? walk.stageStartedAt)
                guard observed >= start else { continue }
                if let old = item.observation, old.stage == walk.stage.rawValue,
                   abs(old.start.timeIntervalSince(start)) < 1,
                   item.last != "waiting" || observed <= old.observed { continue }
                let sample = Sample(revision: item.rule.revision, stage: walk.stage.rawValue,
                                    start: start, observed: observed, suggestions: item.rule.nearby ? journal.checkSuggestions() : [])
                _ = try await client.checkRequest(["observe", item.id], method: "POST", body: CompanionCheckFeed.encode(sample))
            }
        } catch DailyBriefClient.Failure.notFound {
            if version == revision && valid(store) { failure = checkText("unavailable") }
        } catch {
            if version == revision && valid(store) { failure = error.localizedDescription }
        }
    }

    /// Takes back the traveler's own "not today" for this conversation. The
    /// server clears the mute and nothing else: a task keeps its schedule, and
    /// an alert the mute already withdrew is not replayed.
    func unmute(_ store: CompanionHomeStore) async throws {
        guard valid(store) else { throw CancellationError() }
        _ = try await client.checkRequest(["unmute"], method: "POST", body: CompanionCheckFeed.encode(["conversation": conversation]))
        await refresh(store)
    }

    func react(_ id: UUID, feedback: CheckFeedback, store: CompanionHomeStore) async throws {
        guard valid(store), history.contains(where: { $0.id == id }) else { throw CancellationError() }
        try await client.reactToCheck(id, feedback: feedback)
        await refresh(store)
    }

    func preview(_ rule: CompanionCheckRule, text: String, store: CompanionHomeStore) async throws -> CompanionCheckRule {
        guard valid(store) else { throw CancellationError() }
        let data = try await client.checkRequest(["preview"], method: "POST", body: CompanionCheckFeed.encode(Draft(text: text, rule: rule)))
        let result: CompanionCheckRule = try CompanionCheckFeed.decode(data)
        guard valid(store), result.id == rule.id, result.revision == rule.revision,
              (result.regions ?? false) == (rule.regions ?? false), result.calendar == rule.calendar, result.notify == rule.notify, result.routes == rule.routes, result.nearby == rule.nearby, (result.web ?? false) == (rule.web ?? false),
              (result.travelTime ?? false) == (rule.travelTime ?? false) else { throw DailyBriefClient.Failure.invalid }
        return result
    }

    func save(_ rule: CompanionCheckRule, island: Bool, store: CompanionHomeStore, deleting: Bool = false) async throws {
        guard valid(store) else { throw CancellationError() }
        // Persist the initial conversation ID before a first-run schedule can outlive onboarding.
        if rule.revision == 0 && !store.savePresentation() { throw DailyBriefClient.Failure.unavailable }
        if !deleting && rule.enabled && rule.notify {
            await notices.requestAuthorization()
            guard valid(store), notices.isAuthorized else { throw CheckError.permission }
        }
        revision = UUID()
        if deleting {
            _ = try await client.checkRequest([rule.id], method: "DELETE", body: CompanionCheckFeed.encode(["revision": rule.revision]))
        } else {
            _ = try await client.checkRequest([], method: "PUT", body: CompanionCheckFeed.encode(rule))
        }
        guard valid(store) else { throw CancellationError() }
        let enabled = !deleting && rule.enabled
        if enabled && rule.mode == "journey" { ProactiveNudgeScheduler.shared.setCompanionEventsEnabled(false) }
        if island && enabled { UserDefaults.standard.set(rule.id, forKey: Self.islandKey) }
        else if activeIsland == rule.id { UserDefaults.standard.removeObject(forKey: Self.islandKey) }
        let center = UNUserNotificationCenter.current()
        let identifier = Self.prefix + rule.id
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        scheduledDue[identifier] = nil
        if enabled && rule.reminder && rule.notify, let at = rule.at {
            if !(await notices.showCheck(id: rule.id, due: at, conversation: conversation)) {
                await refresh(store)
                throw CheckError.local
            }
            scheduledDue[identifier] = at
            guard valid(store) else {
                center.removePendingNotificationRequests(withIdentifiers: [identifier])
                scheduledDue[identifier] = nil
                throw CancellationError()
            }
        }
        await refresh(store)
    }

    /// What this device must change about its pending reminder notifications.
    /// Kept pure so the rules can be checked without a live notification
    /// center: saving a rule schedules its notification once, signing out
    /// clears every pending one, and a reinstall or a second device never had
    /// it — without this, a reminder the traveler set would silently never
    /// ring.
    static func reminderSync(items: [CompanionCheckItem], pending: [String: Date?], now: Date) -> CompanionReminderSync {
        var schedule: [CompanionReminderSync.Pending] = []
        var keep = Set<String>()
        for item in items {
            let rule = item.rule
            let identifier = NotificationService.checkReminderPrefix + rule.id
            guard rule.enabled, rule.reminder, rule.notify, let due = item.next else { continue }
            keep.insert(identifier)
            // The moment has passed: the server owns what happens next, and a
            // request that has not fired yet must still get its chance. Adding
            // one back would ring a second time.
            guard due > now else { continue }
            // A request that already waits for the right moment is left alone.
            if let scheduled = pending[identifier], let fire = scheduled, abs(fire.timeIntervalSince(due)) < 1 { continue }
            schedule.append(.init(id: rule.id, due: due))
        }
        let cancel = pending.keys
            .filter { $0.hasPrefix(NotificationService.checkReminderPrefix) && !keep.contains($0) }
            .sorted()
        return CompanionReminderSync(schedule: schedule, cancel: cancel)
    }

    // A feed only describes one conversation. A legacy request without
    // metadata may be adopted when its rule appears, never deleted on absence.
    static func belongsToFeed(identifier: String, scope: String?, conversation: String, known: Set<String>) -> Bool {
        guard identifier.hasPrefix(prefix) else { return false }
        if let scope { return scope.lowercased() == conversation.lowercased() }
        return known.contains(String(identifier.dropFirst(prefix.count)))
    }

    private func syncReminders(_ store: CompanionHomeStore, version: UUID) async {
        let center = UNUserNotificationCenter.current()
        let requests = await center.pendingNotificationRequests()
        guard valid(store), revision == version else { return }
        let known = Set(items.map(\.id))
        var pending: [String: Date?] = [:]
        for request in requests {
            let info = request.content.userInfo
            guard Self.belongsToFeed(identifier: request.identifier, scope: info["conversationId"] as? String,
                                     conversation: conversation, known: known) else { continue }
            let due = (info["due"] as? Double).map { Date(timeIntervalSince1970: $0) }
            pending[request.identifier] = .some(due ?? scheduledDue[request.identifier])
        }
        let plan = Self.reminderSync(items: items, pending: pending, now: .now)
        if !plan.cancel.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: plan.cancel)
            for identifier in plan.cancel { scheduledDue[identifier] = nil }
        }
        for reminder in plan.schedule {
            guard valid(store), revision == version else { return }
            guard await notices.showCheck(id: reminder.id, due: reminder.due, conversation: conversation) else { continue }
            let key = Self.prefix + reminder.id
            guard owner == account.identityGeneration, account.identity != nil else {
                center.removePendingNotificationRequests(withIdentifiers: [key])
                return
            }
            scheduledDue[key] = reminder.due
        }
    }

    private func syncIsland() async {
        #if !targetEnvironment(macCatalyst)
        let next = items.first {
            $0.id == activeIsland && $0.rule.enabled && ($0.rule.reminder || ($0.mutedUntil ?? .distantPast) <= .now)
        }
        let island = LiveActivityService.shared
        let generation = account.identityGeneration
        island.onCheckToken = { [weak self] activityID, checkID, token in
            guard let self, account.identity != nil, generation == account.identityGeneration,
                  activeIsland == checkID else { return false }
            do {
                try await client.putCheckActivity(activityID: activityID, checkID: checkID, token: token,
                                                  environment: PushTokenService.dailyBriefPushEnvironment)
                return true
            } catch { return false }
        }
        island.onCheckActivityEnded = { [weak self] activityID in
            guard let self, account.identity != nil, generation == account.identityGeneration else { return }
            try? await client.dropCheckActivity(activityID: activityID)
        }
        await island.syncCheck(id: next?.id, date: next?.next, reminder: next?.rule.reminder == true)
        #endif
    }

    /// Whether one journey observation may leave the device right now. Kept
    /// pure so a permission withdrawn mid-journey is testable without a live
    /// manager: the recorder only clears its walk once the authorization
    /// callback lands, so the live status is part of the gate rather than
    /// something the walk session is trusted to imply.
    static func mayObserveJourney(ready: Bool, enabled: Bool, ownerMatches: Bool,
                                  status: CLAuthorizationStatus, hasWalk: Bool,
                                  observed: Date?, now: Date) -> Bool {
        guard ready, enabled, ownerMatches, hasWalk else { return false }
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return false }
        guard let observed, abs(observed.timeIntervalSince(now)) < 120 else { return false }
        return true
    }

    static func notificationReaction(action: String, payload: [AnyHashable: Any]) -> (UUID, CheckFeedback)? {
        guard payload["type"] as? String == "companion_check", let raw = payload["messageId"] as? String,
              let id = UUID(uuidString: raw),
              let choice = ["helpful", "bad_time", "less"].first(where: { "sc.check." + $0 == action }) else { return nil }
        return (id, CheckFeedback(choice: choice))
    }

    static func signOut(token: String?, origin: URL?) async {
        CompanionTravelSignals.shared.reset()
        UserDefaults.standard.removeObject(forKey: islandKey)
        let center = UNUserNotificationCenter.current()
        let ids = await center.pendingNotificationRequests().map(\.identifier)
            .filter { $0.hasPrefix(prefix) || $0.hasPrefix(messagePrefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        #if !targetEnvironment(macCatalyst)
        await LiveActivityService.shared.syncCheck(id: nil, date: nil, reminder: false) { activityID in
            guard let token, let origin else { return }
            try? await DailyBriefClient(baseURL: origin, fixed: true)
                .dropCheckActivity(activityID: activityID, departingToken: token)
        }
        #endif
    }

    enum CheckError: LocalizedError {
        case permission, local
        var errorDescription: String? {
            switch self {
            case .permission: return checkText("permission")
            case .local: return checkText("localFailed")
            }
        }
    }
}

func checkText(_ key: String) -> String {
    NSLocalizedString("companion.check." + key, comment: "Travel companion schedules")
}
