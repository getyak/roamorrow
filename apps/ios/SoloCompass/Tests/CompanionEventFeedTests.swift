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
        CompanionEventCoordinator(client: client, uploader: JourneySignalUploader(client: client),
                                  notifierProvider: { notifier }, defaults: defaults,
                                  currentOwner: { account.userID }, remindersEnabled: { true },
                                  reporter: reporter)
    }

    private static func event(id: String, dedupe: String) -> CompanionFeedEvent {
        CompanionFeedEvent(id: id, type: "stay", title: "A place", body: "Stay a while",
                           placeName: "Cafe", createdAt: "2026-01-02T03:04:05Z",
                           dedupeKey: dedupe, payload: [:])
    }
}

/// The account the signed-in traveler has right now.
@MainActor
final class FakeAccount {
    var userID: String?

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

    func upload(signals: [CompanionJourneySignal]) async throws {}

    func events(since cursor: String?, limit: Int) async throws -> (events: [CompanionFeedEvent], cursor: String?) {
        requestedCursors.append(cursor)
        if !pullFailures.isEmpty { throw pullFailures.removeFirst() }
        if blocksUntilReleased {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = continuation
            }
        }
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
