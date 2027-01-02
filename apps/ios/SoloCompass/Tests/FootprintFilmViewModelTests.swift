import CoreLocation
import XCTest
@testable import SoloCompass

@MainActor
final class FootprintFilmViewModelTests: XCTestCase {
    // Production builds the day interval with Calendar.current; keep the fixture
    // aligned so entries land inside the same local day.
    private let calendar = Calendar.current
    private let date = ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!

    @MainActor
    private final class FakeJournal: FootprintFilmJournalProviding {
        var journalSnapshot: FootprintJournalSnapshot?
        var privacy: FootprintPostcardPrivacy?
        init(snapshot: FootprintJournalSnapshot?, privacy: FootprintPostcardPrivacy?) {
            journalSnapshot = snapshot
            self.privacy = privacy
        }
        func reloadPostcardPrivacy(for journal: FootprintJournalIdentity) -> FootprintPostcardPrivacy? {
            guard journalSnapshot?.journal == journal else { return nil }
            return privacy
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private struct Fixture {
        let day: FootprintMapDay
        let story: FootprintDayStory
        let snapshot: FootprintJournalSnapshot
        let privacy: FootprintPostcardPrivacy
        let cafeCoordinate: CLLocationCoordinate2D
        let cafeID: UUID
    }

    private func makeFixture(snapshot: FootprintJournalSnapshot? = nil,
                             includeCafe: Bool = true) -> Fixture {
        let dayStart = calendar.startOfDay(for: date)
        let baseMinutes = date.timeIntervalSince(dayStart) / 60 + 8 * 60
        let lat0 = 31.23, lon0 = 121.47
        let earth = 6_371_008.8
        func coord(_ x: Double, _ y: Double) -> (Double, Double) {
            (lat0 + y / earth * 180 / .pi, lon0 + x / (earth * cos(lat0 * .pi / 180)) * 180 / .pi)
        }
        let dayStartMs = Int64((dayStart.timeIntervalSince1970 * 1000).rounded())
        func stamp(_ minutes: Double) -> Int64 { dayStartMs + Int64(minutes * 60_000) }
        let segment = UUID()
        var entries: [FootprintEntry] = []
        for i in 0..<11 {
            let (lat, lon) = coord(Double(i) * 60, 0)
            entries.append(FootprintEntry(kind: .point, at: stamp(baseMinutes + Double(i)),
                                          latitude: lat, longitude: lon, accuracy: 5, segment: segment))
        }
        let (cafeLat, cafeLon) = coord(300, 0)
        let cafe = FootprintEntry(kind: .visit, at: stamp(baseMinutes + 20),
                                  end: stamp(baseMinutes + 30), latitude: cafeLat, longitude: cafeLon,
                                  accuracy: 12, stopIcon: .coffee)
        if includeCafe { entries.append(cafe) }
        let map = FootprintMapDay(entries: entries)
        let interval = calendar.dateInterval(of: .day, for: date)!
        let privacy = FootprintPostcardPrivacy(places: [])
        let story = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true,
                                      venues: [], memory: nil, privacy: privacy)
        let snapshot = snapshot ?? FootprintJournalSnapshot(
            journal: FootprintJournalIdentity(scope: "qa", generation: 1), accessRevision: 1)
        return Fixture(day: map, story: story, snapshot: snapshot, privacy: privacy,
                       cafeCoordinate: CLLocationCoordinate2D(latitude: cafeLat, longitude: cafeLon),
                       cafeID: cafe.id)
    }

    private func makeDraft(fixture: Fixture, snapshot: FootprintJournalSnapshot? = nil,
                           reload: @escaping @MainActor () async -> FootprintFilmDraft? = { nil }) -> FootprintFilmDraft {
        FootprintFilmDraft(id: UUID(), date: date, day: fixture.day, story: fixture.story,
                           snapshot: snapshot ?? fixture.snapshot, allowedEntryIDs: nil, inHistory: false,
                           reload: reload)
    }

