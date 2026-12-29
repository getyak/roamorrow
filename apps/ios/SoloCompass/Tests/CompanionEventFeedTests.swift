import Observation
import XCTest
@testable import SoloCompass

/// The companion-event feed: the cursor and the dedupe keys belong to one
/// account, an event is only acknowledged after it was delivered, and two
/// overlapping pulls never deliver the same page twice.
@MainActor
final class CompanionEventFeedTests: XCTestCase {

    func testCursorAndDedupeKeysBelongToOneAccount() async throws {
        let defaults = try Self.defaults()
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        let account = FakeAccount("account-a")
        let coordinator = Self.coordinator(client: client, notifier: notifier,
                                           account: account, defaults: defaults)

        let event = Self.event(id: "event-1", dedupe: "dedupe-1")
        client.pages = [(events: [event], cursor: "cursor-a")]
        await coordinator.poll()
        XCTAssertEqual(client.requestedCursors, [nil])
        XCTAssertEqual(notifier.delivered, ["event-1"])
        XCTAssertEqual(client.acknowledged, ["event-1"])

        // The second account must not start at the first account's cursor and
        // must not be silenced by the first account's dedupe keys.
        account.userID = "account-b"
        client.pages = [(events: [event], cursor: "cursor-b")]
        await coordinator.poll()
        XCTAssertEqual(client.requestedCursors, [nil, nil],
                       "The second account must not inherit the first account's cursor")
        XCTAssertEqual(notifier.delivered, ["event-1", "event-1"],
                       "The second account must not be silenced by the first account's dedupe keys")

        // The first account keeps its own position in the feed.
        account.userID = "account-a"
        client.pages = []
        await coordinator.poll()
        XCTAssertEqual(client.requestedCursors, [nil, nil, "cursor-a"])
    }

    func testEventsAreNotAcknowledgedWhileNotificationsAreNotAllowed() async throws {
        let defaults = try Self.defaults()
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        notifier.isAuthorized = false
        let coordinator = Self.coordinator(client: client, notifier: notifier,
                                           account: FakeAccount("account-a"), defaults: defaults)

        let event = Self.event(id: "event-1", dedupe: "dedupe-1")
        client.pages = [(events: [event], cursor: "cursor-1")]
        await coordinator.poll()
        XCTAssertEqual(client.requestedCursors, [nil])
        XCTAssertTrue(notifier.delivered.isEmpty)
        XCTAssertTrue(client.acknowledged.isEmpty,
                      "An event that was never shown must not be acknowledged")

        // The cursor stays where it is, so the event is delivered later
        // instead of being lost.
        client.pages = [(events: [event], cursor: "cursor-1")]
        await coordinator.poll()
        XCTAssertEqual(client.requestedCursors, [nil, nil],
                       "The cursor must not move while the events are unacknowledged")
        XCTAssertTrue(client.acknowledged.isEmpty)
    }

    func testAnEventIsNotShownTwiceWhenTheAcknowledgementFails() async throws {
        let defaults = try Self.defaults()
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        client.failingAcks = ["event-1"]
        let coordinator = Self.coordinator(client: client, notifier: notifier,
                                           account: FakeAccount("account-a"), defaults: defaults)

        let event = Self.event(id: "event-1", dedupe: "dedupe-1")
        client.pages = [(events: [event], cursor: "cursor-1")]
        await coordinator.poll()
        XCTAssertEqual(notifier.delivered, ["event-1"])
        XCTAssertTrue(client.acknowledged.isEmpty)

        // The dedupe key is remembered before the acknowledgement, so the
        // next pull does not show the same event a second time.
        client.pages = [(events: [event], cursor: "cursor-1")]
        await coordinator.poll()
        XCTAssertEqual(notifier.delivered, ["event-1"],
                       "A failed acknowledgement must not make the event nag twice")
    }

    func testTwoOverlappingPullsNeverDeliverTheSamePageTwice() async throws {
        let defaults = try Self.defaults()
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        let coordinator = Self.coordinator(client: client, notifier: notifier,
                                           account: FakeAccount("account-a"), defaults: defaults)

        let event = Self.event(id: "event-1", dedupe: "dedupe-1")
        client.pages = [(events: [event], cursor: "cursor-1")]
        client.blocksUntilReleased = true

        async let first = coordinator.poll()
        async let second = coordinator.poll()
        try await Task.sleep(for: .milliseconds(100))
        client.releaseWaiter()
        _ = await (first, second)

        XCTAssertEqual(client.requestedCursors.count, 1,
                       "Two overlapping pulls must not read the same cursor")
        XCTAssertEqual(notifier.delivered, ["event-1"])
        XCTAssertEqual(client.acknowledged, ["event-1"])
    }

