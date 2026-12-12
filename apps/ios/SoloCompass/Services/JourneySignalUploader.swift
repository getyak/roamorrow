import CoreLocation
import Foundation
import os
import UIKit

/// Journey signals and the companion-event feed.
///
/// `JourneySignalUploader` reads the footprint recorder's journey classifier
/// output — the very `FootprintWalkActivityStage` the walk Live Activity
/// shows — and turns it into the four moments the harness contract accepts:
/// walking, staying, arrival and departure. The recorder itself is never
/// modified; this file only reads its published state.
///
/// `CompanionEventCoordinator` owns the polling loop that keeps the feed
/// fresh: upload the buffered signals, pull new events, surface each one as a
/// local notification and ack it so the same event never nags twice.

/// Collects journey signals from the footprint recorder and uploads them in
/// batches.
@MainActor
final class JourneySignalUploader {
    /// Maximum number of signals one upload carries.
    static let batchLimit = 20
    /// A continuous segment is re-reported at most once per this interval.
    static let segmentReportInterval: TimeInterval = 300
    /// Buffer cap — a long offline stretch must not grow without bound.
    static let bufferLimit = 120

    private static let bufferKey = "com.solocompass.companionEvents.pendingSignals.v1"
    private static let ownerKey = "com.solocompass.companionEvents.pendingOwner.v1"

    /// The coordinates, speed and place name that describe the journey now.
    private struct JourneyContext {
        var coordinate: CLLocationCoordinate2D?
        var speed: Double?
        var accuracy: CLLocationAccuracy = 0
        var placeName: String = ""
    }

    private let client: CompanionEventServing
    private var pending: [CompanionJourneySignal] = []
    /// The account the buffered signals belong to.
    private var owner: String?

    /// The stage the traveler was in during the previous collection.
    private var lastStage: FootprintWalkActivityStage = .unknown
    /// When the current stage began — the anchor for every dwell time.
    private var lastStageStart: Date?
    /// When the current stage was last reported to the server.
    private var lastReportedAt: Date?

    init(client: CompanionEventServing) {
        self.client = client
        restore()
    }

    // MARK: - Collection

    /// Reads the recorder's current journey state and queues the matching
    /// signal. Cheap to call often: the journal is only read when a signal is
    /// actually produced.
    func collect(now: Date = Date()) async {
        adoptCurrentOwner()
        guard let walk = FootprintRecorder.shared.walkSession else {
            await closeSegment(at: now)
            return
        }
        let stage = walk.stage
        guard stage != .unknown else { return }
        let stageStart = walk.stageStartedAt
        if stage != lastStage {
            await handleTransition(to: stage, startedAt: stageStart, now: now)
            lastStage = stage
            lastStageStart = stageStart
            lastReportedAt = now
            return
        }
        guard let lastReport = lastReportedAt,
              now.timeIntervalSince(lastReport) >= Self.segmentReportInterval else { return }
        lastReportedAt = now
        await report(stage: stage, startedAt: stageStart, now: now)
    }

    /// The walk ended — close an open stay with a departure.
    private func closeSegment(at now: Date) async {
        guard Self.isStay(lastStage), let startedAt = lastStageStart else {
            resetStage()
            return
        }
        let context = await context(near: now)
        queue(.departure, stage: lastStage, context: context, startedAt: startedAt, endedAt: now,
              dwellSeconds: max(0, Int(now.timeIntervalSince(startedAt))))
        resetStage()
    }

    /// The traveler changed stage — announce the arrival or the departure.
    private func handleTransition(to stage: FootprintWalkActivityStage, startedAt: Date, now: Date) async {
        if Self.isStay(stage) {
            let context = await context(near: startedAt)
            queue(.arrival, stage: stage, context: context, startedAt: startedAt, endedAt: now,
                  dwellSeconds: max(0, Int(now.timeIntervalSince(startedAt))))
            return
        }
        let context = await context(near: now)
        if Self.isStay(lastStage), let previousStart = lastStageStart {
            queue(.departure, stage: lastStage, context: context, startedAt: previousStart, endedAt: now,
                  dwellSeconds: max(0, Int(now.timeIntervalSince(previousStart))))
        }
        if Self.isMovement(stage) {
            queue(.walking, stage: stage, context: context, startedAt: startedAt, endedAt: now, dwellSeconds: 0)
        }
    }

    /// Re-report the running segment so the server keeps a live picture.
    private func report(stage: FootprintWalkActivityStage, startedAt: Date, now: Date) async {
        let context = await context(near: now)
        if Self.isStay(stage) {
            queue(.staying, stage: stage, context: context, startedAt: startedAt, endedAt: now,
                  dwellSeconds: max(0, Int(now.timeIntervalSince(startedAt))))
        } else {
            queue(.walking, stage: stage, context: context, startedAt: startedAt, endedAt: now, dwellSeconds: 0)
        }
    }

    // MARK: - Upload

    /// Uploads the buffered signals. The batch is all-or-nothing and stays in
    /// the buffer until the server accepts it.
    func flush() async {
        adoptCurrentOwner()
        guard !pending.isEmpty else { return }
        let batch = Array(pending.prefix(Self.batchLimit))
        do {
            try await client.upload(signals: batch)
            pending.removeFirst(batch.count)
            persist()
        } catch let failure as CompanionEventClient.Failure {
            if case .rejected = failure {
                // The server refused this payload — retrying would block the
                // queue behind a batch it will never take.
                pending.removeFirst(batch.count)
                persist()
            }
        } catch {
            // Network or sign-in problem — keep the batch for the next attempt.
        }
    }

    // MARK: - Journey context

