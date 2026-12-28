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
    func testTravelSourcesOpenCitedPostFirstWithoutChangingStoredSourceFormat() {
        let note = "https://www.xiaohongshu.com/explore/abc"
        let post = "https://x.com/i/status/123"
        let labels = CompanionHomeAgent.researchSourceLabels([post, "companion_routes", note,
            "https://user@example.org/", "file:///tmp/unsupported"], reply: "[攻略](\(note))")
        XCTAssertEqual(labels.count, 3)
        XCTAssertTrue(labels[0].hasSuffix("小红书\n" + note))
        XCTAssertTrue(labels[1].hasSuffix("X\n" + post))
        XCTAssertTrue(labels[2].hasSuffix("companion_routes"))
    }

    func testPlaceLinksMatchCompleteNamesAndPreserveCitations() throws {
        let names: [CompanionPlaceLinks.Name] = [
            .init(id: "a", name: "Cafe"), .init(id: "b", name: "Cafe North"),
            .init(id: "c", name: "早餐店"), .init(id: "d", name: "Market"), .init(id: "e", name: "Market")
        ]
        let text = "🥐去**Cafe North**，或早餐店。cafe / Cafe North / Cafeteria / Market / `Cafe` [Cafe](https://example.org) [fake](roamorrow-mention://place/1)"
        let parsed = CompanionMarkdown(text, sources: ["via\nhttps://example.org"], places: names)
        guard case let .paragraph(rendered) = parsed.blocks.first else { return XCTFail("Expected paragraph") }
        XCTAssertEqual(parsed.mentions, [1, 2, 0])
        XCTAssertEqual(rendered.runs.compactMap { $0.link }, [
            CompanionPlaceLinks.url(1), CompanionPlaceLinks.url(2), CompanionPlaceLinks.url(0),
            CompanionPlaceLinks.url(1), try XCTUnwrap(URL(string: "https://example.org"))
        ])
    }

    func testDiningPlaceLinksSurviveReloadAndFocusTheTappedBranch() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let venues = ["West Coffee", "East Coffee", "Market", "Rice (North)", "Unmentioned"]
        fixture.agent.findDeviceDining = { _, _ in
            venues.enumerated().map { index, title in
                .init(osmId: Int64(index + 1), name: title, nameEn: nil,
                      lat: EvaluationFixture.current.latitude + 0.001,
                      lon: EvaluationFixture.current.longitude + Double(index + 1) * 0.001,
                      tags: ["amenity": "restaurant"])
            }
        }
        let reply = "早餐先去 **West Coffee**，也可去East Coffee。\n\n午餐 **Market** 或 **Rice (North)**。"
        fixture.installBackend(device: "nearby", reply: reply)
        let run = try XCTUnwrap(fixture.agent.backendTurn)
        fixture.agent.backendTurn = { [unowned fixture] request, conversationID in
            let answer = try await run(request, conversationID)
            let tool = CompanionRun.PendingTool(callID: "d", name: "search_device_dining", arguments: .object([:]))
            let result = try await fixture.agent.deviceContext(tool, request: request, session: fixture.store.agentSession)
            XCTAssertEqual(result?["status"], .string("ok"))
            return answer
        }
        await fixture.store.send(text: "附近有什么吃的？")
        let store = CompanionHomeStore(url: fixture.url)
        let entry = try XCTUnwrap(store.entries.last)
        XCTAssertEqual(entry.text, reply)
        XCTAssertEqual(entry.mapPlaceIDs, ["mapkit-1", "mapkit-2", "mapkit-3", "mapkit-4"])
        let data = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
        XCTAssertFalse(data.contains("Unmentioned"))
        XCTAssertFalse(data.contains(String(EvaluationFixture.current.latitude)))
        XCTAssertTrue(store.captureMapSource(messageID: entry.id, experienceIDs: entry.mapPlaceIDs))
        for index in [4, 1, 4] {
            let id = "mapkit-\(index)"
            fixture.map.openMessageResults(entry.mapPlaceIDs, selectedID: id, places: entry.messageExperiences)
            XCTAssertEqual(fixture.map.selectedExperience?.id, id)
            XCTAssertEqual(fixture.map.visibleExperiences.count, 4)
            let camera = try XCTUnwrap(fixture.map.cameraPosition.region)
            XCTAssertEqual(camera.center.longitude, EvaluationFixture.current.longitude + Double(index) * 0.001, accuracy: 0.00001)
            XCTAssertLessThanOrEqual(camera.span.latitudeDelta, MapViewModel.MapZoom.streetLevel)
            XCTAssertNil(fixture.experiences.getExperience(id: id))
        }
        XCTAssertTrue(store.restoreMapSource())
        fixture.installBackend(reply: "再去 **Rice (North)**。")
        await fixture.store.send(text: "第四家呢？")
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["mapkit-4"])
    }

    func testNamedPlaceLinkUsesThePublicLookupWithoutGPS() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("No location requested"); return nil }
        fixture.agent.resolveNearbyArea = { name in
            XCTAssertEqual(name, "River Museum")
            return .init(latitude: 18.78, longitude: 98.98, expiresAt: Date().addingTimeInterval(60), isApproximate: false)
        }
        fixture.installBackend(reply: "先到 **River Museum**。")
        let run = try XCTUnwrap(fixture.agent.backendTurn)
        fixture.agent.backendTurn = { [unowned fixture] request, conversationID in
            let tool = CompanionRun.PendingTool(callID: "a", name: "resolve_search_area",
                arguments: .object(["name": .string("River Museum")]))
            let result = try await fixture.agent.deviceContext(tool, request: request, session: fixture.store.agentSession)
            XCTAssertEqual(result?["status"], .string("ok"))
            return try await run(request, conversationID)
        }
        await fixture.store.send(text: "River Museum 在哪？")
        let place = try XCTUnwrap(fixture.store.entries.last?.messageExperiences.first)
        XCTAssertEqual(place.title, "River Museum")
        XCTAssertEqual(place.coordinate?.longitude, 98.98)
    }

    func testPlaceLinksKeepOSMTypesSeparateAndIgnoreInvalidCoordinates() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(reply: "先去 **河岸公园**，然后去 **西门**，跳过空白点。", places: [
            Self.backendPlace("osm:way:8", name: "河岸公园", latitude: 18.78, longitude: 98.99),
            Self.backendPlace("osm:node:8", name: "西门", latitude: 18.79, longitude: 98.98),
            Self.backendPlace("osm:node:9", name: "空白点", latitude: 91, longitude: 98.99)
        ])
        await fixture.store.send(text: "从公园到西门")
        let entry = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(entry.mapPlaces?.map(\.id), ["osm:way:8", "osm:node:8"])
        let pins = entry.messageExperiences
        XCTAssertEqual(pins.first?.sources.first?.url?.absoluteString, "https://www.openstreetmap.org/way/8")
        XCTAssertEqual(pins.last?.coordinate?.longitude, 98.98)
    }

    func testInlineReferencesRequireAnExactToolURLInEitherLanguage() throws {
        let link = "https://x.com/i/status/123"
        for label in ["本轮检索", "This turn's search"] {
            let sources = [label + " · X\n" + link, "other\nhttps://user@example.com/"]
            let text = "[原帖](\(link)) [different](\(link)4) [credentials](https://user@example.com/) [local](file:///tmp/test)"
            guard case let .paragraph(value) = CompanionMarkdown(text, sources: sources).blocks.first
            else { return XCTFail("Expected paragraph") }
            XCTAssertEqual(value.runs.compactMap { $0.link?.absoluteString }, [link])
        }
    }

    func testOrderedRouteKeepsOnlyVerifiedLegsOnFailure() async {
        let bridge = CompanionLocalToolBridge()
        let names = ["Station", "Tower", "Market"]
        var seen: [String] = []
        bridge.lookup = { name, _ in
            seen.append(name)
            guard let index = names.firstIndex(of: name) else { return nil }
            return (name, .init(latitude: 35, longitude: Double(index)))
        }
        let call = CompanionRun.PendingTool(callID: "route", name: "plan_route",
            arguments: .object(["origin": .string(names[0]), "waypoints": .array([.string(names[1])]),
                                "destination": .string(names[2]), "mode": .string("walk")]))
        bridge.measure = { from, to, mode in
            XCTAssertEqual(mode, .walking)
            XCTAssertEqual(to.longitude, from.longitude + 1)
            return (100, from.longitude == 0 ? 300 : 1920)
        }
        let result = await bridge.execute(call) { XCTFail("Named routes must not request GPS"); return nil }
        XCTAssertEqual(seen, names)
        XCTAssertEqual(result["status"], .string("ok"))
        XCTAssertEqual(result["duration_s"], .number(2220))
        XCTAssertEqual(result["distance_m"], .number(200))
        bridge.measure = { from, _, _ in
            if from.longitude == 1 { throw URLError(.timedOut) }
            return (100, 300)
        }
        let partial = await bridge.execute(call) { nil }
        XCTAssertEqual(partial["status"], .string("partial"))
        XCTAssertEqual(partial["failed_stage"], .string("directions"))
        XCTAssertEqual(partial["failed_stop_index"], .number(2))
        XCTAssertNil(partial["duration_s"])
        XCTAssertNil(partial["distance_m"])
        guard case let .array(legs)? = partial["legs"] else { return XCTFail("Missing verified leg") }
        XCTAssertEqual(legs.count, 1)
        bridge.lookup = { _, _ in nil }
        let failed = await bridge.execute(call) { XCTFail("No GPS fallback"); return nil }
        XCTAssertEqual(failed["failed_stage"], .string("origin_lookup"))
        XCTAssertEqual(failed["failed_stop_index"], .number(0))
        XCTAssertNil(failed["duration_s"])
    }

    func testTravelPlanComparesOnlySavedVisitLabels() {
        let visits = [
            FootprintEntry(kind: .visit, at: 100, label: "Café Kyoto"),
            FootprintEntry(kind: .visit, at: 200, label: "Hidden", deleted: true),
            FootprintEntry(kind: .point, at: 300, label: "Station"),
            FootprintEntry(kind: .visit, at: 400, label: "天龙寺")
        ]
        let candidates = ["Station", "Cafe Kyoto", "Hidden", "天龙寺", "Kyoto"]
        XCTAssertEqual(CompanionHomeAgent.visitMatches(names: candidates, entries: visits), [1, 3])
    }

    func testLocalNearbySearchRequiresItsOwnConsentBeforeReadingLocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var reads = 0
        fixture.agent.currentNearbyFix = {
            reads += 1
            return fixture.fix()
        }
        var input = CompanionHomeEntry(role: .user, text: "我附近有什么好吃的吗")
        XCTAssertTrue(fixture.agent.enableNearbyLocation())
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

    func testCatalogDoesNotDependOnWordingOrPreReadGPS() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("Device read before tool selection"); return nil }
        var inventory: [String]?
        for text in ["我现在在哪里", "你知道我现在地点吗", "我现在在哪个区", "我现在在什么位置",
                     "Where am I?", "你是什么模型", "东京站附近", "我昨天在哪", "我住在这里", "每天九点发晨报"] {
            guard case .ready(let request) = try await fixture.agent.prepareTurn(
                to: [.init(role: .user, text: text)], acceptsLocationRequest: false) else {
                return XCTFail("Bypassed DSH for " + text)
            }
            XCTAssertEqual(request.text, text)
            XCTAssertNil(request.context.location)
            XCTAssertNil(request.context.searchArea)
            XCTAssertTrue(request.context.deviceTools.contains("get_current_location"))
            XCTAssertTrue(request.context.deviceTools.contains("get_map_context"))
            if let inventory { XCTAssertEqual(request.context.deviceTools, inventory) }
            inventory = request.context.deviceTools
        }
    }

    func testAuthorizedLocationLabelReachesAgentOnceAndSupportsFollowUp() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let call = try JSONDecoder().decode(CompanionRun.ToolCall.self, from: Data(
            #"{"name":"get_current_location","status":"ok","location_answered":true}"#.utf8))
        let label = "示例市 · 纸鸢区 · 风筝路 · 湖心公园"
        let answer = "你在示例市纸鸢区风筝路的湖心公园附近。"
        fixture.agent.describePosition = { fix, locale in
            CompanionNearbySearch.areaLabel(region: "示例市", city: "示例市", district: "纸鸢区",
                street: "风筝路", landmark: "湖心公园", approximate: fix.isApproximate, locale: locale)
        }
        fixture.installBackend(device: "display", reply: answer, toolCalls: [call])
        await fixture.store.send(text: "我现在在哪里？")
        XCTAssertEqual(fixture.receipt, ["status": .string("ok"), "location_label": .string(label), "approximate": .bool(false)])
        let reply = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(reply.text, answer)
        XCTAssertFalse(try XCTUnwrap(fixture.store.visiblePosition(for: reply)).showsFallback)
        fixture.store.invalidateForegroundNearbySearch()
        XCTAssertNil(fixture.store.visiblePosition(for: reply))
        fixture.installBackend(device: "nearby", reply: "正在查附近咖啡馆。", onTurn: { request in
            XCTAssertTrue(request.context.history.contains { $0.text == answer })
            XCTAssertNil(request.context.location)
        })
        await fixture.store.send(text: "那周围有什么咖啡馆？")
        XCTAssertNotNil(fixture.receipt["latitude"])
        XCTAssertNil(fixture.receipt["location_label"])
    }

    func testPreviousLocalOnlyGrantDoesNotAuthorizeSharingAStreet() throws {
        let suite = "old-grant-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "companion.location.enabled.v1.guest")
        XCTAssertFalse(CompanionLocationAccess(defaults: defaults).isEnabled)
    }

    func testLegacyServerKeepsLocalPositionFallbackAndRemembersChoice() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "display")
        fixture.agent.locationAccess.setEnabled(false)
        fixture.agent.requestNearbyPermission = { XCTFail("Map already authorized"); return nil }
        fixture.agent.requestFreshNearbyFix = { XCTFail("Fresh map fix available") }
        var reads = 0
        fixture.agent.currentNearbyFix = { reads += 1; return fixture.fix() }
        var resolutions = 0
        fixture.agent.describePosition = { fix, locale in
            XCTAssertEqual(locale.language.languageCode?.identifier, "zh")
            XCTAssertEqual(fix.latitude, EvaluationFixture.current.latitude)
            resolutions += 1
            return "示例市 · 纸鸢区"
        }
        await fixture.store.send(text: "你知道我在哪里吗")
        let initialID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: initialID)?.state, .consent)
        XCTAssertEqual(reads, 0)
        await fixture.store.provideNearbyLocation(turnID: initialID)
        XCTAssertTrue(fixture.store.locationAccess.isEnabled)
        XCTAssertEqual(fixture.store.entries.count, 2)
        for question in ["你知道我在哪来吗", "你知道我的位置吗？"] {
            await fixture.store.send(text: question)
            let reply = try XCTUnwrap(fixture.store.entries.last)
            let live = try XCTUnwrap(fixture.store.visiblePosition(for: reply))
            XCTAssertEqual(live.text, "你现在大约在示例市 · 纸鸢区附近。")
            XCTAssertFalse(reply.text.contains("纸鸢区"))
            XCTAssertEqual(live.preview.longitude, EvaluationFixture.current.longitude)
            XCTAssertNil(fixture.store.nearbyLocationPreview)
        }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(resolutions, 3)
        let snapshot = try String(contentsOf: fixture.url, encoding: .utf8)
        XCTAssertFalse(snapshot.contains("纸鸢区"))
        XCTAssertFalse(snapshot.contains(String(EvaluationFixture.current.longitude)))
        let reply = try XCTUnwrap(fixture.store.entries.last)
        fixture.store.invalidateForegroundNearbySearch()
        XCTAssertNil(fixture.store.visiblePosition(for: reply))
        fixture.installBackend(reply: "Hello", onTurn: { request in
            XCTAssertNil(request.context.location)
            XCTAssertFalse(request.context.history.contains { $0.text.contains("纸鸢区") })
        })
        await fixture.store.send(text: "你好")
        XCTAssertEqual(reads, 3)
        fixture.store.locationAccess.setEnabled(false)
        fixture.installBackend(device: "display")
        await fixture.store.send(text: "你知道我的位置吗？")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
        XCTAssertEqual(reads, 3)
    }

    func testMixedPositionAndDiningKeepPublicAnswerAfterLeavingForeground() async throws {
        for status in ["ok", "error"] {
            let fixture = EvaluationFixture()
            defer { fixture.cleanUp() }
            let text = status == "ok" ? "示例咖啡，直线距离 120 米。" : "餐饮数据源暂时没有返回结果。"
            fixture.agent.describePosition = { _, _ in "示例市 · 纸鸢区" }
            fixture.installBackend(device: "display", reply: text, toolCalls: [
                .init(name: "get_current_location", status: "ok", presentation: nil),
                .init(name: "search_places", status: status, presentation: nil)
            ])
            await fixture.store.send(text: "我在哪里，以及我旁边有什么吃的喝的")
            let reply = try XCTUnwrap(fixture.store.entries.last)
            let live = try XCTUnwrap(fixture.store.visiblePosition(for: reply))
            XCTAssertTrue(live.text.contains("纸鸢区"))
            XCTAssertFalse(live.text.contains(text))
            XCTAssertEqual(reply.text, text)
            fixture.store.invalidateForegroundNearbySearch()
            XCTAssertNil(fixture.store.visiblePosition(for: reply))
            XCTAssertEqual(fixture.store.entries.last?.text, text)
            let snapshot = try String(contentsOf: fixture.url, encoding: .utf8)
            XCTAssertTrue(snapshot.contains(text))
            XCTAssertFalse(snapshot.contains("纸鸢区"))
            XCTAssertFalse(snapshot.contains(String(EvaluationFixture.current.longitude)))
        }
    }

    func testDisplayDoesNotReplaceAgentProseOrAttachPrivateLabelToHistory() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let original = "定位完成。\n\nYour next stop is unavailable today.  Check tomorrow."
        fixture.agent.describePosition = { _, _ in "模拟地名" }
        fixture.installBackend(device: "display", reply: original, toolCalls: [
            .init(name: "get_current_location", status: "ok", presentation: nil)
        ])
        await fixture.store.send(text: "我在哪？")
        let reply = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(reply.text, original)
        XCTAssertTrue(try XCTUnwrap(fixture.store.visiblePosition(for: reply)).text.contains("模拟地名"))
        fixture.store.invalidateForegroundNearbySearch()
        XCTAssertEqual(CompanionHomeStore(url: fixture.url).entries.last?.text, original)
        XCTAssertFalse(try String(contentsOf: fixture.url, encoding: .utf8).contains("模拟地名"))
    }

    func testJournalSupplementPreservesIndependentAnswerOnReloadButNotPrivateRecall() async throws {
        for privateRead in [false, true] {
            let fixture = EvaluationFixture()
            defer { fixture.cleanUp() }
            fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
            fixture.agent.journalSummary = { .init(trackPoints: 2371, visits: 4, pending: 0, rejected: 0) }
            let original = privateRead ? "私人笔记示例" : "商店今天休息，明天再去。"
            fixture.installBackend(reply: original, toolCalls: [
                .init(name: privateRead ? "recall_memory" : "search_places", status: "ok", presentation: nil),
                .init(name: "present_device_journal", status: "scheduled",
                      presentation: ["view": .string("overview"), "language": .string("zh-Hans")])
            ])
            await fixture.store.send(text: "足迹和店铺一起看")
            let answer = try XCTUnwrap(fixture.store.entries.last)
            XCTAssertTrue(answer.text.contains("2371"))
            XCTAssertTrue(answer.text.contains(original))
            let restored = try XCTUnwrap(CompanionHomeStore(url: fixture.url).entries.last)
            XCTAssertFalse(restored.text.contains("2371"))
            if privateRead { XCTAssertFalse(restored.text.contains(original)) }
            else { XCTAssertEqual(restored.text, original) }
            XCTAssertNil(restored.publicReplyForHistory)
        }
    }

    func testDeviceDiningRequiresBoundLocationAndDiscardsResultsAfterRevocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let input = CompanionHomeEntry(role: .user, text: "我附近有什么吃的喝的")
        let prepared = try await fixture.agent.prepareTurn(to: [input], acceptsLocationRequest: false)
        guard case .ready(let request) = prepared else { return XCTFail("missing device request") }
        let session = fixture.store.agentSession
        let dining = CompanionRun.PendingTool(callID: "d", name: "search_device_dining", arguments: .object([:]))
        var calls = 0
        fixture.agent.findDeviceDining = { center, radius in
            XCTAssertEqual(radius, 1500)
            calls += 1
            if calls == 2 { fixture.agent.locationAccess.setEnabled(false) }
            return [.init(osmId: 21, name: "Test Café", nameEn: nil, lat: center.latitude + 0.0001,
                          lon: center.longitude, tags: ["amenity": "cafe"])]
        }
        let denied = try await fixture.agent.deviceContext(dining, request: request, session: session)
        XCTAssertEqual(denied?["status"], .string("denied"))
        XCTAssertEqual(calls, 0)
        _ = try await fixture.agent.deviceContext(.init(callID: "l", name: "get_current_location",
            arguments: .object(["purpose": .string("nearby")])), request: request, session: session)
        let result = try await fixture.agent.deviceContext(dining, request: request, session: session)
        XCTAssertEqual(result?["status"], .string("ok"))
        XCTAssertEqual(result?["distance_type"], .string("straight_line"))
        let payload = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertTrue(payload.contains("Test Café"))
        XCTAssertTrue(payload.contains("mapkit-21"))
        XCTAssertFalse(payload.contains("latitude"))
        XCTAssertFalse(payload.contains(String(EvaluationFixture.current.longitude)))
        let revoked = try await fixture.agent.deviceContext(dining, request: request, session: session)
        XCTAssertEqual(revoked?["status"], .string("denied"))
        XCTAssertNil(revoked?["places"])
        XCTAssertEqual(calls, 2)
    }

    func testPositionAnswerDropsTheDistrictWithReducedAccuracyAndKeepsMapIfGeocoderFails() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "display")
        XCTAssertEqual(CompanionNearbySearch.areaLabel(region: "示例市", city: "示例市", district: "虚构区",
            street: "不可靠街道", landmark: "不可靠地标", approximate: true, locale: Locale(identifier: "zh-Hans")), "示例市")
        fixture.agent.currentNearbyFix = {
            .init(latitude: 48.8584, longitude: 2.2945, expiresAt: Date().addingTimeInterval(60), isApproximate: true)
        }
        fixture.agent.describePosition = { _, _ in nil }
        await fixture.store.send(text: "Where am I?")
        let reply = try XCTUnwrap(fixture.store.entries.last)
        let live = try XCTUnwrap(fixture.store.visiblePosition(for: reply))
        XCTAssertTrue(live.text.contains("map"))
        XCTAssertTrue(live.preview.isApproximate)
        XCTAssertEqual(fixture.receipt, ["status": .string("ok"), "approximate": .bool(true)])
        fixture.agent.locationAccess.setEnabled(false)
        XCTAssertNil(fixture.store.visiblePosition(for: reply))
    }

    func testDirectPositionRetriesStaleFixAndUsesOnlyANearbyCatalogCenterWhenGeocoderIsOffline() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "display")
        var refreshes = 0
        fixture.agent.nearbyFixWait = .milliseconds(15)
        fixture.agent.requestFreshNearbyFix = { refreshes += 1 }
        fixture.agent.currentNearbyFix = { fixture.fix(expiresAt: .distantPast) }
        fixture.agent.describePosition = { _, _ in XCTFail("Expired coordinates"); return nil }
        await fixture.store.send(text: "你知道我的位置吗？")
        let id = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: id)?.state, .needsFix)
        XCTAssertEqual(refreshes, 1)
        fixture.agent.currentNearbyFix = {
            .init(latitude: 35.6817, longitude: 139.7708, expiresAt: Date().addingTimeInterval(60),
                  isApproximate: false, horizontalAccuracy: 45)
        }
        fixture.agent.describePosition = { _, _ in nil }
        await fixture.store.provideNearbyLocation(turnID: id)
        let reply = try XCTUnwrap(fixture.store.entries.last)
        let live = try XCTUnwrap(fixture.store.visiblePosition(for: reply))
        XCTAssertEqual(live.text, "你现在大约在东京附近。")
        XCTAssertEqual(live.preview.turnID, id)
        XCTAssertEqual(fixture.store.entries.count, 2)
    }

    func testPositionAnswerDoesNotSurviveRevocationDuringReverseGeocoding() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "display")
        fixture.agent.conversationID = { UUID() }
        fixture.agent.describePosition = { _, _ in
            fixture.agent.locationAccess.setEnabled(false)
            return "Revoked area"
        }
        do {
            _ = try await fixture.agent.respond(to: [.init(role: .user, text: "你知道我的位置吗？")])
            XCTFail("Revoked location became visible")
        } catch is CancellationError {}
    }

    func testVetoCannotBeOverriddenByDeviceCall() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("User declined"); return nil }
        let input = CompanionHomeEntry(role: .user, text: "不要使用我的位置，查地图上的咖啡馆")
        guard case .ready(let request) = try await fixture.agent.prepareTurn(to: [input], acceptsLocationRequest: false)
        else { return XCTFail("Expected a DSH turn") }
        XCTAssertFalse(request.context.deviceTools.contains("get_current_location"))
        let receipt = try await fixture.agent.deviceContext(.init(callID: "x", name: "get_current_location",
            arguments: .object(["purpose": .string("display")])), request: request, session: fixture.store.agentSession)
        XCTAssertEqual(receipt?["status"], .string("denied"))
    }

    func testChatLocationGrantSupportsNearbyThenRouteAndDoesNotAskAgain() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.locationAccess.setEnabled(false)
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
        fixture.installBackend(device: "nearby", reply: "Canal Bakery is a six-minute walk.",
                               places: [Self.backendPlace("exp_osm_1499", name: place.name, latitude: place.lat, longitude: place.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "从我这里出发，找家烘焙店，规划步行路线")
        XCTAssertNil(fixture.store.entries.first?.usesCurrentLocation)
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .consent)
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(sent.isEmpty, "The device must not return a location receipt before consent")

        await fixture.store.provideNearbyLocation(turnID: turnID)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1499"])
        let first = try XCTUnwrap(sent.last)
        XCTAssertFalse(first.context.usesCurrentLocation)
        XCTAssertEqual(fixture.receipt["latitude"]?.numberValue, EvaluationFixture.current.latitude)
        XCTAssertEqual(fixture.receipt["longitude"]?.numberValue, EvaluationFixture.current.longitude)
        XCTAssertTrue(first.context.deviceTools.contains("get_current_location"))
        await fixture.store.send(text: "从我这里出发，找家烘焙店再走过去")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1499"])
        XCTAssertEqual(sent.count, 2)
        XCTAssertFalse(sent[1].context.usesCurrentLocation)
        XCTAssertTrue(try fixture.checkpoints().isEmpty, "The device no longer journals backend tool calls")
    }

    func testChatLocationChoicePersistsAcrossRelaunchAndCanBeRevoked() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let suite = "location-access-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = UUID()
        fixture.agent.locationAccess = .init(owner: owner, defaults: defaults)
        fixture.agent.requestNearbyPermission = { XCTFail("Already authorized by the system"); return nil }

        let cafe = Self.venue(1497, "Canal Cafe", amenity: "cafe")
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(device: "nearby", reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_1497", name: cafe.name, latitude: cafe.lat, longitude: cafe.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "附近有什么咖啡馆？")
        let initialID = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: initialID)?.state, .consent)
        await fixture.store.provideNearbyLocation(turnID: initialID)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1497"])

        fixture.store.invalidateForegroundNearbySearch()
        XCTAssertTrue(fixture.store.locationAccess.isEnabled)
        XCTAssertFalse(CompanionLocationAccess(owner: UUID(), defaults: defaults).isEnabled)
        XCTAssertFalse(CompanionLocationAccess(defaults: defaults).isEnabled)
        fixture.agent.locationAccess = .init(owner: owner, defaults: defaults)
        XCTAssertTrue(fixture.store.locationAccess.isEnabled)
        XCTAssertEqual(defaults.persistentDomain(forName: suite)?.count, 1)
        fixture.agent.currentNearbyFix = { fixture.fix(approximate: true, horizontalAccuracy: 800) }
        await fixture.store.send(text: "我附近还有咖啡馆吗？")
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1497"])

        XCTAssertEqual(fixture.receipt["approximate"], .bool(true))
        fixture.store.locationAccess.setEnabled(false)
        XCTAssertFalse(CompanionLocationAccess(owner: owner, defaults: defaults).isEnabled)
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
        fixture.agent.currentNearbyFix = { XCTFail("Revoked access"); return nil }
        fixture.installBackend(reply: "Please share an origin.", toolCalls: [
            .init(name: "request_location_consent", status: "scheduled", presentation: [:])
        ], onTurn: { XCTAssertNil($0.context.location) })
        await fixture.store.send(text: "周边有其他咖啡馆吗？")
        let latestID = try XCTUnwrap(fixture.store.entries.last(where: { $0.role == .user })?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: latestID)?.state, .consent)
        XCTAssertEqual(sent.count, 2)
    }

    func testRememberedAccessHandlesNearbyAndDirectionsButNeverGeneralChatOrNamedPlaces() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(device: "nearby", reply: "Done", onTurn: { sent.append($0) })
        fixture.agent.requestNearbyPermission = { XCTFail("Already authorized"); return nil }
        fixture.agent.requestFreshNearbyFix = { XCTFail("Map has a fresh location") }
        await fixture.store.send(text: "我附近有什么")
        fixture.store.invalidateForegroundNearbySearch()
        await fixture.store.send(text: "怎么去东京站？")
        XCTAssertEqual(sent.map { $0.context.usesCurrentLocation }, [false, false])
        XCTAssertNotNil(fixture.receipt["latitude"])
        fixture.installBackend(reply: "Done", onTurn: { sent.append($0) })
        fixture.agent.currentNearbyFix = { XCTFail("Not a device location question"); return nil }
        await fixture.store.send(text: "你是什么模型")
        await fixture.store.send(text: "京都站附近有什么咖啡馆？")
        await fixture.store.send(text: "不要使用我的位置，找附近的咖啡馆")
        XCTAssertEqual(sent.suffix(3).map { $0.context.usesCurrentLocation }, [false, false, false])
    }

    func testRevokingDuringFixAcquisitionDiscardsLateLocationAndKeepsSettingOff() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "nearby")
        let started = expectation(description: "Waiting for a fresh sample")
        var reads = 0
        var cancelled = false
        fixture.agent.currentNearbyFix = { reads += 1; return nil }
        fixture.agent.requestFreshNearbyFix = { started.fulfill() }
        fixture.agent.cancelPendingNearbyFix = { cancelled = true }
        let search = Task { await fixture.store.send(text: "我附近有什么") }
        await fulfillment(of: [started], timeout: 3)
        fixture.store.locationAccess.setEnabled(false)
        fixture.agent.currentNearbyFix = { XCTFail("Location was revoked"); return fixture.fix() }
        await search.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(fixture.store.locationAccess.isEnabled)
        XCTAssertNil(fixture.store.nearbyLocationPreview)
    }

    func testRevocationInvalidatesPreparedTurnEvenAfterReenabling() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let input = CompanionHomeEntry(role: .user, text: "我附近有什么")
        let prepared = try await fixture.agent.prepareTurn(to: [input], acceptsLocationRequest: false)
        guard case .ready(let request) = prepared else { return XCTFail("Expected a foreground location") }
        XCTAssertNil(request.context.location)
        fixture.agent.locationAccess.setEnabled(false)
        fixture.agent.locationAccess.setEnabled(true)
        XCTAssertNil(fixture.agent.authorizedRouteFix(for: request))
        do {
            _ = try await fixture.agent.deviceContext(.init(callID: "x", name: "get_current_location", arguments: .object(["purpose": .string("nearby")])), request: request, session: fixture.store.agentSession)
            XCTFail("Revoked coordinates escaped")
        } catch is CancellationError {}
    }

    func testRememberedAccessWithSystemDenialOffersSettingsAndReadsNothing() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "nearby")
        fixture.agent.nearbyLocationAuthorized = { false }
        fixture.agent.requestNearbyPermission = { .denied }
        fixture.agent.currentNearbyFix = { XCTFail("System denial wins"); return nil }
        await fixture.store.send(text: "我附近有什么")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .denied)
        XCTAssertTrue(fixture.agent.locationAccess.isEnabled)
    }

    func testBackendCannotAcquireLocationForAnUnscopedTurnEvenWithSystemPermission() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.locationAccess.setEnabled(false)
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
        XCTAssertTrue(request.context.deviceTools.contains("get_current_location"))
        let pending = CompanionRun.PendingTool(callID: "location", name: "get_current_location", arguments: .object([:]))
        let invalid = try await fixture.agent.deviceContext(pending, request: request, session: fixture.store.agentSession)
        let denied = try XCTUnwrap(invalid)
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
        fixture.installBackend(device: "route", reply: "正在规划步行路线。", onTurn: { sent.append($0) })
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
        fixture.installBackend(device: "nearby")
        fixture.agent.nearbyFixWait = .milliseconds(30)
        fixture.agent.currentNearbyFix = { nil }
        var refreshes = 0
        fixture.agent.requestFreshNearbyFix = { refreshes += 1 }
        await fixture.store.send(text: "周边有没有面包店？")
        let reply = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(reply.nearbyRequest?.state, .needsFix)
        XCTAssertEqual(refreshes, 1)
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
        fixture.agent.currentNearbyFix = { fixture.fix() }
        let bakery = Self.venue(1498, "Canal Bakery")
        fixture.installBackend(device: "nearby", reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_1498", name: bakery.name, latitude: bakery.lat, longitude: bakery.lon)])
        await fixture.store.provideNearbyLocation(turnID: reply.id)
        XCTAssertEqual(fixture.store.entries.count, 2)
        XCTAssertEqual(fixture.store.entries.last?.replyToID, reply.id)
        XCTAssertNil(fixture.store.entries.last?.locationProblem)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1498"])
    }

    func testChatLocationDenialOffersSettingsWithoutReadingPosition() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "nearby")
        fixture.agent.locationAccess.setEnabled(false)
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
        fixture.agent.locationAccess.setEnabled(false)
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
        fixture.installBackend(device: "nearby", reply: "80 元以内、步行 8 分钟的三个地方。",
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
        fixture.agent.locationAccess.setEnabled(false)
        var fixReads = 0
        fixture.agent.currentNearbyFix = { fixReads += 1; return fixture.fix() }
        fixture.agent.requestNearbyPermission = { XCTFail("Already-authorized OS must not be prompted"); return nil }
        fixture.agent.researchResponder = { _, _ in XCTFail("Nearby must not consult research location hints"); return nil }
        let cafe = Self.venue(1510, "Canal Cafe", amenity: "cafe")
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(device: "nearby", reply: "Here is a place from the search.",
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
        fixture.agent.locationAccess.setEnabled(false)
        let readsBeforeNewTask = fixReads
        await fixture.store.send(text: "附近还有什么咖啡馆？")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
        XCTAssertEqual(fixReads, readsBeforeNewTask)
        XCTAssertEqual(sent.count, 2)
    }

    func testDeniedNearbySearchAcceptsNamedAreaWithoutReadingDeviceLocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.locationAccess.setEnabled(false)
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
        fixture.installBackend(device: "nearby", reply: "以你指定的 静安寺 为中心查询。",
                               places: [Self.backendPlace("exp_osm_1511", name: kitchen.name, latitude: kitchen.lat, longitude: kitchen.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "附近有什么好吃的？")
        let turnID = try XCTUnwrap(fixture.store.entries.first?.id)
        await fixture.store.provideNearbyLocation(turnID: turnID)
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .denied)
        fixture.store.chooseNearbyManualArea(turnID: turnID)
        await fixture.store.submitNearbyManualArea("静安寺", turnID: turnID)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(fixture.store.entries.count, 2)
        XCTAssertEqual(fixture.store.entries.last?.replyToID, turnID)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_1511"])
        XCTAssertTrue(fixture.store.entries.last?.text.contains("静安寺") == true)
        let request = try XCTUnwrap(sent.last)
        XCTAssertFalse(request.context.usesCurrentLocation)
        XCTAssertNil(request.context.location)
        XCTAssertTrue(request.context.deviceTools.contains("get_current_location"))
        XCTAssertEqual(fixture.receipt["name"]?.stringValue, "静安寺")
        XCTAssertEqual(fixture.receipt["latitude"]?.numberValue, EvaluationFixture.selected.latitude)
        XCTAssertEqual(fixture.receipt["longitude"]?.numberValue, EvaluationFixture.selected.longitude)
        XCTAssertNil(fixture.agent.authorizedRouteFix(for: request))
    }

    func testCancelledNearbyRequestIgnoresLatePermissionResult() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "nearby")
        fixture.agent.locationAccess.setEnabled(false)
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
        XCTAssertTrue(fixture.store.cancelNearbyRequest(turnID: turnID))
        authorized = true
        try XCTUnwrap(finishPermission).resume(returning: .authorizedWhenInUse)
        await action.value
        XCTAssertEqual(fixture.store.nearbyRequest(for: turnID)?.state, .cancelled)
        XCTAssertEqual(fixture.store.entries.count, 1)
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
    }

    func testFootprintDayUsesLocalHarnessAndKeepsVisitNamesOutOfTransport() async throws {
        let fixture = EvaluationFixture()
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
                                                presentation: ["view": .string("day"), "date": .string("today"),
                                                               "language": .string("zh-Hans")])])
        fixture.agent.sampleCount = { _ in 800 }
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

    func testOvernightClueIsDeviceOnlyAndNeverClaimsCheckIn() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
            presentation: ["view": .string("day"), "date": .string("yesterday"), "language": .string("zh-Hans")])])
        fixture.agent.sampleCount = { _ in nil }
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.currentNearbyFix = { XCTFail("A journal review must not start GPS"); return nil }
        fixture.agent.savedVisits = { day in
            let at = FootprintEntry.timestamp(day.start)
            return [.init(kind: .visit, at: at - 3_600_000, end: at + 28_800_000,
                          label: "Test Inn", nightStay: .lodging)]
        }
        await fixture.store.send(text: "昨天凌晨在哪里过夜？")
        let answer = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(answer.containsPrivateFootprints, true)
        XCTAssertTrue(answer.text.contains("可能在这里过夜"))
        XCTAssertFalse(answer.text.contains("已入住"))
        XCTAssertFalse(try fixture.resultJSON().contains("Test Inn"))
        XCTAssertFalse(try fixture.resultJSON().contains("过夜"))
        XCTAssertTrue(CompanionWorkspaceTurn.snapshot(fixture.store.entries, placeForID: { _ in nil }).isEmpty)
    }

    func testRecentJournalDisplaysVisitsWithoutExposingNamesOrReadingCurrentLocation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
            presentation: ["view": .string("recent"), "language": .string("zh-Hans")])])
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.currentNearbyFix = { XCTFail("Saved visits are independent of location"); return nil }
        fixture.agent.sampleCount = { _ in 5 }
        fixture.agent.savedVisits = { window in
            XCTAssertEqual(Calendar.current.dateComponents([.day], from: window.start, to: window.end).day, 7)
            let at = FootprintEntry.timestamp(window.start.addingTimeInterval(90000))
            return [.init(kind: .visit, at: at, end: at + 1500000, label: "模拟历史书店")]
        }
        await fixture.store.send(text: "你能看到我最近去了哪里吗")
        let answer = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertTrue(answer.text.contains("模拟历史书店"))
        XCTAssertEqual(answer.footprintReplay?.recent, true)
        XCTAssertFalse(answer.redactingPrivateFootprints.text.contains("模拟历史书店"))
        XCTAssertFalse(try fixture.resultJSON().contains("模拟历史书店"))
        XCTAssertEqual(try fixture.checkpoints().map(\.name), ["get_recent_footprint_visits"])
    }

    func testAgentCalendarUsesDeviceZoneAndRejectsInvalidDates() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let sent = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-02T17:20:00Z"))
        let today = CompanionFootprintDay.Intent(day: "today", language: "zh-Hans")
        XCTAssertEqual(today.query(at: sent, timeZone: zone)?.window.start,
                       ISO8601DateFormatter().date(from: "2026-12-02T16:00:00Z"))
        let invalid = CompanionFootprintDay.Intent(day: "2026-02-30", language: "en")
        XCTAssertNil(invalid.query(at: sent, timeZone: zone))
        let recent = try XCTUnwrap(CompanionFootprintDay.intent(fields: ["view": .string("recent"), "days": .number(7)], language: "en"))
        XCTAssertEqual(recent.query(at: sent, timeZone: zone)?.window.start,
                       ISO8601DateFormatter().date(from: "2026-11-26T16:00:00Z"))
    }

    @MainActor
    private final class ParkedRun: CompanionRunTransport {
        var creates = 0
        var fetches = 0
        var receipts = 0
        var message = UUID()
        var mismatch = false
        func snapshot(_ conversation: UUID, _ id: UUID, done: Bool = false) -> CompanionRun {
            .init(id: id.uuidString, conversationID: conversation.uuidString, messageID: message.uuidString,
                  status: done ? .completed : .waiting, phase: done ? .finished : .waiting, toolCalls: 1,
                  error: nil, result: nil, pendingTool: done ? nil : .init(callID: "loc", name: "get_current_location",
                      arguments: .object(["purpose": .string("display")])))
        }
        func createRun(conversationID: UUID, runID: UUID, messageID: UUID, text: String,
                       context: CompanionRunContext) async throws -> CompanionRun {
            message = messageID
            creates += 1
            XCTAssertNil(context.location)
            return snapshot(conversationID, runID)
        }
        func run(conversationID: UUID, runID: UUID) async throws -> CompanionRun {
            fetches += 1
            return snapshot(conversationID, runID)
        }
        func submitToolResult(conversationID: UUID, runID: UUID, callID: String, name: String,
                              result: [String: CompanionJSONValue]) async throws -> CompanionRun {
            receipts += 1
            XCTAssertEqual(callID, "loc")
            XCTAssertEqual(result, ["status": .string("ok")])
            return snapshot(mismatch ? UUID() : conversationID, runID, done: true)
        }
    }

    func testPermissionPauseResumesSameRunAfterRelaunchAndChecksTerminalIdentity() async throws {
        enum Pause: Error { case permission }
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suite))
        for mismatch in [false, true] {
            let question = CompanionHomeEntry(role: .user, text: "我现在在哪里")
            guard case .ready(let turn) = try await fixture.agent.prepareTurn(to: [question], acceptsLocationRequest: false)
            else { return XCTFail("Expected a DSH turn") }
            let conversation = UUID()
            let client = ParkedRun()
            client.mismatch = mismatch
            let parked = CompanionRunSession(client: client, toolExecutor: { _ in throw Pause.permission },
                                              identities: .init(defaults: defaults))
            do {
                _ = try await parked.execute(conversationID: conversation, messageID: question.id, text: turn.text, context: turn.context)
                XCTFail("Expected permission pause")
            } catch Pause.permission {}
            let restored = CompanionRunIdentityStore(defaults: defaults)
            let id = try XCTUnwrap(restored.existingRunID(for: question.id))
            let resumed = CompanionRunSession(client: client, toolExecutor: { _ in ["status": .string("ok")] }, identities: restored)
            do {
                let run = try await resumed.execute(conversationID: conversation, messageID: question.id, text: turn.text,
                                                    context: turn.context, resume: true)
                XCTAssertFalse(mismatch)
                XCTAssertEqual(UUID(uuidString: run.id), id)
            } catch CompanionRunClient.Failure.rejected { XCTAssertTrue(mismatch) }
            XCTAssertEqual(client.creates, 1)
            XCTAssertEqual(client.fetches, 1)
            XCTAssertEqual(client.receipts, 1)
            XCTAssertNil(restored.existingRunID(for: question.id))
        }
    }

    func testMapCatalogReadsAndFiltersWithoutGPS() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("No location requested"); return nil }
        let question = CompanionHomeEntry(role: .user, text: "显示地图上的咖啡馆")
        guard case .ready(let turn) = try await fixture.agent.prepareTurn(to: [question], acceptsLocationRequest: false)
        else { return XCTFail("Expected a DSH turn") }
        for name in ["list_map_experiences", "filter_visible"] {
            let receipt = try await fixture.agent.deviceContext(.init(callID: name, name: name,
                arguments: .object(["category": .string("coffee")])), request: turn, session: fixture.store.agentSession)
            XCTAssertEqual(receipt?["status"], .string("ok"))
            XCTAssertNil(receipt?["latitude"])
        }
    }

    func testApprovedPrivateAnswerIsExcludedFromNextTurn() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(reply: "private fixture", toolCalls: [.init(name: "list_saved_places", status: "ok", presentation: nil)])
        await fixture.store.send(text: "我的收藏")
        XCTAssertEqual(fixture.store.entries.last?.containsPrivateFootprints, true)
        fixture.installBackend(onTurn: { request in
            XCTAssertFalse(request.context.history.contains { $0.text == "private fixture" })
        })
        await fixture.store.send(text: "查一下明天的天气")
    }

    func testCatalogAndOriginalTextDoNotDependOnGuessingIntent() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("No tool call"); return nil }
        var reference: [String]?
        for text in ["你好", "我现在在哪里", "你知道我现在地点吗", "What's on the map?", "想找附近的早餐"] {
            let question = CompanionHomeEntry(role: .user, text: text)
            guard case .ready(let request) = try await fixture.agent.prepareTurn(to: [question], acceptsLocationRequest: false)
            else { return XCTFail("Expected a DSH turn") }
            XCTAssertEqual(text, request.text)
            let tools = request.context.deviceTools.sorted()
            if let reference { XCTAssertEqual(reference, tools) } else { reference = tools }
            XCTAssertTrue(tools.contains("get_current_location"))
            XCTAssertTrue(tools.contains("get_map_context"))
            XCTAssertFalse(tools.contains("request_location_consent"))
            XCTAssertEqual(Set(tools).count, tools.count)
            XCTAssertNil(request.context.location)
        }
    }

    func testCatalogLetsAgentAskForLocationWithoutPreReadingGPS() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.locationAccess.setEnabled(false)
        fixture.agent.currentNearbyFix = { XCTFail("Location was not approved"); return nil }
        var sent = 0
        fixture.installBackend(reply: "Use your location?", toolCalls: [
            .init(name: "request_location_consent", status: "scheduled", presentation: [:])
        ], onTurn: { request in
            sent += 1
            XCTAssertFalse(request.context.usesCurrentLocation)
            XCTAssertNil(request.context.location)
        })
        await fixture.store.send(text: "走几步能吃到什么？")
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
    }

    func testSavedGrantOnlyReadsGPSOnAnActualToolRequest() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "nearby")
        await fixture.store.send(text: "走几步能吃到什么？")
        XCTAssertEqual(fixture.receipt["latitude"]?.numberValue, EvaluationFixture.current.latitude)
        XCTAssertNil(fixture.store.entries.first?.nearbyRequest)
        fixture.agent.currentNearbyFix = { XCTFail("Unsolicited device read"); return nil }
        fixture.installBackend(reply: "Hello")
        await fixture.store.send(text: "你是什么模型？")
        XCTAssertTrue(fixture.receipt.isEmpty)
    }

    func testFirstNearbyRequestWithCatalogWaitsForOptInAndResumesTheSameTurn() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.locationAccess.setEnabled(false)
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(device: "nearby", reply: "Done", onTurn: { sent.append($0) })
        await fixture.store.send(text: "我附近有什么")
        let id = try XCTUnwrap(fixture.store.entries.first?.id)
        XCTAssertEqual(fixture.store.nearbyRequest(for: id)?.state, .consent)
        XCTAssertTrue(sent.isEmpty)
        await fixture.store.provideNearbyLocation(turnID: id)
        XCTAssertTrue(fixture.agent.locationAccess.isEnabled)
        XCTAssertEqual(sent.map { $0.messageID }, [id])
        XCTAssertNil(sent.first?.context.location)
        XCTAssertNotNil(fixture.receipt["latitude"])
    }

    func testLocationRefusalWinsOverAgentPresentation() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("Location explicitly declined"); return nil }
        fixture.installBackend(reply: "Choose an area", toolCalls: [
            .init(name: "request_location_consent", status: "scheduled", presentation: [:])
        ])
        await fixture.store.send(text: "不要用我的当前位置，找附近的咖啡馆")
        XCTAssertNil(fixture.store.entries.last?.nearbyRequest)
        XCTAssertEqual(fixture.store.entries.last?.text, "Choose an area")
    }

    func testAgentSelectsEditablePreviewsAndNoAutomaticWrite() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(toolCalls: [.init(name: "preview_calendar_coordination", status: "scheduled", presentation: [:])])
        let text = "Find when we are both free next week"
        await fixture.store.send(text: text)
        XCTAssertEqual(fixture.store.pendingPreview, .calendar(text))
        fixture.installBackend(toolCalls: [.init(name: "preview_daily_brief", status: "scheduled",
                                                 presentation: ["time": .string("08:15")])])
        await fixture.store.send(text: "每天早上八点一刻发给我晨报")
        guard case .dailyBrief(let draft) = fixture.store.pendingPreview else { return XCTFail("Preview required") }
        XCTAssertEqual(draft.localTime, "08:15")
        XCTAssertFalse(draft.includeFootprints)
        let id = UUID().uuidString.lowercased()
        fixture.installBackend(toolCalls: [.init(name: "preview_companion_check", status: "scheduled", presentation: ["id": .string(id)])])
        let change = "把提醒改到下午三点"
        await fixture.store.send(text: change)
        XCTAssertEqual(fixture.store.pendingPreview, .check(change, id))
        fixture.installBackend(reply: "这是晨报功能的介绍。")
        await fixture.store.send(text: "什么是晨报？")
        XCTAssertNil(fixture.store.pendingPreview)
    }

    func testWalkingDistanceDoesNotListPrivateStopsOrInventKilometres() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.sampleCount = { _ in 800 }
        fixture.agent.savedVisits = { window in
            [.init(kind: .visit, at: FootprintEntry.timestamp(window.start.addingTimeInterval(300)), label: "Private stop")]
        }
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
            presentation: ["view": .string("recent"), "days": .number(7), "language": .string("zh-Hans"),
                           "metric": .string("walking_distance")])])
        await fixture.store.send(text: "这七天步行了几公里？")
        let answer = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertTrue(answer.text.contains("无法算出步行里程"))
        XCTAssertTrue(answer.text.contains("800"))
        XCTAssertFalse(answer.text.contains("Private stop"))
        XCTAssertNotNil(answer.footprintReplay)
    }

    func testAgentOverviewDistinguishesPointsFromStops() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.journalSummary = { .init(trackPoints: 800, visits: 0, pending: 0, rejected: 0) }
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
                                                presentation: ["view": .string("overview"), "language": .string("zh-Hans")])])
        await fixture.store.send(text: "您能看到我的轨迹吗？")
        let answer = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertTrue(answer.text.contains("800 个轨迹点"))
        XCTAssertTrue(answer.containsPrivateFootprints == true)
        XCTAssertFalse(answer.redactingPrivateFootprints.text.contains("800"))
    }

    func testFootprintDayDiscardsResultsWhenSavedVisitScopeChanges() async throws {
        let fixture = EvaluationFixture()
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
                                                presentation: ["view": .string("day"), "date": .string("today")])])
        fixture.agent.sampleCount = { _ in 800 }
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
        fixture.installBackend(toolCalls: [.init(name: "present_device_journal", status: "scheduled",
                                                presentation: ["view": .string("day"), "date": .string("yesterday")])])
        fixture.agent.sampleCount = { _ in 800 }
        defer { fixture.cleanUp() }
        fixture.agent.savedVisitScope = { EvaluationFixture.footprintLease }
        fixture.agent.savedVisits = { day in
            let input = try XCTUnwrap(fixture.store.entries.last)
            let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: input.createdAt))
            XCTAssertEqual(day, Calendar.current.dateInterval(of: .day, for: yesterday))
            return []
        }
        await fixture.store.send(text: "Where did I go yesterday?")
        XCTAssertTrue(fixture.store.entries.last?.text.contains("800") == true)
        fixture.agent.savedVisitScope = { nil }
        fixture.agent.savedVisits = { _ in
            XCTFail("No footprint source is available")
            return []
        }
        await fixture.store.send(text: "Where did I go today?")
        XCTAssertFalse(fixture.store.entries.last?.text.contains("800") == true)
        XCTAssertFalse(fixture.store.entries.last?.text.contains("permission") == true)
    }

    func testEvalX01NamedWalkingOriginNeverUsesGPSOrFootprints() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.currentNearbyFix = { XCTFail("The traveler named a different starting point"); return nil }
        fixture.agent.savedVisits = { _ in XCTFail("Do not read footprints for the named map origin"); return [] }
        fixture.installBackend(reply: "Tokyo Station")
        for query in ["昨天没去过、从东京站步行十五分钟内的咖啡馆",
                      "Cafes I didn't visit yesterday within a 15 minute walk of Tokyo Station"] {
            await fixture.store.send(text: query)
            XCTAssertEqual(fixture.store.entries.last?.text, "Tokyo Station")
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
        fixture.installBackend(device: "nearby", reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_101", name: place.name, latitude: place.lat, longitude: place.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "周边有什么好吃的？")

        let request = try XCTUnwrap(sent.last)
        XCTAssertEqual(fixture.receipt["latitude"]?.numberValue, EvaluationFixture.current.latitude)
        XCTAssertEqual(fixture.receipt["longitude"]?.numberValue, EvaluationFixture.current.longitude)
        XCTAssertFalse(request.context.usesCurrentLocation)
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
        fixture.installBackend(device: "map", reply: "Harbor Kitchen is in the map area.",
                               places: [Self.backendPlace("exp_osm_102", name: kitchen.name, latitude: kitchen.lat, longitude: kitchen.lon)],
                               onTurn: { sent.append($0) })
        await fixture.store.send(text: "地图上那片附近有什么好吃的？")

        let request = try XCTUnwrap(sent.last)
        XCTAssertNil(request.context.location)
        XCTAssertFalse(request.context.usesCurrentLocation)
        XCTAssertTrue(request.context.deviceTools.contains("get_current_location"))
        let route = CompanionRun.PendingTool(callID: "route", name: "plan_route",
                                             arguments: .object(["destination": .string("Harbor Kitchen")]))
        let answer = await fixture.agent.executeDeviceTool(route, for: request)
        XCTAssertEqual(answer["error"], .string("route_unavailable"))
        // A map-area question searches the viewport the map shows, not the
        // center of the selected city.
        XCTAssertEqual(fixture.receipt["latitude"]?.numberValue, EvaluationFixture.selected.latitude)
        XCTAssertEqual(fixture.receipt["longitude"]?.numberValue, EvaluationFixture.selected.longitude)
        XCTAssertFalse(fixture.receipt["name"]?.stringValue?.isEmpty ?? true)
        XCTAssertEqual(fixture.store.entries.last?.mapPlaceIDs, ["exp_osm_102"])
        XCTAssertFalse(try String(contentsOf: fixture.url, encoding: .utf8).contains(String(EvaluationFixture.selected.latitude)))
        XCTAssertTrue(try fixture.checkpoints().isEmpty)
    }

    func testEvalN03DeniedStaleAndReducedKeepTheirOwnScope() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.agent.locationAccess.setEnabled(false)
        var sent: [CompanionTurnRequest] = []
        fixture.installBackend(device: "nearby", reply: "Here is a place from the search.",
                               places: [Self.backendPlace("exp_osm_103", name: "Canal Bakery", latitude: 38.72, longitude: -9.13)],
                               onTurn: { sent.append($0) })
        fixture.agent.nearbyLocationAuthorized = { false }
        await fixture.store.send(text: "周边有什么烘焙店？")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
        XCTAssertTrue(sent.isEmpty)
        fixture.agent.nearbyLocationAuthorized = { true }
        XCTAssertTrue(fixture.agent.enableNearbyLocation())
        fixture.agent.currentNearbyFix = { fixture.fix(expiresAt: .distantPast) }
        fixture.agent.requestFreshNearbyFix = {}
        await fixture.store.send(text: "周边有什么好吃的？")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .needsFix)
        XCTAssertTrue(sent.isEmpty)
        fixture.agent.currentNearbyFix = { fixture.fix(approximate: true, horizontalAccuracy: 4_250.1) }
        await fixture.store.send(text: "周边有什么好吃的？")
        let reply = try XCTUnwrap(fixture.store.entries.last)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(reply.mapPlaceIDs, ["exp_osm_103"])
        let request = try XCTUnwrap(sent.last)
        XCTAssertEqual(fixture.receipt["approximate"], .bool(true))
        XCTAssertEqual(fixture.receipt["accuracy"]?.numberValue, 4_250.1)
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
        fixture.installBackend(device: "nearby", reply: "Here is a place from the search.",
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
        fixture.installBackend(device: "nearby", reply: "Here are some nearby cafes.",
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
        XCTAssertTrue(agent.enableNearbyLocation())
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
        XCTAssertNil(request.context.location)
        XCTAssertTrue(request.context.deviceTools.contains("get_current_location"))
        XCTAssertFalse(request.text.contains("39.0123456"))
        XCTAssertFalse(request.text.contains("116.0765432"))
        XCTAssertFalse(request.text.contains("Singapore"))
        let persisted = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(persisted.contains("39.0123456"))
        XCTAssertFalse(persisted.contains("116.0765432"))
        XCTAssertEqual(CompanionHomeStore(url: url).entries.last?.mapPlaceIDs, [venue.id])
    }

    func testMissingOrStaleForegroundFixPausesDeviceRequestWithoutSubstitutingMap() async throws {
        let fixture = EvaluationFixture()
        defer { fixture.cleanUp() }
        fixture.installBackend(device: "nearby")
        fixture.agent.locationAccess.setEnabled(false)
        await fixture.store.send(text: "周边有什么好吃的")
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .consent)
        fixture.agent.nearbyFixWait = .milliseconds(20)
        fixture.agent.requestFreshNearbyFix = {}
        fixture.agent.currentNearbyFix = { fixture.fix(expiresAt: .distantPast) }
        await fixture.store.provideNearbyLocation(turnID: try XCTUnwrap(fixture.store.entries.last?.id))
        XCTAssertEqual(fixture.store.entries.last?.nearbyRequest?.state, .needsFix)
        XCTAssertTrue(fixture.receipt.isEmpty)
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
        let suite = "nearby-eval-\(UUID())"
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
            XCTAssertTrue(agent.enableNearbyLocation())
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
        var receipt: [String: CompanionJSONValue] = [:]
        func installBackend(device: String? = nil, reply: String = "Here is a place from the search.",
                            sources: [String]? = nil,
                            toolCalls: [CompanionRun.ToolCall]? = nil,
                            places: [CompanionRun.Cards.Place]? = nil,
                            route: CompanionJSONValue? = nil,
                            placeOrigin: String? = nil,
                            onTurn: ((CompanionTurnRequest) -> Void)? = nil) {
            receipt = [:]
            agent.backendTurn = { [unowned self] request, conversationID in
                XCTAssertNil(request.context.location, "The initial message must not carry GPS")
                if let device {
                    let isMap = device == "map"
                    let pending = CompanionRun.PendingTool(callID: "device", name: isMap ? "get_map_context" : "get_current_location",
                      arguments: .object(isMap ? [:] : ["purpose": .string(device)]))
                    let result = try await self.agent.deviceContext(pending, request: request,
                        session: self.agent.journalStore?.agentSession ?? self.store.agentSession)
                    self.receipt = try XCTUnwrap(result)
                    XCTAssertEqual(self.receipt["status"], .string("ok"))
                    if device == "route" { XCTAssertEqual(self.receipt.count, 1) }
                    if device == "display" {
                        XCTAssertNil(self.receipt["latitude"])
                        XCTAssertNil(self.receipt["longitude"])
                    }
                }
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
            agent.savedVisits = { _ in nil }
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
