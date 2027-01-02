import XCTest

/// Runs the installed app with native controls. No mailbox requests, fake account,
/// database erasure, or assumed provider success. Terms use the argument domain.
@MainActor
final class AccountOnboardingUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: "com.solocompass.app")
        app.launchArguments = ["-forceOnboarding", "-SoloCompass.hasAcceptedTerms", "YES",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["FF_CONTINUOUS_COMPANION"] = "1"
        app.launch()
        waitForSignInForm()
    }

    private func waitForSignInForm() {
        let email = app.textFields["account.email"]
        XCTAssertTrue(email.waitForExistence(timeout: 25))
        // On cold launch SwiftUI can publish the field before it has a valid
        // activation point. Asking XCTest for isHittable then throws instead
        // of polling. Wait for the form to finish its initial setup and lay
        // out the field, then still require real hittability and native taps.
        let submit = app.buttons["account.continue"]
        let formReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                guard submit.exists, submit.isEnabled, email.exists else { return false }
                let frame = email.frame
                return !frame.isEmpty && !frame.isInfinite
                    && self.app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
            },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [formReady], timeout: 20), .completed,
                       "The sign-in form must be ready with the email field on screen")
        XCTAssertTrue(email.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    override func tearDown() async throws {
        app?.terminate()
        try await super.tearDown()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func enterAsGuest() {
        let guest = app.buttons["account.guest"]
        XCTAssertTrue(guest.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertFalse(app.buttons["atlas.search"].exists, "Map controls must stay behind onboarding")
        guest.tap()
        XCTAssertTrue(guest.waitForNonExistence(timeout: 10), "One tap should leave onboarding")
        openAtlasFromHome()
    }

    /// Home opens on the exploration map now; the illustrated atlas (days,
    /// memories, search) stays one tap away in the navigation bar.
    private func openAtlasFromHome() {
        let entry = app.buttons["atlas.return"]
        XCTAssertTrue(entry.waitForExistence(timeout: 20),
                      "The atlas entry must be reachable from the map home")
        XCTAssertTrue(entry.wait(for: \.isHittable, toEqual: true, timeout: 10))
        entry.tap()
    }

    func testFirstLaunchDeclineAndReviewKeepTheMapClosed() {
        app.terminate()
        // Override only this launch's argument domain. Never write a consent decision.
        app.launchArguments = ["-SoloCompass.hasAcceptedTerms", "NO",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let decline = app.buttons["暂不"]
        XCTAssertTrue(decline.waitForExistence(timeout: 25))
        for _ in 0..<4 where !decline.isHittable { app.swipeUp() }
        XCTAssertTrue(decline.isHittable)
        XCTAssertFalse(app.buttons["atlas.search"].exists)
        XCTAssertFalse(app.buttons["account.guest"].exists)
        capture("terms-entry")
        decline.tap()
        let review = app.buttons["重新查看"]
        XCTAssertTrue(review.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["atlas.search"].exists)
        XCTAssertFalse(app.buttons["account.guest"].exists)
        capture("terms-declined")
        review.tap()
        XCTAssertTrue(decline.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["atlas.search"].exists)
    }

    func test01InvalidEmailKeepsTheRealEntryRecoverable() {
        XCTAssertTrue(app.staticTexts["登录 Roamorrow"].exists)
        XCTAssertFalse(app.switches["account.calendar"].exists)
        XCTAssertFalse(app.switches["account.mail"].exists)
        capture("email-entry-zh")
        let field = app.textFields["account.email"]
        field.tap(); field.typeText("not-an-email")
        app.buttons["account.continue"].tap()
        XCTAssertTrue(app.staticTexts["account.notice"].waitForExistence(timeout: 5))
        XCTAssertTrue(field.exists)
        XCTAssertEqual(field.value as? String, "not-an-email")
        capture("email-invalid-recoverable")
    }

    func test03GuestCanSeeAndDismissRecordingConsent() {
        enterAsGuest()
        let recording = app.buttons["atlas.recording"]
        XCTAssertTrue(recording.waitForExistence(timeout: 20))
        recording.tap()
        let cancel = app.buttons["footprints.setup.later"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        capture("automatic-memory-setup")
        cancel.tap()
        XCTAssertTrue(recording.waitForExistence(timeout: 10))
        let day = app.buttons["atlas.day"]
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        day.swipeRight()
        XCTAssertTrue(app.buttons["atlas.today"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["footprints.setup.enable"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(day.isHittable)
        XCTAssertFalse(app.buttons["footprints.returnToToday"].exists)
        capture("yesterday")
        day.tap()
        XCTAssertTrue(app.buttons["footprints.returnToToday"].waitForExistence(timeout: 8))
        let calendar = app.buttons["footprints.chooseDay"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 5))
        XCTAssertTrue(calendar.isHittable)
        capture("yesterday-journal")
        calendar.tap()
        let done = app.buttons["footprints.calendarDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.tap()
        XCTAssertTrue(calendar.wait(for: \.isHittable, toEqual: true, timeout: 8))
    }

    func test04SwitchDatesWithoutOpeningJournalOrLosingAtlas() {
        enterAsGuest()
        let day = app.buttons["atlas.day"]
        let previous = app.buttons["atlas.previous"]
        let today = app.buttons["atlas.today"]
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 20))
        XCTAssertTrue(day.isHittable)
        let initial = day.label
        for _ in 0..<3 { previous.tap() }
        XCTAssertTrue(today.waitForExistence(timeout: 5))
        XCTAssertNotEqual(initial, day.label)
        XCTAssertFalse(app.buttons["footprints.recordSettings"].exists)
        today.tap()
        XCTAssertTrue(today.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 5))
        XCTAssertTrue(day.isHittable)
        XCTAssertFalse(app.buttons["atlas.next"].exists)
    }

    func testAtlasGlideAndScaleRecovery() {
        app.terminate()
        app.launchArguments += ["-uiTestAtlasDesign", "-uiTestBypassLocationPrompt"]
        app.launch()
        enterAsGuest()
        let street = app.buttons["atlas.scale.street"]
        let overview = app.buttons["atlas.scale.footprint"]
        let mini = app.buttons["atlas.minimap"]
        func verifyCamera(_ expected: String) {
            let predicate = NSPredicate(format: "value == %@", expected)
            let ready = XCTNSPredicateExpectation(predicate: predicate, object: mini)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed,
                           "Expected camera \(expected), got \(String(describing: mini.value))")
        }
        XCTAssertTrue(street.wait(for: \.isHittable, toEqual: true, timeout: 15))
        street.tap()
        XCTAssertTrue(street.wait(for: \.isSelected, toEqual: true, timeout: 5))
        verifyCamera("centered")
        capture("atlas-street")
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.53))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.19, dy: 0.53))
        center.press(forDuration: 0.06, thenDragTo: left, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(street.wait(for: \.isSelected, toEqual: false, timeout: 5))
        verifyCamera("panned-glide")
        capture("atlas-after-flick")
        left.press(forDuration: 0.06, thenDragTo: center, withVelocity: .fast, thenHoldForDuration: 0)
        overview.tap()
        XCTAssertTrue(overview.wait(for: \.isSelected, toEqual: true, timeout: 5))
        XCTAssertTrue(app.buttons["atlas.day"].isHittable)
        verifyCamera("centered")
        capture("atlas-recentered")
    }

    func testMemoryPeriodsAndStreetGuestPreview() {
        enterAsGuest()
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 25))
        let daily = app.buttons["atlas.period.1"]
        XCTAssertTrue(daily.wait(for: \.isSelected, toEqual: true, timeout: 10))
        capture("range-1")
        for period in [7, 30, 1] {
            let choice = app.buttons["atlas.period.\(period)"]
            XCTAssertTrue(choice.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertGreaterThanOrEqual(choice.frame.width, 44)
            XCTAssertGreaterThanOrEqual(choice.frame.height, 44)
            choice.tap()
            XCTAssertTrue(choice.wait(for: \.isSelected, toEqual: true, timeout: 10))
            for p in [1, 7, 30] where p != period {
                XCTAssertFalse(app.buttons["atlas.period.\(p)"].isSelected)
            }
            if period != 1 { capture("range-\(period)") }
        }
        app.buttons["atlas.menu"].tap()
        let street = app.buttons["atlas.street"].firstMatch
        XCTAssertTrue(street.waitForExistence(timeout: 10))
        street.tap()
        let done = app.buttons["street.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        capture("friend-street")
        XCTAssertTrue(app.textFields["street.invitation"].waitForExistence(timeout: 10))
        done.tap()
        XCTAssertTrue(daily.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(daily.isSelected)
    }

    func testLargeTypeAtlasKeepsTheDayAndCompanionReachable() {
        app.terminate()
        app.launchArguments = ["-forceOnboarding", "-SoloCompass.hasAcceptedTerms", "YES",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-AppleInterfaceStyle", "Dark",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let guest = app.buttons["account.guest"]
        XCTAssertTrue(guest.waitForExistence(timeout: 25))
        enterAsGuest()
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 25))
        let day = app.buttons["atlas.day"]
        let chat = app.buttons["companion.surface.now"].firstMatch
        capture("atlas-large-type")
        XCTAssertTrue(day.isHittable)
        XCTAssertTrue(chat.isHittable)
        app.buttons["atlas.previous"].tap()
        XCTAssertTrue(app.buttons["atlas.today"].waitForExistence(timeout: 5))
        capture("atlas-large-type-past")
        let example = app.staticTexts["atlas.example"]
        XCTAssertTrue(example.waitForExistence(timeout: 10))
        XCTAssertLessThanOrEqual(app.buttons["atlas.recording"].frame.maxY, example.frame.minY)
        XCTAssertLessThan(example.frame.maxY, app.buttons["atlas.today"].frame.minY)
        XCTAssertLessThanOrEqual(app.buttons["atlas.today"].frame.maxY, day.frame.minY)
        for button in [day, chat, app.buttons["atlas.next"], app.buttons["atlas.search"]] {
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(button.frame))
        }
    }

    private func typeMapQuery(_ query: String, into field: XCUIElement,
                              file: StaticString = #filePath, line: UInt = #line) {
        field.typeText(query)
        // The simulator may return from typeText with only a prefix visible in AX.
        let complete = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in field.value as? String == query }, object: field
        )
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 10), .completed,
                       "The map search field must contain the complete query", file: file, line: line)
    }

    func testAtlasSearchOpensAnEditableFieldAndReturnsHome() {
        enterAsGuest()
        let atlas = app.buttons["atlas.search"]
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 25))
        XCTAssertTrue(atlas.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertGreaterThanOrEqual(atlas.frame.width, 44)
        XCTAssertGreaterThanOrEqual(atlas.frame.height, 44)
        // Hit the material beside the glyph. No extra tap to focus the field.
        atlas.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.5)).tap()
        let field = app.textFields["companion.map.searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        typeMapQuery("park", into: field)
        capture("map-search")
        app.buttons["companion.map.search"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        let home = app.buttons["atlas.return"]
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        home.tap()
        XCTAssertTrue(atlas.waitForExistence(timeout: 10))
        app.buttons["atlas.menu"].tap()
        let itinerary = app.buttons["companion.surface.itinerary"]
        XCTAssertTrue(itinerary.waitForExistence(timeout: 5))
    }

    func testGuestCanInspectAMapPlaceAndReturnToTheResults() {
        enterAsGuest()
        let menu = app.buttons["atlas.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 25))
        menu.tap()
        let nearby = app.buttons["atlas.standard"].firstMatch
        XCTAssertTrue(nearby.wait(for: \.isHittable, toEqual: true, timeout: 10))
        nearby.tap()
        XCTAssertTrue(menu.waitForNonExistence(timeout: 8))
        // The simulator may have a walking route. Leave it intact and
        // explicitly ask for the nearby collection from the map header.
        let collection = app.buttons["map.workspace.mode.nearby"].firstMatch
        XCTAssertTrue(collection.waitForExistence(timeout: 10))
        XCTAssertTrue(collection.wait(for: \.isHittable, toEqual: true, timeout: 6))
        collection.tap()
        let result = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "companion.nearby.place.")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 15))
        XCTAssertTrue(result.wait(for: \.isHittable, toEqual: true, timeout: 6))
        let placeID = String(result.identifier.dropFirst("companion.nearby.place.".count))
        let favorite = app.buttons["companion.nearby.save." + placeID]
        XCTAssertTrue(favorite.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertGreaterThanOrEqual(favorite.frame.width, 44)
        XCTAssertGreaterThanOrEqual(favorite.frame.height, 44)
        capture("nearby-results")
        if !favorite.isSelected {
            favorite.tap()
            let saved = favorite.wait(for: \.isSelected, toEqual: true, timeout: 6)
            if favorite.isSelected { favorite.tap() }
            XCTAssertTrue(saved)
            XCTAssertTrue(favorite.wait(for: \.isSelected, toEqual: false, timeout: 6))
        }
        let rowText = result.label
        result.tap()
        let open = app.buttons["companion.panel.detail"]
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        let distance = app.staticTexts["companion.panel.distance"]
        XCTAssertTrue(distance.waitForExistence(timeout: 6))
        let amount = distance.label.split(separator: " ").suffix(2).joined(separator: " ")
        XCTAssertFalse(amount.isEmpty)
        XCTAssertTrue(rowText.contains(amount))
        capture("nearby-peek")
        open.tap()
        let close = app.buttons["companion.place.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["companion.place.favorite"].exists)
        XCTAssertTrue(app.buttons["companion.place.directions"].wait(for: \.isHittable, toEqual: true, timeout: 6))
        capture("nearby-detail")
        let original = app.descendants(matching: .any)["companion.place.original"].firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 6))
        if !original.isHittable { app.swipeUp() }
        XCTAssertTrue(original.isHittable)
        original.tap()
        capture("nearby-original")
        close.tap()
        let back = app.buttons["companion.panel.backToList"]
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 8))
        back.tap()
        XCTAssertTrue(result.waitForExistence(timeout: 8))
    }

    func test02GuestCanStartWithoutGoogleOrEmail() {
        enterAsGuest()
        let atlas = app.buttons["atlas.search"]
        XCTAssertTrue(atlas.waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["atlas.day"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["companion.composer"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 10))
        capture("illustrated-map-home")
        let chatTab = app.buttons["companion.surface.now"].firstMatch
        XCTAssertTrue(chatTab.waitForExistence(timeout: 10))
        chatTab.tap()
        let start = app.buttons["companion.guide.now"]
        // The primary device can retain an earlier guest conversation.
        if !start.waitForExistence(timeout: 5) {
            let more = app.buttons["companion.more"]
            XCTAssertTrue(more.waitForExistence(timeout: 10))
            more.tap()
            let reopen = app.buttons["companion.guide.open"]
            XCTAssertTrue(reopen.waitForExistence(timeout: 5))
            reopen.tap()
        }
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["footprints.setup.enable"].exists)
        XCTAssertTrue(app.buttons["companion.guide.trip"].exists)
        XCTAssertTrue(app.buttons["companion.guide.daily"].exists)
        capture("guest-welcome")
        start.tap()
        XCTAssertTrue(app.buttons["companion.map.search"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["companion.guide.coffee"].exists)
        XCTAssertFalse(app.buttons["companion.guide.explore"].exists)
        capture("guest-walk")
        chatTab.tap()
        let daily = app.buttons["companion.guide.daily"]
        XCTAssertTrue(daily.waitForExistence(timeout: 10))
        daily.tap()
        XCTAssertTrue(app.buttons["companion.guide.journal"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["dailyBrief.confirm"].exists)
        capture("guest-companion-started")
        app.buttons["companion.guide.back"].tap()
        let trip = app.buttons["companion.guide.trip"]
        XCTAssertTrue(trip.waitForExistence(timeout: 5))
        trip.tap()
        XCTAssertTrue(app.buttons["trip.create"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["companion.guide.trips"].exists)
        XCTAssertFalse(app.textFields["companion.guide.city"].exists)
        capture("guest-trips")
        app.buttons["companion.surface.me"].firstMatch.tap()
        XCTAssertTrue(app.buttons["me.settings.toolbar"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["me.footprints"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["me.archive"].exists)
        capture("guest-me")
    }

    private func openTripPlanner() {
        enterAsGuest()
        let menu = app.buttons["atlas.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 20))
        menu.tap()
        let trips = app.buttons["companion.surface.itinerary"].firstMatch
        XCTAssertTrue(trips.waitForExistence(timeout: 8))
        trips.tap()
        let create = app.buttons["trip.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        let retry = app.buttons["trip.workspace.retry"]
        if retry.waitForExistence(timeout: 2) {
            capture("trip-storage-unavailable")
            XCTAssertTrue(retry.isHittable)
            retry.tap()
            XCTAssertTrue(retry.waitForNonExistence(timeout: 6))
        }
        let empty = app.buttons["trip.manual.empty"].firstMatch.waitForExistence(timeout: 3)
        if empty {
            let weekend = app.buttons["trip.scenario.weekend"].firstMatch
            XCTAssertTrue(weekend.waitForExistence(timeout: 5))
            XCTAssertTrue(weekend.isHittable)
            weekend.tap()
        } else {
            // Retain existing itineraries on shared simulators.
            create.tap()
            let plan = app.buttons["用 Roamorrow 规划"].firstMatch
            XCTAssertTrue(plan.waitForExistence(timeout: 8))
            plan.tap()
        }
        let generate = app.buttons["trip.agent.generate"]
        XCTAssertTrue(generate.waitForExistence(timeout: 10))
        let scenario = app.buttons["trip.agent.scenario"].firstMatch
        XCTAssertTrue(scenario.waitForExistence(timeout: 5))
        XCTAssertTrue(scenario.isHittable)
        XCTAssertEqual(scenario.value as? String, empty ? "在城里过个周末" : "在附近逛几个小时")
        XCTAssertTrue(app.buttons["trip.agent.length"].firstMatch.exists)
        XCTAssertTrue(app.buttons["trip.agent.interest"].firstMatch.exists)
    }

    private func openPlans() {
        enterAsGuest()
        let menu = app.buttons["atlas.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 25))
        menu.tap()
        let trips = app.buttons["companion.surface.itinerary"].firstMatch
        XCTAssertTrue(trips.waitForExistence(timeout: 10))
        trips.tap()
        let open = app.buttons["companion.journey.open"].firstMatch
        // The toolbar may publish the leading button before navigation has
        // laid it out. Querying isHittable with an invalid activation point
        // aborts XCTest instead of waiting for the next accessibility snapshot.
        let toolbarReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard self.app.buttons["trip.create"].exists, open.exists, open.isEnabled else { return false }
            let frame = open.frame
            return !frame.isEmpty && !frame.isInfinite
                && self.app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [toolbarReady], timeout: 15), .completed)
        XCTAssertTrue(open.wait(for: \.isHittable, toEqual: true, timeout: 6))
        open.tap()
        let close = app.buttons["companion.journey.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
    }

    func testEmptyPlansCanSearchForAMeetingPointInOneTap() {
        openPlans()
        let search = app.buttons["companion.journey.choosePlace"]
        guard search.waitForExistence(timeout: 3) else {
            // Leave existing local plans alone.
            XCTAssertTrue(app.descendants(matching: .any)["companion.journey.items"].firstMatch.exists)
            app.buttons["companion.journey.close"].tap()
            XCTAssertTrue(app.buttons["trip.create"].waitForExistence(timeout: 8))
            return
        }
        search.tap()
        let field = app.textFields["companion.map.searchField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        typeMapQuery("park", into: field)
        capture("plans-search")
    }

    func testPlansAndInvitationsAreReachableWithoutStartingATrip() {
        openPlans()
        let close = app.buttons["companion.journey.close"]
        let write = app.buttons["companion.journey.write"]
        if write.waitForExistence(timeout: 3) {
            XCTAssertTrue(write.isHittable)
            XCTAssertTrue(app.buttons["companion.journey.choosePlace"].isHittable)
            capture("plans-empty")
            write.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 8))
            XCTAssertTrue(app.descendants(matching: .any)["companion.composer"].firstMatch.waitForExistence(timeout: 12))
        } else {
            // An existing local list stays untouched on a shared simulator.
            XCTAssertTrue(app.descendants(matching: .any)["companion.journey.items"].firstMatch.exists)
            close.tap()
            XCTAssertTrue(app.buttons["trip.create"].waitForExistence(timeout: 8))
        }
    }

    func testTripPlannerOpensFromAStyleOrTheCreateMenuWithoutSaving() {
        openTripPlanner()
        let scenario = app.buttons["trip.agent.scenario"].firstMatch
        let generate = app.buttons["trip.agent.generate"]
        let create = app.buttons["trip.create"]
        capture("trip-planner")
        scenario.tap()
        let indoor = app.buttons["找个地方待一下午"].firstMatch
        XCTAssertTrue(indoor.waitForExistence(timeout: 5))
        indoor.tap()
        XCTAssertTrue(scenario.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(scenario.value as? String, "找个地方待一下午")
        let close = app.navigationBars.buttons["关闭"].firstMatch
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(generate.waitForNonExistence(timeout: 8))
        XCTAssertTrue(create.isHittable)
    }

    func testCatalogDraftCanBeRenamedAndDismissedBeforeSaving() {
        openTripPlanner()
        let scenario = app.buttons["trip.agent.scenario"].firstMatch
        if scenario.value as? String != "在城里过个周末" {
            scenario.tap()
            let weekend = app.buttons["在城里过个周末"].firstMatch
            XCTAssertTrue(weekend.waitForExistence(timeout: 5))
            weekend.tap()
        }
        let city = app.buttons["trip.agent.city"].firstMatch
        XCTAssertTrue(city.wait(for: \.isHittable, toEqual: true, timeout: 8))
        city.tap()
        let destination = app.buttons["清迈"].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 8))
        destination.tap()
        let idea = app.descendants(matching: .any)["trip.agent.idea"].firstMatch
        XCTAssertTrue(idea.wait(for: \.isHittable, toEqual: true, timeout: 8))
        idea.tap()
        idea.typeText("one coffee stop")
        XCTAssertTrue(app.staticTexts["trip.agent.ideaHint"].waitForExistence(timeout: 6))
        let done = app.buttons["trip.agent.idea.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        capture("planner-idea")
        // Draft directly above the keyboard without a separate dismissal.
        let generate = app.buttons["trip.agent.generate"]
        XCTAssertTrue(generate.wait(for: \.isHittable, toEqual: true, timeout: 8))
        generate.tap()
        let name = app.descendants(matching: .any)["trip.review.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 40))
        let save = app.buttons["trip.confirm"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        XCTAssertTrue(save.isEnabled)
        XCTAssertTrue(app.staticTexts["trip.review.summary"].exists)
        capture("catalog-draft")
        name.tap()
        name.typeText(" Walk")
        XCTAssertTrue((name.value as? String)?.contains("Walk") == true)
        XCTAssertTrue(save.isEnabled)
        capture("catalog-rename")
        app.navigationBars.buttons["返回"].firstMatch.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        XCTAssertTrue(generate.isHittable)
        XCTAssertTrue((idea.value as? String)?.lowercased().contains("one coffee stop") == true)
        app.navigationBars.buttons["关闭"].firstMatch.tap()
        XCTAssertTrue(generate.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["trip.create"].isHittable)
    }

    func test04PasswordIsSecureAndFootprintUploadsRequireOptIn() {
        XCTAssertTrue(app.secureTextFields["account.password"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["account.password"].exists)
        let guest = app.buttons["account.guest"]
        XCTAssertTrue(guest.isHittable)
        XCTAssertGreaterThanOrEqual(guest.frame.height, 44)
        XCTAssertLessThan(guest.frame.maxY, app.textFields["account.email"].frame.minY)
        let sync = app.switches["account.footprints.sync"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        XCTAssertEqual(sync.value as? String, "0")
        capture("existing-account-password-entry")
    }
}
