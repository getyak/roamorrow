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

    func test02GuestCanStartWithoutGoogleOrEmail() {
        app.buttons["account.guest"].tap()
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

    func test03ExistingAccountPasswordIsSecureAndOptional() {
        let credentialMode = app.buttons["account.credentialMode"]
        credentialMode.tap()
        XCTAssertTrue(app.secureTextFields["account.password"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["account.guest"].exists)
        capture("existing-account-password-entry")
        credentialMode.tap()
        XCTAssertFalse(app.secureTextFields["account.password"].exists)
        XCTAssertTrue(app.textFields["account.email"].exists)
    }
}
