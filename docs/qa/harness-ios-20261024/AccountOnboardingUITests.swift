import XCTest

/// Runs the installed app with native controls. No mailbox requests, fake account,
/// database erasure, or assumed provider success. Terms use the argument domain.
@MainActor
final class AccountOnboardingUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: "com.solocompass.app")
        app.launchArguments = ["-forceOnboarding", "-SoloCompass.hasAcceptedTerms", "YES",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["FF_CONTINUOUS_COMPANION"] = "1"
        app.launch()
        XCTAssertTrue(app.textFields["account.email"].waitForExistence(timeout: 25))
    }

    override func tearDownWithError() throws { app?.terminate() }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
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
        app.buttons["account.guest"].tap()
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
        capture("yesterday-journal")
    }

    func test04SwitchDatesWithoutOpeningJournalOrLosingAtlas() {
        app.buttons["account.guest"].tap()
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
        XCTAssertFalse(app.buttons["atlas.next"].isEnabled)
    }

    func test02GuestCanStartWithoutGoogleOrEmail() {
        app.buttons["account.guest"].tap()
        let atlas = app.buttons["atlas.search"]
        XCTAssertTrue(atlas.waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["atlas.day"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["companion.composer"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["atlas.example"].waitForExistence(timeout: 10))
        capture("illustrated-map-home")
        atlas.tap()
        let chatTab = app.buttons["companion.surface.now"].firstMatch
        XCTAssertTrue(chatTab.waitForExistence(timeout: 10))
        chatTab.tap()
        let start = app.buttons["companion.guide.now"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["footprints.setup.enable"].exists)
        XCTAssertTrue(app.buttons["companion.guide.trip"].exists)
        XCTAssertTrue(app.buttons["companion.guide.daily"].exists)
        capture("guest-welcome")
        start.tap()
        XCTAssertTrue(app.buttons["companion.guide.signIn"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["companion.guide.coffee"].exists)
        app.buttons["companion.guide.back"].tap()
        app.buttons["companion.guide.daily"].tap()
        XCTAssertTrue(app.buttons["companion.guide.journal"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["dailyBrief.confirm"].exists)
        capture("guest-companion-started")
    }

    func test04PasswordIsSecureAndFootprintUploadsRequireOptIn() {
        XCTAssertTrue(app.secureTextFields["account.password"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["account.password"].exists)
        XCTAssertTrue(app.buttons["account.guest"].exists)
        let sync = app.switches["account.footprints.sync"].firstMatch
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        XCTAssertEqual(sync.value as? String, "0")
        capture("existing-account-password-entry")
    }
}