    func testAForbiddenFeedIsNotReportedAsASignIn() {
        XCTAssertNil(CompanionEventClient.failure(forStatus: 200))
        XCTAssertNil(CompanionEventClient.failure(forStatus: 204))
        XCTAssertEqual(CompanionEventClient.failure(forStatus: 401), .signInRequired)
        XCTAssertEqual(CompanionEventClient.failure(forStatus: 403), .forbidden,
                       "A refused identity or origin must not ask the traveler to sign in again")
        XCTAssertEqual(CompanionEventClient.failure(forStatus: 429), .unavailable)
        XCTAssertEqual(CompanionEventClient.failure(forStatus: 503), .unavailable)
        XCTAssertEqual(CompanionEventClient.failure(forStatus: 500), .rejected)
    }

    func testAFailedPullIsReportedOncePerReasonAndKeepsItsPosition() async throws {
        let defaults = try Self.defaults()
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        let reporter = RecordingErrorReporter()
        let coordinator = Self.coordinator(client: client, notifier: notifier,
                                           account: FakeAccount("account-a"), defaults: defaults,
                                           reporter: reporter)

        client.pullFailures = [CompanionEventClient.Failure.network,
                               CompanionEventClient.Failure.network,
                               CompanionEventClient.Failure.unavailable]
        await coordinator.poll()
        await coordinator.poll()
        await coordinator.poll()

        XCTAssertEqual(reporter.contexts, ["companion-events.pull", "companion-events.pull"],
                       "Each reason is reported once; the loop retries every minute")
        XCTAssertTrue(notifier.delivered.isEmpty)
        XCTAssertEqual(client.requestedCursors, [nil, nil, nil],
                       "A failed pull must not move the cursor")
    }

    func testASignedOutPullIsNotReportedAsAFailure() async throws {
        let defaults = try Self.defaults()
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        let reporter = RecordingErrorReporter()
        let coordinator = Self.coordinator(client: client, notifier: notifier,
                                           account: FakeAccount("account-a"), defaults: defaults,
                                           reporter: reporter)

        client.pullFailures = [CompanionEventClient.Failure.signInRequired]
        await coordinator.poll()

        XCTAssertTrue(reporter.contexts.isEmpty,
                      "A signed-out traveler is an expected state, not a failure")
    }

    func testDisabledRemindersAndSignedOutAccountsNeverReadTheWalkOrPoll() async throws {
        let client = FakeCompanionEventClient()
        let defaults = try Self.defaults()
        let account = FakeAccount("a")
        let notifier = FakeCompanionEventNotifier()
        let uploader = JourneySignalUploader(client: client, defaults: defaults,
            authorization: { .init(owner: "a", generation: 0) }, observation: { _ in
                XCTFail("The disabled coordinator must never inspect the walk")
                return nil
            })
        let coordinator = CompanionEventCoordinator(client: client, uploader: uploader,
            notifierProvider: { notifier }, defaults: defaults, currentOwner: { account.userID },
            identityGeneration: { 0 }, remindersEnabled: { account.enabled })
        account.enabled = false
        await coordinator.poll()
        account.userID = nil
        account.enabled = true
        await coordinator.poll()
        XCTAssertTrue(client.requestedCursors.isEmpty)
        XCTAssertTrue(client.uploaded.isEmpty)
    }

