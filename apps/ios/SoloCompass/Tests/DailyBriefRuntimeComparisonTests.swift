import CoreLocation
import Foundation
import XCTest
@testable import SoloCompass

@MainActor
final class DailyBriefRuntimeComparisonTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Tool: Decodable {
            let name: String
            let description: String
        }

        struct Scenario: Decodable {
            struct Origin: Decodable {
                let latitude: Double
                let longitude: Double
            }

            struct Candidate: Decodable {
                let id: String
                let name: String
                let latitude: Double
                let longitude: Double
                let walkingSeconds: Double?
                let visitedYesterday: Bool

                func mapItem() throws -> OverpassService.POI {
                    let nativePrefix = "exp_osm_"
                    XCTAssertTrue(id.hasPrefix(nativePrefix))
                    let osmID = try XCTUnwrap(Int64(id.dropFirst(nativePrefix.count)))
                    return .init(osmId: osmID, name: name, nameEn: nil, lat: latitude, lon: longitude,
                                 tags: ["source": "mapkit", "amenity": "cafe"])
                }
            }

            let id: String
            let prompt: String
            let arguments: [String: String]
            let origin: Origin
            let candidates: [Candidate]
            let expectedIds: [String]
            let expectedBaselineIds: [String]
            let coverage: String?
        }

        let tool: Tool
        let scenarios: [Scenario]
    }

    private enum Runtime: String, CaseIterable {
        case baseline = "swift-baseline"
        case enhanced = "swift-enhanced"

        var origin: String { self == .baseline ? "explicit_coordinates" : "authorized_location" }
    }

    func testX03PairedSwiftRuntimeScenarios() async throws {
        let fixtureURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "x03-scenarios", withExtension: "json"))
        let data = try Data(contentsOf: fixtureURL)
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tool = try XCTUnwrap(document["tool"] as? [String: Any])
        let parameters = try XCTUnwrap(tool["parameters"])
        let schema = try JSONSerialization.data(withJSONObject: parameters, options: [.sortedKeys])

        XCTAssertEqual(fixture.scenarios.map(\.id), ["nearby", "daily-brief", "constrained-nearby"])
        for scenario in fixture.scenarios {
            for runtime in Runtime.allCases {
                try await measure(scenario, tool: fixture.tool, schema: schema, runtime: runtime)
            }
        }
    }

    private func measure(_ scenario: Fixture.Scenario, tool: Fixture.Tool, schema: Data, runtime: Runtime) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("daily-brief-x03-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "daily-brief-x03-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = UserPreferences(defaults: defaults)
        let locationManager = CLLocationManager()
        let location = LocationService(manager: locationManager)
        locationManager.delegate = nil
        location.updateAuthorization(.authorizedWhenInUse, accuracy: .fullAccuracy)
        let experience = ExperienceService(seed: [])
        let ai = AIService(useSharedCache: false)
        let map = MapViewModel(locationService: location, experienceService: experience, aiService: ai, preferences: preferences)
        defer { withExtendedLifetime(map) {} }
        let router = VoiceAgentToolRouter(mapViewModel: map, preferences: preferences)
        let agent = CompanionHomeAgent(aiService: ai, experienceService: experience)
        let store = CompanionHomeStore(url: directory.appendingPathComponent("v1.json"))
        store.configure(agent: agent)
        agent.toolRouter = router

        let origin = scenario.origin
        let fix = CompanionNearbySearch.Fix(latitude: origin.latitude, longitude: origin.longitude,
                                            expiresAt: Date().addingTimeInterval(60), isApproximate: false)
        agent.nearbyLocationAuthorized = { true }
        XCTAssertTrue(agent.grantNearbyLocationForCurrentSession())
        agent.currentNearbyFix = { fix }
        if runtime == .baseline {
            // A user-selected public map scope exercises the original search path in the same app build.
            XCTAssertTrue(store.setNextTurnArea(.init(name: "Fixture map area", latitude: origin.latitude, longitude: origin.longitude)))
        }

        var placeProviderCalls = 0
        var routeCandidateIDs: [String] = []
        var footprintReads = 0
        let places = try scenario.candidates.map { try $0.mapItem() }
        router.searchNearbyPlaces = { query, center, radius in
            placeProviderCalls += 1
            XCTAssertEqual(query, scenario.arguments["query"])
            XCTAssertEqual(center.latitude, origin.latitude, accuracy: 0.000001)
            XCTAssertEqual(center.longitude, origin.longitude, accuracy: 0.000001)
            XCTAssertEqual(radius, 2_000)
            return places
        }
        agent.nearbyWalkingTime = { sampledFix, candidate in
            XCTAssertEqual(sampledFix.latitude, origin.latitude, accuracy: 0.000001)
            XCTAssertEqual(sampledFix.longitude, origin.longitude, accuracy: 0.000001)
            routeCandidateIDs.append(candidate.id)
            return try XCTUnwrap(scenario.candidates.first { $0.id == candidate.id }).walkingSeconds
        }
        let footprintScope = CompanionVisitEvidenceScope(journal: .init(scope: "x03", generation: 1), accessRevision: 0)
        agent.nearbyFootprintEvidenceScope = { footprintScope }
        agent.nearbyYesterdayVisits = { day in
            footprintReads += 1
            let visitedAt = day.start.addingTimeInterval(12 * 60 * 60)
            XCTAssertTrue(day.contains(visitedAt))
            return scenario.candidates.filter(\.visitedYesterday).map { candidate in
                FootprintEntry(kind: .visit, at: FootprintEntry.timestamp(visitedAt),
                               end: FootprintEntry.timestamp(visitedAt.addingTimeInterval(20 * 60)),
                               latitude: candidate.latitude, longitude: candidate.longitude, accuracy: 10, label: candidate.name)
            }
        }

        var modelCalls = 0
        var toolContent: [String: Any] = [:]
        var groundedIDs: [String] = []
        let arguments = try JSONSerialization.data(withJSONObject: scenario.arguments, options: [.sortedKeys])
        agent.messageSender = { messages, tools in
            modelCalls += 1
            XCTAssertEqual(messages.last(where: { $0.role == .user })?.content?.components(separatedBy: "\n\n").first, scenario.prompt)
            if modelCalls == 1 {
                let searchTool = try XCTUnwrap(tools.first { $0.name == tool.name })
                XCTAssertEqual(searchTool.description, tool.description)
                let actualSchema = try JSONSerialization.jsonObject(with: Data(searchTool.parametersJSON.utf8))
                XCTAssertEqual(try JSONSerialization.data(withJSONObject: actualSchema, options: [.sortedKeys]), schema)
                let call = VoiceAgentSession.ToolCall(id: "x03-\(scenario.id)", name: tool.name,
                                                      argumentsJSON: String(decoding: arguments, as: UTF8.self))
                return .init(content: nil, toolCalls: [call])
            }
            XCTAssertEqual(modelCalls, 2)
            if runtime == .enhanced { XCTAssertTrue(tools.isEmpty) }
            let receipt = try XCTUnwrap(messages.last(where: { $0.role == .tool }))
            XCTAssertEqual(receipt.name, tool.name)
            XCTAssertEqual(receipt.toolCallId, "x03-\(scenario.id)")
            let content = try XCTUnwrap(receipt.content)
            toolContent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
            let records = try XCTUnwrap(toolContent["actual_experience_records"] as? [[String: Any]])
            groundedIDs = records.compactMap { $0["id"] as? String }
            let names = records.compactMap { $0["name"] as? String }
            return .init(content: names.joined(separator: "、"), toolCalls: [])
        }

        let clock = ContinuousClock()
        let start = clock.now
        let observeFirstCard = Task { @MainActor () -> ContinuousClock.Instant? in
            while !Task.isCancelled {
                if store.entries.contains(where: { $0.role == .companion && !$0.mapPlaceIDs.isEmpty }) { return clock.now }
                try? await Task.sleep(for: .milliseconds(1))
            }
            return nil
        }
        defer { observeFirstCard.cancel() }
        await store.send(text: scenario.prompt)
        let finished = clock.now
        let elapsedMs = milliseconds(start.duration(to: finished))

        let user = try XCTUnwrap(store.entries.first(where: { $0.role == .user }))
        let reply = store.entries.first(where: { $0.replyToID == user.id && $0.role == .companion })
        let cardIDs = reply?.mapPlaceIDs ?? []
        if cardIDs.isEmpty { observeFirstCard.cancel() }
        let observed = await observeFirstCard.value
        let firstCardMs = observed.map { milliseconds(start.duration(to: min($0, finished))) }
        let calls = store.toolJournal(for: user.id).flatMap(\.calls)
        let coverage = toolContent["footprint_coverage"] as? String
        let actualOrigin = toolContent["origin_source"] as? String
        let completed = store.activity == .completed(user.id) && reply?.status == .delivered
        let correct = completed && cardIDs == scenario.expectedIds && (scenario.coverage == nil || coverage == scenario.coverage)
        let metrics: [String: Any] = [
            "runtime": runtime.rawValue, "scenario": scenario.id, "modelCalls": modelCalls,
            "toolCalls": calls.count, "toolNames": calls.map(\.name), "placeProviderCalls": placeProviderCalls,
            "routeProviderCalls": routeCandidateIDs.count, "footprintReads": footprintReads,
            "elapsedMs": elapsedMs, "firstCardMs": firstCardMs.map { $0 as Any } ?? NSNull(),
            "firstCardBoundary": "native chat entry exposed card IDs",
            "costUSD": 0, "inputTokens": NSNull(), "outputTokens": NSNull(),
            "tokenReason": "scripted provider has no tokenizer", "completed": completed, "correct": correct,
            "candidateIds": cardIDs, "origin": actualOrigin.map { $0 as Any } ?? NSNull(),
            "footprintCoverage": coverage.map { $0 as Any } ?? NSNull()
        ]
        let encodedMetrics = try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys])
        print("X03_METRIC \(String(decoding: encodedMetrics, as: UTF8.self))")
        if runtime == .enhanced {
            let receipt: [String: Any] = ["scenario": scenario.id, "receipt": toolContent]
            let encodedReceipt = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
            print("X03_RECEIPT \(String(decoding: encodedReceipt, as: UTF8.self))")
        }

        let expected = runtime == .baseline ? scenario.expectedBaselineIds : scenario.expectedIds
        XCTAssertTrue(completed, "\(runtime.rawValue)/\(scenario.id)")
        XCTAssertEqual(modelCalls, 2)
        XCTAssertEqual(calls.map(\.name), [tool.name])
        XCTAssertEqual(calls.first?.argumentsJSON, String(decoding: arguments, as: UTF8.self))
        XCTAssertEqual(calls.first?.state, .completed)
        XCTAssertEqual(placeProviderCalls, 1)
        XCTAssertEqual(actualOrigin, runtime.origin)
        XCTAssertEqual(groundedIDs, expected)
        XCTAssertEqual(cardIDs, expected)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(firstCardMs), 0)
        if runtime == .enhanced, let expectedCoverage = scenario.coverage {
            XCTAssertEqual(coverage, expectedCoverage)
            XCTAssertEqual(footprintReads, 1)
            XCTAssertEqual(routeCandidateIDs.sorted(), scenario.candidates.filter { !$0.visitedYesterday }.map(\.id).sorted())
        } else {
            XCTAssertEqual(footprintReads, 0)
            XCTAssertTrue(routeCandidateIDs.isEmpty)
        }
    }

    private func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}