    private func fakeOutput(fileName: String = "Roamorrow-day-film.mp4") throws -> FootprintFilmExportResult {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("film-vm-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(fileName)
        try Data([0, 1, 2, 3]).write(to: url)
        return FootprintFilmExportResult(url: url, directory: directory, frameCount: 12, duration: 0.4,
                                         width: 1080, height: 1920, fps: 30, fileSize: 4,
                                         firstFrameSeconds: 0.01, totalSeconds: 0.02,
                                         peakFootprintBytes: 0, thermalState: 0)
    }

    private let neverRunner: FootprintFilmExportRunner = { _, _ in throw CancellationError() }
    private let neverPhotoSaver: FootprintFilmPhotoSaver = { _ in throw FootprintFilmPhotoError.denied }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async {
        let started = Date()
        while !condition() && Date().timeIntervalSince(started) < timeout {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Tests

    func testReduceMotionShowsPosterFrameAndDoesNotAutoplay() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.currentFrame, model.plan?.posterFrame)
        await waitUntil { model.previewImage != nil }
        XCTAssertNotNil(model.previewImage)
        model.applyReduceMotion(false)
        XCTAssertFalse(model.isPlaying, "turning reduce motion off keeps the still frame until the user plays")
        model.setPlaying(true)
        XCTAssertTrue(model.isPlaying)
        model.setPlaying(false)
        model.shutdown()
    }

    func testRouteTogglePreservesFrameFactsAndSummary() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.routeAvailable)
        let stagePlan = model.plan!
        XCTAssertEqual(stagePlan.mode, .stage)
        XCTAssertNil(stagePlan.route)
        XCTAssertEqual(stagePlan.shots.count, 3)
        let summary = stagePlan.summary
        model.scrub(toSeconds: 1.0)
        let frame = model.currentFrame
        XCTAssertGreaterThan(frame, 0)
        model.setRoute(true)
        XCTAssertTrue(model.includesRoute)
        XCTAssertEqual(model.plan?.mode, .route)
        XCTAssertEqual(model.currentFrame, frame, "toggling route keeps the playback position")
        XCTAssertEqual(model.plan?.summary, summary)
        XCTAssertEqual(model.plan?.shots.map(\.captionTitle), stagePlan.shots.map(\.captionTitle))
        XCTAssertNotNil(model.routeGeometry)
        model.setRoute(false)
        XCTAssertFalse(model.includesRoute)
        XCTAssertEqual(model.plan?.mode, .stage)
        XCTAssertEqual(model.currentFrame, frame)
        XCTAssertNil(model.routeGeometry)
        model.shutdown()
    }

    func testActionFocusHideUndoAndValidation() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        let initial = model.plan!
        let items = model.adjustItems().visible
        XCTAssertEqual(items.count, 2)
        let walk = items.first { !$0.isVisit }!
        let cafe = items.first { $0.isVisit }!
        XCTAssertEqual(initial.summary.totalSeconds ?? 0, 1200, accuracy: 0.01)
        XCTAssertEqual(initial.focusEventIndex, 1, "the confirmed café stop is the default highlight")

        model.setAction(.sip, token: cafe.token)
        XCTAssertEqual(model.plan?.shots[1].action, .sip)
        XCTAssertEqual(model.plan?.shots[1].captionTitle, model.copy.text(FootprintFilmAction.sip.captionKey))
        XCTAssertTrue(model.canUndo)
        let undoCountBefore = model.undoStack.count
        model.setAction(.walk, token: cafe.token)
        XCTAssertEqual(model.plan?.shots[1].action, .sip, "disallowed action for a visit is ignored")
        XCTAssertEqual(model.undoStack.count, undoCountBefore)

        model.toggleFocus(token: walk.token)
        XCTAssertEqual(model.plan?.focusEventIndex, 0)
        XCTAssertEqual(model.plan?.finaleGesture, .restOnStraps)

