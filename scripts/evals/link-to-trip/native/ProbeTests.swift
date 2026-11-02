import XCTest

@MainActor final class TravelNativeProbeTests: XCTestCase {
    private func app(large: Bool = false, reset: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if reset { app.launchArguments.append("-reset-travel-eval") }
        if large { app.launchArguments.append("-eval-large-text") }
        return app
    }
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<12 {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
        }
        print(app.debugDescription)
        return false
    }
    func testA45EditPreviewRejectAndRelaunchWithLargeText() {
        let app = app(large: true); app.launch()
        let stop = app.buttons["travel.stop.stop-a"]
        XCTAssertTrue(reveal(stop,in: app)); XCTAssertGreaterThanOrEqual(stop.frame.height,44); stop.tap()
        let title = app.textFields["travel.stop.title"]
        XCTAssertTrue(title.waitForExistence(timeout:10)); title.tap()
        title.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue,count: (title.value as? String ?? "").count) + "EVAL edited visit")
        app.buttons["travel.stop.save"].tap()
        let preview = app.buttons["travel.previewPlan"]
        XCTAssertTrue(reveal(preview,in:app)); preview.tap()
        XCTAssertTrue(app.buttons["travel.confirm"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["EVAL edited visit"].firstMatch.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "A45-large-text-preview"; attachment.lifetime = .keepAlways; add(attachment)
        let reject = app.buttons["travel.reject"]
        XCTAssertTrue(reveal(reject,in:app)); reject.tap()
        app.terminate()
        let restored = self.app(large:true,reset:false); restored.launch()
        XCTAssertTrue(reveal(restored.staticTexts["EVAL edited visit"].firstMatch,in:restored))
    }
    func testA30SystemEditorCanCancelWithoutCalendarReads() {
        let app = app(); app.launch()
        let entry = app.buttons["travel.apple.preview.stop-a"]
        XCTAssertTrue(reveal(entry,in:app)); entry.tap()
        let open = app.buttons["travel.apple.editor"]
        XCTAssertTrue(open.waitForExistence(timeout:10)); open.tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout:15))
        let attachment = XCTAttachment(screenshot:app.screenshot()); attachment.name="A30-system-editor-no-read-access"; attachment.lifetime = .keepAlways; add(attachment)
        cancel.tap()
        let discard = app.buttons.matching(NSPredicate(format: "label IN %@", ["Discard Changes", "放弃更改", "丢弃更改"])).firstMatch
        if discard.waitForExistence(timeout: 3) { discard.tap() }
        XCTAssertTrue(app.staticTexts["travel.apple.outcome"].waitForExistence(timeout:10))
        XCTAssertTrue(app.staticTexts["System editing cancelled."].exists || app.staticTexts["已取消系统编辑。"].exists)
    }
}
