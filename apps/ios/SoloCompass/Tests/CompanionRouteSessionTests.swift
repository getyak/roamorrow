import SwiftData
import XCTest
@testable import SoloCompass

@MainActor
final class CompanionRouteSessionTests: XCTestCase {
    private struct SaveFailure: Error {}
    private final class Publisher: CompanionRoutePublishing {
        var shown: [CompanionRouteProgress] = []
        var ended: [String] = []
        func show(_ value: CompanionRouteProgress) async -> Bool { shown.append(value); return true }
        func end(contextID: String) async { ended.append(contextID) }
    }
    private func fixture() -> (RouteStore, Publisher, Experience) {
        let store = RouteStore(context: ModelContext(SoloCompassModelContainer.makeInMemory()))
        return (store, Publisher(), ExperienceService.hardcodedSeed[0])
    }
    func testDurableStartRestoresSameTaskWithoutStartingAnotherRoute() async throws {
        let (store, publisher, place) = fixture()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        let outcome1 = await session.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(outcome1)
        let first = try XCTUnwrap(session.active)
        XCTAssertEqual(first.placeID, place.id)
        XCTAssertEqual(first.stopIndex, 0)
        XCTAssertEqual(first.totalStops, 1)
        XCTAssertEqual(first.etaText, "")
        let reopened = CompanionRouteSession(routeStore: store, publisher: publisher)
        await reopened.refresh(experiences: [place])
        XCTAssertEqual(reopened.active?.contextID, first.contextID)
        XCTAssertEqual(store.all().count, 1)
        let outcome2 = await reopened.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(outcome2)
        XCTAssertEqual(store.all().count, 1)
    }
    func testStartingLinkedRouteAndRevealingItsCurrentStopPreservesProgress() async throws {
        let (store, publisher, first) = fixture()
        let second = ExperienceService.hardcodedSeed[1]
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        await session.refresh(experiences: [first, second])
        let route = Route(id: RouteId(rawValue: "linked-itinerary"), title: "Two stops", summary: "",
                          experienceIds: [first.id, second.id], cityCode: "cmi", region: "",
                          estimatedDuration: 60, distanceMeters: 600, pace: .relaxed, source: .userCreated)
        let didStart = await session.start(route: route)
        XCTAssertTrue(didStart)
        let active = try XCTUnwrap(session.active)
        let didArrive = await session.arrived(expectedContextID: active.contextID, expectedStopIndex: active.stopIndex)
        XCTAssertTrue(didArrive)

        let didReopen = await session.start(experience: second, cityCode: "cmi")
        XCTAssertTrue(didReopen)
        XCTAssertEqual(session.active?.routeID, route.id.rawValue)
        XCTAssertEqual(session.active?.stopIndex, 1)
        XCTAssertTrue(session.wantsRoutePresentation)
        XCTAssertEqual(store.all().map(\.id), [route.id])
    }

