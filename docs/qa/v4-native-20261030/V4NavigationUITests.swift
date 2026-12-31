import XCTest
import UIKit

/// Exercises the shipping root with seeded local history and bundled IDs where needed.
@MainActor
final class V4NavigationUITests: XCTestCase {
    private let identityStyles = ["moss", "pixel", "moon", "landscape"]
    private var app: XCUIApplication!
    private var originalDraft = ""
    private var editedDraft = false

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: ProcessInfo.processInfo.environment["COMPANION_UI_APP_ID"] ?? "com.solocompass.app")
        app.launchArguments = ["-devSkipOnboarding", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        launchHome()
        originalDraft = draft.value as? String ?? ""
        if originalDraft == draft.placeholderValue { originalDraft = "" }
    }

    override func tearDownWithError() throws {
        if app != nil {
            dismissKeyboard()
            if editedDraft {
                tab("now").tap()
                try replaceDraft(originalDraft)
                editedDraft = false
                dismissKeyboard()
            }
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "v4-final-native-screen"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    private var draft: XCUIElement { app.descendants(matching: .any).matching(identifier: "companion.composer").firstMatch }
    private func tab(_ name: String) -> XCUIElement { app.buttons["companion.surface.\(name)"].firstMatch }

    private func launchHome() {
        app.launch()
        let chatTab = app.buttons["companion.surface.now"].firstMatch
        XCTAssertTrue(chatTab.waitForExistence(timeout: 25))
        chatTab.tap()
        let home = tab("now")
        XCTAssertTrue(home.waitForExistence(timeout: 25))
        let later = app.buttons["footprints.setup.later"].firstMatch
        if later.waitForExistence(timeout: 5) {
            later.tap()
            XCTAssertTrue(later.waitForNonExistence(timeout: 10))
        }
        let homeReady = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in home.exists && home.isHittable },
            object: home
        )
        XCTAssertEqual(XCTWaiter.wait(for: [homeReady], timeout: 10), .completed)
    }

    private func dismissKeyboard() {
        let dismiss = app.buttons["companion.keyboard.dismiss"].firstMatch
        if dismiss.waitForExistence(timeout: 2) { dismiss.tap() }
    }
    private func capture(_ name: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let data = try! JSONSerialization.data(withJSONObject: ["scene": name, "epoch": Date().timeIntervalSince1970])
        let timing = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        timing.name = name + "-timing"
        timing.lifetime = .keepAlways
        add(timing)
    }
    private func replaceDraft(_ value: String) throws {
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        let current = draft.value as? String ?? ""
        draft.tap()
        if !current.isEmpty && current != draft.placeholderValue {
            draft.press(forDuration: 1)
            let candidates = [app.menuItems["全选"], app.buttons["全选"],
                              app.menuItems["Select All"], app.buttons["Select All"]]
            guard let selectAll = candidates.first(where: { $0.waitForExistence(timeout: 1) }) else {
                if editedDraft { XCTFail("Cannot safely select all to restore the original draft") }
                throw XCTSkip("Native Select All is unavailable; no further text was inserted")
            }
            selectAll.tap()
        }
        draft.typeText(value.isEmpty ? XCUIKeyboardKey.delete.rawValue : value)
        editedDraft = true
    }

    func testTestFlightUpdateAppearsOnlyWhenAvailable() {
        app.terminate()
        app.launchEnvironment["FF_CONTINUOUS_COMPANION"] = "0"
        app.launchEnvironment["FF_LIFE_STUDIO"] = "1"
        let baseArguments = app.launchArguments
        let update = app.buttons["app.testFlightUpdate"]
        app.launchArguments = baseArguments + ["-testflightUpdateFixture", "current"]
        launchHome()
        XCTAssertFalse(update.exists)
        app.terminate()
        app.launchArguments = baseArguments + ["-testflightUpdateFixture", "99999.0.0"]
        launchHome()

        XCTAssertTrue(app.descendants(matching: .any)["companion.header"].waitForExistence(timeout: 20))
        XCTAssertTrue(update.waitForExistence(timeout: 5))
        XCTAssertTrue(update.isHittable)
        XCTAssertGreaterThanOrEqual(update.frame.height, 44)
        XCTAssertEqual(update.label, "有新版本")
        capture("testflight-update-available")
        update.tap()
        XCTAssertTrue(app.alerts["无法打开 TestFlight"].waitForExistence(timeout: 5))
        app.alerts.buttons["好"].tap()
        XCTAssertTrue(update.exists)
    }

    func testFourDestinationsPreserveTheUnsentDraft() throws {
        XCTAssertTrue(tab("now").isSelected)
        for name in ["now", "nearby", "itinerary", "me"] {
            XCTAssertTrue(tab(name).exists)
            XCTAssertGreaterThanOrEqual(tab(name).frame.height, 44)
            XCTAssertLessThanOrEqual(tab(name).frame.height, 50)
        }
        // Continuity should preserve an existing draft without overwriting it
        // merely to create a marker (and depending on a native Select All menu
        // again during teardown). Empty fixtures still exercise text entry.
        let marker = originalDraft.isEmpty ? "V4 unsent draft stays with the conversation" : originalDraft
        if originalDraft.isEmpty { try replaceDraft(marker) }
        else {
            draft.tap()
        }
        XCTAssertEqual(draft.value as? String, marker)
        // Editing replaces the dock. Wait for each control to accept a single tap.
        let dismiss = app.buttons["companion.keyboard.dismiss"].firstMatch
        XCTAssertTrue(dismiss.wait(for: \.isHittable, toEqual: true, timeout: 8))
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 8), "The composer must leave editing before navigation")
        for name in ["nearby", "itinerary", "me", "nearby", "now"] {
            let destination = tab(name)
            XCTAssertTrue(destination.wait(for: \.isHittable, toEqual: true, timeout: 8), "\(name) is not ready")
            destination.tap()
            XCTAssertTrue(destination.wait(for: \.isSelected, toEqual: true, timeout: 8), "\(name) did not activate on the first tap")
            if name == "nearby" {
                // The dock can be selected before the map has finished presenting its controls.
                let city = app.buttons["companion.nearby.city"].firstMatch
                XCTAssertTrue(city.wait(for: \.isHittable, toEqual: true, timeout: 10))
            }
            capture("v4-destination-\(name)")
        }
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, marker)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "v4-four-tabs-draft-restored"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testAgentNameAndStyleSurviveRestartAndCancelledEdits() throws {
        guard originalDraft == "V4 fixture draft" else {
            throw XCTSkip("Identity editing requires the isolated CI UI fixture")
        }
        let title = app.buttons["companion.identity.open"].firstMatch
        let nameField = app.textFields["companion.identity.name"].firstMatch
        func openEditor() {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in title.isHittable }, object: title)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
            title.tap()
            XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        }

        let originalName = title.label
        openEditor()
        let originalStyle = try XCTUnwrap(identityStyles.first {
            app.buttons["companion.identity.style.\($0)"].isSelected
        })
        func editName(_ value: String) {
            nameField.tap()
            let old = nameField.value as? String ?? ""
            nameField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count) + value)
        }
        editName("沿途小伴")
        app.buttons["companion.identity.style.pixel"].tap()
        capture("identity-pixel-editor")
        app.buttons["companion.identity.save"].tap()
        XCTAssertTrue(nameField.waitForNonExistence(timeout: 10))
        XCTAssertEqual(title.label, "沿途小伴")
        XCTAssertEqual(draft.value as? String, originalDraft)
        capture("identity-compact-header")

        app.terminate()
        launchHome()
        XCTAssertTrue(title.waitForExistence(timeout: 25))
        XCTAssertEqual(title.label, "沿途小伴")
        openEditor()
        XCTAssertTrue(app.buttons["companion.identity.style.pixel"].isSelected)
        editName("取消这次")
        app.buttons["取消"].tap()
        XCTAssertTrue(nameField.waitForNonExistence(timeout: 10))
        XCTAssertEqual(title.label, "沿途小伴")

        openEditor()
        editName(originalName)
        app.buttons["companion.identity.style.\(originalStyle)"].tap()
        app.buttons["companion.identity.save"].tap()
        XCTAssertTrue(nameField.waitForNonExistence(timeout: 10))
        XCTAssertEqual(title.label, originalName)
        XCTAssertEqual(draft.value as? String, originalDraft)
    }

    func testIdentityStylePreviewsAndLargeTextEditor() throws {
        guard originalDraft == "V4 fixture draft" else {
            throw XCTSkip("Identity editing requires the isolated CI UI fixture")
        }
        let title = app.buttons["companion.identity.open"].firstMatch
        title.tap()
        for style in identityStyles {
            app.buttons["companion.identity.style.\(style)"].tap()
            capture("identity-style-\(style)")
        }
        app.buttons["取消"].tap()

        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        launchHome()
        XCTAssertTrue(title.waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["companion.identity.open"].isHittable)
        capture("identity-large-type-header")
        app.buttons["companion.identity.open"].tap()
        XCTAssertTrue(app.textFields["companion.identity.name"].waitForExistence(timeout: 5))
        capture("identity-large-type-editor")
        app.buttons["取消"].tap()
    }

    func testSourceMapFavoriteScopeAndReadingReturn() throws {
        guard originalDraft == "V4 fixture draft" else {
            throw XCTSkip("Source round trip requires the explicitly seeded public CI UI fixture")
        }
        let placeID = "exp_cmi_bookstore_work"
        let sourceID = "40000000-0000-0000-0000-000000000005"
        let source = app.buttons["companion.message.map.\(sourceID).\(placeID)"]
        let stream = app.scrollViews["companion.stream"]
        func waitForHistoricalSource() -> Bool {
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard source.exists, stream.exists else { return false }
                let sourceFrame = source.frame
                let viewport = stream.frame.intersection(self.app.frame)
                return !sourceFrame.isEmpty && !viewport.isEmpty && viewport.contains(sourceFrame)
            }, object: source)
            return XCTWaiter.wait(for: [visible], timeout: 20) == .completed
        }
        for _ in 0..<8 {
            if source.exists && source.isHittable { break }
            stream.swipeDown()
        }
        XCTAssertTrue(source.isHittable, "The fixture source must be visibly readable before opening the map")
        capture("v4-source-reading")
        source.tap()
        XCTAssertTrue(tab("nearby").isSelected)
        let save = app.buttons["companion.panel.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        let wasSaved = save.isSelected
        capture("v4-source-on-native-map")
        if !wasSaved { save.tap() }
        XCTAssertTrue(save.isSelected)
        let savedMode = app.buttons["map.workspace.mode.saved"]
        savedMode.tap()
        XCTAssertTrue(savedMode.isSelected)
        let savedPlace = app.buttons["companion.nearby.place.\(placeID)"]
        XCTAssertTrue(savedPlace.waitForExistence(timeout: 5))
        capture("v4-saved-collection")
        savedPlace.tap()
        let ask = app.buttons["companion.map.askPlace"]
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.tap()
        let scope = app.descendants(matching: .any).matching(identifier: "companion.scope.next").firstMatch
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, "V4 fixture draft")
        capture("v4-place-scope-with-preserved-draft")
        app.buttons["companion.scope.clear"].tap()
        XCTAssertFalse(scope.exists)
        dismissKeyboard()
        XCTAssertTrue(tab("now").isSelected)
        XCTAssertTrue(waitForHistoricalSource(), "Returning from the map must restore the historical source rather than the newest message")
        capture("v4-original-reading-restored")

        // Check the real touch route: XCTest's isHittable probes the retained
        // map hierarchy even when the exact source is visibly in the chat.
        let sourceFrame = source.frame
        let appFrame = app.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: sourceFrame.midX - appFrame.minX, dy: sourceFrame.midY - appFrame.minY
        )).tap()
        let returnSource = app.buttons["map.workspace.source.return"]
        XCTAssertTrue(returnSource.waitForExistence(timeout: 10))
        XCTAssertTrue(tab("nearby").isSelected)
        let nearbyMode = app.buttons["map.workspace.mode.nearby"]
        XCTAssertTrue(nearbyMode.isSelected)
        XCTAssertTrue(ask.waitForExistence(timeout: 5))

        // Restore only the favorite introduced by this case. The fixture never
        // authorizes changing an already-saved place in a developer profile.
        if !wasSaved {
            savedMode.tap()
            XCTAssertTrue(savedMode.isSelected)
            // Saved restores the detail selected earlier in this test.
            XCTAssertTrue(save.waitForExistence(timeout: 5))
            XCTAssertTrue(save.isSelected)
            save.tap()
            let unfavorited = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in !save.exists || !save.isSelected }, object: save
            )
            XCTAssertEqual(XCTWaiter.wait(for: [unfavorited], timeout: 10), .completed)

            // Reopen the saved collection to check the persisted favorite state.
            nearbyMode.tap()
            XCTAssertTrue(nearbyMode.isSelected)
            savedMode.tap()
            XCTAssertTrue(savedMode.isSelected)
            let collection = app.descendants(matching: .any)["companion.nearby.candidates"].firstMatch
            XCTAssertTrue(collection.waitForExistence(timeout: 10))
            XCTAssertFalse(savedPlace.exists)
            capture("v4-final-unsave-clears-selection")
        }
        XCTAssertTrue(returnSource.waitForExistence(timeout: 5))
        returnSource.tap()
        XCTAssertTrue(waitForHistoricalSource(), "Returning from the map must restore the same historical source")
        XCTAssertEqual(draft.value as? String, "V4 fixture draft")
        app.terminate()
        launchHome()
        XCTAssertEqual(draft.value as? String, "V4 fixture draft")
        XCTAssertTrue(waitForHistoricalSource(), "A native relaunch must restore the persisted historical reading position")
        capture("v4-native-relaunch-restored")
    }

    func testCompactIdentityAndMapControlsReturnAfterPanning() {
        let identity = app.buttons["companion.identity.open"].firstMatch
        XCTAssertTrue(identity.isHittable)
        XCTAssertGreaterThanOrEqual(identity.frame.height, 44)
        XCTAssertFalse(app.buttons["companion.nearby.city"].exists, "City selection belongs to the map")
        capture("polish-combined-identity")
        tab("nearby").tap()
        let city = app.buttons["companion.nearby.city"].firstMatch
        XCTAssertTrue(city.waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "companion.nearby.city").count, 1)
        XCTAssertFalse(app.buttons["map.workspace.searchArea"].exists)
        let map = app.descendants(matching: .any)["companion.nearby.map"].firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 5))
        capture("polish-map-resting")
        let from = map.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.50))
        let to = map.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.50))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.5)
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in city.exists && city.isHittable }, object: city)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 6), .completed)
        XCTAssertTrue(tab("itinerary").isHittable)
        XCTAssertTrue(app.buttons["map.workspace.mode.saved"].isHittable)
        XCTAssertTrue(app.buttons["companion.nearby.locate"].isHittable)
        capture("polish-map-restored")
        let filters = app.buttons["companion.panel.filters"].firstMatch
        let collapsedPanel = app.buttons["companion.panel.open"].firstMatch
        XCTAssertTrue(collapsedPanel.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "companion.panel.open").count, 1)
        XCTAssertGreaterThanOrEqual(collapsedPanel.frame.height, 44)
        collapsedPanel.tap()
        let collapse = app.buttons["companion.panel.collapse"].firstMatch
        XCTAssertTrue(collapse.waitForExistence(timeout: 8))
        XCTAssertTrue(collapsedPanel.waitForNonExistence(timeout: 5))
        collapse.tap()
        XCTAssertTrue(collapsedPanel.waitForExistence(timeout: 8))
        filters.tap()
        let coffee = app.buttons["companion.nearby.filter.coffee"].firstMatch
        XCTAssertTrue(coffee.waitForExistence(timeout: 5))
        collapse.tap()
        let collapsed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            collapsedPanel.exists && collapsedPanel.isHittable && !coffee.exists && filters.exists && filters.isHittable
        }, object: collapsedPanel)
        XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 8), .completed,
                       "The collapsed panel and filter button must be ready before the next tap")
        filters.tap()
        XCTAssertTrue(coffee.waitForExistence(timeout: 5), "Reopening collapsed filters must show the categories on the first tap")
        XCTAssertTrue(coffee.isHittable)
    }

    func testAttachmentMenuKeepsDraftAndShowsPhotosWithActions() {
        let before = draft.value as? String
        app.buttons["companion.media.add"].tap()
        let recents = app.descendants(matching: .any)["companion.media.recentPhotos"].firstMatch
        XCTAssertTrue(recents.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["companion.media.allPhotos"].isHittable)
        for key in ["photos", "camera", "voice", "files", "place"] {
            let action = app.buttons["companion.media." + key].firstMatch
            XCTAssertTrue(action.exists)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
        }
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists,
                       "Opening + must not request library access")
        capture("polish-recent-photos-and-actions")
        app.buttons["取消"].firstMatch.tap()
        XCTAssertEqual(draft.value as? String, before)
    }

}

