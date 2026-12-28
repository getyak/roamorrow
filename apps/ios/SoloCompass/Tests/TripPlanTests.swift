#if DEBUG
import CoreLocation
import MapKit
import XCTest
@testable import SoloCompass

@MainActor
final class TripPlanTests: XCTestCase {
    func testIllustratedPinsStayOnTheirCoordinates() throws {
        // The hotel and station are only a few points apart at the overview zoom.
        let base = FootprintPostcardViewport(center: MKMapPoint(x: 215_000_000, y: 105_000_000), span: 39_300)
        let points = [("hotel", MKMapPoint(x: base.x - 2300, y: base.y + 9400)),
                      ("station", MKMapPoint(x: base.x - 2100, y: base.y + 9100)),
                      ("market", MKMapPoint(x: base.x + 2300, y: base.y - 9400))]
        let size = CGSize(width: 393, height: 534)
        for factor in [0.55, 0.8, 1.0, 1.3, 1.65, 2.72] {
            let camera = TripPaperCamera(zoom: factor)
            let view = camera.viewport(base, size: size)
            for selection in ["hotel", "station", "market"] {
                let pins = TripPaperPin.layout(points: points, viewport: view, size: size, selected: selection)
                for (id, point) in points {
                    XCTAssertEqual(try XCTUnwrap(pins[id]).anchor, view.position(point, in: size))
                }
                let station = try XCTUnwrap(pins["station"])
                let hotel = try XCTUnwrap(pins["hotel"])
                XCTAssertGreaterThan(station.anchor.x, hotel.anchor.x)
                if factor < 2 {
                    let first = try XCTUnwrap(station.label)
                    let second = try XCTUnwrap(hotel.label)
                    XCTAssertGreaterThanOrEqual(abs(first.y - second.y), 44)
                    XCTAssertGreaterThan(first.x, second.x)
                }
            }
        }
        let edge = MKMapPoint(x: base.x + 19250, y: base.y - 23400)
        let pin = try XCTUnwrap(TripPaperPin.layout(points: [("edge", edge)], viewport: base,
                                                   size: size, selected: "edge")["edge"])
        XCTAssertEqual(pin.anchor, CGPoint(x: 389, y: 33))
        XCTAssertLessThan(try XCTUnwrap(pin.label).x, size.width - 57)
    }

    func testTripCameraPreservesFingerPositionAndDrag() {
        let center = MKMapPoint(x: 210_000_000, y: 115_000_000)
        let base = FootprintPostcardViewport(center: center, span: 40_000)
        let location = MKMapPoint(x: center.x + 3400, y: center.y - 5100)
        for size in [CGSize(width: 393, height: 534), CGSize(width: 700, height: 245)] {
            let camera = TripPaperCamera()
            let finger = camera.viewport(base, size: size).position(location, in: size)
            let zoomed = camera.applying(.init(factor: 2.4, point: finger), size: size)
            let fixed = zoomed.viewport(base, size: size).position(location, in: size)
            XCTAssertEqual(fixed.x, finger.x, accuracy: 0.001)
            XCTAssertEqual(fixed.y, finger.y, accuracy: 0.001)
            var pan = TripMapMotion()
            pan.translation = CGSize(width: -37, height: 61)
            let moved = zoomed.applying(pan, size: size).viewport(base, size: size).position(location, in: size)
            XCTAssertEqual(moved.x, finger.x - 37, accuracy: 0.001)
            XCTAssertEqual(moved.y, finger.y + 61, accuracy: 0.001)
        }
    }

