import CoreLocation
import XCTest
@testable import SoloCompass

final class FootprintActivityRecommendationTests: XCTestCase {
    func testProtectedCorridorBlocksEvidenceEvenWhenBothEndpointsAreOutside() throws {
        let privateID = UUID()
        let center = CLLocationCoordinate2D(latitude: 1.3, longitude: 103.8)
        let place = try XCTUnwrap(FootprintPostcardPrivacy.Place(id: privateID, coordinate: center))
        let privacy = FootprintPostcardPrivacy(places: [place])
        let west = CLLocationCoordinate2D(latitude: 1.3, longitude: 103.796)
        let east = CLLocationCoordinate2D(latitude: 1.3, longitude: 103.804)
        XCTAssertFalse(privacy.allowsActivityEvidence(id: nil, coordinates: [west, east]))
        XCTAssertFalse(privacy.allowsActivityEvidence(id: privateID, coordinates: [west]))
        XCTAssertFalse(privacy.allowsActivityEvidence(id: nil, coordinates: []))
        XCTAssertTrue(privacy.allowsActivityEvidence(id: nil, coordinates: [west]))
    }

    @MainActor
    func testAgentCannotUseUnlistedOrDuplicateChoices() {
        let valid = VoiceAgentSession.ToolCall(id: "1", name: "choose_footprint_walk", argumentsJSON: #"{"option":2}"#)
        XCTAssertEqual(FootprintActivityRouteRecommendation.optionIndex(from: [valid], count: 2), 1)
        XCTAssertNil(FootprintActivityRouteRecommendation.optionIndex(from: [valid], count: 1))
        XCTAssertNil(FootprintActivityRouteRecommendation.optionIndex(from: [valid, valid], count: 2))
        let extra = VoiceAgentSession.ToolCall(id: "2", name: "choose_footprint_walk", argumentsJSON: #"{"option":1,"name":"unverified"}"#)
        XCTAssertNil(FootprintActivityRouteRecommendation.optionIndex(from: [extra], count: 2))
        let boolean = VoiceAgentSession.ToolCall(id: "3", name: "choose_footprint_walk", argumentsJSON: #"{"option":true}"#)
        XCTAssertNil(FootprintActivityRouteRecommendation.optionIndex(from: [boolean], count: 2))
    }

    @MainActor
    func testTextLookupStillRequiresTypedPublicPlaceEvidence() {
        func place(_ tags: [String: String]) -> OverpassService.POI {
            .init(osmId: 10, name: "Coffee Park", nameEn: nil, lat: 1.3, lon: 103.8, tags: tags)
        }
        XCTAssertFalse(FootprintActivityRouteRecommendation.isVerifiedStop(place([:]), category: .coffee))
        XCTAssertFalse(FootprintActivityRouteRecommendation.isVerifiedStop(place(["shop": "coffee"]), category: .coffee))
        XCTAssertFalse(FootprintActivityRouteRecommendation.isVerifiedStop(place(["leisure": "park"]), category: .coffee))
        XCTAssertTrue(FootprintActivityRouteRecommendation.isVerifiedStop(place(["amenity": "cafe"]), category: .coffee))
        XCTAssertTrue(FootprintActivityRouteRecommendation.isVerifiedStop(place(["leisure": "garden"]), category: .nature))
    }

    @MainActor
    func testJournalFallbackOnlyPersistsApproximateSafeAnchors() throws {
        let coords = [
            CLLocationCoordinate2D(latitude: 1.29264, longitude: 103.84531),
            CLLocationCoordinate2D(latitude: 1.29408, longitude: 103.84614)
        ]
        let rounded = try XCTUnwrap(FootprintActivityRouteRecommendation.approximateJournalAnchors(
            coords, privacy: FootprintPostcardPrivacy(places: [])))
        XCTAssertEqual(rounded.map(\.latitude), [1.293, 1.294])
        XCTAssertEqual(rounded.map(\.longitude), [103.845, 103.846])
        let protected = try XCTUnwrap(FootprintPostcardPrivacy.Place(id: UUID(), coordinate: coords[1]))
        XCTAssertNil(FootprintActivityRouteRecommendation.approximateJournalAnchors(
            coords, privacy: FootprintPostcardPrivacy(places: [protected])))
    }
}
