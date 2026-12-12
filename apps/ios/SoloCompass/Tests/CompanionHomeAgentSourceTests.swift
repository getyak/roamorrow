import XCTest
import CoreLocation
import MapKit
import SwiftData
@testable import SoloCompass

/// The Companion agent loop runs on the backend. The device freezes one turn
/// context, hands it over and renders what comes back. These tests guard the
/// device side of that contract: which context is frozen, which turns never
/// reach the backend at all, and how the backend's answer is rendered.
@MainActor
final class CompanionHomeAgentSourceTests: XCTestCase {
    func testLocalNearbySearchRequiresItsOwnConsentBeforeReadingLocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var reads = 0
        fixture.agent.currentNearbyFix = {
            reads += 1
            return fixture.fix()
        }
        var input = CompanionHomeEntry(role: .user, text: "我附近有什么好吃的吗")
        XCTAssertTrue(CompanionHomeAgent.isLocalNearbySearch(input))
        XCTAssertTrue(fixture.agent.grantNearbyLocationForCurrentSession())
        let before = try await fixture.agent.prepareLocalNearbySearch(input, consent: false, isCurrent: { true })
        guard case .waiting(let pending) = before else { return XCTFail("Expected a consent card") }
        XCTAssertEqual(pending.nearbyRequestState, .consent)

        input.nearbyRequest = .init(state: .denied)
        let noRetry = try await fixture.agent.prepareLocalNearbySearch(input, consent: false, isCurrent: { true })
        guard case .waiting(let denied) = noRetry else { return XCTFail("Expected explicit reapproval after denial") }
        XCTAssertEqual(denied.nearbyRequestState, .denied)
        XCTAssertEqual(reads, 0)