    func testChatTripApprovalAndPace() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let scope = TravelScope(owner: "chat-trip", generation: 1)
        let key = Data(repeating: 7, count: 32)
        let file = folder.appending(path: "trips.sealed")
        let workspace = try TripWorkspace(url: file, scope: scope, key: key)
        let input = """
        {"title":"Kyoto","summary":"tea","days":[{"date":"2025-05-01","city":"Kyoto","timezone":"Asia/Tokyo","stops":[
          {"title":"walk","time":"09:00","minutes":60},{"title":"tea","time":"15:00","minutes":60,"locked":true}]}]}
        """
        let source = try JSONDecoder().decode(ChatTrip.Create.self, from: Data(input.utf8)).proposal()
        try workspace.stageChat(source, session: "a", message: UUID(), call: "draft")
        XCTAssertTrue(workspace.trips.isEmpty)
        let card = try XCTUnwrap(workspace.chatTrip("a"))
        XCTAssertThrowsError(try workspace.approveChat(card, session: "b"))
        let saved = try workspace.approveChat(card, session: "a")
        XCTAssertThrowsError(try workspace.approveChat(card, session: "a"))
        let reopened = try TripWorkspace(url: file, scope: scope, key: key)
        let (plan, revision) = try reopened.chatSource("a")
        XCTAssertEqual(plan.tripId, saved.id)
        let stops = plan.plan.days[0].stops
        func edit(_ id: String, _ time: String) throws -> TripProposal {
            let raw = """
            {"summary":"later","revision":"\(revision)","changes":[{"action":"update","id":"\(id)","time":"\(time)"}]}
            """
            return try JSONDecoder().decode(ChatTrip.Edit.self, from: Data(raw.utf8)).applying(to: plan)
        }
        XCTAssertThrowsError(try edit(stops[1].id, "16:00"))
        XCTAssertThrowsError(try edit(stops[0].id, "14:30"))
        let revised = try edit(stops[0].id, "10:00")
        XCTAssertEqual(revised.plan.days[0].stops[1], stops[1])
        try reopened.stageChat(revised, session: "a", message: UUID(), call: "edit")
        let stale = try XCTUnwrap(reopened.chatTrip("a"))
        try reopened.applyTrip(try edit(stops[0].id, "11:00"))
        XCTAssertThrowsError(try reopened.approveChat(stale, session: "a"))
        XCTAssertEqual(try reopened.chatSource("a").0.plan.days[0].stops.first?.time, "11:00")
        var mapped = plan.plan.days[0]
        var dinner = TripStop(id: "dinner", time: "18:00", title: "Dinner", durationMinutes: 75, activity: .indoor, locked: false)
        dinner.kind = .food
        dinner.place = TripPlace(name: "Example", latitude: 35, longitude: 135, address: "Example branch")
        mapped.stops.append(dinner)
        let moved = try mapped.assigning(["dinner", stops[0].id])
        XCTAssertEqual(moved[0].time, "09:00")
        XCTAssertEqual(moved[1], stops[1])
        XCTAssertEqual(moved[2].time, "18:00")
        XCTAssertEqual(try JSONDecoder().decode([TripStop].self, from: JSONEncoder().encode(moved)), moved)
        XCTAssertThrowsError(try mapped.assigning([stops[1].id, "dinner"]))
        let scopeDay = plan.plan.days[0]
        let selection = TripChatFocus(tripID: saved.id, version: saved.version, date: scopeDay.date, stopIDs: [stops[0].id])
        try selection.validate(plan)
        XCTAssertThrowsError(try reopened.chatSource(selection.key("a"), selection: selection))
        let currentTrip = try XCTUnwrap(reopened.trip(saved.id))
        let focused = TripChatFocus(tripID: saved.id, version: currentTrip.version, date: scopeDay.date, stopIDs: [stops[0].id])
        let selected = try reopened.chatSource(focused.key("a"), selection: focused)
        XCTAssertEqual(selected.0.plan, currentTrip.plan)
        XCTAssertEqual(try reopened.chatSource("a").0.plan, currentTrip.plan)
        func operation(_ id: String, date: String) throws -> ChatTrip.Change {
            let raw = """
            {"action":"update","id":"\(id)","date":"\(date)","time":"13:00"}
            """
            return try JSONDecoder().decode(ChatTrip.Change.self, from: Data(raw.utf8))
        }
        try focused.check([operation(stops[0].id, date: scopeDay.date)])
        XCTAssertThrowsError(try focused.check([operation(stops[1].id, date: scopeDay.date)]))
        XCTAssertThrowsError(try focused.check([operation(stops[0].id, date: "2025-05-02")]))
        var tight = currentTrip
        tight.plan.days[0].stops[0].time = "14:00"
        let pair = tight.plan.days[0]
        let repair = try XCTUnwrap(TripGapRepair.proposal(tight, day: pair, from: pair.stops[0], to: pair.stops[1],
                                                         requiredMinutes: 15, summary: "buffer"))
        XCTAssertEqual(repair.plan.days[0].stops[0].time, "13:45")
        XCTAssertEqual(repair.plan.days[0].stops[1], stops[1])
        XCTAssertNil(TripGapRepair.proposal(currentTrip, day: currentTrip.plan.days[0], from: currentTrip.plan.days[0].stops[0],
                                            to: stops[1], requiredMinutes: 15, summary: "buffer"))
        tight.plan.days[0].stops[0].locked = true
        XCTAssertNil(TripGapRepair.proposal(tight, day: tight.plan.days[0], from: tight.plan.days[0].stops[0],
                                            to: stops[1], requiredMinutes: 15, summary: "buffer"))
        var example = saved
        example.isExample = true
        let pace = TripPace.summary(trips: [saved, example], durations: [5, 48, 60, 76, 720], now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(pace, TripPace(plannedDays: 1, stopsPerDay: 2, sampledStops: 3, typicalMinutes: 60))
        XCTAssertNil(TripPace.summary(trips: nil, durations: [60], now: Date()).typicalMinutes)
    }