@MainActor
final class DesktopWorkspaceUITests: XCTestCase {
    func testWorkspaceKeepsConversationAndMapThroughWindowSizes() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Uses iPad rotation to exercise Mac window widths")
        continueAfterFailure = false
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication()
        app.launchArguments = ["-devSkipOnboarding", "-devDesktopWorkspace", "-AppleLanguages", "(en)"]
        app.launch()

        let footprints = app.navigationBars["Footprints"]
        if footprints.waitForExistence(timeout: 4) { footprints.buttons["Done"].tap() }
        XCUIDevice.shared.orientation = .landscapeLeft

        let conversation = app.buttons["companion.surface.now"]
        let mapTab = app.buttons["companion.surface.nearby"]
        let write = app.buttons["companion.desktop.write"]
        let draft = app.descendants(matching: .any)["companion.composer"].firstMatch
        let map = app.descendants(matching: .any)["companion.nearby.map"].firstMatch
        let search = app.buttons["companion.map.search"]
        let searchField = app.textFields["companion.map.searchField"]

        XCTAssertTrue(write.waitForExistence(timeout: 25))
        try XCTSkipUnless(min(app.frame.width, app.frame.height) < 960 && max(app.frame.width, app.frame.height) >= 960,
                          "The iPad must cross the desktop split width when rotated")
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        XCTAssertTrue(search.isHittable)
        XCTAssertTrue(conversation.isSelected)
        XCTAssertLessThan(draft.frame.midX, map.frame.midX)
        XCTAssertEqual(app.buttons["companion.panel.open"].label, "Browse nearby")
        attach(named: "desktop-wide")