    func testFailedStartDoesNotLeavePhantomProgressOrPublishAnActivity() async {
        let (store, publisher, place) = fixture()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher,
                                            commit: { throw SaveFailure() })
        let outcome3 = await session.start(experience: place, cityCode: "cmi")
        XCTAssertFalse(outcome3)
        XCTAssertNil(session.active)
        XCTAssertNil(store.loadActiveRoute())
        XCTAssertTrue(publisher.shown.isEmpty)
        XCTAssertNotNil(session.errorMessage)
    }
    func testFailedEndKeepsDurableTaskAndDoesNotEndItsActivity() async {
        let (store, publisher, place) = fixture()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        let outcome4 = await session.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(outcome4)
        let failing = CompanionRouteSession(routeStore: store, publisher: publisher,
                                            commit: { throw SaveFailure() })
        await failing.refresh(experiences: [place])
        let outcome5 = await failing.end()
        XCTAssertFalse(outcome5)
        XCTAssertNotNil(store.loadActiveRoute())
        XCTAssertNotNil(failing.active)
        XCTAssertTrue(publisher.ended.isEmpty)
    }
    func testArrivalCompletesOnlyCurrentTaskAndRetainsHistory() async throws {
        let (store, publisher, place) = fixture()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        let outcome6 = await session.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(outcome6)
        let contextID = try XCTUnwrap(session.active?.contextID)
        let differentRoute = await session.arrived(expectedContextID: "companion-route:previous", expectedStopIndex: 0)
        let differentStop = await session.arrived(expectedContextID: contextID, expectedStopIndex: 1)
        XCTAssertFalse(differentRoute)
        XCTAssertFalse(differentStop)
        XCTAssertEqual(session.active?.contextID, contextID)
        let outcome7 = await session.arrived(expectedContextID: contextID, expectedStopIndex: 0)
        XCTAssertTrue(outcome7)
        XCTAssertNil(session.active)
        XCTAssertNil(store.loadActiveRoute())
        XCTAssertEqual(publisher.ended, [contextID])
        XCTAssertEqual(store.all().count, 1)
    }
    func testRepeatedArrivalFromAnotherSessionDoesNotAdvanceNextStop() async throws {
        let container = SoloCompassModelContainer.makeInMemory()
        let store = RouteStore(context: ModelContext(container))
        let publisher = Publisher()
        let route = Route(id: RouteId(rawValue: "companion-walk-two-stops"), title: "Two stops", summary: "",
                          experienceIds: ["first", "second"], cityCode: "cmi", region: "",
                          estimatedDuration: 0, distanceMeters: 0, pace: .relaxed, source: .userCreated)
        try store.persistCompanionProgress(route: route, index: 0, completed: [])
        let firstSession = CompanionRouteSession(routeStore: store, publisher: publisher)
        let secondStore = RouteStore(context: ModelContext(container))
        let secondSession = CompanionRouteSession(routeStore: secondStore, publisher: publisher)
        XCTAssertEqual(secondSession.active?.stopIndex, 0)

        let contextID = try XCTUnwrap(firstSession.active?.contextID)
        let didAdvance = await firstSession.arrived(expectedContextID: contextID, expectedStopIndex: 0)
        XCTAssertTrue(didAdvance)

        let didRepeat = await secondSession.arrived(expectedContextID: contextID, expectedStopIndex: 0)
        XCTAssertFalse(didRepeat)
        XCTAssertEqual(store.loadActiveRoute()?.stopIndex, 1)
        XCTAssertEqual(store.loadActiveRoute()?.completedIds, ["first"])
        XCTAssertTrue(publisher.ended.isEmpty)
    }
    func testStartingAnotherPlaceDoesNotOverwriteExistingActiveTask() async {
        let (store, publisher, place) = fixture()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        let outcome8 = await session.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(outcome8)
        let firstID = session.active?.contextID
        let other = ExperienceService.hardcodedSeed[1]
        let outcome9 = await session.start(experience: other, cityCode: "cmi")
        XCTAssertFalse(outcome9)
        XCTAssertEqual(session.active?.contextID, firstID)
        XCTAssertEqual(store.all().count, 1)
    }
private final class PausedPublisher: CompanionRoutePublishing {
        var continuation: CheckedContinuation<Void, Never>?
        func show(_ value: CompanionRouteProgress) async -> Bool { true }
        func end(contextID: String) async { await withCheckedContinuation { continuation = $0 } }
        func resume() { continuation?.resume(); continuation = nil }
    }
    func testEndingRouteBlocksNewStartUntilPublisherHasFinished() async throws {
        let (store, _, place) = fixture()
        let publisher = PausedPublisher()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        let started = await session.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(started)
        let ending = Task { await session.end() }
        for _ in 0..<100 where publisher.continuation == nil { await Task.yield() }
        XCTAssertNotNil(publisher.continuation)
        XCTAssertTrue(session.isUpdating)
        let interleaved = await session.start(experience: ExperienceService.hardcodedSeed[1], cityCode: "cmi")
        XCTAssertFalse(interleaved)
        publisher.resume()
        let ended = await ending.value
        XCTAssertTrue(ended)
        let next = await session.start(experience: ExperienceService.hardcodedSeed[1], cityCode: "cmi")
        XCTAssertTrue(next)
        XCTAssertEqual(session.active?.placeID, ExperienceService.hardcodedSeed[1].id)
    }
    func testRouteRevealRemainsPendingUntilViewAcknowledgesIt() async {
        let (store, publisher, place) = fixture()
        let session = CompanionRouteSession(routeStore: store, publisher: publisher)
        session.reveal()
        await session.refresh(experiences: [])
        XCTAssertTrue(session.wantsRoutePresentation)
        _ = await session.start(experience: place, cityCode: "cmi")
        XCTAssertTrue(session.wantsRoutePresentation)
        session.acknowledgeReveal()
        XCTAssertFalse(session.wantsRoutePresentation)
    }
    func testLegacyActivityStateDecodesWithoutContextID() throws {
        let state = SoloCompassActivityState(routeTitle: "Old route")
        let data = try JSONEncoder().encode(state)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "contextID")
        let decoded = try JSONDecoder().decode(SoloCompassActivityState.self,
                                              from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.contextID)
        XCTAssertEqual(decoded.routeTitle, "Old route")
    }
}