    private func plannerRequest(_ note: String) -> TripAgentPlanner.Request {
        let city = TripPlannerDestination(id: "cmi", name: "Chiang Mai", center: nil)
        return TripAgentPlanner.Request(destination: city, scenario: .weekend, start: Date(timeIntervalSince1970: 1_900_000_000),
                                        dayCount: 1, interest: .coffee,
                                        coarseOrigin: CLLocationCoordinate2D(latitude: 18.777777, longitude: 98.999999),
                                        idea: note)
    }

    private func inPlanner(_ request: TripAgentPlanner.Request, scope: TravelScope? = nil,
                           choose: TripAgentPlanner.SelectionProvider) async throws -> TripProposal {
        let suite = "test.trip-planner-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UserPreferences(defaults: defaults)
        preferences.lastSelectedCity = "private-last-city"
        return try await TripAgentPlanner.generate(request, catalog: ExperienceService.hardcodedSeed,
            preferences: preferences, scope: scope ?? TripWorkspace.currentScope,
            now: Date(timeIntervalSince1970: 1_800_000_000), choose: choose)
    }

    func testIdeaOnlyEntersTheExplicitRequestAndDoesNotFillAQuietDay() async throws {
        let idea = "Just one stop for coffee, then a long break"
        let request = plannerRequest("  \(idea)\n")
        var calls = 0
        let proposal = try await inPlanner(request) { messages, tool in
            calls += 1
            XCTAssertEqual(tool.name, "choose_itinerary_stops")
            XCTAssertEqual(messages.count, 2)
            let instruction = try XCTUnwrap(messages.first?.content)
            XCTAssertFalse(instruction.contains(idea))
            let raw = try XCTUnwrap(messages.last?.content)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            XCTAssertEqual(json["idea"] as? String, idea)
            XCTAssertEqual(Set(json.keys), ["days", "scenario", "interest", "places", "idea"])
            for omitted in ["18.777777", "98.999999", "private-last-city", "exp_cmi_", "Soi 7"] {
                XCTAssertFalse(raw.contains(omitted))
            }
            let places = try XCTUnwrap(json["places"] as? [[String: Any]])
            XCTAssertGreaterThan(places.count, 1)
            let cafe = try XCTUnwrap(places.first { $0["title"] as? String == "Nimman Roasters" })
            let ref = try XCTUnwrap(cafe["ref"] as? Int)
            return #"{"days":[[\#(ref)]],"title":"An unhurried morning"}"#
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(proposal.plan.days.first?.stops.map(\.title), ["Nimman Roasters"])
        XCTAssertTrue(proposal.plan.title.contains("An unhurried morning"))
        XCTAssertTrue(proposal.summary.contains(tripText("agent.ideaDraft", "")))
        let encoded = try JSONEncoder().encode(proposal)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(idea))
        try proposal.plan.validate()
    }

