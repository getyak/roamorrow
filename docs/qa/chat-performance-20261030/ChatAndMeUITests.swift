import UIKit
import UniformTypeIdentifiers
import XCTest

/// Shipping views with an externally seeded, explicitly owned CI fixture.
/// Host tests cover incoming/IO races; these tests exercise native scroll/input.
@MainActor
final class ChatAndMeUITests: XCTestCase {
    private var app: XCUIApplication!
    private let lastID = "61000000-0000-0000-0000-000000001388"

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: "com.solocompass.app")
    }

    override func tearDownWithError() throws {
        capture("final-screen")
        app.terminate()
    }

    private func launch(large: Bool = false, dark: Bool = false, restoreLatest: Bool = false) {
        app.launchArguments = ["-devSkipOnboarding", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-AppleInterfaceStyle", dark ? "Dark" : "Light"]
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launchEnvironment["FF_CONTINUOUS_COMPANION"] = "1"
        app.launch()
        let chatTab = app.buttons["companion.surface.now"].firstMatch
        XCTAssertTrue(chatTab.waitForExistence(timeout: 25))
        chatTab.tap()
        if !restoreLatest {
            XCTAssertTrue(tab("now").waitForExistence(timeout: 30))
            return
        }
        XCTAssertTrue(stream.waitForExistence(timeout: 30))
        // A cold launch at the tail has no "latest" button. Only query the
        // optional control while waiting for an offscreen tail to restore.
        if !lastMessage.isHittable {
            let latest = app.buttons["companion.stream.latest"].firstMatch
            let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                self.lastMessage.isHittable || latest.isHittable
            }, object: latest)
            XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 20), .completed,
                           "The timeline must show either its tail or the return control")
            if !lastMessage.isHittable { latest.tap() }
        }
    }

    private func tab(_ id: String) -> XCUIElement { app.buttons["companion.surface.\(id)"].firstMatch }
    private var stream: XCUIElement { app.scrollViews["companion.stream"].firstMatch }
    private var lastMessage: XCUIElement {
        stream.descendants(matching: .any).matching(identifier: "companion.message.\(lastID)").firstMatch
    }
    private var composer: XCUIElement { app.descendants(matching: .any).matching(identifier: "companion.composer").firstMatch }
    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }

    private func capture(_ name: String) {
        guard app != nil else { return }
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "get338-" + name
        image.lifetime = .keepAlways
        add(image)
    }

    private func assertTailVisibleWithKeyboard(_ tail: XCUIElement, _ message: String,
                                               file: StaticString = #filePath, line: UInt = #line) {
        let keyboard = app.keyboards.firstMatch
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in keyboard.exists && tail.isHittable && keyboard.exists },
            object: tail
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed, message, file: file, line: line)
    }

    func testLongHistoryScrollAndSendRetainTheNewDraftAndKeyboard() throws {
        launch(restoreLatest: true)
        let last = lastMessage
        XCTAssertTrue(last.waitForExistence(timeout: 20))
        XCTAssertTrue(last.isHittable)
        let marker = "[native send] keep scrolling with 5000 messages"
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        assertTailVisibleWithKeyboard(last, "Opening the keyboard at latest keeps the tail visible")
        // Paste through the system edit menu to exercise a wrapping draft
        // without a burst of XCTest key events through the simulated keyboard.
        UIPasteboard.general.setItems(
            [[UTType.utf8PlainText.identifier: marker]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)]
        )
        // Reading .string synchronously can deadlock the test runner in UIKit's
        // type conversion. Watch the generation and verify the actual pasted text below.
        let pasteGeneration = UIPasteboard.general.changeCount
        composer.press(forDuration: 0.7)
        let paste = app.menuItems
            .matching(NSPredicate(format: "label IN %@", ["粘贴", "Paste"])).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        XCTAssertTrue(paste.isHittable)
        guard UIPasteboard.general.changeCount == pasteGeneration else {
            XCTFail("The simulator pasteboard changed before the edit action")
            return
        }
        paste.tap()
        let pasted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.composer.value as? String == marker },
            object: composer
        )
        // On a cold simulator the edit menu can dismiss before the text field
        // publishes its wrapped value to accessibility. Use the same readiness
        // window as the keyboard and tail checks, without repeating the paste.
        XCTAssertEqual(XCTWaiter.wait(for: [pasted], timeout: 15), .completed,
                       "The system Paste action must insert the complete draft")
        assertTailVisibleWithKeyboard(last, "Composer line wrapping keeps the latest tail and keyboard visible")
        capture("latest-with-keyboard")
        for _ in 0..<3 { stream.swipeDown(velocity: .fast) }
        XCTAssertEqual(composer.value as? String, marker)
        XCTAssertFalse(last.isHittable)
        capture("history-with-draft")
        // Interactive scrolling is allowed to dismiss the keyboard. Explicitly
        // resume composing before testing that send itself keeps it open.
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(last.isHittable)
        let started = Date()
        app.buttons["companion.send"].tap()
        // The row owns the bubble's interactions. Its nested StaticText can be
        // fully on screen without being a separate hit target. Match the exact
        // new body inside the stream and probe the same row as lastMessage.
        let sent = stream.otherElements
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "companion.message."))
            .containing(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@",
                                    "companion.message.body.", marker))
            .firstMatch
        // The eager tail exposes the new cell before scroll-to-bottom settles.
        // Require all three conditions together within the original five seconds.
        let visible = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in sent.exists && sent.isHittable && self.app.keyboards.firstMatch.exists },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed,
                       "The sent message must be visible with the keyboard open")
        XCTAssertNotEqual(composer.value as? String, marker)
        print("GET338 bridge-inclusive send-to-visible seconds: \(Date().timeIntervalSince(started))")
        let nextDraft = "[native draft] next message"
        app.typeText(nextDraft)
        // Do not dismiss the keyboard while the simulator is still delivering keystrokes.
        let complete = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in self.composer.value as? String == nextDraft }, object: composer
        )
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 15), .completed,
                       "The full next draft must appear before leaving the conversation")
        let dismissKeyboard = app.buttons["companion.keyboard.dismiss"].firstMatch
        if dismissKeyboard.isHittable { dismissKeyboard.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        tab("me").tap()
        tab("now").tap()
        XCTAssertEqual(composer.value as? String, nextDraft)
        capture("sent-with-next-draft")
    }

    func testColdLongHistoryScrollWithoutKeyboard() {
        launch(restoreLatest: true)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let last = lastMessage
        XCTAssertTrue(last.waitForExistence(timeout: 20))
        XCTAssertTrue(last.isHittable)
        stream.swipeDown(velocity: .fast)
        XCTAssertFalse(last.isHittable)
        capture("cold-scroll-without-keyboard")
        // The observed history position must survive a presentation flush and
        // explicit restore, even though modern readback does not publish UI state.
        tab("me").tap()
        XCTAssertTrue(tab("me").wait(for: \.isSelected, toEqual: true, timeout: 3))
        tab("now").tap()
        XCTAssertTrue(tab("now").wait(for: \.isSelected, toEqual: true, timeout: 3))
        // The timeline is rebuilt on return. Its initial bottom layout can
        // precede the saved-position task by one or more accessibility snapshots.
        let latest = app.buttons["companion.stream.latest"].firstMatch
        XCTAssertTrue(latest.wait(for: \.isHittable, toEqual: true, timeout: 3))
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: false, timeout: 3))
        capture("history-after-tab-return")
        XCTAssertTrue(stream.isHittable)
        XCTAssertTrue(latest.isHittable)
        XCTAssertFalse(last.isHittable)
        latest.tap()
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 3))

        // Returning from a measured history row must not swallow the next swipe.
        stream.swipeDown(velocity: .fast)
        XCTAssertFalse(last.isHittable)
        XCTAssertTrue(latest.wait(for: \.isHittable, toEqual: true, timeout: 3))
        latest.tap()
        XCTAssertTrue(last.wait(for: \.isHittable, toEqual: true, timeout: 3))
    }

    func testLongHistoryNativeScrollingMetrics() {
        launch(restoreLatest: true)
        XCTAssertTrue(lastMessage.waitForExistence(timeout: 20))
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        options.invocationOptions = [.manuallyStop]
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric,
                          XCTCPUMetric(application: app), XCTMemoryMetric(application: app)], options: options) {
            stream.swipeDown(velocity: .fast)
            stream.swipeDown(velocity: .fast)
            stream.swipeUp(velocity: .fast)
            stopMeasuring()
            // Reposition outside the interval so each sample traverses the
            // same rows. No warm-up gesture is added before the first swipe.
            let latest = app.buttons["companion.stream.latest"].firstMatch
            if latest.exists { latest.tap() }
            XCTAssertTrue(lastMessage.isHittable)
        }
        capture("scroll-metrics")
    }

    func testMeEmptyHubAndWorkingExploreAction() {
        launch()
        tab("me").tap()
        XCTAssertTrue(element("me.profile.edit").waitForExistence(timeout: 8))
        XCTAssertTrue(element("me.archive").exists)
        XCTAssertFalse(element("me.travel.counts").exists)
        capture("me-light-empty")
        let explore = app.buttons["me.explore"].firstMatch
        for _ in 0..<4 where !explore.isHittable { app.swipeUp() }
        XCTAssertTrue(explore.isHittable)
        explore.tap()
        XCTAssertTrue(tab("nearby").isSelected)
        tab("me").tap()
        let archive = element("me.archive")
        for _ in 0..<4 where !archive.isHittable { app.swipeDown() }
        archive.tap()
        XCTAssertTrue(app.navigationBars["旅行档案"].waitForExistence(timeout: 8))
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["me.settings.toolbar"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8))
    }

    func testSettingsShowsSignInAndMCPWithoutScrolling() {
        launch()
        tab("me").tap()
        app.buttons["me.settings.toolbar"].tap()
        let signIn = element("settings.emailAccount")
        let connectedApps = element("settings.connectedApps")
        XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        XCTAssertTrue(signIn.isHittable)
        XCTAssertTrue(connectedApps.isHittable)
        XCTAssertLessThan(signIn.frame.minY, connectedApps.frame.minY)
        capture("settings-guest")
        connectedApps.tap()
        let connectSignIn = element("footprints.connectSignIn")
        XCTAssertTrue(connectSignIn.waitForExistence(timeout: 8))
        XCTAssertFalse(element("footprints.copyEndpoint").exists)
        connectSignIn.tap()
        XCTAssertTrue(app.textFields["account.email"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.secureTextFields["account.password"].waitForExistence(timeout: 5))
    }

    func testFootprintSettingsAndAboutAreDiscoverable() {
        launch()
        let toolbarSettings = element("me.settings.toolbar")
        for _ in 0..<3 where !toolbarSettings.exists {
            tab("me").tap()
            if toolbarSettings.waitForExistence(timeout: 4) { break }
        }
        XCTAssertTrue(toolbarSettings.isHittable)
        toolbarSettings.tap()

        let footprints = element("settings.footprints")
        XCTAssertTrue(footprints.waitForExistence(timeout: 8))
        XCTAssertTrue(footprints.isHittable)
        footprints.tap()
        let footprintNavigation = app.navigationBars["足迹记录与同步"]
        XCTAssertTrue(footprintNavigation.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["自动记录"].exists)
        XCTAssertTrue(app.staticTexts["这台 iPhone 上的足迹"].exists)
        capture("footprint-recording-and-sync")
        let clearRoutes = element("footprints.clearRoutes")
        for _ in 0..<4 where !clearRoutes.isHittable { app.swipeUp() }
        XCTAssertTrue(clearRoutes.isHittable && clearRoutes.isEnabled)
        clearRoutes.tap()
        let cancel = app.alerts.firstMatch.buttons["取消"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        capture("footprint-clear-routes-confirmation")
        cancel.tap()
        XCTAssertTrue(footprintNavigation.exists)
        footprintNavigation.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8))

        let about = element("settings.about")
        for _ in 0..<3 where !about.isHittable { app.swipeUp() }
        XCTAssertTrue(about.isHittable)
        about.tap()
        XCTAssertTrue(element("settings.about.version").waitForExistence(timeout: 8))
        XCTAssertTrue(element("settings.about.build").exists)
        let copyVersion = element("settings.about.copy")
        copyVersion.tap()
        XCTAssertTrue(copyVersion.label.contains("已复制版本信息"))

        let mode = app.switches["settings.about.developerMode"]
        XCTAssertTrue(mode.isHittable)
        let switchControl = mode.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5))
        let localData = element("settings.about.localData")
        if localData.exists { switchControl.tap() }
        XCTAssertFalse(localData.exists)
        switchControl.tap()
        XCTAssertTrue(localData.waitForExistence(timeout: 8))
        capture("about-version-and-developer-mode")
        localData.tap()
        XCTAssertTrue(element("settings.about.clearFootprintCopies").exists)
        app.navigationBars["本机数据"].buttons.firstMatch.tap()
        XCTAssertTrue(mode.waitForExistence(timeout: 8))
        switchControl.tap()
        XCTAssertFalse(localData.exists)
    }

    /// Run separately after the populated/long-name fixture is installed.
    func testMeLongNameLargeTypeAndDarkAppearance() {
        launch(large: true, dark: true)
        tab("me").tap()
        XCTAssertTrue(element("me.profile.edit").waitForExistence(timeout: 8))
        let profile = element("me.profile.edit")
        // The header deliberately combines its children into one edit-profile
        // control; verify the accessible name rather than a hidden text child.
        XCTAssertTrue(profile.label.contains("一个带着很长昵称慢慢旅行的人 · 界面演示"))
        XCTAssertGreaterThanOrEqual(profile.frame.width, 44)
        XCTAssertGreaterThan(profile.frame.height, 160)
        XCTAssertLessThanOrEqual(profile.frame.maxX, app.frame.maxX + 1)
        capture("me-dark-accessibility-long-name")
        let archive = element("me.archive")
        for _ in 0..<6 where !archive.isHittable { app.swipeUp() }
        XCTAssertTrue(archive.isHittable)
        XCTAssertGreaterThanOrEqual(archive.frame.height, 44)
        archive.tap()
        XCTAssertTrue(app.navigationBars["旅行档案"].waitForExistence(timeout: 8))
    }
}
