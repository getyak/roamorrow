import CoreLocation
import Foundation
import Observation
import os
import UIKit

/// A short in-memory retry queue for the current opt-in session. The event
/// detector needs intervals, never raw locations or the user's journal.
@MainActor
final class JourneySignalUploader {
    static let batchLimit = 20
    static let segmentReportInterval: TimeInterval = 300
    static let bufferLimit = 120

    struct Access: Equatable {
        let owner: String
        let generation: UInt64
    }

    private let client: CompanionEventServing
    private let authorization: @MainActor () -> Access?
    struct Observation {
        let activity: FootprintJourneyClassifier.State
        let at: Date
    }

    private let observation: @MainActor (Date) -> Observation?
    private var lastObserved: Date?
    private var pending: [CompanionJourneySignal] = []
    private var access: Access?
    private var consentID = UUID()
    private var consentStart = Date.distantFuture
    private var segment: FootprintJourneyClassifier.State?
    private var lastReport: Date?

    init(client: CompanionEventServing, defaults: UserDefaults,
         authorization: @escaping @MainActor () -> Access?,
         observation: @escaping @MainActor (Date) -> Observation? = { _ in
             guard let walk = FootprintRecorder.shared.walkSession,
                   let state = walk.activity, let at = walk.lastObservedAt else { return nil }
             return Observation(activity: state, at: at)
         }) {
        self.client = client
        self.authorization = authorization
        self.observation = observation
        // A prior build persisted coordinates and private stop labels. They
        // must never be restored, even if the same account opts in again.
        defaults.removeObject(forKey: "com.solocompass.companionEvents.pendingSignals.v1")
        defaults.removeObject(forKey: "com.solocompass.companionEvents.pendingOwner.v1")
    }

    func reset() {
        access = nil
        consentID = UUID()
        consentStart = .distantFuture
        pending.removeAll()
        segment = nil
        lastObserved = nil
        lastReport = nil
    }

    func collect(now: Date = Date()) {
        guard let current = authorization() else { reset(); return }
        if access != current {
            reset()
            // Observe only the consent inputs, not the walk itself. All
            // mutations of these observable services run on the main actor.
            let id = consentID
            access = withObservationTracking { authorization() } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    guard self?.consentID == id else { return }
                    self?.reset()
                }
            }
            guard access == current else { reset(); return }
            consentStart = now
        }

        // A timer tick is not evidence of movement. Bound both periodic
        // and final reports by the last fix supporting that exact stage.
        let sample = observation(now)
        let next = sample?.activity
        if segment != next {
            if let segment, let lastObserved, lastObserved > (lastReport ?? .distantPast) {
                record(segment, until: min(next?.startedAt ?? now, lastObserved))
            }
            segment = next
            lastObserved = nil
            lastReport = now
        }
        guard let sample, sample.at <= now, sample.at >= sample.activity.startedAt,
              sample.at > (lastObserved ?? .distantPast) else { return }
        lastObserved = sample.at
        if let lastReport, sample.at.timeIntervalSince(lastReport) >= Self.segmentReportInterval {
            record(sample.activity, until: sample.at)
            self.lastReport = sample.at
        }
    }

    private func record(_ segment: FootprintJourneyClassifier.State, until end: Date) {
        let kind: CompanionJourneySignal.Kind
        switch segment.stage {
        case .walking, .stroll, .running, .hiking: kind = .walking
        case .cafe, .park, .stop: kind = .staying
        default: return
        }
        // Opting in midway through a walk cannot authorize its earlier part.
        let start = max(segment.startedAt, consentStart)
        guard end > start else { return }
        pending.append(.init(kind: kind, startedAt: start, endedAt: end, timeZone: TimeZone.current.identifier))
        if pending.count > Self.bufferLimit { pending.removeFirst(pending.count - Self.bufferLimit) }
    }

    func flush() async {
        guard let access, authorization() == access else { reset(); return }
        guard !pending.isEmpty else { return }
        let id = consentID
        let batch = Array(pending.prefix(Self.batchLimit))
        let allowed: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.consentID == id && self.authorization() == access
        }
        do {
            try await client.upload(signals: batch, whileAuthorized: allowed)
        } catch {
            // Only a permanently rejected batch should be discarded.
            guard error as? CompanionEventClient.Failure == .rejected else { return }
        }
        guard allowed(), pending.starts(with: batch) else { return }
        pending.removeFirst(batch.count)
    }
}

/// The seam the coordinator uses to surface an event. The production
/// implementation is `NotificationService`; the tests use a fake.
@MainActor
protocol CompanionEventNotifying: AnyObject {
    var isAuthorized: Bool { get }
    func checkAuthorizationStatus() async
    func deliverCompanionEvent(_ event: CompanionFeedEvent) async -> Bool
}

/// Keeps the companion-event feed fresh and turns new events into local
/// notifications.
///
/// The loop is deliberately foreground-only: the app pulls once at launch,
/// once every minute while it is in front, and once more just before it goes
/// to the background. No `BGTaskScheduler` — that is a later round.
@MainActor
final class CompanionEventCoordinator {
    static let shared = CompanionEventCoordinator()