    func testExplicitStartHourFitsTheBookshopWindowAndDoesNotQuoteTheIdea() async throws {
        let result = try await inPlanner(plannerRequest("Books after three")) { messages, tool in
            let raw = try XCTUnwrap(messages.last?.content)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let dates = try XCTUnwrap(json["days"] as? [[String: Any]])
            XCTAssertEqual(dates.first?["allowedHours"] as? [Int], [9, 21])
            let places = try XCTUnwrap(json["places"] as? [[String: Any]])
            let bookshop = try XCTUnwrap(places.first { $0["title"] as? String == "Backstreet Books" })
            XCTAssertEqual(bookshop["suggestedHours"] as? [[Int]], [[13, 18]])
            let ref = try XCTUnwrap(bookshop["ref"] as? Int)
            let content = #"{"days":[[\#(ref)]],"startHours":[15],"title":"BOOKS AFTER THREE"}"#
            let call = ["id": "fixture", "function": ["name": tool.name, "arguments": content]] as [String: Any]
            let payload = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["tool_calls": [call]]]]])
            return TripAgentPlanner.selectionJSON(try AIService.parseAgentResponse(payload))
        }
        let chosen = try XCTUnwrap(result.plan.days.first?.stops.first)
        XCTAssertEqual(chosen.time, "15:00")
        XCTAssertEqual(chosen.title, "Backstreet Books")
        XCTAssertFalse(result.plan.title.contains("BOOKS AFTER THREE"))
    }

    func testLaterIdeaCanMoveANearbyOutingBeyondTheEmptyDefaultWindow() async throws {
        let city = TripPlannerDestination(id: "cmi", name: "Chiang Mai", center: nil)
        let request = TripAgentPlanner.Request(destination: city, scenario: .nearby,
            start: Date(timeIntervalSince1970: 1_900_000_000), dayCount: 1, interest: nil, coarseOrigin: nil,
            idea: "傍晚去散步")
        let suite = "test.trip-evening-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UserPreferences(defaults: defaults)
        let sunset = try XCTUnwrap(ExperienceService.hardcodedSeed.first { $0.id == "exp_cmi_suan_dok_sunset" })
        let result = try await TripAgentPlanner.generate(request, catalog: [sunset], preferences: preferences,
            scope: TripWorkspace.currentScope, now: Date(timeIntervalSince1970: 1_800_000_000)) { _, _ in
            #"{"days":[[0]],"startHours":[17],"title":"一起傍晚去散步"}"#
        }
        XCTAssertEqual(result.plan.days.first?.stops.first?.time, "17:00")
        XCTAssertFalse(result.plan.title.contains(request.idea))
        do {
            _ = try await TripAgentPlanner.generate(request, catalog: [sunset], preferences: preferences,
                scope: TripWorkspace.currentScope, now: Date(timeIntervalSince1970: 1_800_000_000)) { _, _ in nil }
            XCTFail("An empty day cannot be presented as a successful draft")
        } catch TripAgentPlanner.Failure.noAvailableTimes {}
    }

    func testInvalidHoursDoNotShiftLaterDaysOrAllowOtherTools() throws {
        for hours in [[-1, 4], [7, 24], [], [8], [9, 10, 11]] {
            let data = try JSONSerialization.data(withJSONObject: ["days": [[0], [1]], "startHours": hours])
            let picks = try XCTUnwrap(TripAgentPlanner.parseSelections(String(decoding: data, as: UTF8.self),
                                                                         allowed: [0..<1, 1..<2], scenario: .weekend))
            XCTAssertNil(picks.startHours)
            XCTAssertEqual(picks.days, [[0], [1]])
        }
        let raw = #"{"days":[[0]]}"#
        let wrong = VoiceAgentSession.ToolCall(id: "test", name: "other", argumentsJSON: raw)
        let right = VoiceAgentSession.ToolCall(id: "test2", name: "choose_itinerary_stops", argumentsJSON: raw)
        XCTAssertNil(TripAgentPlanner.selectionJSON(.init(content: raw, toolCalls: [wrong])))
        XCTAssertNil(TripAgentPlanner.selectionJSON(.init(content: nil, toolCalls: [right, right])))
        XCTAssertEqual(TripAgentPlanner.selectionJSON(.init(content: raw, toolCalls: [])), raw)
    }

    func testLateStartNeverSchedulesAnUnavailableCafe() async throws {
        let result = try await inPlanner(plannerRequest("coffee at night")) { messages, _ in
            let raw = try XCTUnwrap(messages.last?.content)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            let places = try XCTUnwrap(json["places"] as? [[String: Any]])
            let cafe = try XCTUnwrap(places.first { $0["title"] as? String == "Nimman Roasters" })
            let ref = try XCTUnwrap(cafe["ref"] as? Int)
            return #"{"days":[[\#(ref)]],"startHours":[20],"title":"After dark"}"#
        }
        XCTAssertEqual(result.summary, tripText("agent.ideaFallback", ""))
        XCTAssertFalse(result.plan.title.contains("After dark"))
        for stop in result.plan.days[0].stops where stop.title == "Nimman Roasters" {
            XCTAssertLessThan(stop.startMinute, 11 * 60)
        }
    }

    func testNoIdeaUsesTheExistingCatalogPathAndOmitsTheField() async throws {
        let result = try await inPlanner(plannerRequest(" \n  ")) { messages, _ in
            let raw = try XCTUnwrap(messages.last?.content)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
            XCTAssertNil(json["idea"])
            return nil
        }
        XCTAssertGreaterThan(result.plan.days[0].stops.count, 1)
        XCTAssertEqual(result.summary, tripText("agent.catalogDraft", ""))
    }

    func testFailedOrUnusableIdeaSelectionIdentifiesCatalogFallback() async throws {
        for reply in [nil, "bad format", #"{"days":[[99]],"title":"Unverified"}"#] as [String?] {
            let result = try await inPlanner(plannerRequest("only one stop")) { _, _ in reply }
            XCTAssertEqual(result.summary, tripText("agent.ideaFallback", ""))
            XCTAssertFalse(result.plan.title.contains("Unverified"))
            XCTAssertFalse(result.plan.days[0].stops.isEmpty)
        }
    }

    func testPlanIdeaLimitsRejectOversizedTextWithoutSilentlyTruncating() async throws {
        XCTAssertFalse(TripAgentPlanner.Idea(String(repeating: "读", count: 200)).tooLong)
        for idea in [String(repeating: "读", count: 201), "x" + String(repeating: "\u{301}", count: 420)] {
            XCTAssertTrue(TripAgentPlanner.Idea(idea).tooLong)
            do {
                _ = try await inPlanner(plannerRequest(idea)) { _, _ in XCTFail("sent oversized text"); return nil }
                XCTFail("accepted oversized input")
            } catch TravelResearchError.invalidArguments {}
        }
    }

    func testNoIdeaRequestAfterAccountSwitchOrCancellation() async throws {
        var stale = TripWorkspace.currentScope
        stale.generation &+= 1
        do {
            _ = try await inPlanner(plannerRequest("slow pace"), scope: stale) { _, _ in
                XCTFail("sent across accounts"); return nil
            }
            XCTFail("accepted stale scope")
        } catch is CancellationError {}
        do {
            _ = try await inPlanner(plannerRequest("slow pace")) { _, _ in throw CancellationError() }
            XCTFail("returned a fallback after cancellation")
        } catch is CancellationError {}
    }

    func testNewPlannerDraftCanBeRenamedWithoutChangingTheRoute() throws {
        var proposal = TripProposal(tripId: nil, baseVersion: nil, summary: "Preview", plan: TripExamples.preview.plan)
        let revised = try XCTUnwrap(proposal.renamedForReview("  Morning \n light   "))
        XCTAssertEqual(revised.plan.title, "Morning light")
        XCTAssertEqual(revised.plan.days, proposal.plan.days)
        XCTAssertEqual(revised.plan.handbook, proposal.plan.handbook)
        XCTAssertEqual(revised.summary, proposal.summary)
        XCTAssertNil(proposal.renamedForReview(" \n "))
        let padded = String(repeating: "字", count: 160) + "  "
        XCTAssertEqual(TripProposal.reviewTitle(padded).count, 160)
        XCTAssertNotNil(proposal.renamedForReview(padded))
        XCTAssertNil(proposal.renamedForReview(String(repeating: "字", count: 161)))
        proposal.tripId = "existing"
        XCTAssertNil(proposal.renamedForReview("Another name"))
    }

    func testPlannerNamesOnlySurviveWhenTheChosenStopsFitTheirDates() throws {
        let input = #"{"days":[[0],[1]],"title":"  茶香与河风  "}"#
        let chosen = try XCTUnwrap(TripAgentPlanner.parseSelections(input, allowed: [0..<1, 1..<3], scenario: .weekend))
        let days = Array(TripExamples.preview.plan.days.prefix(2))
        let ids = try days.map { try XCTUnwrap($0.stops.first?.id) }
        let all = chosen.contribution(to: days, catalogIDs: ids)
        XCTAssertTrue(all.applied)
        XCTAssertEqual(all.title, "茶香与河风")
        let partial = chosen.contribution(to: days, catalogIDs: [ids[0], "unavailable"])
        XCTAssertTrue(partial.applied)
        XCTAssertNil(partial.title)
        let wrongDays = chosen.contribution(to: days, catalogIDs: Array(ids.reversed()))
        XCTAssertFalse(wrongDays.applied)
        XCTAssertNil(wrongDays.title)
    }

    func testPlannerOptionalNameCannotInvalidateAValidOrderOrSupplyAnExternalLink() throws {
        let raw = #"{"days":[[0]],"title":false}"#
        let malformed = try XCTUnwrap(TripAgentPlanner.parseSelections(raw, allowed: [0..<1], scenario: .nearby))
        XCTAssertNil(malformed.title)
        XCTAssertEqual(malformed.days, [[0]])
        for title in ["预订已确认", "已 预 订", "营业中", "已出票", "免费入场", "Free Entry",
                      "Reservation Confirmed", "Tickets BOOKED", "Open today",
                      "", " ( ) ", "https://example.org", "Road\nTrip", "At 7 PM", "Ab\u{202e}cd", String(repeating: "x", count: 49)] {
            let data = try JSONSerialization.data(withJSONObject: ["title": title, "days": [[0]]])
            let selection = try XCTUnwrap(TripAgentPlanner.parseSelections(String(decoding: data, as: UTF8.self),
                                                                          allowed: [0..<1], scenario: .nearby))
            XCTAssertNil(selection.title)
            XCTAssertEqual(selection.days, [[0]])
        }
        let legacy = try XCTUnwrap(TripAgentPlanner.parseSelections(#"{"days":[[0]]}"#, allowed: [0..<1], scenario: .nearby))
        XCTAssertNil(legacy.title)
        XCTAssertEqual(legacy.days, [[0]])
    }

    func testPlannerRejectsInvalidOrdersEvenWithAName() throws {
        for refs in [[[1], [0]], [[0, 0], [1]], [[0]], [[0], [4]], [[0], [1, 2, 3]], [[], []], [[-1], [1]]] {
            let data = try JSONSerialization.data(withJSONObject: ["title": "Soft light", "days": refs])
            XCTAssertNil(TripAgentPlanner.parseSelections(String(decoding: data, as: UTF8.self),
                                                          allowed: [0..<1, 1..<4], scenario: .nearby))
        }
    }

    func testExamplesAndRainPreview() throws {
        let examples = TripExamples.records
        XCTAssertEqual(examples.map { $0.plan.cityRoute.count }, [3, 2, 2])
        for example in examples { try example.plan.validate() }
        let trip = examples[0]
        let originalDay = trip.plan.days[2]
        let walk = try XCTUnwrap(originalDay.stops.first { $0.id == "jp-river" })
        let proposal = try XCTUnwrap(TripAdviser.indoorAlternative(to: walk, day: originalDay, in: trip, summary: "Rain example"))
        XCTAssertEqual(proposal.baseVersion, trip.version)
        XCTAssertEqual(proposal.plan.days[2].stops.first { $0.id == "jp-tea" }?.time, "14:30")
        XCTAssertEqual(proposal.plan.days[3].stops.first { $0.id == "jp-river" }?.time, "10:30")
        XCTAssertEqual(proposal.plan.days[2].stops.first { $0.id == "jp-dinner" }, originalDay.stops.first { $0.id == "jp-dinner" })
        XCTAssertEqual(Set(TripPlanChange.between(trip.plan, and: proposal.plan).map(\.id)), ["stop.jp-river", "stop.jp-tea"])
        XCTAssertEqual(trip.plan.days[2].stops.first { $0.id == "jp-river" }?.time, "14:10")
    }

    func testApplyUndoAndStaleDraftAfterReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let scope = TravelScope(owner: "test-trip-owner", generation: 1)
        let key = Data(repeating: 0x55, count: 32)
        let file = folder.appending(path: "trips.sealed")
        let store = try TripWorkspace(url: file, scope: scope, key: key)
        try store.addTripExamples()
        let japan = try XCTUnwrap(store.trip("example-japan"))
        let day = japan.plan.days[2]
        let walk = try XCTUnwrap(japan.plan.plannedChanges["jp-river"])
        let proposal = try XCTUnwrap(TripAdviser.indoorAlternative(to: walk, day: day, in: japan, summary: "Rain"))
        let applied = try store.applyTrip(proposal)
        XCTAssertThrowsError(try store.applyTrip(proposal))
        let reopened = try TripWorkspace(url: file, scope: scope, key: key)
        XCTAssertEqual(reopened.trip(japan.id), applied)
        let restored = try reopened.undoTrip(japan.id, expectedVersion: applied.version)
        XCTAssertEqual(restored.plan, japan.plan)
        XCTAssertEqual(restored.version, applied.version + 1)
        XCTAssertThrowsError(try reopened.applyTrip(proposal))
        XCTAssertThrowsError(try reopened.deleteTrip(japan.id, expectedVersion: applied.version))
        try reopened.deleteTrip(japan.id, expectedVersion: restored.version)
        let afterDeletion = try TripWorkspace(url: file, scope: scope, key: key)
        XCTAssertNil(afterDeletion.trip(japan.id))
        XCTAssertEqual(afterDeletion.trips.count, 2)
        let bytes = try Data(contentsOf: file)
        XCTAssertNil(bytes.range(of: Data(japan.plan.title.utf8)))
        XCTAssertThrowsError(try TripWorkspace(url: file, scope: .init(owner: "someone-else", generation: 1), key: key))
    }

    func testImportedItinerarySurvivesReopenAndRejectsStaleAppend() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "import.sealed")
        let scope = TravelScope(owner: "itinerary-test", generation: 1)
        let key = Data(repeating: 0xAB, count: 32)
        let workspace = try TripWorkspace(url: file, scope: scope, key: key)
        let source = TripImportSource(id: "S1", name: "rail.txt", text: "2026-12-02 Train at 09:30")
        let draft = try TripImportMarkdown.parse("""
        # Travel test
        <!-- roamorrow-itinerary:v1 -->
        ## 2026-12-02
        - 09:30 | Train | ? | ? | S1 | 2026-12-02 Train at 09:30
        """, sources: [source])
        try workspace.saveImport(draft, baseVersion: nil)
        let reopened = try TripWorkspace(url: file, scope: scope, key: key)
        XCTAssertEqual(reopened.importedTrip(draft.id), draft)
        try reopened.saveImport(draft, baseVersion: 1)
        XCTAssertThrowsError(try workspace.saveImport(draft, baseVersion: 1))
        XCTAssertThrowsError(try reopened.saveImport(draft, baseVersion: 1))
        XCTAssertNil(try Data(contentsOf: file).range(of: Data(source.text.utf8)))
        try reopened.deleteImport(draft.id, expectedVersion: 2)
        XCTAssertTrue(reopened.importedTrips.isEmpty)
    }

    func testDraftImportAndLockedAndOverlapRejection() throws {
        let original = TripExamples.records[0]
        var modified = original.plan
        modified.days[2].stops.removeAll { $0.id == "jp-dinner" }
        XCTAssertThrowsError(try modified.validate(preserving: original.plan))
        modified = original.plan
        modified.days[2].stops[1].time = "10:45"
        XCTAssertThrowsError(try modified.validate())

        let candidate = TripProposal(summary: "Bangkok and Chiang Mai", plan: TripExamples.records[1].plan)
        let payload = String(decoding: try JSONEncoder().encode(candidate), as: UTF8.self)
        XCTAssertEqual(try TripMuseExchange.proposal(from: "```json\n" + payload + "\n```", for: nil), candidate)
        XCTAssertThrowsError(try TripMuseExchange.proposal(from: payload, for: original))
        XCTAssertTrue(try TripMuseExchange.request("Keep dinner", revising: original).contains("jp-dinner"))
    }

    func testWeatherAndEventsUseEvidence() throws {
        let input = #"{"list":[{"dt":1797234000,"main":{"temp":12.3},"weather":[{"id":500}],"pop":0.67}]}"#
        let reading = try XCTUnwrap(WeatherService.decodeTripForecast(Data(input.utf8)).first)
        XCTAssertEqual(reading.probability, 67)
        XCTAssertTrue(reading.warrantsIndoorOption)
        let day = TripExamples.records[0].plan.days[2]
        let walk = try XCTUnwrap(day.stops[1].place)
        let inputEvents = """
        [
          {"id":"near","city_code":"kyoto","name":"Nearby","when_label":"Afternoon","starts_at":"2026-12-14T06:00:00Z","lat":35.005,"lng":135.773,"source_url":"https://example.com/event"},
          {"id":"other-day","city_code":"kyoto","name":"Other day","when_label":"Afternoon","starts_at":"2026-12-15T06:00:00Z","lat":35.005,"lng":135.773,"source_url":"https://example.com/event"},
          {"id":"far","city_code":"kyoto","name":"Far","when_label":"Afternoon","starts_at":"2026-12-14T06:00:00Z","lat":34.9,"lng":135.3,"source_url":"https://example.com/event"},
          {"id":"no-url","city_code":"kyoto","name":"No source","when_label":"Afternoon","starts_at":"2026-12-14T06:00:00Z","lat":35.005,"lng":135.773}
        ]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try decoder.decode([CityEvent].self, from: Data(inputEvents.utf8))
        XCTAssertEqual(TripAdviser.nearbyEvents(events, day: day, place: walk).map(\.id), ["near"])
    }
}
#endif
