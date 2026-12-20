import XCTest
@testable import SoloCompass

/// The backend turn path: a run the device cannot render is a failure the
/// traveler can read, a signed-out turn is a sign-in instead of a dead
/// retry, and the numbers the backend sends can never trap the device.
@MainActor
final class CompanionBackendTurnTests: XCTestCase {

    // MARK: - Route numbers

    /// `Int(1e30)` and `Int(.nan)` are runtime traps, so an untrusted
    /// number must never reach the conversion.
    func testRouteNumbersOutsideTheSafeRangeAreDroppedInsteadOfTrapping() {
        XCTAssertNil(CompanionHomeAgent.routeMeters(1e30))
        XCTAssertNil(CompanionHomeAgent.routeMeters(.nan))
        XCTAssertNil(CompanionHomeAgent.routeMeters(.infinity))
        XCTAssertNil(CompanionHomeAgent.routeMeters(-1))
        XCTAssertNil(CompanionHomeAgent.routeMeters(nil))
        XCTAssertNil(CompanionHomeAgent.routeSeconds(1e30))
        XCTAssertNil(CompanionHomeAgent.routeSeconds(.nan))
        XCTAssertNil(CompanionHomeAgent.routeSeconds(-0.5))
        XCTAssertEqual(CompanionHomeAgent.routeMeters(1234.6), 1235)
        XCTAssertEqual(CompanionHomeAgent.routeSeconds(90.2), 90)
    }