        let draftBeforeNavigation = draft.value as? String
        try XCTSkipUnless(draftBeforeNavigation == "V4 fixture draft", "Requires isolated public V4 fixture history")
        search.tap()
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        XCTAssertTrue(conversation.isSelected)
        write.tap()
        app.buttons["companion.desktop.closeSearch"].tap()
        XCTAssertEqual(draft.value as? String, draftBeforeNavigation)

        let place = app.buttons["companion.message.map.40000000-0000-0000-0000-000000000005.exp_cmi_bookstore_work"]
        XCTAssertTrue(place.waitForExistence(timeout: 10))
        place.tap()
        XCTAssertTrue(app.buttons["map.workspace.source.return"].waitForExistence(timeout: 5))
        XCTAssertTrue(conversation.isSelected)
        XCTAssertEqual(draft.value as? String, draftBeforeNavigation)
        attach(named: "desktop-inline-place")

        mapTab.tap()
        XCTAssertTrue(mapTab.isSelected)
        XCTAssertFalse(write.exists)
        XCTAssertGreaterThan(map.frame.width, app.frame.width * 0.9)
        conversation.tap()
        XCTAssertTrue(write.waitForExistence(timeout: 5))
        XCTAssertEqual(draft.value as? String, draftBeforeNavigation)

        app.buttons["companion.nearby.city"].tap()
        let cityDismiss = app.buttons["companion.city.cancel"]
        XCTAssertTrue(cityDismiss.waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
        let compact = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.frame.width < 960 }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [compact], timeout: 8), .completed)
        XCTAssertTrue(cityDismiss.isHittable)
        cityDismiss.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 10))
        XCTAssertTrue(write.isHittable)
        XCTAssertTrue(conversation.isSelected)
        XCTAssertEqual(draft.value as? String, draftBeforeNavigation)
        attach(named: "desktop-narrow")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        XCTAssertEqual(draft.value as? String, draftBeforeNavigation)
    }

    private func attach(named name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