    func testOptInOnlySharesIntervalsAfterConsentAndDeletesLegacyLocations() async throws {
        let client = FakeCompanionEventClient()
        let defaults = try Self.defaults()
        let key = "com.solocompass.companionEvents.pendingSignals.v1"
        let ownerKey = "com.solocompass.companionEvents.pendingOwner.v1"
        defaults.set(Data("legacy location".utf8), forKey: key)
        defaults.set("a", forKey: ownerKey)
        let account = FakeAccount("a")
        account.enabled = false
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let uploader = JourneySignalUploader(client: client, defaults: defaults, authorization: { account.access },
            observation: { now in
                XCTAssertTrue(account.enabled)
                return .init(activity: .init(stage: .cafe, startedAt: start), at: now)
            })
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertNil(defaults.object(forKey: ownerKey))
        uploader.collect(now: start)
        await uploader.flush()
        XCTAssertTrue(client.uploaded.isEmpty)
        account.enabled = true
        let granted = start.addingTimeInterval(100)
        uploader.collect(now: granted)
        uploader.collect(now: granted.addingTimeInterval(300))
        await uploader.flush()
        let signal = try XCTUnwrap(client.uploaded.first)
        XCTAssertEqual(signal.kind, .staying)
        XCTAssertEqual(signal.started_at, CompanionEventTime.string(from: granted))
        XCTAssertEqual(signal.dwell_seconds, 300)
        let data = try JSONEncoder().encode(signal)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["id", "kind", "started_at", "ended_at", "dwell_seconds", "metadata"])
        XCTAssertEqual(Set(signal.metadata.keys), ["timezone"])
        XCTAssertNil(defaults.object(forKey: key))
    }

    func testPollingAndStageChangesCannotExtendTheLastObservedWalk() async throws {
        let client = FakeCompanionEventClient()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let uploader = JourneySignalUploader(client: client, defaults: try Self.defaults(),
            authorization: { .init(owner: "a", generation: 0) }, observation: { now in
                if now.timeIntervalSince(start) > 600 {
                    return .init(activity: .init(stage: .cafe, startedAt: now), at: now)
                }
                return .init(activity: .init(stage: .walking, startedAt: start),
                             at: min(now, start.addingTimeInterval(420)))
            })
        for offset in [0.0, 300, 420, 600, 900] { uploader.collect(now: start.addingTimeInterval(offset)) }
        await uploader.flush()
        let ends = [300.0, 420].map { CompanionEventTime.string(from: start.addingTimeInterval($0)) }
        XCTAssertEqual(client.uploaded.map(\.ended_at), ends)
    }

    func testRevokingAndRegrantingWhileOfflineDropsIntervalsAndResetsTheStage() async throws {
        let client = FakeCompanionEventClient()
        let account = FakeAccount("a")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let uploader = JourneySignalUploader(client: client, defaults: try Self.defaults(),
            authorization: { account.access }, observation: { .init(activity: .init(stage: .walking, startedAt: start), at: $0) })
        uploader.collect(now: start)
        uploader.collect(now: start.addingTimeInterval(300))
        client.uploadFailure = .network
        await uploader.flush()
        account.enabled = false
        account.enabled = true
        client.uploadFailure = nil
        await uploader.flush()
        XCTAssertTrue(client.uploaded.isEmpty, "A retry must never replay an interval from a revoked grant")
        let regrant = start.addingTimeInterval(600)
        uploader.collect(now: regrant)
        uploader.collect(now: regrant.addingTimeInterval(300))
        await uploader.flush()
        XCTAssertEqual(client.uploaded.count, 1)
        XCTAssertEqual(client.uploaded.first?.started_at, CompanionEventTime.string(from: regrant))
    }

    func testSwitchDuringTokenRefreshOrFeedPullDiscardsTheOldAccount() async throws {
        let client = FakeCompanionEventClient()
        let account = FakeAccount("a")
        let defaults = try Self.defaults()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let uploader = JourneySignalUploader(client: client, defaults: defaults,
            authorization: { account.access }, observation: { .init(activity: .init(stage: .walking, startedAt: start), at: $0) })
        uploader.collect(now: start)
        uploader.collect(now: start.addingTimeInterval(300))
        client.beforeUpload = { account.userID = "b" }
        await uploader.flush()
        XCTAssertTrue(client.uploaded.isEmpty)

        let notifier = FakeCompanionEventNotifier()
        let coordinator = Self.coordinator(client: client, notifier: notifier, account: account, defaults: defaults)
        client.pages = [(events: [Self.event(id: "old", dedupe: "old")], cursor: "old")]
        client.beforeResponse = { account.userID = "c" }
        await coordinator.poll()
        XCTAssertTrue(notifier.delivered.isEmpty)
        XCTAssertTrue(client.acknowledged.isEmpty)
    }

    func testExpiredEventIsAcknowledgedWithoutPermissionAndDoesNotBlockThePage() async throws {
        let client = FakeCompanionEventClient()
        let notifier = FakeCompanionEventNotifier()
        notifier.isAuthorized = false
        let coordinator = Self.coordinator(client: client, notifier: notifier, account: FakeAccount("a"),
                                           defaults: try Self.defaults())
        let old = CompanionFeedEvent(id: "old", type: "walking", title: "", body: "", placeName: "",
            createdAt: CompanionEventTime.string(from: Date().addingTimeInterval(-121)), dedupeKey: "old", payload: [:])
        client.pages = [([old], "advanced"), ([], nil)]
        await coordinator.poll()
        await coordinator.poll()
        XCTAssertEqual(client.acknowledged, ["old"])
        XCTAssertEqual(client.requestedCursors, [nil, "advanced"])
        XCTAssertTrue(notifier.delivered.isEmpty)
    }

    func testWalkingAdviceNeedsThisStageFreshEvidenceAndDaylight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 43_200)
        let start = now.addingTimeInterval(-600)
        var walk = FootprintWalkSession(id: UUID(), startedAt: start, activity: .init(stage: .walking, startedAt: start),
                                        lastObservedAt: now)
        let event = CompanionFeedEvent(id: "one", type: "walking", title: "", body: "", placeName: "",
            createdAt: CompanionEventTime.string(from: now), dedupeKey: "one",
            payload: ["started_at": .string(CompanionEventTime.string(from: start)),
                      "observed_at": .string(CompanionEventTime.string(from: now))])
        XCTAssertTrue(event.canSuggestRest(during: walk, at: now, calendar: calendar))
        XCTAssertFalse(event.canSuggestRest(during: walk, at: now.addingTimeInterval(121), calendar: calendar))
        walk.activity = .init(stage: .stop, startedAt: now)
        XCTAssertFalse(event.canSuggestRest(during: walk, at: now, calendar: calendar))
        walk.activity = .init(stage: .walking, startedAt: now)
        XCTAssertFalse(event.canSuggestRest(during: walk, at: now, calendar: calendar))
    }

    // MARK: - Fixtures

    private static func defaults() throws -> UserDefaults {
        let suite = "companion-event-feed-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private static func coordinator(client: FakeCompanionEventClient,
                                    notifier: FakeCompanionEventNotifier,
                                    account: FakeAccount,
                                    defaults: UserDefaults,
                                    reporter: any SyncErrorReporting = LiveSyncErrorReporter()) -> CompanionEventCoordinator {
        let uploader = JourneySignalUploader(client: client, defaults: defaults, authorization: { nil },
                                             observation: { _ in nil })
        return CompanionEventCoordinator(client: client, uploader: uploader,
                                  notifierProvider: { notifier }, defaults: defaults,
                                  currentOwner: { account.userID }, identityGeneration: { 0 }, remindersEnabled: { true },
                                  reporter: reporter)
    }

    private static func event(id: String, dedupe: String) -> CompanionFeedEvent {
        CompanionFeedEvent(id: id, type: "stay", title: "A place", body: "Stay a while",
                           placeName: "Cafe", createdAt: CompanionEventTime.string(from: .now),
                           dedupeKey: dedupe, payload: [:])
    }
}