    /// Resolves the coordinates, speed and place name for the journey right
    /// now. The app's own foreground fix is preferred; the journal's last
    /// track point is the fallback when that fix is stale.
    private func context(near date: Date) async -> JourneyContext {
        var context = JourneyContext()
        if let fix = LocationService.shared.currentLocation,
           abs(fix.timestamp.timeIntervalSince(date)) <= 120,
           fix.horizontalAccuracy > 0, fix.horizontalAccuracy <= 100 {
            context.coordinate = fix.coordinate
            context.speed = fix.speed >= 0 ? fix.speed : nil
            context.accuracy = fix.horizontalAccuracy
        }
        let day = (try? await FootprintRecorder.shared.journalDay(on: date, allowedEntryIDs: nil,
                                                                   includePhotos: false)) ?? FootprintMapDay()
        if context.coordinate == nil {
            let point = day.entries
                .filter { $0.kind == .point && $0.coordinate != nil }
                .max { $0.at < $1.at }
            if let point, let coordinate = point.coordinate {
                context.coordinate = coordinate
                context.accuracy = point.accuracy ?? 0
            }
        }
        // The place name is the traveler's own label for the stop they are in.
        let cutoff = date.addingTimeInterval(-12 * 3600)
        if let visit = day.stops
            .filter({ $0.date >= cutoff && $0.date <= date })
            .max(by: { $0.at < $1.at }),
           let label = visit.label, !label.isEmpty {
            context.placeName = label
        }
        return context
    }

    // MARK: - Queue

    private func queue(_ kind: CompanionJourneySignal.Kind, stage: FootprintWalkActivityStage,
                        context: JourneyContext, startedAt: Date, endedAt: Date?, dwellSeconds: Int) {
        guard let coordinate = context.coordinate,
              (-90...90).contains(coordinate.latitude),
              (-180...180).contains(coordinate.longitude) else { return }
        let signal = CompanionJourneySignal(
            kind: kind,
            placeName: context.placeName,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            startedAt: startedAt,
            endedAt: endedAt,
            dwellSeconds: dwellSeconds,
            confidence: Self.confidence(for: kind, stage: stage),
            speedMetersPerSecond: context.speed ?? 0,
            timeZone: TimeZone.current.identifier
        )
        pending.append(signal)
        if pending.count > Self.bufferLimit {
            pending.removeFirst(pending.count - Self.bufferLimit)
        }
        persist()
    }

    private func resetStage() {
        lastStage = .unknown
        lastStageStart = nil
        lastReportedAt = nil
    }

    // MARK: - Persistence

    /// Location data must never follow an account change — drop the buffer
    /// when the signed-in traveler is a different one.
    private func adoptCurrentOwner() {
        let current = EmailAccountService.shared.identity?.userID
        guard current != owner else { return }
        owner = current
        pending.removeAll()
        persist()
    }

    private func persist() {
        let defaults = UserDefaults.standard
        if let data = try? JSONEncoder().encode(pending) {
            defaults.set(data, forKey: Self.bufferKey)
        } else {
            defaults.removeObject(forKey: Self.bufferKey)
        }
        defaults.set(owner, forKey: Self.ownerKey)
    }

    private func restore() {
        let defaults = UserDefaults.standard
        owner = defaults.string(forKey: Self.ownerKey)
        guard let data = defaults.data(forKey: Self.bufferKey),
              let restored = try? JSONDecoder().decode([CompanionJourneySignal].self, from: data) else { return }
        pending = restored
    }

    // MARK: - Stage helpers

    /// The stages that mean "the traveler is at a place".
    static func isStay(_ stage: FootprintWalkActivityStage) -> Bool {
        switch stage {
        case .cafe, .park, .stop: return true
        default: return false
        }
    }

    /// The stages that mean "the traveler is on foot".
    static func isMovement(_ stage: FootprintWalkActivityStage) -> Bool {
        switch stage {
        case .walking, .stroll: return true
        default: return false
        }
    }

    /// How much the classifier's evidence is trusted for this stage.
    static func confidence(for kind: CompanionJourneySignal.Kind,
                           stage: FootprintWalkActivityStage) -> Double {
        switch stage {
        case .cafe: return 0.85
        case .park: return 0.75
        case .stop: return 0.6
        case .walking: return 0.7
        case .stroll: return 0.65
        default: return kind == .arrival || kind == .departure ? 0.6 : 0.5
        }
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
         remindersEnabled: @escaping @MainActor () -> Bool = { ProactiveNudgeScheduler.shared.isEnabled(.companionEvents) },
         reporter: any SyncErrorReporting = LiveSyncErrorReporter()) {
        self.client = client
        self.uploader = uploader ?? JourneySignalUploader(client: client)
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
        await uploader.collect()
        await uploader.flush()
        await deliverEvents()
    }

    private func deliverEvents() async {
        // The "事件提醒" switch gates the reminders only — the journey signals
        // keep flowing so the server can compose an event for later.
        guard remindersEnabled() else { return }
        let notifier = notifierProvider()
        await notifier.checkAuthorizationStatus()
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
        guard notifier.isAuthorized else {
            // Without notification permission there is nothing to show, so
            // nothing is acknowledged either: the page stays unacked and the
            // cursor stays where it is. The events composed before the
            // traveler allows notifications are delivered later, not lost.
            return
        }
        var complete = true
        for event in events {
            guard !event.id.isEmpty else { continue }
            if acked.contains(event.dedupeIdentity) { continue }
            guard await notifier.deliverCompanionEvent(event) else {
                complete = false
                continue
            }
            // The event was shown: it is remembered before the ack, so a
            // failing ack cannot make the next pull show it a second time.
            remember(event.dedupeIdentity)
            do { try await client.acknowledge(id: event.id) }
            catch {
                complete = false
                continue
            }
        }
        if complete, let nextCursor {
            // Only a fully delivered page moves the cursor, and it moves to the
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