    func testAbsurdRouteFromTheBackendIsSkippedWithoutCrashing() throws {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: []))
        var card: CompanionNearbyCardState?
        agent.onProgress = { progress in
            if case .nearbyActivity(let snapshot) = progress { card = snapshot.content }
        }
        let run = Self.run(messageID: UUID().uuidString, route: .object([
            "distance_m": .number(1e30),
            "duration_s": .number(.nan),
            "mode": .string("walk")
        ]))
        _ = try agent.reply(for: run)
        XCTAssertNil(card?.route, "A route the device cannot represent must be skipped, not converted")
        XCTAssertEqual(card?.phase == .ready, true)
    }

    func testUsableRouteFromTheBackendIsStillRendered() throws {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: []))
        var card: CompanionNearbyCardState?
        agent.onProgress = { progress in
            if case .nearbyActivity(let snapshot) = progress { card = snapshot.content }
        }
        let run = Self.run(messageID: UUID().uuidString, route: .object([
            "distance_m": .number(1234.6),
            "duration_s": .number(90.2),
            "mode": .string("walk")
        ]))
        _ = try agent.reply(for: run)
        XCTAssertEqual(card?.route?.meters, 1235)
        XCTAssertEqual(card?.route?.seconds, 90)
    }

    // MARK: - Signed out turns

    func testSignedOutTurnOffersTheSignInAffordance() async throws {
        let (store, agent) = try Self.makeStore()
        agent.backendTurn = { _, _ in throw CompanionRunClient.Failure.signInRequired }
        store.configure(agent: agent)

        await store.send(text: "Tell me about the museum")
        let entry = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(entry.status, .failed)
        let notice = try XCTUnwrap(store.notice)
        XCTAssertTrue(notice.requiresSignIn, "A signed-out turn must offer the sign-in affordance")
        XCTAssertFalse(notice.allowsRetry, "A signed-out turn must not offer a retry that cannot work")
        XCTAssertEqual(notice.replyID, entry.id)
        XCTAssertFalse(notice.message.isEmpty)
    }

    // MARK: - Failed runs

    func testFailedRunIsReportedWithItsReasonInsteadOfAnEmptyReply() async throws {
        let (store, agent) = try Self.makeStore()
        agent.backendTurn = { request, conversationID in
            CompanionRun(id: "run-failed", conversationID: conversationID.uuidString,
                         messageID: request.messageID.uuidString, status: .failed, phase: .finished,
                         toolCalls: nil, error: "model_timeout", result: nil, pendingTool: nil)
        }
        store.configure(agent: agent)

        await store.send(text: "Tell me about the museum")
        let entry = try XCTUnwrap(store.entries.first)
        XCTAssertEqual(entry.status, .failed)
        let notice = try XCTUnwrap(store.notice)
        XCTAssertFalse(notice.message.isEmpty, "A failed run must not read as an empty reply")
        XCTAssertTrue(notice.message.contains("model_timeout"),
                      "The reason the backend reported must reach the traveler")
        XCTAssertFalse(store.entries.contains { $0.role == .companion && $0.text.isEmpty })
    }

    func testReplyForARunWithoutAReplyFailsWithTheBackendReason() {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: []))
        let run = CompanionRun(id: "run-failed", conversationID: "conversation-1", messageID: UUID().uuidString,
                               status: .failed, phase: .finished, toolCalls: nil, error: "model_timeout",
                               result: nil, pendingTool: nil)
        var caught: Error?
        do { _ = try agent.reply(for: run) } catch { caught = error }
        guard let caught else { return XCTFail("A run without a reply must fail with its reason") }
        guard case CompanionHomeAgent.ReplyFailure.noReply(let status, let reason) = caught else {
            return XCTFail("A run without a reply must fail with its reason")
        }
        XCTAssertEqual(status, .failed)
        XCTAssertEqual(reason, "model_timeout")
    }

    func testCardWithAnUnparsableMessageIDIsNotRenderedUnderAnInventedID() {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: []))
        let run = Self.run(messageID: "not-a-uuid", route: nil)
        var caught: Error?
        do { _ = try agent.reply(for: run) } catch { caught = error }
        guard let caught else { return XCTFail("An unparsable message id must be an error, not an invented id") }
        guard case CompanionHomeAgent.ReplyFailure.invalidMessageID(let id) = caught else {
            return XCTFail("An unparsable message id must be an error, not an invented id")
        }
        XCTAssertEqual(id, "not-a-uuid")
    }

    // MARK: - Localized failures

    func testEveryRunFailureCopyIsASentenceAndNeverARawKey() throws {
        let failures: [CompanionRunClient.Failure] = [.unconfigured, .unavailable, .signInRequired,
                                                       .permissionRequired, .rejected, .network,
                                                       .timedOut, .noResult, .unknownStatus]
        for failure in failures {
            let text = try XCTUnwrap(failure.errorDescription)
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("companion.run."),
                           "The failure copy must be a sentence, not a key: \(text)")
        }
    }

    func testEveryNewRunKeyExistsInBothLocalizations() throws {
        let keys = ["companion.run.unavailable", "companion.run.signInRequired",
                    "companion.run.permissionRequired", "companion.run.rejected",
                    "companion.run.network", "companion.run.timedOut", "companion.run.noResult",
                    "companion.run.unknownStatus", "companion.reply.runFailed",
                    "companion.reply.runIdentity", "companion.source.thisTurnSearch",
                    "companion.source.tool"]
        for localization in ["en", "zh-Hans"] {
            let strings = try XCTUnwrap(Self.strings(localization: localization),
                                        "\(localization).lproj/Localizable.strings is missing")
            for key in keys {
                XCTAssertNotNil(strings[key], "\(localization) is missing \(key)")
            }
        }
    }

    // MARK: - Unknown status

    func testProgressTracksCallsAndOnlyShowsPendingWorkWhileWaiting() {
        func progress(_ status: CompanionRunStatus, _ count: Int?) -> CompanionRun.Progress? {
            CompanionRun(id: "r", conversationID: "c", messageID: "m", status: status, phase: .tools,
                         toolCalls: count, error: nil, result: nil,
                         pendingTool: .init(callID: "p", name: "check_visit_history", arguments: nil)).progress
        }
        XCTAssertNil(progress(.queued, nil))
        XCTAssertNil(progress(.running, 0))
        XCTAssertEqual(progress(.waiting, 2), .init(calls: 2, pendingName: "check_visit_history"))
        XCTAssertEqual(progress(.running, 2), .init(calls: 2, pendingName: nil))
        XCTAssertNil(progress(.completed, 2))
        XCTAssertNil(progress(.unknown, 2))
    }

    func testAnUnknownStatusEndsTheTurnInsteadOfCostingTheWholeBudget() {
        var watch = CompanionRunStatusWatch(tolerance: 1)
        XCTAssertTrue(watch.observe(.unknown), "The server gets one more answer")
        XCTAssertFalse(watch.observe(.unknown), "A second unknown answer ends the turn")

        var fresh = CompanionRunStatusWatch(tolerance: 1)
        XCTAssertTrue(fresh.observe(.running))
        XCTAssertTrue(fresh.observe(.unknown), "A known status resets the count")
    }

    // MARK: - Fixtures

    private static func makeStore() throws -> (CompanionHomeStore, CompanionHomeAgent) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("companion-backend-turn-\(UUID().uuidString)")
        let store = CompanionHomeStore(url: directory.appendingPathComponent("v1.json"))
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: []))
        return (store, agent)
    }

    private static func run(messageID: String, route: CompanionJSONValue?) -> CompanionRun {
        CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: messageID,
                     status: .completed, phase: .finished, toolCalls: nil, error: nil,
                     result: .init(reply: "Here is what I found.", toolCalls: nil, sources: nil,
                                   cards: .init(places: [CompanionRun.Cards.Place(
                                                        id: "exp_osm_1", name: "Cafe", category: nil,
                                                        latitude: 39.0, longitude: 116.0,
                                                        distanceMeters: nil, address: nil, mapsURL: nil)],
                                                 placeOrigin: "authorized_location", route: route)),
                     pendingTool: nil)
    }

    private static func strings(localization: String) -> [String: String]? {
        for bundle in [Bundle.main, Bundle(for: CompanionBackendTurnTests.self)] {
            guard let url = bundle.url(forResource: "Localizable", withExtension: "strings",
                                       subdirectory: nil, localization: localization),
                  let dict = NSDictionary(contentsOf: url) as? [String: String] else { continue }
            return dict
        }
        return nil
    }
}