/// The account the signed-in traveler has right now.
@Observable @MainActor
final class FakeAccount {
    var userID: String?
    var enabled = true
    var access: JourneySignalUploader.Access? {
        guard let userID, enabled else { return nil }
        return .init(owner: userID, generation: 0)
    }

    init(_ userID: String?) {
        self.userID = userID
    }
}

/// The harness feed, without a network.
@MainActor
final class FakeCompanionEventClient: CompanionEventServing {
    private(set) var requestedCursors: [String?] = []
    private(set) var acknowledged: [String] = []
    /// The pages the next pulls read, oldest first.
    var pages: [(events: [CompanionFeedEvent], cursor: String?)] = []
    /// The events whose acknowledgement fails.
    var failingAcks: Set<String> = []
    /// The failures the next pulls throw, oldest first.
    var pullFailures: [Error] = []
    /// The next pull waits for the test to release it.
    var blocksUntilReleased = false
    private var waiter: CheckedContinuation<Void, Never>?

    private(set) var uploaded: [CompanionJourneySignal] = []
    var beforeUpload: (() -> Void)?
    var beforeResponse: (() -> Void)?
    var uploadFailure: CompanionEventClient.Failure?

    func upload(signals: [CompanionJourneySignal], whileAuthorized: @escaping @MainActor () -> Bool) async throws {
        beforeUpload?()
        guard whileAuthorized() else { throw CancellationError() }
        if let uploadFailure { throw uploadFailure }
        uploaded.append(contentsOf: signals)
    }

    func events(since cursor: String?, limit: Int) async throws -> (events: [CompanionFeedEvent], cursor: String?) {
        requestedCursors.append(cursor)
        if !pullFailures.isEmpty { throw pullFailures.removeFirst() }
        if blocksUntilReleased {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
        }
        beforeResponse?()
        guard !pages.isEmpty else { return ([], nil) }
        return pages.removeFirst()
    }

    func acknowledge(id: String) async throws {
        if failingAcks.contains(id) { throw CompanionEventClient.Failure.rejected }
        acknowledged.append(id)
    }

    func releaseWaiter() {
        blocksUntilReleased = false
        waiter?.resume()
        waiter = nil
    }
}

/// The error reporter, without Sentry.
final class RecordingErrorReporter: SyncErrorReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(context: String, payload: String?)] = []

    var contexts: [String] { lock.withLock { stored.map(\.context) } }

    func capture(_ error: Error, context: String, payload: String?) {
        lock.withLock { stored.append((context, payload)) }
    }
}

/// The notification seam, without a system notification center.
@MainActor
final class FakeCompanionEventNotifier: CompanionEventNotifying {
    var isAuthorized = true
    private(set) var delivered: [String] = []

    func checkAuthorizationStatus() async {}

    func deliverCompanionEvent(_ event: CompanionFeedEvent) async -> Bool {
        guard isAuthorized else { return false }
        delivered.append(event.id)
        return true
    }
}