    /// Foreground poll interval.
    static let pollInterval: TimeInterval = 60
    /// Maximum number of events one pull may carry.
    static let pageLimit = 50
    /// How many acked dedupe keys are remembered for redelivery protection.
    static let dedupeHistoryLimit = 256

    /// The cursor and the dedupe keys belong to one account: the keys carry
    /// the account they were written for, so a second account never inherits
    /// the first one's position in the feed.
    private static let cursorKeyPrefix = "com.solocompass.companionEvents.cursor.v3"
    private static let ackedKeyPrefix = "com.solocompass.companionEvents.acked.v2"
    /// The account the stored cursor and dedupe keys belong to.
    private static let ownerKey = "com.solocompass.companionEvents.owner.v1"
    /// The keys of the first version, which were shared by every account.
    private static let legacyCursorKey = "com.solocompass.companionEvents.cursor.v2"
    private static let legacyAckedKey = "com.solocompass.companionEvents.acked.v1"

    private let client: CompanionEventServing
    private let uploader: JourneySignalUploader
    /// The notification service is resolved lazily: the coordinator is created
    /// while the notification service itself is starting up, so touching
    /// `NotificationService.shared` here would re-enter its own start.
    private let notifierProvider: @MainActor () -> CompanionEventNotifying
    private let defaults: UserDefaults
    /// The account the signed-in traveler has right now.
    private let currentOwner: @MainActor () -> String?
    private let identityGeneration: @MainActor () -> UInt64
    /// Whether the "事件提醒" switch lets the reminders through.
    private let remindersEnabled: @MainActor () -> Bool
    /// Where a failed pull is reported. Injectable so the tests can assert
    /// that a feed that stopped answering is never silently swallowed.
    private let reporter: any SyncErrorReporting
    /// The pull failures already reported in this session. The loop retries
    /// every minute, so one reason is reported once instead of once a minute.
    private var reportedPullFailures: Set<String> = []
    /// The device log is the second place a failed pull leaves a trace: a
    /// build without telemetry has no reporter to send it to, and a feed that
    /// stopped answering must be diagnosable somewhere.
    private static let logger = Logger(subsystem: "com.solocompass", category: "companion-events")
    private var pollTask: Task<Void, Never>?
    /// The pull that is running right now. A second pull waits for it instead
    /// of reading the same cursor a second time.
    private var activePoll: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var isForeground = false
    /// The account the cursor and the dedupe keys belong to.
    private var owner: String?
    /// The opaque cursor the server handed out with the last complete page.
    private var cursor: String?
    /// Dedupe keys of the events already delivered and acknowledged.
    private var acked: [String] = []

    init(client: CompanionEventServing = CompanionEventClient(),
         uploader: JourneySignalUploader? = nil,
         notifierProvider: @escaping @MainActor () -> CompanionEventNotifying = { NotificationService.shared },
         defaults: UserDefaults = .standard,
         currentOwner: @escaping @MainActor () -> String? = { EmailAccountService.shared.identity?.userID },
         identityGeneration: @escaping @MainActor () -> UInt64 = { EmailAccountService.shared.identityGeneration },
         remindersEnabled: @escaping @MainActor () -> Bool = { ProactiveNudgeScheduler.shared.isEnabled(.companionEvents) },
         reporter: any SyncErrorReporting = LiveSyncErrorReporter()) {
        self.client = client
        self.identityGeneration = identityGeneration
        self.uploader = uploader ?? JourneySignalUploader(client: client, defaults: defaults, authorization: {
            guard let owner = currentOwner(), !owner.isEmpty, remindersEnabled(), notifierProvider().isAuthorized else {
                return nil
            }
            let recorder = FootprintRecorder.shared
            guard recorder.isAccountReady, recorder.accountID == owner, recorder.cloudEnabled,
                  recorder.authorization == .authorizedAlways || recorder.authorization == .authorizedWhenInUse else {
                return nil
            }
            return .init(owner: owner, generation: identityGeneration())
        })
        self.notifierProvider = notifierProvider
        self.defaults = defaults
        self.currentOwner = currentOwner
        self.remindersEnabled = remindersEnabled
        self.reporter = reporter
        self.owner = defaults.string(forKey: Self.ownerKey)
        restore()
    }

    // MARK: - Lifecycle