        model.setHidden(true, token: cafe.token)
        XCTAssertEqual(model.plan?.shots.map(\.captionTitle).count, 2)
        XCTAssertEqual(model.plan?.summary.totalSeconds ?? 0, 600, accuracy: 0.01)
        XCTAssertFalse(model.adjustItems().hidden.isEmpty)
        XCTAssertEqual(model.plan?.focusEventIndex, 0)
        model.undo()
        XCTAssertNotNil(model.plan?.shots.first { $0.action == .sip })
        XCTAssertEqual(model.plan?.summary.totalSeconds ?? 0, 1200, accuracy: 0.01)
        model.undo()
        model.undo()
        XCTAssertEqual(model.plan?.shots[1].action, .cafePause)
        XCTAssertEqual(model.plan?.focusEventIndex, 1)
        model.shutdown()
    }

    func testPrivacyFailureBlocksOldPreviewAndRetryRecovers() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: nil)
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        XCTAssertEqual(model.phase, .privacyError)
        XCTAssertNil(model.result)
        XCTAssertNil(model.previewImage)
        model.beginShare()
        XCTAssertFalse(model.isExporting)
        XCTAssertNil(model.shareRequest)

        journal.privacy = fixture.privacy
        model.retryPrivacy()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNotNil(model.plan)
        await waitUntil { model.previewImage != nil }
        XCTAssertNotNil(model.previewImage)
        model.shutdown()
    }

    func testPrivacyChangeBeforeShareRebuildsAndNeverDeliversOldPlan() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let counter = Counter()
        let runner: FootprintFilmExportRunner = { _, _ in
            counter.increment()
            throw CancellationError()
        }
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: runner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        XCTAssertEqual(model.plan?.shots.count, 3)
        journal.privacy = FootprintPostcardPrivacy(places: [
            FootprintPostcardPrivacy.Place(id: fixture.cafeID, coordinate: fixture.cafeCoordinate)!
        ])
        model.beginShare()
        await waitUntil { model.showChangedNotice }
        XCTAssertEqual(counter.count, 0, "old plan must not start exporting after privacy changes")
        XCTAssertFalse(model.isExporting)
        XCTAssertNil(model.shareRequest)
        XCTAssertTrue(model.plan?.shots.allSatisfy { $0.action != .cafePause && $0.action != .sip } ?? false)
        XCTAssertEqual(model.plan?.summary.totalSeconds ?? 0, 600, accuracy: 0.01)
        XCTAssertTrue(model.showChangedNotice)
        model.shutdown()
    }

    func testSnapshotChangeReloadsFreshDraftAndResetsDraftState() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let newSnapshot = FootprintJournalSnapshot(journal: fixture.snapshot.journal, accessRevision: 2)
        let freshDraft = makeDraft(fixture: fixture, snapshot: newSnapshot)
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture, reload: { freshDraft }),
                                           recorder: journal, exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        model.setRoute(true)
        XCTAssertTrue(model.includesRoute)
        model.scrub(toSeconds: 1.0)
        let oldFrame = model.currentFrame
        journal.journalSnapshot = newSnapshot
        model.handleSnapshotChange(newSnapshot)
        await waitUntil { model.draft.snapshot == newSnapshot && model.phase == .ready }
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.draft.snapshot, newSnapshot)
        XCTAssertFalse(model.draftState.includesRoute, "changed data discards stale draft route consent")
        XCTAssertTrue(model.draftState.edits.isEmpty)
        XCTAssertTrue(model.showChangedNotice)
        XCTAssertEqual(model.currentFrame, min(oldFrame, (model.plan?.totalFrames ?? 1) - 1))
        XCTAssertNil(model.savedIdentity)
        model.shutdown()
    }

    func testJournalIdentityChangeBlocksHandoff() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        let other = FootprintJournalSnapshot(
            journal: FootprintJournalIdentity(scope: "other-account", generation: 2), accessRevision: 9)
        journal.journalSnapshot = other
        model.handleSnapshotChange(other)
        XCTAssertEqual(model.phase, .changed)
        XCTAssertNil(model.result)
        XCTAssertNil(model.previewImage)
        XCTAssertFalse(model.isExporting)
        model.beginShare()
        XCTAssertNil(model.shareRequest)
        model.shutdown()
    }

    func testShareExportFlowCleanupCancelAndFailure() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let output = try? fakeOutput()
        XCTAssertNotNil(output)
        let sharedOutput = try! fakeOutput()
        let runner: FootprintFilmExportRunner = { plan, progress in
            progress(.preparing)
            progress(.writing(progress: 1, written: plan.totalFrames, total: plan.totalFrames))
            return sharedOutput
        }
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: runner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        model.beginShare()
        await waitUntil { model.shareRequest != nil }
        XCTAssertEqual(model.shareRequest?.url, sharedOutput.url)
        XCTAssertFalse(model.isExporting)
        model.shareFinished(false)
        XCTAssertNil(model.shareRequest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedOutput.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedOutput.directory.path))

        // Cancel an in-flight export.
        let slow: FootprintFilmExportRunner = { _, _ in
            for _ in 0..<100 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                try Task.checkCancellation()
            }
            throw CancellationError()
        }
        let cancelModel = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                                 exportRunner: slow, photoSaver: neverPhotoSaver)
        cancelModel.reduceMotion = true
        cancelModel.startIfNeeded()
        cancelModel.beginShare()
        await waitUntil { cancelModel.isExporting }
        cancelModel.cancelExport()
        XCTAssertFalse(cancelModel.isExporting)
        XCTAssertNil(cancelModel.shareRequest)
        await waitUntil { !cancelModel.isExporting }

        // Exporter failure returns to preview with an error notice, no sheet.
        let failing: FootprintFilmExportRunner = { _, _ in throw FootprintFilmExportError.appendFailed }
        let failModel = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                               exportRunner: failing, photoSaver: neverPhotoSaver)
        failModel.reduceMotion = true
        failModel.startIfNeeded()
        failModel.beginShare()
        await waitUntil { failModel.photosNotice != nil }
        XCTAssertEqual(failModel.photosNotice, failModel.copy.text("exportFailed"))
        XCTAssertTrue(failModel.photosNoticeIsError)
        XCTAssertNil(failModel.shareRequest)
        XCTAssertFalse(failModel.isExporting)
        model.shutdown(); cancelModel.shutdown(); failModel.shutdown()
    }

    func testLateExportAfterSnapshotChangeIsDiscardedAndDeleted() async throws {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        let output = try fakeOutput()
        defer { try? FileManager.default.removeItem(at: output.directory) }
        // Hold the result until the journal changes, even if the task is cancelled.
        let started = expectation(description: "Export started")
        let (release, gate) = AsyncStream<Void>.makeStream()
        let delayedOutput = Task {
            for await _ in release {}
            return output
        }
        defer { gate.finish() }
        let runner: FootprintFilmExportRunner = { _, _ in
            started.fulfill()
            return await delayedOutput.value
        }
        let model = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                           exportRunner: runner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        model.beginShare()
        // Scheduling the fake exporter on a busy simulator is setup. Keep
        // the deletion deadline below relative to releasing its late result.
        await fulfillment(of: [started], timeout: 10)
        XCTAssertTrue(model.isExporting)
        let other = FootprintJournalSnapshot(
            journal: FootprintJournalIdentity(scope: "switched", generation: 3), accessRevision: 1)
        journal.journalSnapshot = other
        model.handleSnapshotChange(other)
        XCTAssertEqual(model.phase, .changed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.url.path))
        gate.finish()
        await waitUntil { !FileManager.default.fileExists(atPath: output.directory.path) }
        XCTAssertNil(model.shareRequest, "a late export callback must not open the share sheet")
        XCTAssertFalse(model.isExporting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.directory.path))
        model.shutdown()
    }

    func testPhotosDeniedShowsFallbackAndSuccessDeduplicates() async {
        let fixture = makeFixture()
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)

        let deniedOutput = try! fakeOutput()
        let runner: FootprintFilmExportRunner = { _, _ in deniedOutput }
        let denied = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                            exportRunner: runner,
                                            photoSaver: { _ in throw FootprintFilmPhotoError.denied })
        denied.reduceMotion = true
        denied.startIfNeeded()
        denied.beginSavePhotos()
        await waitUntil { denied.photosNotice != nil && !denied.isSavingPhotos }
        XCTAssertEqual(denied.photosNotice, denied.copy.text("photosDenied"))
        XCTAssertTrue(denied.photosNoticeIsError)
        XCTAssertEqual(denied.fileExportURL, deniedOutput.url, "file is kept for the Save to Files fallback")
        XCTAssertNil(denied.savedIdentity)
        denied.fileExportFinished(false)
        XCTAssertNil(denied.fileExportURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: deniedOutput.url.path))
        denied.shutdown()

        let okOutput = try! fakeOutput()
        let saves = Counter()
        let exports = Counter()
        let okRunner: FootprintFilmExportRunner = { _, _ in
            exports.increment()
            return okOutput
        }
        let ok = FootprintFilmViewModel(draft: makeDraft(fixture: fixture), recorder: journal,
                                        exportRunner: okRunner,
                                        photoSaver: { _ in saves.increment() })
        ok.reduceMotion = true
        ok.startIfNeeded()
        ok.beginSavePhotos()
        await waitUntil { ok.savedIdentity != nil && !ok.isSavingPhotos }
        XCTAssertEqual(ok.photosNotice, ok.copy.text("savedPhotos"))
        XCTAssertFalse(ok.photosNoticeIsError)
        XCTAssertTrue(ok.isSavedCurrent)
        XCTAssertEqual(exports.count, 1)
        XCTAssertEqual(saves.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: okOutput.url.path))
        ok.beginSavePhotos()
        XCTAssertEqual(exports.count, 1, "saving the same film twice is prevented")
        XCTAssertEqual(saves.count, 1)
        ok.shutdown()
    }

    func testEmptyDayShowsEmptyState() async {
        let fixture = makeFixture(includeCafe: false)
        let journal = FakeJournal(snapshot: fixture.snapshot, privacy: fixture.privacy)
        // Hide the only remaining walk clip through an empty day: build a day with no entries.
        let emptyDay = FootprintMapDay(entries: [])
        let interval = calendar.dateInterval(of: .day, for: date)!
        let story = FootprintDayStory(day: emptyDay, interval: interval, corrections: [:], allowGaps: true,
                                      venues: [], memory: nil, privacy: fixture.privacy)
        let draft = FootprintFilmDraft(id: UUID(), date: date, day: emptyDay, story: story,
                                       snapshot: fixture.snapshot, allowedEntryIDs: nil, inHistory: false,
                                       reload: { nil })
        let model = FootprintFilmViewModel(draft: draft, recorder: journal,
                                           exportRunner: neverRunner, photoSaver: neverPhotoSaver)
        model.reduceMotion = true
        model.startIfNeeded()
        XCTAssertEqual(model.phase, .empty)
        XCTAssertNil(model.plan)
        model.shutdown()
    }
}