        let after = try await fixture.agent.prepareLocalNearbySearch(input, consent: true, isCurrent: { true })
        guard case .ready(let scope) = after else { return XCTFail("Expected a fresh search origin") }
        XCTAssertEqual(reads, 0, "Acquire the fix when the tool is called")
        let resolved = try await scope.resolveOrigin()
        let origin = try XCTUnwrap(resolved?.snapshot)
        XCTAssertEqual(origin.source, "authorized_location")
        XCTAssertEqual(origin.latitude, EvaluationFixture.current.latitude)
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(scope.isCurrent())
        fixture.agent.nearbyLocationAuthorized = { false }
        XCTAssertFalse(scope.isCurrent())
    }

    func testLocalNearbySearchResolvesManualAreaAfterDenialWithoutReadingDevice() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.nearbyLocationAuthorized = { false }
        fixture.agent.requestNearbyPermission = { .denied }
        fixture.agent.currentNearbyFix = { XCTFail("Manual search must not read the device"); return nil }
        var input = CompanionHomeEntry(role: .user, text: "我附近有什么好吃的吗")
        let denied = try await fixture.agent.prepareLocalNearbySearch(input, consent: true, isCurrent: { true })
        guard case .waiting(let result) = denied else { return XCTFail("Expected system denial") }
        XCTAssertEqual(result.nearbyRequestState, .denied)

        input.nearbyRequest = .init(state: .manual, manualArea: "静安寺")
        fixture.agent.resolveNearbyArea = { area in
            XCTAssertEqual(area, "静安寺")
            return .init(latitude: 31.223, longitude: 121.446, expiresAt: Date().addingTimeInterval(60), isApproximate: false)
        }
        let manual = try await fixture.agent.prepareLocalNearbySearch(input, consent: false, isCurrent: { true })
        guard case .ready(let scope) = manual else { return XCTFail("Expected the manually selected public area") }
        let origin = try await scope.resolveOrigin()
        XCTAssertEqual(origin?.snapshot.source, "explicit_coordinates")
        XCTAssertEqual(origin?.snapshot.latitude, 31.223)
    }

    func testLocalNearbySearchLeavesNamedAreasAndMapRequestsPublic() {
        for text in ["清迈古城附近有什么好吃的？", "地图这片附近有什么餐厅？", "不用我的定位，附近找咖啡馆"] {
            XCTAssertFalse(CompanionHomeAgent.isLocalNearbySearch(.init(role: .user, text: text)), text)
        }
    }

    func testLocationIntentRecognizesNaturalTripOrigins() {
        for text in ["从我这里出发，走路去东京站", "用我的当前位置规划路线", "用我的當前位置找咖啡館", "Start from where I am and plan a walk",
                     "从我这里出发，找家不要排队的店", "从我这里出发，别用高速", "从我这去东京站", "从我这里到东京站"] {
            XCTAssertTrue(CompanionNearbySearch.requestsTurnLocation(text), text)
        }
        for text in ["从东京站出发", "东京站附近的咖啡馆", "Do not use my current location", "Not from here",
                     "不要用我的当前位置，找附近的咖啡馆", "不是从我这里出发，从东京站出发",
                     "别从我的位置出发", "不要用我的當前位置", "此功能为什么要用当前位置？"] {
            XCTAssertFalse(CompanionNearbySearch.requestsTurnLocation(text), text)
        }
    }

    func testLocationToolIsOnlyAvailableForDirectionsWithoutAnOrigin() {
        for text in ["怎么去东京站？", "東京站怎麼去？", "How do I get to Tokyo Station?"] {
            XCTAssertTrue(CompanionNearbySearch.allowsLocationRequestTool(text), text)
            XCTAssertTrue(CompanionNearbySearch.requestsDirections(text), text)
        }
        for text in ["我上次怎么去东京站？", "从上野站怎么去东京站？", "怎麼去東京站？不要用我的當前位置",
                     "How do I get to Tokyo Station without sharing location?",
                     "How do I get to Tokyo Station from Ueno?", "How do I get to Tokyo Station without sharing my location?",
                     "由东京站到池袋怎么去？", "东京站到上野怎么去？", "怎麼去東京站，別讀取我的當前位置？",
                     "How do I get to Akihabara starting at Ueno?", "「怎麼去東京站」"] {
            XCTAssertFalse(CompanionNearbySearch.allowsLocationRequestTool(text), text)
        }
    }

    func testChatLocationGrantSupportsNearbyThenRouteAndDoesNotAskAgain() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var authorized = false
        var prompts = 0
        fixture.agent.nearbyLocationAuthorized = { authorized }
        fixture.agent.requestNearbyPermission = {
            prompts += 1
            authorized = true
            return .authorizedWhenInUse
        }
        let place = Self.venue(1499, "Canal Bakery")
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "Canal Bakery is a six-minute walk.",
                               places: [Self.backendPlace("exp_osm_1499", name: place.name, latitude: place.lat, longitude: place.lon)],
                               onTurn: { sent.append($0) })
        fixture.store.nextTurnUsesCurrentLocation = true
        await fixture.store.send(text: "找家烘焙店，规划步行路线")
        XCTAssertFalse(fixture.store.nextTurnUsesCurrentLocation)
        XCTAssertEqual(fixture.store.entries.first?.usesCurrentLocation, true)
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .consent)
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(sent.isEmpty, "A turn that still needs consent never reaches the backend")

        await fixture.store.provideNearbyLocation(turnID: turnID)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1499"])
        let first = try XCTUnwrap(sent.last)
        XCTAssertTrue(first.context.usesCurrentLocation)
        XCTAssertEqual(first.context.location?.latitude, EvaluationFixture.current.latitude)
        XCTAssertEqual(first.context.location?.longitude, EvaluationFixture.current.longitude)
        XCTAssertFalse(first.context.deviceTools.contains("get_current_location"),
                       "A turn that already carries the position does not offer the position tool")

        await fixture.store.send(text: "从我这里出发，找家烘焙店再走过去")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1499"])
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent[1].context.usesCurrentLocation)
        XCTAssertTrue(try fixture.checkpoints().isEmpty, "The device no longer journals backend tool calls")
    }

    func testChatLocationGrantExpiresAfterTwoHoursWithoutExtendingOnReuse() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let grantedAt = ContinuousClock.now
        var now = grantedAt
        fixture.agent.nearbyGrantNow = { now }
        fixture.store.invalidateForegroundNearbySearch()

        let cafe = Self.venue(1497, "Canal Cafe", amenity: "cafe")
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_1497", name: cafe.name, latitude: cafe.lat, longitude: cafe.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "附近有什么咖啡馆？")
        let initialID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: initialID)?.state, .consent)
        await fixture.store.provideNearbyLocation(turnID: initialID)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1497"])

        now = grantedAt.advanced(by: .seconds(119 * 60))
        await fixture.store.send(text: "我附近还有咖啡馆吗？")
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1497"])

        now = grantedAt.advanced(by: .seconds(120 * 60))
        await fixture.store.send(text: "周边有其他咖啡馆吗？")
        let latestID = try XCTUnwrap(fixture.store.entries.last(where: { $0.role == .user })?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: latestID)?.state, .consent)
        XCTAssertEqual(sent.count, 2, "The expired grant stops the turn before the backend")
    }

    func testBackendCannotAcquireLocationForAnUnscopedTurnEvenWithSystemPermission() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.store.invalidateForegroundNearbySearch()
        fixture.agent.nearbyLocationAuthorized = { true }
        fixture.agent.requestNearbyPermission = { XCTFail("No implicit permission prompt"); return .denied }
        fixture.agent.currentNearbyFix = { XCTFail("A backend request cannot read GPS"); return nil }
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "请选择起点。", onTurn: { sent.append($0) })

        await fixture.store.send(text: "怎么去东京站？")
        let request = try XCTUnwrap(sent.first)
        XCTAssertNil(request.context.location)
        XCTAssertFalse(request.context.usesCurrentLocation)
        XCTAssertFalse(request.context.deviceTools.contains("get_current_location"))
        let pending = CompanionRun.PendingTool(callID: "location", name: "get_current_location", arguments: .object([:]))
        let denied = await fixture.agent.executeDeviceTool(pending, for: request)
        XCTAssertEqual(denied["status"], .string("denied"))
        XCTAssertNil(denied["latitude"])
        XCTAssertNil(denied["longitude"])
        XCTAssertNil(fixture.store.nearbyLocationPreview)
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
        XCTAssertEqual(fixture.store.entries.first?.id, request.messageID)
    }

    func testBackendRouteCanOnlyUseThisTurnsAuthorizedFrozenOrigin() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "正在规划步行路线。", onTurn: { sent.append($0) })
        fixture.store.nextTurnUsesCurrentLocation = true
        await fixture.store.send(text: "从我这里出发，走路去东京站")
        let request = try XCTUnwrap(sent.first)
        fixture.agent.currentNearbyFix = { XCTFail("A route must not sample the location again"); return nil }
        let origin = try XCTUnwrap(fixture.agent.authorizedRouteFix(for: request))
        XCTAssertEqual(origin.latitude, EvaluationFixture.current.latitude)
        XCTAssertEqual(origin.longitude, EvaluationFixture.current.longitude)
        let unrelated = CompanionTurnRequest(messageID: UUID(), text: request.text, context: request.context)
        XCTAssertNil(fixture.agent.authorizedRouteFix(for: unrelated))
        fixture.agent.nearbyLocationAuthorized = { false }
        XCTAssertNil(fixture.agent.authorizedRouteFix(for: request))
        fixture.agent.nearbyLocationAuthorized = { true }
        fixture.agent.invalidateForegroundNearbySearch()
        XCTAssertNil(fixture.agent.authorizedRouteFix(for: request))
    }

    func testChatLocationRetriesTheSameMessageAfterNoFix() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.nearbyFixWait = .milliseconds(30)
        fixture.agent.currentNearbyFix = { nil }
        var refreshes = 0
        fixture.agent.requestFreshNearbyFix = { refreshes += 1 }
        await fixture.store.send(text: "周边有没有面包店？")
        let reply = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(reply.locationProblem, .unavailable)
        XCTAssertEqual(refreshes, 1)
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
        fixture.agent.currentNearbyFix = { fixture.fix() }
        let bakery = Self.venue(1498, "Canal Bakery")
        fixture.installBackend(reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_1498", name: bakery.name, latitude: bakery.lat, longitude: bakery.lon)])
        await fixture.store.retryLocation(replyID: reply.id)
        XCTAssertEqual(fixture.store.entries.count, 2)
        XCTAssertEqual(fixture.store.entries.last?.id, reply.id)
        XCTAssertNil(fixture.store.entries.last?.locationProblem)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1498"])
    }

    func testChatLocationDenialOffersSettingsWithoutReadingPosition() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.nearbyLocationAuthorized = { false }
        fixture.agent.requestNearbyPermission = { .denied }
        fixture.agent.currentNearbyFix = { XCTFail("Denied location cannot be read"); return nil }
        await fixture.store.send(text: "从我这里出发，走路去东京站")
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .consent)
        await fixture.store.provideNearbyLocation(turnID: turnID)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .denied)
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
    }

    func testNearbyCardSurvivesReloadAndSearchWaitsForTheActualFix() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var authorized = false
        var availableFix: CompanionNearbySearch.Fix?
        var permissionCalls = 0
        var fixReads = 0
        let locating = expectation(description: "Starts device fix acquisition")
        fixture.agent.nearbyLocationAuthorized = { authorized }
        fixture.agent.currentNearbyFix = { fixReads += 1; return availableFix }
        fixture.agent.requestNearbyPermission = {
            permissionCalls += 1
            authorized = true
            return .authorizedWhenInUse
        }
        fixture.agent.requestFreshNearbyFix = { locating.fulfill() }
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "80 元以内、步行 8 分钟的三个地方。",
                               places: [Self.backendPlace("exp_osm_1501", name: "One", latitude: 38.72, longitude: -9.13),
                                        Self.backendPlace("exp_osm_1502", name: "Two", latitude: 38.73, longitude: -9.12),
                                        Self.backendPlace("exp_osm_1503", name: "Three", latitude: 38.74, longitude: -9.11)],
                               onTurn: { sent.append($0) })
        let original = "附近有什么适合一个人吃饭的地方？人均 80 元以内，最好走路 15 分钟能到。"
        await fixture.store.send(text: original)
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .consent)
        XCTAssertEqual(permissionCalls, 0)
        XCTAssertEqual(fixReads, 0)
        XCTAssertTrue(sent.isEmpty)

        let reloaded = CompanionHomeStore(url: fixture.url)
        reloaded.configure(agent: fixture.agent)
        XCTAssertEqual(reloaded.nearbyRequest(for: turnID)?.state, .consent)
        let action = Task { await reloaded.provideNearbyLocation(turnID: turnID) }
        await fulfillment(of: [locating], timeout: 3)
        XCTAssertEqual(sent.count, 0)
        XCTAssertEqual(reloaded.workingProgress, .locating)
        await reloaded.provideNearbyLocation(turnID: turnID)
        availableFix = fixture.fix()
        await action.value

        XCTAssertEqual(permissionCalls, 1)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(reloaded.entries.count, 2)
        XCTAssertEqual(reloaded.entries.first?.text, original)
        XCTAssertEqual(reloaded.entries.last?.replyToID, turnID)
        XCTAssertEqual(reloaded.entries.last?.mapPlaceIDs, ["exp_osm_1501", "exp_osm_1502", "exp_osm_1503"])
        XCTAssertTrue(reloaded.entries.last?.text.contains("80") == true)
        XCTAssertTrue(reloaded.entries.last?.text.contains("8") == true)
        let history = try String(contentsOf: fixture.url, encoding: .utf8)
        XCTAssertFalse(history.contains(String(EvaluationFixture.current.longitude)))
    }

    func testSystemPermissionAloneDoesNotAuthorizeAnImplicitNearbyTask() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.invalidateForegroundNearbySearch()
        var fixReads = 0
        fixture.agent.currentNearbyFix = { fixReads += 1; return fixture.fix() }
        fixture.agent.requestNearbyPermission = { XCTFail("Already-authorized OS must not be prompted"); return nil }
        fixture.agent.researchResponder = { _, _ in XCTFail("Nearby must not consult research location hints"); return nil }
        let cafe = Self.venue(1510, "Canal Cafe", amenity: "cafe")
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_1510", name: cafe.name, latitude: cafe.lat, longitude: cafe.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "附近有什么咖啡馆？")
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .consent)
        XCTAssertEqual(fixReads, 0)
        XCTAssertEqual(sent.count, 0)

        await fixture.store.provideNearbyLocation(turnID: turnID)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1510"])
        await fixture.store.send(text: "附近还有什么咖啡馆？")
        XCTAssertEqual(sent.count, 2)
        XCTAssertNil(fixture.store.entries.last(where: { $0.role == .user })?.nearbyRequest)
        fixture.agent.invalidateForegroundNearbySearch()
        let readsBeforeNewTask = fixReads
        await fixture.store.send(text: "附近还有什么咖啡馆？")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
        XCTAssertEqual(fixReads, readsBeforeNewTask)
        XCTAssertEqual(sent.count, 2)
    }

    func testDeniedNearbySearchAcceptsNamedAreaWithoutReadingDeviceLocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var prompts = 0
        fixture.agent.nearbyLocationAuthorized = { false }
        fixture.agent.requestNearbyPermission = { prompts += 1; return .denied }
        fixture.agent.currentNearbyFix = { XCTFail("Manual area attempted to read location"); return nil }
        fixture.agent.requestFreshNearbyFix = { XCTFail("Manual area attempted to request location") }
        fixture.agent.resolveNearbyArea = { name in
            XCTAssertEqual(name, "静安寺")
            return .init(latitude: EvaluationFixture.selected.latitude, longitude: EvaluationFixture.selected.longitude,
                         expiresAt: Date().addingTimeInterval(60), isApproximate: false)
        }
        let kitchen = Self.venue(1511, "Temple Kitchen", near: EvaluationFixture.selected)
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "以你指定的 静安寺 为中心查询。",
                               places: [Self.backendPlace("exp_osm_1511", name: kitchen.name, latitude: kitchen.lat, longitude: kitchen.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "附近有什么好吃的？")
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        await fixture.store.provideNearbyLocation(turnID: turnID)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .denied)
        await fixture.store.send(text: "就在静安寺附近找")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(fixture.store.entries.count, 2)
        XCTAssertEqual(fixture.store.entries.last?.replyToID, turnID)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1511"])
        XCTAssertTrue(fixture.store.entries.last?.text.contains("静安寺") == true)
        let request = try XCTUnwrap(sent.last)
        XCTAssertFalse(request.context.usesCurrentLocation)
        XCTAssertNil(request.context.location)
        XCTAssertFalse(request.context.deviceTools.contains("get_current_location"))
        XCTAssertEqual(request.context.searchArea?.name, "静安寺")
        XCTAssertEqual(request.context.searchArea?.latitude, EvaluationFixture.selected.latitude)
        XCTAssertEqual(request.context.searchArea?.longitude, EvaluationFixture.selected.longitude)
        XCTAssertNil(fixture.agent.authorizedRouteFix(for: request))
    }

    func testCancelledNearbyRequestIgnoresLatePermissionResult() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var authorized = false
        var finishPermission: CheckedContinuation<CLAuthorizationStatus?, Never>?
        let prompting = expectation(description: "Permission request in flight")
        fixture.agent.nearbyLocationAuthorized = { authorized }
        fixture.agent.requestNearbyPermission = {
            await withCheckedContinuation {
                finishPermission = $0
                prompting.fulfill()
            }
        }
        fixture.agent.currentNearbyFix = { XCTFail("Cancelled turn read location"); return nil }
        await fixture.store.send(text: "附近有什么好吃的？")
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        let action = Task { await fixture.store.provideNearbyLocation(turnID: turnID) }
        await fulfillment(of: [prompting], timeout: 3)
        await fixture.store.send(text: "取消")
        authorized = true
        try XCTUnwrap(finishPermission).resume(returning: .authorizedWhenInUse)
        await action.value
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .cancelled)
        XCTAssertEqual(fixture.store.entries.count, 1)
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
    }

    func testFootprintDayUsesLocalHarnessAndKeepsVisitNamesOutOfTransport() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.currentNearbyFix = { XCTFail("A saved-footprint query must not acquire GPS"); return nil }
        fixture.agent.nearbyLocationAuthorized = { XCTFail("Saved records do not use current location permission"); return false }
        fixture.agent.savedVisits = { day in
            let input = try XCTUnwrap(fixture.store.entries.last)
            XCTAssertEqual(day, Calendar.current.dateInterval(of: .day, for: input.createdAt))
            XCTAssertEqual(try fixture.checkpoints().map(\.state), [.started])
            let at = FootprintEntry.timestamp(day.start.addingTimeInterval(3_600))
            return [
                .init(kind: .visit, at: at, end: at + 1_800_000,
                      latitude: 38.7212345, longitude: -9.1398765, label: "Garden library"),
                .init(kind: .visit, at: at + 3_600_000, district: "Garden district"),
                .init(kind: .visit, at: at + 7_200_000, latitude: 38.7223, longitude: -9.1393, accuracy: 30),
                .init(kind: .visit, at: at + 8_400_000, latitude: 38.7223, longitude: -9.1393, accuracy: 800),
                .init(kind: .point, at: at, label: "Passing point"),
                .init(kind: .visit, at: at - 7_200_000, end: at - 3_600_001, label: "Yesterday only")
            ]
        }

        #if targetEnvironment(macCatalyst)
        fixture.store.selectedLocalAgent = .codex
        #endif
        await fixture.store.send(text: "我今天去了哪里？")
        let answer = try XCTUnwrap(fixture.store.entries.last)
        #if targetEnvironment(macCatalyst)
        XCTAssertNil(answer.agentLoop)
        fixture.store.selectedLocalAgent = nil
        #endif
        XCTAssertEqual(answer.status, .delivered)
        XCTAssertEqual(answer.containsPrivateFootprints, true)
        XCTAssertTrue(answer.text.contains("Garden library"))
        XCTAssertTrue(answer.text.contains("01:00–01:30"))
        XCTAssertTrue(answer.text.contains("30分钟") || answer.text.contains("30 分钟"))
        XCTAssertEqual(answer.footprintReplay?.window, Calendar.current.dateInterval(of: .day, for: answer.createdAt))
        XCTAssertNil(answer.redactingPrivateFootprints.footprintReplay)
        XCTAssertTrue(answer.text.contains("Garden district"))
        XCTAssertEqual(answer.text.components(separatedBy: "Lisbon一带").count, 2)
        XCTAssertTrue(answer.text.contains("未命名停留点"))
        XCTAssertTrue(answer.text.contains("离开时间未记录"))
        XCTAssertFalse(answer.text.contains("Yesterday only"))
        XCTAssertFalse(answer.text.contains("Passing point"))
        XCTAssertFalse(answer.text.contains("38.7212345"))
        XCTAssertTrue(CompanionWorkspaceTurn.snapshot(fixture.store.entries, placeForID: { _ in nil }).isEmpty)
        let checkpoints = try fixture.checkpoints()
        XCTAssertEqual(checkpoints.map(\.name), ["get_footprint_day"])
        XCTAssertEqual(checkpoints.map(\.state), [.completed])
        XCTAssertFalse(try fixture.resultJSON().contains("Garden library"))
        XCTAssertFalse(try fixture.resultJSON().contains("Lisbon"))

        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "你好！", onTurn: { sent.append($0) })
        await fixture.store.send(text: "你好")
        XCTAssertEqual(fixture.store.entries.last?.text, "你好！")
        let request = try XCTUnwrap(sent.last)
        XCTAssertFalse(request.text.contains("Garden library"))
        XCTAssertFalse(request.text.contains("Lisbon"))
        XCTAssertFalse(request.context.deviceTools.contains("get_footprint_day"))
    }

    func testFootprintDayIntentUsesNaturalLanguageAndTheDeviceCalendar() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let sent = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T17:20:00Z"))
        let expected = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T16:00:00Z"))
        for question in ["我今天去了哪里？", "今天我都去了哪些地方？", "查一下我今天的足迹", "我今天在哪儿待过？",
                         "Show me my footprints today.", "What places have I visited today?",
                         "回放 2026-12-03 的轨迹", "2026-12-03 我去了哪里，分别待了多久？",
                         "Show my recorded route on 2026-12-03."] {
            let intent = try XCTUnwrap(CompanionFootprintDay.intent(for: question), question)
            XCTAssertEqual(intent.query(at: sent, timeZone: zone)?.window.start, expected)
        }
        let invalid = try XCTUnwrap(CompanionFootprintDay.intent(for: "查看 2026-02-30 的足迹"))
        XCTAssertNil(invalid.query(at: sent, timeZone: zone))
        let recent = try XCTUnwrap(CompanionFootprintDay.intent(for: "我最近去过哪些地方")?.query(at: sent, timeZone: zone))
        XCTAssertEqual(recent.window.start, ISO8601DateFormatter().date(from: "2026-11-26T16:00:00Z"))
        XCTAssertEqual(recent.window.end, ISO8601DateFormatter().date(from: "2026-12-03T16:00:00Z"))
        XCTAssertEqual(recent.toolName, "get_recent_footprint_visits")
        for question in ["最近五天去了哪里", "过去5天我去过哪些地方", "Where did I go in the last 5 days?"] {
            let fiveDays = try XCTUnwrap(CompanionFootprintDay.intent(for: question)?.query(at: sent, timeZone: zone), question)
            XCTAssertEqual(fiveDays.window.start, ISO8601DateFormatter().date(from: "2026-11-28T16:00:00Z"))
            XCTAssertEqual(fiveDays.window.end, recent.window.end)
        }
        for question in ["我昨天去了那里", "昨天我都去哪儿了？", "查一下我昨天去了哪裡"] {
            let yesterday = try XCTUnwrap(CompanionFootprintDay.intent(for: question)?.query(at: sent, timeZone: zone), question)
            XCTAssertEqual(yesterday.window.start, ISO8601DateFormatter().date(from: "2026-12-01T16:00:00Z"))
        }
        for question in ["你好", "我现在在哪里？", "我今天想去哪里？", "查一下我的记录",
                         "他说：我今天去了哪里？", "我今天去了哪里？把足迹发给同伴。"] {
            XCTAssertNil(CompanionFootprintDay.intent(for: question), question)
        }
    }

    func testFootprintDayDiscardsResultsWhenSavedVisitScopeChanges() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let started = expectation(description: "Saved visit read owns the original scope")
        var resume: CheckedContinuation<[FootprintEntry], Never>?
        var scope: CompanionVisitEvidenceScope? = EvaluationFixture.footprintLease
        fixture.agent.savedVisitScope = { scope }
        fixture.agent.savedVisits = { _ in
            await withCheckedContinuation {
                resume = $0
                started.fulfill()
            }
        }
        let request = Task { await fixture.store.send(text: "我今天去了哪里？") }
        await fulfillment(of: [started], timeout: 5)
        scope = nil
        let read = try XCTUnwrap(resume)
        read.resume(returning: [.init(kind: .visit, at: 1, end: 2, label: "Earlier scope")])
        await request.value

        XCTAssertEqual(fixture.store.entries.last?.status, .failed)
        XCTAssertFalse(fixture.store.entries.contains { $0.role == .companion })
        XCTAssertNil(try fixture.checkpoints().first?.resultJSON)

        let original = try XCTUnwrap(fixture.store.entries.last)
        scope = EvaluationFixture.footprintLease
        fixture.agent.savedVisits = { day in
            XCTAssertEqual(day, Calendar.current.dateInterval(of: .day, for: original.createdAt))
            return [.init(kind: .visit, at: FootprintEntry.timestamp(day.start), label: "Restored library")]
        }
        await fixture.store.retry(id: original.id)

        XCTAssertEqual(fixture.store.entries.last?.status, .delivered)
        XCTAssertTrue(fixture.store.entries.last?.text.contains("Restored library") == true)
        XCTAssertFalse(fixture.store.entries.last?.text.contains("Earlier scope") == true)
        XCTAssertFalse(try fixture.resultJSON().contains("Restored library"))
    }

    func testFootprintDayDistinguishesEmptyAndUnavailable() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.savedVisits = { day in
            let input = try XCTUnwrap(fixture.store.entries.last)
            let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: input.createdAt))
            XCTAssertEqual(day, Calendar.current.dateInterval(of: .day, for: yesterday))
            return []
        }
        await fixture.store.send(text: "Where did I go yesterday?")
        XCTAssertTrue(fixture.store.entries.last?.text.contains("no saved stops") == true)
        fixture.agent.savedVisitScope = { nil }
        fixture.agent.savedVisits = { _ in
            XCTFail("No footprint source is available")
            return []
        }
        await fixture.store.send(text: "Where did I go today?")
        XCTAssertTrue(fixture.store.entries.last?.text.contains("couldn’t read") == true)
        XCTAssertFalse(fixture.store.entries.last?.text.contains("permission") == true)
    }

    func testEvalX01NamedWalkingOriginNeverUsesGPSOrFootprints() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("The traveler named a different starting point"); return nil }
        fixture.agent.nearbyFootprintEvidenceScope = { XCTFail("Do not admit private evidence for a named map origin"); return nil }
        fixture.agent.nearbyYesterdayVisits = { _ in XCTFail("Do not read footprints for the named map origin"); return [] }
        for query in ["昨天没去过、从东京站步行十五分钟内的咖啡馆",
                      "Cafes I didn't visit yesterday within a 15 minute walk of Tokyo Station"] {
            await fixture.store.send(text: query)
            XCTAssertEqual(fixture.store.entries.last?.requestsSearchArea, true)
            XCTAssertTrue(fixture.store.entries.last?.mapPlaceIDs.isEmpty == true)
            XCTAssertTrue(try fixture.checkpoints().isEmpty)
        }
    }

    func testEvalN01CurrentLocationGroundsAnOpenableCard() async throws {
        let place = Self.venue(101, "Canal Noodle House")
        let fixture = EvaluationFixture(seed: [AIService.skeletonExperience(from: place, cityCode: "NYC")])
        defer { fixture.cleanUp() }
        var locationReads = 0
        fixture.agent.currentNearbyFix = {
            locationReads += 1
            return fixture.fix()
        }
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_101", name: place.name, latitude: place.lat, longitude: place.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "周边有什么好吃的？")

        let request = try XCTUnwrap(sent.last)
        XCTAssertEqual(request.context.location?.latitude, EvaluationFixture.current.latitude)
        XCTAssertEqual(request.context.location?.longitude, EvaluationFixture.current.longitude)
        XCTAssertTrue(request.context.usesCurrentLocation)
        let card = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(card.mapPlaceIDs, ["exp_osm_101"])
        let persisted = try String(contentsOf: fixture.url, encoding: .utf8)
        XCTAssertFalse(persisted.contains(String(EvaluationFixture.current.latitude)))
        fixture.map.openMessageResults(card.mapPlaceIDs, selectedID: "exp_osm_101")
        XCTAssertEqual(fixture.map.selectedExperience?.title, place.name)
    }

    func testEvalN02MapRequestUsesSelectedAreaWithoutReadingLocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("A map-only request must not read a device fix"); return nil }
        fixture.agent.nearbyLocationAuthorized = { XCTFail("A map-only request must not read permissions"); return false }
        fixture.agent.requestFreshNearbyFix = { XCTFail("A map-only request must not start a location read") }
        let kitchen = Self.venue(102, "Harbor Kitchen", near: EvaluationFixture.selected)
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "Harbor Kitchen is in the map area.",
                               places: [Self.backendPlace("exp_osm_102", name: kitchen.name, latitude: kitchen.lat, longitude: kitchen.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "地图上那片附近有什么好吃的？")

        let request = try XCTUnwrap(sent.last)
        XCTAssertNil(request.context.location)
        XCTAssertFalse(request.context.usesCurrentLocation)
        XCTAssertFalse(request.context.deviceTools.contains("get_current_location"))
        let route = CompanionRun.PendingTool(callID: "route", name: "plan_route",
                                             arguments: .object(["destination": .string("Harbor Kitchen")]))
        let answer = await fixture.agent.executeDeviceTool(route, for: request)
        XCTAssertEqual(answer["error"], .string("route_unavailable"))
        // A map-area question searches the viewport the map shows, not the
        // center of the selected city.
        XCTAssertEqual(request.context.searchArea?.latitude, EvaluationFixture.selected.latitude)
        XCTAssertEqual(request.context.searchArea?.longitude, EvaluationFixture.selected.longitude)
        XCTAssertFalse(request.context.searchArea?.name.isEmpty ?? true)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_102"])
        XCTAssertFalse(try String(contentsOf: fixture.url, encoding: .utf8).contains(String(EvaluationFixture.selected.latitude)))
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
    }

    func testEvalN03DeniedStaleAndReducedKeepTheirOwnScope() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_103", name: "Canal Bakery", latitude: 38.72, longitude: -9.13)],
                               onTurn: { sent.append($0) })
        fixture.agent.nearbyLocationAuthorized = { false }
        await fixture.store.send(text: "周边有什么烘焙店？")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
        XCTAssertTrue(sent.isEmpty)
        fixture.agent.nearbyLocationAuthorized = { true }
        XCTAssertTrue(fixture.agent.grantNearbyLocationForCurrentSession())
        fixture.agent.currentNearbyFix = { fixture.fix(expiresAt: .distantPast) }
        fixture.agent.requestFreshNearbyFix = {}
        await fixture.store.send(text: "周边有什么好吃的？")
        XCTAssertEqual(fixture.store.entries.last?.requestsSearchArea, true)
        XCTAssertTrue(sent.isEmpty)
        fixture.agent.currentNearbyFix = { fixture.fix(approximate: true, horizontalAccuracy: 4_250.1) }
        await fixture.store.send(text: "周边有什么好吃的？")
        let reply = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(reply.mapPlaceIDs, ["exp_osm_103"])
        let request = try XCTUnwrap(sent.last)
        XCTAssertEqual(request.context.location?.approximate, true)
        XCTAssertEqual(request.context.location?.accuracy, 4_250.1)
    }

    func testEvalN07DeliveredCardReopensAfterReloadWithoutNewCalls() async throws {
        let venueDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("nearby-venues-\(UUID())")
        try FileManager.default.createDirectory(at: venueDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: venueDirectory) }
        let venueURL = venueDirectory.appendingPathComponent("venues.sqlite")
        let configuration = ModelConfiguration(url: venueURL, cloudKitDatabase: .none)
        let originalContainer = try ModelContainer(for: ExperienceRecord.self, configurations: configuration)
        let place = Self.venue(107, "Canal Noodle House")
        let venue = AIService.skeletonExperience(from: place, cityCode: "NYC")
        let fixture = EvaluationFixture(container: originalContainer, seed: [venue])
        defer { fixture.cleanUp() }
        // A reload reads the venue from the store, so the record this search
        // produced has to be in that store — not only in the first service's
        // memory — or the reopened map has nothing to select.
        XCTAssertGreaterThan(fixture.experiences.appendGenerated([venue]), 0,
                             "The venue a delivered card names must survive a reload")
        var backendCalls = 0
        fixture.installBackend(reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_107", name: place.name, latitude: place.lat, longitude: place.lon)],
                               onTurn: { _ in backendCalls += 1 })
        await fixture.store.send(text: "周边有什么好吃的？")
        let originMessage = try XCTUnwrap(fixture.store.entries.last)
        let question = try XCTUnwrap(originMessage.replyToID)

        let reopenedStore = CompanionHomeStore(url: fixture.url)
        let reopenedContainer = try ModelContainer(for: ExperienceRecord.self, configurations: configuration)
        let reopenedExperiences = ExperienceService(repository: .init(context: ModelContext(reopenedContainer), preferences: nil))
        let reopenedMap = MapViewModel(locationService: LocationService(), experienceService: reopenedExperiences,
            aiService: AIService(useSharedCache: false), preferences: fixture.preferences)
        let offlineAgent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: reopenedExperiences)
        offlineAgent.currentNearbyFix = { XCTFail("A delivered card must not read GPS"); return nil }
        offlineAgent.requestFreshNearbyFix = { XCTFail("A delivered card must not request GPS") }
        offlineAgent.backendTurn = { _, _ in
            XCTFail("Persisted cards must not contact the backend")
            throw URLError(.notConnectedToInternet)
        }
        reopenedStore.configure(agent: offlineAgent)
        let turn = AgentTurnIdentity(session: reopenedStore.agentSession, turnID: question)
        for _ in 0..<2 {
            await reopenedStore.retry(id: question)
            XCTAssertTrue(reopenedStore.toolBatches(for: turn).flatMap(\.calls).isEmpty)
            let message = try XCTUnwrap(reopenedStore.entries.last)
            XCTAssertEqual(message.id, originMessage.id)
            XCTAssertTrue(reopenedStore.captureMapSource(messageID: message.id, experienceIDs: message.mapPlaceIDs))
            reopenedMap.openMessageResults(message.mapPlaceIDs, selectedID: "exp_osm_107")
            XCTAssertEqual(reopenedMap.selectedExperience?.id, "exp_osm_107")
            XCTAssertEqual(reopenedMap.selectedExperience?.title, "Canal Noodle House")
        }
        XCTAssertEqual(backendCalls, 1)
    }

    func testNearbyCardShowsCandidatesBeforeRoutingAndRecalculatesInPlace() async throws {
        let first = Self.venue(1491, "Canal Cafe", amenity: "cafe")
        let second = Self.venue(1492, "Harbor Cafe", amenity: "cafe")
        let fixture = EvaluationFixture(seed: [AIService.skeletonExperience(from: first, cityCode: "NYC"),
                                               AIService.skeletonExperience(from: second, cityCode: "NYC")])
        defer { fixture.cleanUp() }
        var routedIDs: [String] = []
        fixture.agent.routeFromCurrentLocation = { _, request, _ in
            let stop = try XCTUnwrap(request.stops.first)
            routedIDs.append(stop)
            let live = try XCTUnwrap(fixture.store.liveNearbyCard)
            XCTAssertEqual(live.candidates.count, 2)
            XCTAssertEqual(live.phase, .routing)
            XCTAssertNil(live.route)
            return .init(status: .ok, mode: "walk", legs: [
                .init(destination: stop == "exp_osm_1491" ? first.name : second.name,
                      meters: stop == "exp_osm_1491" ? 280 : 510, seconds: 300)
            ])
        }
        fixture.installBackend(reply: "Here are some nearby cafes.",
                               places: [Self.backendPlace("exp_osm_1491", name: "Canal Cafe", latitude: first.lat, longitude: first.lon),
                                        Self.backendPlace("exp_osm_1492", name: "Harbor Cafe", latitude: second.lat, longitude: second.lon)],
                               route: .object(["distance_m": .number(280), "duration_s": .number(300), "mode": .string("walk")]),
                               placeOrigin: "authorized_location")
        await fixture.store.send(text: "从我这里出发，找家咖啡馆。")
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        let original = try XCTUnwrap(fixture.store.nearbyCard(for: turnID))
        XCTAssertEqual(original.phase, .ready)
        XCTAssertEqual(original.route?.meters, 280)
        XCTAssertEqual(original.candidates.map(\.id), ["exp_osm_1491", "exp_osm_1492"])
        let responseID = try XCTUnwrap(fixture.store.entries.last?.id)
        await fixture.store.replanNearbyRoute(turnID: turnID, placeID: "exp_osm_1492")
        let updated = try XCTUnwrap(fixture.store.nearbyCard(for: turnID))
        XCTAssertEqual(updated.id, original.id)
        XCTAssertEqual(updated.selectedPlaceID, "exp_osm_1492")
        XCTAssertEqual(updated.route?.meters, 510)
        XCTAssertEqual(fixture.store.entries.last?.id, responseID)
        XCTAssertEqual(fixture.store.entries.count, 2)
        XCTAssertEqual(routedIDs, ["exp_osm_1492"])
        let restored = CompanionHomeStore(url: fixture.url)
        XCTAssertEqual(restored.nearbyCard(for: turnID), updated)
    }

    func testNearbyFoodUsesDeviceScopeWithoutExposingCoordinates() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("companion-nearby-\(UUID())/v1.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = CompanionHomeStore(url: url)
        let venue = try XCTUnwrap(ExperienceService.hardcodedSeed.first)
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        store.configure(searchArea: { .init(name: "Singapore", latitude: 1.35, longitude: 103.82) })
        store.configure(agent: agent)
        agent.nearbyLocationAuthorized = { true }
        XCTAssertTrue(agent.grantNearbyLocationForCurrentSession())
        agent.currentNearbyFix = { .init(latitude: 39.0123456, longitude: 116.0765432, expiresAt: Date().addingTimeInterval(60), isApproximate: true) }
        var sent: [CompanionTurnRequest] = []
        agent.backendTurn = { request, conversationID in
            sent.append(request)
            return CompanionRun(id: "run-1", conversationID: conversationID.uuidString, messageID: request.messageID.uuidString,
                                status: .completed, phase: .finished, toolCalls: nil, error: nil,
                                result: .init(reply: "Nearby candidate", toolCalls: nil, sources: nil,
                                              cards: .init(places: [CompanionRun.Cards.Place(
                                                id: venue.id, name: venue.shortName, category: nil,
                                                latitude: 39.0123456, longitude: 116.0765432,
                                                distanceMeters: nil, address: nil, mapsURL: nil)],
                                                           placeOrigin: "authorized_location", route: nil)),
                                pendingTool: nil)
        }
        await store.send(text: "周边有什么好吃的？")
        XCTAssertEqual(store.entries.last?.mapPlaceIDs, [venue.id])
        let request = try XCTUnwrap(sent.last)
        XCTAssertEqual(request.context.location?.latitude, 39.0123456)
        XCTAssertEqual(request.context.location?.approximate, true)
        XCTAssertFalse(request.text.contains("39.0123456"))
        XCTAssertFalse(request.text.contains("116.0765432"))
        XCTAssertFalse(request.text.contains("Singapore"))
        let persisted = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(persisted.contains("39.0123456"))
        XCTAssertFalse(persisted.contains("116.0765432"))
        XCTAssertEqual(CompanionHomeStore(url: url).entries.last?.mapPlaceIDs, [venue.id])
    }

    func testMissingOrStaleForegroundFixOffersMapWithoutCallingModel() async throws {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        agent.conversationID = { UUID() }
        agent.backendTurn = { _, _ in
            XCTFail("A missing foreground fix cannot silently become a map or model lookup")
            throw CancellationError()
        }
        agent.nearbyLocationAuthorized = { false }
        let denied = try await agent.respond(to: [.init(role: .user, text: "周边有什么好吃的")])
        XCTAssertEqual(denied.nearbyRequestState, .consent)
        agent.nearbyLocationAuthorized = { true }
        XCTAssertTrue(agent.grantNearbyLocationForCurrentSession())
        agent.requestFreshNearbyFix = {}
        agent.currentNearbyFix = { .init(latitude: 30, longitude: 113, expiresAt: Date.distantPast, isApproximate: false) }
        let stale = try await agent.respond(to: [.init(role: .user, text: "我附近有咖啡馆吗")])
        XCTAssertTrue(stale.requestsSearchArea)
    }

    func testCurrentPlaceScopeIsOneTurnAndCutsUnrelatedLocalRecords() async throws {
        let experiences = Array(ExperienceService.hardcodedSeed.prefix(2))
        let selected = try XCTUnwrap(experiences.first)
        let scope = CompanionHomePlaceScope(experienceID: selected.id, name: selected.shortName, cityCode: selected.location.cityCode,
                                            latitude: selected.location.coordinates[1], longitude: selected.location.coordinates[0])
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: experiences))
        agent.conversationID = { UUID() }
        var sent: [CompanionTurnRequest] = []
        agent.backendTurn = { request, _ in
            sent.append(request)
            return CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: request.messageID.uuidString,
                                status: .completed, phase: .finished, toolCalls: nil, error: nil,
                                result: .init(reply: "Acknowledged", toolCalls: nil, sources: nil, cards: nil),
                                pendingTool: nil)
        }
        let scoped = CompanionHomeEntry(role: .user, text: "这家适合读书吗？", placeScope: scope)
        _ = try await agent.respond(to: [scoped])
        _ = try await agent.respond(to: [scoped, .init(role: .companion, text: "资料待核实", status: .delivered), .init(role: .user, text: "换个话题")])
        XCTAssertEqual(sent.count, 2)
        let current = try XCTUnwrap(sent.first?.context.placeScope)
        XCTAssertEqual(current.name, scope.name)
        XCTAssertEqual(current.latitude, scope.latitude)
        XCTAssertEqual(current.longitude, scope.longitude)
        XCTAssertNil(sent.last?.context.placeScope, "A place scope belongs to one turn only")
        XCTAssertNil(sent.last?.context.searchArea)
        XCTAssertEqual(sent.last?.text, "换个话题")
        if experiences.count == 2 {
            XCTAssertFalse(sent[0].text.contains(experiences[1].id),
                           "A place-scoped question must not carry unrelated local venue records")
        }
    }

    func testFrozenAreaScopeOverridesLaterMapSelectionForThisRequest() async throws {
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        agent.conversationID = { UUID() }
        var liveMapReads = 0
        agent.searchArea = {
            liveMapReads += 1
            return .init(name: "Singapore", latitude: 1.35, longitude: 103.82)
        }
        let area = CompanionHomeAreaScope(area: .init(name: "Tokyo", latitude: 35.7, longitude: 139.7), query: "bookstores", category: "work",
                                          experienceIDs: [], latitudeDelta: 0.02, longitudeDelta: 0.02)
        var sent: [CompanionTurnRequest] = []
        agent.backendTurn = { request, _ in
            sent.append(request)
            return CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: request.messageID.uuidString,
                                status: .completed, phase: .finished, toolCalls: nil, error: nil,
                                result: .init(reply: "I will use the area you asked about", toolCalls: nil, sources: nil, cards: nil),
                                pendingTool: nil)
        }
        _ = try await agent.respond(to: [.init(role: .user, text: "就这片区域", searchArea: area)])
        XCTAssertEqual(liveMapReads, 0, "A queued question owns its frozen area, even if the live map moved")
        let frozen = try XCTUnwrap(sent.first?.context.searchArea)
        XCTAssertEqual(frozen.name, "Tokyo")
        XCTAssertEqual(frozen.latitude, 35.7)
        XCTAssertEqual(frozen.longitude, 139.7)
    }

    func testLocalReferenceIncludesActualURLWithoutClaimingLiveLookup() {
        let label = CompanionHomeAgent.sourceLabel(kind: "本机参考", title: "本机地点 · 手工资料", url: "https://example.org/original")
        XCTAssertEqual(label, "本机参考 · 本机地点 · 手工资料\nhttps://example.org/original")
        XCTAssertFalse(label.contains("实时"))
    }

    func testSearchLabelRetainsActualReturnedLink() {
        XCTAssertEqual(CompanionHomeAgent.sourceLabel(kind: "本轮网页检索", title: "实际结果", url: "https://example.org/result"),
                       "本轮网页检索 · 实际结果\nhttps://example.org/result")
    }

    func testMissingAndUnsupportedLinksDoNotInventAnAddress() {
        for url in [nil, "file:///private/local", "javascript:alert(1)", "https:///", "not a URL"] {
            XCTAssertEqual(CompanionHomeAgent.sourceLabel(kind: "本机参考", title: "原有来源", url: url), "本机参考 · 原有来源")
        }
    }

    func testSearchGroundingPreservesTheRoutersActualOrigin() throws {
        let planned = CompanionHomeToolCheckpoint(id: "search", name: "search_places", argumentsJSON: #"{"query":"books"}"#)
        for origin in ["map_viewport", "map_selection", "selected_city", "authorized_location", "explicit_coordinates"] {
            let raw = #"{"ok":true,"origin_source":""# + origin + #"","eligible_count":0,"search_exhausted":true}"#
            let result = try CompanionHomeAgent.groundedResult(for: planned, raw: raw, effect: nil)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(result.resultJSON).utf8)) as? [String: Any])
            XCTAssertEqual(json["origin_source"] as? String, origin)
            XCTAssertEqual(json["search_area_basis"] as? String, origin)
            XCTAssertFalse((json["search_area_basis"] as? String)?.contains("default") == true)
        }
    }

    func testMissingSearchOriginStaysUnknownEvenWithPartialCoordinates() throws {
        let planned = CompanionHomeToolCheckpoint(id: "search", name: "search_places", argumentsJSON: #"{"query":"books","latitude":35.7}"#)
        let result = try CompanionHomeAgent.groundedResult(for: planned, raw: #"{"ok":false,"outcome":"fatal"}"#, effect: nil)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(result.resultJSON).utf8)) as? [String: Any])
        XCTAssertEqual(json["origin_source"] as? String, "unknown")
        XCTAssertEqual(json["search_area_basis"] as? String, "unknown")
    }

    private static func venue(_ id: Int64, _ title: String, near coordinate: CLLocationCoordinate2D = EvaluationFixture.current,
                              amenity: String = "restaurant", open: String? = nil, vegetarian: String? = nil,
                              price: Int? = nil, solo: Bool = false, work: Bool = false, closedNotice: Bool = false) -> OverpassService.POI {
        var tags = ["source": "mapkit", "name": title, "amenity": amenity]
        tags["open_now"] = open
        tags["diet:vegetarian"] = vegetarian
        tags["price_per_person_cny"] = price.map(String.init)
        if solo { tags["solo_friendly"] = "yes" }
        if work { tags["work_friendly"] = "yes" }
        if open != nil || vegetarian != nil || price != nil || solo || work {
            tags["condition_source"] = "Synthetic venue listing"
        }
        if closedNotice {
            tags["opening_verified_at"] = Date().addingTimeInterval(-3_600).ISO8601Format()
            tags["merchant_opening_source"] = "Merchant notice"
            tags["merchant_open_now"] = "no"
            tags["merchant_open_since"] = Date().addingTimeInterval(-600).ISO8601Format()
        }
        return .init(osmId: id, name: title, nameEn: nil, lat: coordinate.latitude + Double(id % 7) * 0.0004,
                     lon: coordinate.longitude + 0.0007, tags: tags)
    }

    /// One place the backend found, in the shape the backend sends it.
    private static func backendPlace(_ id: String, name: String, latitude: Double, longitude: Double) -> CompanionRun.Cards.Place {
        .init(id: id, name: name, category: nil, latitude: latitude, longitude: longitude,
              distanceMeters: nil, address: nil, mapsURL: nil)
    }

    @MainActor
    private final class EvaluationFixture {
        static let current = CLLocationCoordinate2D(latitude: 38.7223456, longitude: -9.1398765)
        static let selected = CLLocationCoordinate2D(latitude: 38.7071, longitude: -9.1351)
        static let footprintLease = CompanionVisitEvidenceScope(journal: .init(scope: "nearby-eval", generation: 1), accessRevision: 0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nearby-eval-\(UUID())/v1.json")
        let suite = "nearby-eval-(UUID())"
        let store: CompanionHomeStore
        let preferences: UserPreferences
        let experiences: ExperienceService
        let map: MapViewModel
        let router: VoiceAgentToolRouter
        let agent: CompanionHomeAgent

        init(container: ModelContainer = SoloCompassModelContainer.makeInMemory(), seed: [Experience] = []) {
            store = CompanionHomeStore(url: url)
            preferences = UserPreferences(defaults: UserDefaults(suiteName: suite)!)
            experiences = ExperienceService(seed: seed, repository: .init(context: ModelContext(container), preferences: nil))
            let location = LocationService(manager: EvaluationLocationManager())
            let ai = AIService(useSharedCache: false)
            map = MapViewModel(locationService: location, experienceService: experiences, aiService: ai, preferences: preferences)
            map.noteWorkspaceViewport(.init(center: Self.selected,
                span: .init(latitudeDelta: 0.02, longitudeDelta: 0.02)))
            router = VoiceAgentToolRouter(mapViewModel: map, preferences: preferences)
            agent = CompanionHomeAgent(aiService: ai, experienceService: experiences)
            agent.toolRouter = router
            store.configure(searchArea: { .init(name: "New York", latitude: 40.7128, longitude: -74.006) })
            store.configure(agent: agent)
            agent.isLocationRequestForeground = { true }
            agent.nearbyLocationAuthorized = { true }
            XCTAssertTrue(agent.grantNearbyLocationForCurrentSession())
            agent.currentNearbyFix = { [weak self] in self?.fix() }
            // A turn that reaches the backend without being asked to fails the
            // test instead of touching the network.
            agent.backendTurn = { _, _ in
                XCTFail("This turn must not reach the backend loop")
                throw CancellationError()
            }
        }

        func fix(expiresAt: Date = Date().addingTimeInterval(60), approximate: Bool = false,
                 horizontalAccuracy: Double? = nil) -> CompanionNearbySearch.Fix {
            .init(latitude: Self.current.latitude, longitude: Self.current.longitude, expiresAt: expiresAt,
                  isApproximate: approximate, horizontalAccuracy: horizontalAccuracy)
        }

        /// The finished backend run a turn renders.
        func installBackend(reply: String = "Here is a place from the search.",
                            sources: [String]? = nil,
                            toolCalls: [CompanionRun.ToolCall]? = nil,
                            places: [CompanionRun.Cards.Place]? = nil,
                            route: CompanionJSONValue? = nil,
                            placeOrigin: String? = nil,
                            onTurn: ((CompanionTurnRequest) -> Void)? = nil) {
            agent.backendTurn = { request, conversationID in
                onTurn?(request)
                return CompanionRun(id: "run-" + request.messageID.uuidString,
                                    conversationID: conversationID.uuidString,
                                    messageID: request.messageID.uuidString,
                                    status: .completed, phase: .finished,
                                    toolCalls: toolCalls?.count, error: nil,
                                    result: .init(reply: reply, toolCalls: toolCalls, sources: sources,
                                                  cards: (places == nil && route == nil) ? nil
                                                      : .init(places: places, placeOrigin: placeOrigin, route: route)),
                                    pendingTool: nil)
            }
        }

        func checkpoints(for id: UUID? = nil) throws -> [AgentToolCheckpoint] {
            let question = try XCTUnwrap(id ?? store.entries.last(where: { $0.role == .user })?.id)
            return store.toolBatches(for: .init(session: store.agentSession, turnID: question)).flatMap(\.calls)
        }

        func resultJSON() throws -> String { try XCTUnwrap(checkpoints().first?.resultJSON) }

        func cleanUp() {
            store.cancel()
            agent.currentNearbyFix = { nil }
            agent.nearbyYesterdayVisits = { _ in nil }
            agent.backendTurn = nil
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    private final class EvaluationLocationManager: CLLocationManager {
        override var authorizationStatus: CLAuthorizationStatus { .authorizedWhenInUse }
        override var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    }
}