    /// Registers the lifecycle observers and performs the launch pull.
    func start() {
        guard observers.isEmpty else { return }
        restore()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.becameActive() }
        })
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification,
                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.willResignActive() }
        })
        becameActive()
    }

    private func becameActive() {
        isForeground = true
        startPolling()
        Task { await poll() }
    }

    private func willResignActive() {
        isForeground = false
        pollTask?.cancel()
        pollTask = nil
        // Last pull before the app leaves the foreground.
        Task { await poll() }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Int(Self.pollInterval))) }
                catch { return }
                guard let self, self.isForeground else { return }
                await self.poll()
            }
        }
    }

    // MARK: - Polling

    /// One cycle: upload the buffered journey signals, then pull and deliver
    /// the events composed since the last pull.
    ///
    /// One pull runs at a time. `becameActive` and `willResignActive` can
    /// fire close together, and two overlapping pulls would read the same
    /// cursor and deliver the same page twice.
    func poll() async {
        if let running = activePoll {
            await running.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.pollCycle()
        }
        activePoll = task
        await task.value
        activePoll = nil
    }

    private func pollCycle() async {
        adoptCurrentOwner()
        guard let owner, !owner.isEmpty, remindersEnabled() else { uploader.reset(); return }
        let generation = identityGeneration()
        func isCurrent() -> Bool {
            currentOwner() == owner && identityGeneration() == generation && remindersEnabled() && !Task.isCancelled
        }
        let notifier = notifierProvider()
        await notifier.checkAuthorizationStatus()
        guard isCurrent() else { uploader.reset(); return }
        if notifier.isAuthorized {
            uploader.collect()
            await uploader.flush()
            guard isCurrent() else { uploader.reset(); return }
        } else {
            uploader.reset()
        }
        let events: [CompanionFeedEvent]
        let nextCursor: String?
        do { (events, nextCursor) = try await client.events(since: cursor, limit: Self.pageLimit) }
        catch {
            // The next cycle retries, but a feed that stopped answering must
            // never be silent: nothing else would tell anyone that the events
            // are not arriving. A signed-out traveler is not a failure — the
            // account surface already asks for a sign-in.
            reportPullFailure(error)
            return
        }
        guard isCurrent() else { return }
        var complete = true
        for event in events {
            guard isCurrent() else { return }
            guard !event.id.isEmpty else { continue }
            if !acked.contains(event.dedupeIdentity) {
                // Expired advice is terminal even without notification permission.
                // A fresh event may still be useful on a near-immediate retry.
                if event.isFresh(at: .now) {
                    guard notifier.isAuthorized, await notifier.deliverCompanionEvent(event) else {
                        complete = false
                        continue
                    }
                }
                guard isCurrent() else { return }
                remember(event.dedupeIdentity)
            }
            // A failed ack is retried without repeating the visible suggestion.
            do { try await client.acknowledge(id: event.id) }
            catch {
                complete = false
                continue
            }
        }
        if isCurrent(), complete, let nextCursor {
            // Only a fully handled page moves the cursor, and it moves to the
            // server's own position — never to the device clock.
            cursor = nextCursor
            persistCursor()
        }
    }

    // MARK: - Failure reporting

    /// Reports one pull failure per reason. A cancelled pull and a pull that
    /// needs a sign-in are expected states, not failures.
    private func reportPullFailure(_ error: Error) {
        if error is CancellationError { return }
        if case CompanionEventClient.Failure.signInRequired = error { return }
        let reason = String(describing: error)
        guard !reportedPullFailures.contains(reason) else { return }
        reportedPullFailures.insert(reason)
        Self.logger.error("companion event pull failed: \(type(of: error), privacy: .public) \(reason, privacy: .private)")
        reporter.capture(error, context: "companion-events.pull", payload: nil)
    }

    // MARK: - Dedupe

    private func remember(_ key: String) {
        guard !key.isEmpty else { return }
        acked.removeAll { $0 == key }
        acked.append(key)
        if acked.count > Self.dedupeHistoryLimit {
            acked.removeFirst(acked.count - Self.dedupeHistoryLimit)
        }
        persistAcked()
    }

    // MARK: - Persistence

    /// The feed belongs to one account. When the signed-in traveler changes,
    /// the cursor and the dedupe keys of the previous account must not filter
    /// the new one's feed, so this account's own state is loaded — or reset
    /// when this account has none yet.
    private func adoptCurrentOwner() {
        let current = currentOwner()
        guard current != owner else { return }
        owner = current
        defaults.set(current, forKey: Self.ownerKey)
        restore()
    }

    private func restore() {
        // The keys of the first version were shared by every account.
        defaults.removeObject(forKey: Self.legacyCursorKey)
        defaults.removeObject(forKey: Self.legacyAckedKey)
        guard let owner, !owner.isEmpty else {
            cursor = nil
            acked = []
            return
        }
        cursor = defaults.string(forKey: Self.cursorKey(for: owner))
        acked = defaults.stringArray(forKey: Self.ackedKey(for: owner)) ?? []
    }

    private func persistCursor() {
        guard let owner, !owner.isEmpty else { return }
        defaults.set(cursor, forKey: Self.cursorKey(for: owner))
    }

    private func persistAcked() {
        guard let owner, !owner.isEmpty else { return }
        defaults.set(acked, forKey: Self.ackedKey(for: owner))
    }

    private static func cursorKey(for owner: String) -> String {
        cursorKeyPrefix + "." + owner
    }

    private static func ackedKey(for owner: String) -> String {
        ackedKeyPrefix + "." + owner
    }
}
