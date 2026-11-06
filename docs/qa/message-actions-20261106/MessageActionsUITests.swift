import XCTest

/// Runs the production message row inside MessageActionsFixtureApp. No account,
/// model response, network request, microphone or real conversation is used.
@MainActor
final class MessageActionsUITests: XCTestCase {
    private var app: XCUIApplication!
    private let entryID = "41500000-0000-0000-0000-000000000001"
    private let first = "The riverside walk is quiet in the morning."
    private let second = "The bookshop opens later; check its hours before going."
    private let third = "Keep the afternoon free if it rains."

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication(bundleIdentifier: "com.solocompass.message-actions-fixture")
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(bubble(0).waitForExistence(timeout: 8))
    }

    override func tearDownWithError() throws {
        capture("final-" + name)
        app.terminate()
    }

    private func capture(_ label: String) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = label
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }
    private func bubble(_ part: Int) -> XCUIElement { element("companion.bubble.\(entryID).\(part)") }
    private func action(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }
    private var quote: XCUIElement { element("fixture.quote") }

    func testSecondBubbleMenuQuotesOnlyTheSecondPart() {
        func count(_ text: String) -> Int {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", text)).count
        }
        let firstBefore = count(first), secondBefore = count(second), thirdBefore = count(third)
        bubble(1).press(forDuration: 0.7)
        XCTAssertTrue(action("Reply").waitForExistence(timeout: 3))
        // UIKit flattens SwiftUI preview container IDs. Verify its actual
        // additional accessible content rather than an unsupported identifier.
        XCTAssertGreaterThan(count(second), secondBefore)
        XCTAssertEqual(count(first), firstBefore)
        XCTAssertEqual(count(third), thirdBefore)
        capture("second-bubble-native-menu")
        action("Reply").tap()
        XCTAssertTrue(quote.waitForExistence(timeout: 3))
        XCTAssertEqual(quote.label, second)
        XCTAssertEqual(element("fixture.quote.part").label, "1")
    }

    func testCopyUsesOnlyThePressedBubble() {
        bubble(1).press(forDuration: 0.7)
        XCTAssertTrue(action("Copy text").waitForExistence(timeout: 3))
        action("Copy text").tap()
        action("fixture.inspectClipboard").tap()
        XCTAssertEqual(element("fixture.clipboard").label, second)
    }

    func testReactionBelongsToOnlyOnePartAndCanBeRemoved() {
        bubble(1).press(forDuration: 0.7)
        let quick = action("companion.reaction.quick.\(entryID).1.👍")
        XCTAssertTrue(quick.waitForExistence(timeout: 3))
        // UIKit owns the horizontal palette's item width; custom chips and
        // the full picker enforce 44pt/56pt targets below.
        XCTAssertGreaterThanOrEqual(quick.frame.height, 44)
        quick.tap()
        let selected = action("companion.reaction.selected.\(entryID).1.👍")
        XCTAssertTrue(selected.waitForExistence(timeout: 3))
        XCTAssertFalse(action("companion.reaction.selected.\(entryID).0.👍").exists)
        XCTAssertFalse(action("companion.reaction.selected.\(entryID).2.👍").exists)
        XCTAssertGreaterThanOrEqual(selected.frame.height, 44)
        XCTAssertGreaterThanOrEqual(selected.frame.width, 44)
        selected.tap()
        XCTAssertFalse(selected.exists)
    }

    func testMoreReactionsKeepsTheSelectedPart() {
        bubble(1).press(forDuration: 0.7)
        action("More reactions").tap()
        let emoji = action("companion.reaction.picker.😊")
        XCTAssertTrue(emoji.waitForExistence(timeout: 3))
        capture("more-emoji-sheet")
        emoji.tap()
        XCTAssertTrue(action("companion.reaction.selected.\(entryID).1.😊").waitForExistence(timeout: 3))
        XCTAssertFalse(action("companion.reaction.selected.\(entryID).0.😊").exists)
    }

    func testShortSwipeCancelsAndFullLeftSwipeQuotesOnlyItsPart() {
        let start = bubble(1).coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -22, dy: 0)))
        XCTAssertFalse(quote.exists)
        XCTAssertFalse(action("companion.quote.reveal.\(entryID).1").isHittable)
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -116, dy: 0)))
        XCTAssertTrue(quote.waitForExistence(timeout: 3))
        XCTAssertEqual(quote.label, second)
        XCTAssertEqual(element("fixture.quote.part").label, "1")
    }

    func testPartialSwipeRevealsA44PointQuoteButton() {
        let start = bubble(1).coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -58, dy: 0)))
        let reply = action("companion.quote.reveal.\(entryID).1")
        XCTAssertTrue(reply.waitForExistence(timeout: 3))
        XCTAssertTrue(reply.isHittable)
        XCTAssertGreaterThanOrEqual(reply.frame.width, 44)
        XCTAssertGreaterThanOrEqual(reply.frame.height, 44)
        XCTAssertFalse(quote.exists)
        capture("left-swipe-revealed-quote")
        reply.tap()
        XCTAssertEqual(quote.label, second)
    }

    func testRevealedQuoteCanBeClosedBySwipingRightWithoutQuoting() {
        let start = bubble(1).coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -58, dy: 0)))
        let reply = action("companion.quote.reveal.\(entryID).1")
        XCTAssertTrue(reply.waitForExistence(timeout: 3))
        XCTAssertTrue(reply.isHittable)
        let close = bubble(1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        close.press(forDuration: 0.05, thenDragTo: close.withOffset(CGVector(dx: 70, dy: 0)))
        XCTAssertFalse(quote.exists)
        XCTAssertFalse(reply.isHittable)
    }

    func testVerticalScrollAndAttachmentButtonsRetainControl() {
        let initialY = bubble(0).frame.minY
        let start = bubble(1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -8, dy: -150)))
        XCTAssertFalse(quote.exists)
        XCTAssertLessThan(bubble(0).frame.minY, initialY - 30)
        let media = action("companion.media.41500000-0000-0000-0000-000000000002")
        scrollTo(media)
        XCTAssertTrue(media.isHittable)
        media.tap()
        XCTAssertEqual(element("fixture.media.openCount").label, "1")
        XCTAssertFalse(quote.exists)
    }

    func testQuotedReplyCanBeCancelledWithoutChangingTheMessage() {
        bubble(1).press(forDuration: 0.7)
        action("Reply").tap()
        XCTAssertTrue(quote.waitForExistence(timeout: 3))
        action("fixture.quote.cancel").tap()
        XCTAssertFalse(quote.exists)
        XCTAssertTrue(bubble(0).exists)
        XCTAssertTrue(bubble(1).exists)
        XCTAssertTrue(bubble(2).exists)
    }

    func testVoiceAutomaticallyAttemptsOnceAndRetryRemainsExplicitAfterNavigation() {
        app.terminate()
        app.launchArguments += ["-voiceFixture"]
        app.launch()
        let calls = element("fixture.voice.calls")
        expectation(for: NSPredicate(format: "label == '1'"), evaluatedWith: calls)
        waitForExpectations(timeout: 5)
        let recordingID = "41500000-0000-0000-0000-000000000010"
        let retry = action("companion.audio.retryTranscript.\(recordingID)")
        XCTAssertTrue(retry.waitForExistence(timeout: 3))
        XCTAssertTrue(action("companion.audio.play.\(recordingID)").exists)
        retry.tap()
        expectation(for: NSPredicate(format: "label == '2'"), evaluatedWith: calls)
        waitForExpectations(timeout: 5)
        action("fixture.voice.toggleActive").tap()
        XCTAssertEqual(element("fixture.voice.active").label, "inactive")
        action("fixture.voice.toggleActive").tap()
        XCTAssertEqual(element("fixture.voice.active").label, "active")
        XCTAssertTrue(retry.waitForExistence(timeout: 3))
        // A short predicate wait exposes an accidental automatic retry loop.
        let unintended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != '2'"), object: calls)
        XCTAssertEqual(XCTWaiter.wait(for: [unintended], timeout: 1), .timedOut)
        XCTAssertTrue(action("companion.audio.play.\(recordingID)").exists)
    }

    func testExistingVoiceTranscriptIsInlineAndDoesNotStartRecognition() {
        app.terminate()
        app.launchArguments += ["-voiceFixture", "-fixtureDark"]
        app.launch()
        let transcript = element("companion.audio.transcript.41500000-0000-0000-0000-000000000011")
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertEqual(transcript.label, "Please keep the original recording with this transcript.")
        XCTAssertTrue(transcript.isHittable)
        XCTAssertFalse(action("View extracted text · please verify").exists)
        XCTAssertFalse(element("companion.audio.transcribing.41500000-0000-0000-0000-000000000011").exists)
        let calls = element("fixture.voice.calls")
        expectation(for: NSPredicate(format: "label == '1'"), evaluatedWith: calls)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(element("fixture.appearance").label, "dark")
        capture("dark-inline-voice-transcript")
    }

    func testPhotoAndMapButtonsKeepTheirActionsInsideTheSwipeableBubble() {
        let photo = action("companion.media.41500000-0000-0000-0000-000000000003")
        scrollTo(photo)
        XCTAssertTrue(photo.isHittable)
        photo.tap()
        XCTAssertEqual(element("fixture.media.openCount").label, "1")
        let map = action("companion.message.map.41500000-0000-0000-0000-000000000002.fixture-experience")
        scrollTo(map)
        XCTAssertTrue(map.isHittable)
        map.tap()
        XCTAssertEqual(element("fixture.map.openCount").label, "1")
        XCTAssertFalse(quote.exists)
    }

    func testAudioPlayButtonReachesTheRealAudioSessionWithoutQuoting() {
        let play = action("companion.audio.play.41500000-0000-0000-0000-000000000004")
        scrollTo(play)
        XCTAssertTrue(play.isHittable)
        play.tap()
        let state = element("fixture.audio.state")
        expectation(for: NSPredicate(format: "label IN %@", ["playing", "error"]), evaluatedWith: state)
        waitForExpectations(timeout: 3)
        XCTAssertFalse(quote.exists)
        if state.label == "playing" { play.tap() }
    }

    func testVoiceOriginalRemainsReachableWithoutQuoting() {
        let original = action("companion.audio.original.41500000-0000-0000-0000-000000000004")
        scrollTo(original)
        XCTAssertTrue(original.isHittable)
        XCTAssertGreaterThanOrEqual(original.frame.width, 44)
        original.tap()
        XCTAssertEqual(element("fixture.media.openCount").label, "1")
        XCTAssertFalse(quote.exists)
    }

    func testDeactivatingARevealedBubbleResetsTheQuoteAction() {
        let start = bubble(1).coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -58, dy: 0)))
        let reply = action("companion.quote.reveal.\(entryID).1")
        XCTAssertTrue(reply.isHittable)
        action("fixture.toggleActive").tap()
        XCTAssertFalse(reply.isHittable)
        action("fixture.toggleActive").tap()
        XCTAssertFalse(reply.isHittable)
        XCTAssertFalse(quote.exists)
    }

    private func scrollTo(_ element: XCUIElement) {
        let stream = app.scrollViews["fixture.stream"]
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            if element.exists && element.frame.midY < stream.frame.minY { stream.swipeDown() }
            else { stream.swipeUp() }
        }
    }

    func testLargeTypeKeepsActionsAndReactionsReachable() {
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let stream = app.scrollViews["fixture.stream"]
        for _ in 0..<4 where !bubble(1).isHittable { stream.swipeUp() }
        XCTAssertTrue(bubble(1).isHittable)
        bubble(1).press(forDuration: 0.7)
        action("More reactions").tap()
        let emoji = action("companion.reaction.picker.😊")
        XCTAssertTrue(emoji.waitForExistence(timeout: 3))
        XCTAssertGreaterThanOrEqual(emoji.frame.height, 44)
        emoji.tap()
        let selected = action("companion.reaction.selected.\(entryID).1.😊")
        scrollTo(selected)
        XCTAssertTrue(selected.waitForExistence(timeout: 3))
        XCTAssertTrue(selected.isHittable)
    }
}
