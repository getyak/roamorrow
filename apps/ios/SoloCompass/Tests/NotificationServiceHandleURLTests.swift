import UserNotifications
import XCTest
@testable import SoloCompass

/// `NotificationService.handleURL(_:)` is the single entry point for the
/// `solocompass://` custom scheme registered in `project.yml info.properties`.
/// It feeds the same `pendingDeepLink` mechanism APNs payloads use, so a
/// regression here silently breaks share-sheet → app navigation for every
/// path (experience / route / chat / friends).
///
/// These tests run on the shared singleton because `pendingDeepLink` is
/// shared by the default home and notification delegate.
@MainActor
final class NotificationServiceHandleURLTests: XCTestCase {

    private var service: NotificationService { NotificationService.shared }

    override func setUp() async throws {
        try await super.setUp()
        _ = service.takeDeepLink(whenReady: true)
    }

    override func tearDown() async throws {
        _ = service.takeDeepLink(whenReady: true)
        try await super.tearDown()
    }

    func testStreetCardRequiresAValidExplicitExchange() throws {
        var street = FriendStreet()
        street.choose(.books, now: .now)
        let url = try XCTUnwrap(street.outgoing?.url)
        XCTAssertFalse(service.handleURL(try XCTUnwrap(URL(string: url.absoluteString + "?latitude=1"))))
        XCTAssertNil(service.pendingDeepLink)
        XCTAssertTrue(service.handleURL(url))
        XCTAssertNil(service.takeDeepLink(whenReady: false))
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .street(url))
    }

    func testInvitationEditingKeepsADeepLinkPendingUntilTheOwningSheetDismisses() throws {
        let invite = CompanionHomeInvite(placeID: "one", placeName: "Bookshop", date: .distantFuture,
                                         durationMinutes: 45, people: [], note: "")
        let sources: [CompanionHomePresentation] = [
            .editInvite(invite), .journey, .reminder(UUID()),
            .research(.init(taskID: UUID(), scopeRef: "test")),
            .place(try XCTUnwrap(ExperienceService.hardcodedSeed.first), distance: nil)
        ]
        let url = try XCTUnwrap(URL(string: "solocompass://friends"))
        for sheet in sources {
            XCTAssertTrue(service.handleURL(url))
            for presented in [false, true] {
                let ready = CompanionHomePresentation.acceptsIncomingLink(sheet: sheet, isPresented: presented)
                XCTAssertNil(service.takeDeepLink(whenReady: ready))
            }
            let closing = CompanionHomePresentation.acceptsIncomingLink(sheet: nil, isPresented: true)
            XCTAssertNil(service.takeDeepLink(whenReady: closing))
            let done = CompanionHomePresentation.acceptsIncomingLink(sheet: nil, isPresented: false)
            XCTAssertEqual(service.takeDeepLink(whenReady: done), .friendRequestInbox(requestId: nil))
            XCTAssertNil(service.takeDeepLink(whenReady: done))
        }
        XCTAssertTrue(CompanionHomePresentation.acceptsIncomingLink(sheet: .settings, isPresented: true))
    }

    func testCalendarAndReminderWaitForTheInvitationAndTakeTurns() {
        let reminder = NotificationService.CompanionReminderTap(id: UUID(), identityGeneration: 17)
        func next(_ sheet: CompanionHomePresentation?, closing: Bool = false,
                  calendar: String? = nil, link: NotificationService.DeepLink? = nil) -> CompanionIncomingLink? {
            .next(sheet: sheet, isPresented: closing || sheet != nil, calendarID: calendar,
                  deepLink: link, reminder: reminder)
        }
        XCTAssertNil(next(.journey, calendar: "calendar"))
        XCTAssertNil(next(nil, closing: true, calendar: "calendar"))
        XCTAssertEqual(next(nil, calendar: "calendar"), .calendar("calendar"))
        XCTAssertNil(next(.calendarCoordination(.request("calendar"))))
        XCTAssertNil(next(nil, closing: true))
        XCTAssertEqual(next(nil, link: .companionChecks), .deepLink(.companionChecks))
        XCTAssertNil(next(.checks))
        XCTAssertEqual(next(nil), .reminder(reminder))
    }

    // MARK: - Scheme rejection

    func testRejectsForeignScheme() {
        let url = URL(string: "https://daypage.com/experience/abc")!
        XCTAssertFalse(service.handleURL(url))
        XCTAssertNil(service.pendingDeepLink, "non-solocompass scheme must NOT set a deep link")
    }

    func testAcceptsUppercaseScheme() {
        // URL schemes are case-insensitive per RFC 3986 §3.1; the handler
        // lowercases for comparison so SOLOCOMPASS://... still works.
        let url = URL(string: "SOLOCOMPASS://friends")!
        XCTAssertTrue(service.handleURL(url))
        XCTAssertEqual(service.pendingDeepLink, .friendRequestInbox(requestId: nil))
    }

    // MARK: - Each of the 4 recognized paths

    func testExperiencePathSetsExperienceDetailDeepLink() {
        let url = URL(string: "solocompass://experience/exp_vte_mekong_sunset")!
        XCTAssertTrue(service.handleURL(url))
        XCTAssertEqual(
            service.pendingDeepLink,
            .experienceDetail(experienceId: "exp_vte_mekong_sunset")
        )
    }

    func testRoutePathSetsRoutePreviewDeepLink() {
        let url = URL(string: "solocompass://route/mekong-sunset")!
        XCTAssertTrue(service.handleURL(url))
        XCTAssertEqual(
            service.pendingDeepLink,
            .routePreview(routeId: "mekong-sunset")
        )
    }

    func testChatPathSetsChatConversationDeepLink() {
        let url = URL(string: "solocompass://chat/conv_42")!
        XCTAssertTrue(service.handleURL(url))
        XCTAssertEqual(
            service.pendingDeepLink,
            .chatConversation(conversationId: "conv_42")
        )
    }

    func testFriendsPathSetsFriendRequestInboxDeepLink() {
        let url = URL(string: "solocompass://friends")!
        XCTAssertTrue(service.handleURL(url))
        XCTAssertEqual(
            service.pendingDeepLink,
            .friendRequestInbox(requestId: nil)
        )
    }

    func testColdLaunchRetainsRouteUntilNavigationIsReadyAndConsumesItOnce() {
        XCTAssertTrue(service.handleURL(URL(string: "solocompass://route/mekong-sunset")!))
        XCTAssertNil(service.takeDeepLink(whenReady: false))
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .routePreview(routeId: "mekong-sunset"))
        XCTAssertNil(service.takeDeepLink(whenReady: true))
    }

    func testActiveRouteAndPushUseTheSameNavigationChannel() {
        XCTAssertTrue(service.handleURL(URL(string: "solocompass://companion/route")!))
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .activeCompanionRoute)
        service.handleRemotePayload(["type": "message", "conversationId": "conv_42"])
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .chatConversation(conversationId: "conv_42"))
    }

    func testActiveFootprintJourneyWaitsForNavigationAndConsumesOnce() throws {
        let id = UUID()
        let scheme = LiveActivityService.footprintWalkURLScheme
        let url = try XCTUnwrap(URL(string: "\(scheme)://companion/walk?session=\(id.uuidString)"))
        XCTAssertTrue(service.handleURL(url))
        XCTAssertNil(service.takeDeepLink(whenReady: false))
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .activeFootprintJourney(sessionID: id))
        XCTAssertNil(service.takeDeepLink(whenReady: true))
    }

    func testFootprintJourneyRejectsMalformedSessionAndForeignScheme() throws {
        let id = UUID()
        let scheme = LiveActivityService.footprintWalkURLScheme
        let invalidURLs = [
            "\(scheme)://companion/walk",
            "\(scheme)://companion/walk?session=missing",
            "\(scheme)://companion/walk?session=\(id.uuidString)&session=\(UUID().uuidString)",
            "https://companion/walk?session=\(id.uuidString)",
        ]
        for raw in invalidURLs {
            XCTAssertFalse(service.handleURL(try XCTUnwrap(URL(string: raw))))
        }
        XCTAssertNil(service.pendingDeepLink)
    }

    func testDismissNeverRoutesAndRouteActionOpensTheAttachedRoute() {
        let payload = ["kind": "departure", "routeId": "mekong-sunset"]
        service.handleActionResponse(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: payload)
        XCTAssertNil(service.pendingDeepLink)
        service.handleActionResponse(actionIdentifier: SCNotificationCategory.actionViewRoute, userInfo: payload)
        XCTAssertEqual(service.takeDeepLink(whenReady: true), .routePreview(routeId: "mekong-sunset"))
    }

    // MARK: - Defensive: empty ids and unknown paths

    func testExperiencePathWithoutIdIsIgnored() {
        // `solocompass://experience` (no id) must NOT route to an empty
        // experienceDetail — that would crash detail-sheet lookup downstream.
        let url = URL(string: "solocompass://experience")!
        XCTAssertFalse(service.handleURL(url))
        XCTAssertNil(service.pendingDeepLink)
    }

    func testRoutePathWithoutIdIsIgnored() {
        let url = URL(string: "solocompass://route")!
        XCTAssertFalse(service.handleURL(url))
        XCTAssertNil(service.pendingDeepLink)
    }

    func testChatPathWithoutIdIsIgnored() {
        let url = URL(string: "solocompass://chat")!
        XCTAssertFalse(service.handleURL(url))
        XCTAssertNil(service.pendingDeepLink)
    }

    func testUnknownPathIsIgnored() {
        let url = URL(string: "solocompass://settings")!
        XCTAssertFalse(service.handleURL(url))
        XCTAssertNil(service.pendingDeepLink)
    }

    // MARK: - URL shape variations

    func testExperiencePathAcceptsNestedSegments() {
        // exp ids never contain '/' in production, but if a future id format
        // does, we should preserve the suffix rather than truncating it.
        let url = URL(string: "solocompass://experience/group/abc/123")!
        XCTAssertTrue(service.handleURL(url))
        XCTAssertEqual(
            service.pendingDeepLink,
            .experienceDetail(experienceId: "group/abc/123")
        )
    }
}
