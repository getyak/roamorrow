import CoreGraphics
import Observation
import Photos
import SwiftUI

struct FilmImageBox: @unchecked Sendable {
    let image: CGImage
}

@MainActor
struct FootprintFilmDraft: Identifiable {
    let id: UUID
    let date: Date
    let day: FootprintMapDay
    let story: FootprintDayStory
    let snapshot: FootprintJournalSnapshot
    let allowedEntryIDs: Set<UUID>?
    let inHistory: Bool
    let reload: @MainActor () async -> FootprintFilmDraft?

    static func make(date: Date, day: FootprintMapDay, story: FootprintDayStory,
                     snapshot: FootprintJournalSnapshot, allowedEntryIDs: Set<UUID>?,
                     inHistory: Bool, recorder: FootprintRecorder) -> FootprintFilmDraft {
        let builder = Builder(date: date, allowedEntryIDs: allowedEntryIDs, inHistory: inHistory,
                              journal: snapshot.journal, recorder: recorder)
        return builder.build(day: day, story: story, snapshot: snapshot)
    }

    @MainActor
    private final class Builder {
        let date: Date
        let allowedEntryIDs: Set<UUID>?
        let inHistory: Bool
        let journal: FootprintJournalIdentity
        weak var recorder: FootprintRecorder?

        init(date: Date, allowedEntryIDs: Set<UUID>?, inHistory: Bool,
             journal: FootprintJournalIdentity, recorder: FootprintRecorder) {
            self.date = date
            self.allowedEntryIDs = allowedEntryIDs
            self.inHistory = inHistory
            self.journal = journal
            self.recorder = recorder
        }

        func build(day: FootprintMapDay, story: FootprintDayStory,
                   snapshot: FootprintJournalSnapshot) -> FootprintFilmDraft {
            let date = self.date
            let allowedEntryIDs = self.allowedEntryIDs
            let inHistory = self.inHistory
            let journal = self.journal
            return FootprintFilmDraft(
                id: UUID(), date: date, day: day, story: story, snapshot: snapshot,
                allowedEntryIDs: allowedEntryIDs, inHistory: inHistory,
                reload: { [self] in
                    guard let recorder = self.recorder else { return nil }
                    guard let current = recorder.journalSnapshot, current.journal == journal else { return nil }
                    guard recorder.reloadPostcardPrivacy(for: journal) != nil else { return nil }
                    guard let result = try? await recorder.journalDay(on: date, allowedEntryIDs: allowedEntryIDs,
                                                                     preview: false) else { return nil }
                    guard let latest = recorder.journalSnapshot, latest.journal == journal else { return nil }
                    return self.build(day: result.map, story: result.story, snapshot: latest)
                })
        }
    }
}

@MainActor
protocol FootprintFilmJournalProviding: AnyObject {
    var journalSnapshot: FootprintJournalSnapshot? { get }
    func reloadPostcardPrivacy(for journal: FootprintJournalIdentity) -> FootprintPostcardPrivacy?
}

extension FootprintRecorder: FootprintFilmJournalProviding {}

typealias FootprintFilmExportRunner = @Sendable (FootprintFilmPlan, @escaping @Sendable (FootprintFilmExportProgress) -> Void) async throws -> FootprintFilmExportResult
typealias FootprintFilmPhotoSaver = @Sendable (URL) async throws -> Void

@MainActor
@Observable
final class FootprintFilmViewModel {
    enum Phase: Equatable {
        case loading
        case ready
        case empty
        case privacyError
        case changed
    }

    enum ExportState: Equatable {
        case idle
        case preparing
        case writing(progress: Double, written: Int, total: Int)
    }

    enum ExportAction: Equatable {
        case share
        case photos
    }

    struct ShareRequest: Identifiable {
        let id = UUID()
        let url: URL
        let directory: URL
    }

    struct RenderIdentity: Equatable {
        let planRevision: Int
        let snapshot: FootprintJournalSnapshot
        let draftState: FootprintFilmDraftState
        let privacy: FootprintPostcardPrivacy?
        let mode: FootprintFilmMode
        let totalFrames: Int
        let seed: UInt64
    }

    struct AdjustItem: Identifiable {
        let id: String
        let token: String
        let title: String
        let detail: String?
        let action: FootprintFilmAction
        let allowedActions: [FootprintFilmAction]
        let isHidden: Bool
        let isFocus: Bool
        let isVisit: Bool
        let isCafeVisit: Bool
        let shotIndex: Int?
        let frame: Int?
    }

    private(set) var draft: FootprintFilmDraft
    let copy: FootprintFilmCopy
    @ObservationIgnored let recorder: any FootprintFilmJournalProviding
    @ObservationIgnored private let exportRunner: FootprintFilmExportRunner
    @ObservationIgnored private let photoSaver: FootprintFilmPhotoSaver

    private(set) var source: FootprintFilmSource?
    private(set) var privacySnapshot: FootprintPostcardPrivacy?
    private(set) var draftState = FootprintFilmDraftState()
    private(set) var undoStack: [FootprintFilmDraftState] = []
    private(set) var result: FootprintFilmResult?
    private(set) var phase: Phase = .loading
    private(set) var currentFrame = 0
    private(set) var previewImage: CGImage?
    private(set) var isPlaying = false
    private(set) var planRevision = 0
    private(set) var thumbnails: [Int: CGImage] = [:]
    private(set) var exportState: ExportState = .idle
    var shareRequest: ShareRequest?
    private(set) var photosNotice: String?
    private(set) var photosNoticeIsError = false
    private(set) var isSavingPhotos = false
    private(set) var showChangedNotice = false
    private(set) var savedIdentity: RenderIdentity?
    private(set) var pendingPhotoExport: FootprintFilmExportResult?
    private(set) var qaMetrics: String?
    var isFileExporterPresented = false
    var reduceMotion = false

    @ObservationIgnored private var previewRenderer: FootprintFilmRenderer?
    @ObservationIgnored private var previewWidth = 720
    @ObservationIgnored private var previewHeight = 1280
    @ObservationIgnored private var tickerTask: Task<Void, Never>?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var lastTick: Date?
    @ObservationIgnored private var frameBudget: Double = 0
    @ObservationIgnored private var isRendering = false
    @ObservationIgnored private var pendingRender = false
    @ObservationIgnored private var exportGeneration = 0
    @ObservationIgnored private var exportIdentity: RenderIdentity?
    @ObservationIgnored private var wasPlayingBeforeScrub = false
    @ObservationIgnored private var isScrubbing = false
    @ObservationIgnored private var reloadGeneration = 0
    @ObservationIgnored private var pendingShareExport: FootprintFilmExportResult?
    @ObservationIgnored private var isStarted = false

    init(draft: FootprintFilmDraft, recorder: any FootprintFilmJournalProviding = FootprintRecorder.shared,
         exportRunner: @escaping FootprintFilmExportRunner = { plan, progress in
             try await FootprintFilmExporter.export(plan: plan, progress: progress)
         },
         photoSaver: @escaping FootprintFilmPhotoSaver = { try await FootprintFilmPhotos.saveVideo(at: $0) }) {
        self.draft = draft
        self.recorder = recorder
        self.exportRunner = exportRunner
        self.photoSaver = photoSaver
        let language: FootprintFilmLanguage = (Bundle.main.preferredLocalizations.first?.hasPrefix("zh") ?? true) ? .zhHans : .en
        self.copy = FootprintFilmCopy.localized(language: language)
    }

    // MARK: Derived state

    var plan: FootprintFilmPlan? { result?.plan }
    var totalFrames: Int { plan?.totalFrames ?? 0 }
    var fps: Int { plan?.fps ?? FootprintFilmPlanner.fps }
    var totalSeconds: Double { Double(totalFrames) / Double(fps) }
    var currentSeconds: Double { Double(currentFrame) / Double(fps) }
    var routeAvailable: Bool { result?.routeAvailable ?? false }
    var includesRoute: Bool { draftState.includesRoute && plan?.mode == .route }
    var routeGeometry: FootprintFilmRouteGeometry? { plan?.mode == .route ? plan?.route : nil }
    var canUndo: Bool { !undoStack.isEmpty }
    var isExporting: Bool { exportState != .idle }
    var isAtEnd: Bool { totalFrames > 0 && currentFrame >= totalFrames - 1 }
    var isSavedCurrent: Bool { savedIdentity != nil && savedIdentity == currentIdentity }

    var currentClipTitle: String {
        guard let plan, let shot = plan.shots.first(where: { $0.frames.contains(currentFrame) }) else { return "" }
        return shot.captionTitle
    }

    var currentIdentity: RenderIdentity? {
        guard let plan else { return nil }
        return RenderIdentity(planRevision: planRevision, snapshot: draft.snapshot, draftState: draftState,
                              privacy: privacySnapshot, mode: plan.mode, totalFrames: plan.totalFrames,
                              seed: plan.seed)
    }

    var formattedTime: String {
        func clock(_ seconds: Double) -> String {
            let value = max(0, Int(seconds.rounded(.down)))
            return String(format: "%d:%02d", value / 60, value % 60)
        }
        return "\(clock(currentSeconds)) / \(clock(totalSeconds))"
    }

    // MARK: Lifecycle

    func startIfNeeded() {
        guard !isStarted else { return }
        isStarted = true
        loadInitial()
    }

    private func loadInitial() {
        phase = .loading
        cancelPendingExports()
        guard recorder.journalSnapshot == draft.snapshot else {
            handleSnapshotChange(recorder.journalSnapshot)
            return
        }
        guard let privacy = recorder.reloadPostcardPrivacy(for: draft.snapshot.journal) else {
            source = nil
            privacySnapshot = nil
            result = nil
            previewImage = nil
            phase = .privacyError
            return
        }
        privacySnapshot = privacy
        source = FootprintFilmDaySource.build(date: draft.date, day: draft.day, story: draft.story,
                                              privacy: privacy, copy: copy)
        guard source != nil else {
            phase = .privacyError
            return
        }
        buildPlan(resetState: true, initialFrame: reduceMotion ? nil : 0)
        if reduceMotion, let plan {
            currentFrame = plan.posterFrame
            requestRender()
        } else if plan != nil {
            setPlaying(true)
        }
    }

    func retryPrivacy() {
        guard recorder.journalSnapshot == draft.snapshot else {
            handleSnapshotChange(recorder.journalSnapshot)
            return
        }
        loadInitial()
    }

    func applyReduceMotion(_ value: Bool) {
        reduceMotion = value
        guard phase == .ready else { return }
        if value {
            setPlaying(false)
            if let plan, plan.posterFrame != currentFrame {
                currentFrame = plan.posterFrame
                requestRender()
            }
        }
    }

    func refreshOnActivate() {
        guard isStarted, phase == .ready || phase == .privacyError else { return }
        guard recorder.journalSnapshot == draft.snapshot else {
            handleSnapshotChange(recorder.journalSnapshot)
            return
        }
        guard let latest = recorder.reloadPostcardPrivacy(for: draft.snapshot.journal) else {
            discardPreviewForPrivacyFailure()
            return
        }
        if latest != privacySnapshot {
            privacySnapshot = latest
            rebuildSource(preserveState: true, banner: true)
        }
    }

    func shutdown() {
        tickerTask?.cancel(); tickerTask = nil
        renderTask?.cancel(); renderTask = nil
        cancelExportInternal()
        cancelPendingExports()
    }

    // MARK: Snapshot / privacy invalidation

    func handleSnapshotChange(_ newSnapshot: FootprintJournalSnapshot?) {
        guard newSnapshot != draft.snapshot else { return }
        let oldFrame = currentFrame
        let sameJournal = newSnapshot?.journal == draft.snapshot.journal
        discardEverythingForInvalidation()
        showChangedNotice = true
        guard sameJournal, let newSnapshot, newSnapshot != draft.snapshot else {
            phase = .changed
            return
        }
        reloadGeneration += 1
        let generation = reloadGeneration
        phase = .loading
        let closure = draft.reload
        Task { [weak self] in
            let fresh = await closure()
            guard let self, self.reloadGeneration == generation else { return }
            guard let fresh, fresh.snapshot.journal == self.draft.snapshot.journal else {
                if self.recorder.journalSnapshot?.journal != self.draft.snapshot.journal {
                    self.phase = .changed
                } else if self.recorder.reloadPostcardPrivacy(for: self.draft.snapshot.journal) == nil {
                    self.phase = .privacyError
                } else {
                    self.phase = .changed
                }
                return
            }
            guard self.recorder.journalSnapshot == fresh.snapshot else {
                self.phase = .changed
                return
            }
            self.draft = fresh
            self.draftState = FootprintFilmDraftState()
            self.undoStack = []
            guard let privacy = self.recorder.reloadPostcardPrivacy(for: fresh.snapshot.journal) else {
                self.source = nil
                self.privacySnapshot = nil
                self.result = nil
                self.previewImage = nil
                self.phase = .privacyError
                return
            }
            self.privacySnapshot = privacy
            self.source = FootprintFilmDaySource.build(date: fresh.date, day: fresh.day, story: fresh.story,
                                                       privacy: privacy, copy: self.copy)
            self.currentFrame = oldFrame
            self.showChangedNotice = true
            self.buildPlan(resetState: true, initialFrame: oldFrame, preservePlayback: false)
        }
    }

    /// Returns true only when the snapshot and privacy snapshot still match the
    /// plan on screen. Otherwise the stale preview and export are discarded.
    private func ensureFreshForHandoff() -> Bool {
        guard phase == .ready, result?.plan != nil else { return false }
        guard recorder.journalSnapshot == draft.snapshot else {
            handleSnapshotChange(recorder.journalSnapshot)
            return false
        }
        guard let latest = recorder.reloadPostcardPrivacy(for: draft.snapshot.journal) else {
            discardPreviewForPrivacyFailure()
            return false
        }
        if latest != privacySnapshot {
            privacySnapshot = latest
            rebuildSource(preserveState: true, banner: true)
            return false
        }
        return true
    }

    private func discardPreviewForPrivacyFailure() {
        discardEverythingForInvalidation()
        source = nil
        result = nil
        previewRenderer = nil
        previewImage = nil
        privacySnapshot = nil
        phase = .privacyError
    }

    private func discardEverythingForInvalidation() {
        setPlaying(false)
        renderTask?.cancel(); renderTask = nil
        isRendering = false; pendingRender = false
        cancelExportInternal()
        source = nil
        result = nil
        previewRenderer = nil
        previewImage = nil
        thumbnails = [:]
        planRevision += 1
        photosNotice = nil
        photosNoticeIsError = false
        savedIdentity = nil
        isSavingPhotos = false
    }

    // MARK: Plan building

    private func rebuildSource(preserveState: Bool, banner: Bool) {
        guard let privacy = privacySnapshot else {
            discardPreviewForPrivacyFailure()
            return
        }
        guard let built = FootprintFilmDaySource.build(date: draft.date, day: draft.day, story: draft.story,
                                                       privacy: privacy, copy: copy) else {
            discardPreviewForPrivacyFailure()
            return
        }
        let tokens = Set(built.events.map(\.token))
        if preserveState {
            draftState.edits = draftState.edits.filter { tokens.contains($0.key) }
            if let focus = draftState.focusToken, !tokens.contains(focus) { draftState.focusToken = nil }
        } else {
            draftState = FootprintFilmDraftState()
            undoStack = []
        }
        source = built
        if banner { showChangedNotice = true }
        buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
    }

    private func buildPlan(resetState: Bool, initialFrame: Int?, preservePlayback: Bool = false) {
        guard let source else {
            phase = .privacyError
            return
        }
        let requested = draftState.includesRoute
        guard let built = FootprintFilmPlanner.build(source: source, draft: draftState, requestedRoute: requested) else {
            result = nil
            previewRenderer = nil
            previewImage = nil
            thumbnails = [:]
            planRevision += 1
            setPlaying(false)
            phase = .empty
            invalidateExportAndPending()
            return
        }
        if requested && !built.routeAvailable { draftState.includesRoute = false }
        if resetState {
            if !preservePlayback { setPlaying(false) }
            undoStack = []
        }
        result = built
        phase = .ready
        planRevision += 1
        previewRenderer = FootprintFilmRenderer(plan: built.plan)
        thumbnails = [:]
        let maxFrame = max(0, built.plan.totalFrames - 1)
        if let initialFrame {
            currentFrame = min(max(0, initialFrame), maxFrame)
        } else {
            currentFrame = reduceMotion ? built.plan.posterFrame : 0
        }
        previewImage = nil
        invalidateExportAndPending()
        requestRender()
        if isPlaying && currentFrame >= maxFrame { setPlaying(false) }
    }

    // MARK: Playback

    func setPlaying(_ play: Bool) {
        guard phase == .ready, totalFrames > 0 else {
            isPlaying = false
            return
        }
        if !play {
            isPlaying = false
            tickerTask?.cancel(); tickerTask = nil
            lastTick = nil
            frameBudget = 0
            return
        }
        if isExporting || isScrubbing { return }
        if currentFrame >= totalFrames - 1 {
            currentFrame = 0
            requestRender()
        }
        isPlaying = true
        lastTick = Date()
        frameBudget = 0
        tickerTask?.cancel()
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000)
                guard let self, self.isPlaying else { break }
                self.tick()
            }
        }
    }

    func togglePlayback() {
        if isPlaying { setPlaying(false) } else { setPlaying(true) }
    }

    private func tick() {
        guard isPlaying, !isScrubbing, !isExporting else { return }
        let now = Date()
        let dt = min(0.12, max(0, now.timeIntervalSince(lastTick ?? now)))
        lastTick = now
        frameBudget += dt * Double(fps)
        let advance = Int(frameBudget)
        if advance > 0 { frameBudget -= Double(advance) }
        let maxFrame = max(0, totalFrames - 1)
        let next = min(maxFrame, currentFrame + max(0, advance))
        if next != currentFrame {
            currentFrame = next
            requestRender()
        }
        if currentFrame >= maxFrame {
            setPlaying(false)
        }
    }

    func beginScrub() {
        guard !isExporting else { return }
        wasPlayingBeforeScrub = isPlaying
        if isPlaying { setPlaying(false) }
        isScrubbing = true
    }

    func scrub(toSeconds seconds: Double) {
        guard phase == .ready, totalFrames > 0, !isExporting else { return }
        let frame = min(totalFrames - 1, max(0, Int((seconds * Double(fps)).rounded(.down))))
        if frame != currentFrame {
            currentFrame = frame
            requestRender()
        }
    }

    func endScrub() {
        isScrubbing = false
        if wasPlayingBeforeScrub, currentFrame < totalFrames - 1 {
            wasPlayingBeforeScrub = false
            setPlaying(true)
        } else {
            wasPlayingBeforeScrub = false
        }
    }

    func jumpToShot(_ shotIndex: Int) {
        guard let plan, plan.shots.indices.contains(shotIndex), !isExporting else { return }
        setPlaying(false)
        let shot = plan.shots[shotIndex]
        currentFrame = min(shot.frames.upperBound - 1, shot.frames.lowerBound + min(shot.frames.count / 3, 14))
        requestRender()
    }

    // MARK: Preview rendering

    private func requestRender() {
        guard planRevision > 0, previewRenderer != nil else { return }
        if isRendering {
            pendingRender = true
            return
        }
        startRender()
    }

    private func startRender() {
        guard let renderer = previewRenderer else { return }
        let frame = currentFrame
        let revision = planRevision
        let width = previewWidth, height = previewHeight
        isRendering = true
        pendingRender = false
        renderTask?.cancel()
        renderTask = Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) { () -> FilmImageBox? in
                guard !Task.isCancelled else { return nil }
                return renderer.image(frame: frame, width: width, height: height).map(FilmImageBox.init)
            }.value
            guard let self else { return }
            self.isRendering = false
            if self.planRevision == revision, self.currentFrame == frame, let box {
                self.previewImage = box.image
            }
            if self.pendingRender || (self.currentFrame != frame && self.planRevision == revision) {
                self.pendingRender = false
                self.startRender()
            }
        }
    }

    func loadThumbnails() async {
        guard let plan = result?.plan, let renderer = previewRenderer else { return }
        let revision = planRevision
        var output: [Int: CGImage] = [:]
        for shot in plan.shots where shot.kind == .event {
            if Task.isCancelled || revision != planRevision { return }
            let frame = min(shot.frames.upperBound - 1, shot.frames.lowerBound + min(shot.frames.count / 3, 14))
            let box = await Task.detached(priority: .utility) { () -> FilmImageBox? in
                guard !Task.isCancelled else { return nil }
                return renderer.image(frame: frame, width: 180, height: 320).map(FilmImageBox.init)
            }.value
            if let box { output[shot.index] = box.image }
        }
        guard !Task.isCancelled, revision == planRevision else { return }
        thumbnails = output
    }

    // MARK: Edits

    func setRoute(_ enabled: Bool) {
        guard phase == .ready else { return }
        guard enabled, routeAvailable else {
            if !enabled {
                guard ensureFreshForHandoff() else { return }
                guard draftState.includesRoute else { return }
                draftState.includesRoute = false
                showChangedNotice = false
                buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
            }
            return
        }
        guard ensureFreshForHandoff() else { return }
        guard !draftState.includesRoute else { return }
        draftState.includesRoute = true
        showChangedNotice = false
        buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
    }

    func setAction(_ action: FootprintFilmAction, token: String) {
        guard phase == .ready, ensureFreshForHandoff() else { return }
        guard let raw = source?.events.first(where: { $0.token == token }),
              FootprintFilmPlanner.allowedActions(for: raw).contains(action) else { return }
        let current = FootprintFilmPlanner.resolvedAction(for: raw, edit: draftState.edits[token]).0
        guard current != action else { return }
        pushUndo()
        var edit = draftState.edits[token] ?? FootprintFilmEdit()
        edit.action = action
        draftState.edits[token] = edit
        showChangedNotice = false
        buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
    }

    func setHidden(_ hidden: Bool, token: String) {
        guard phase == .ready, ensureFreshForHandoff() else { return }
        guard let raw = source?.events.first(where: { $0.token == token }) else { return }
        let isHidden = draftState.edits[token]?.hidden == true
        guard isHidden != hidden else { return }
        if !hidden {
            guard let privacy = recorder.reloadPostcardPrivacy(for: draft.snapshot.journal) else {
                discardPreviewForPrivacyFailure()
                return
            }
            if privacy != privacySnapshot {
                privacySnapshot = privacy
                rebuildSource(preserveState: true, banner: true)
                return
            }
            if raw.isVisit, let coordinate = raw.coordinate {
                let probe = FootprintEntry(kind: .visit, at: 0, latitude: coordinate.latitude, longitude: coordinate.longitude)
                if privacy.shareableEntries([probe]).isEmpty { return }
            }
        }
        pushUndo()
        var edit = draftState.edits[token] ?? FootprintFilmEdit()
        edit.hidden = hidden
        draftState.edits[token] = edit
        if hidden, draftState.focusToken == token { draftState.focusToken = nil }
        showChangedNotice = false
        buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
    }

    func toggleFocus(token: String) {
        guard phase == .ready, ensureFreshForHandoff() else { return }
        guard source?.events.contains(where: { $0.token == token }) == true else { return }
        pushUndo()
        draftState.focusToken = draftState.focusToken == token ? nil : token
        showChangedNotice = false
        buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
    }

    func undo() {
        guard phase == .ready, let previous = undoStack.popLast() else { return }
        draftState = previous
        showChangedNotice = false
        buildPlan(resetState: false, initialFrame: currentFrame, preservePlayback: isPlaying)
    }

    private func pushUndo() {
        undoStack.append(draftState)
        if undoStack.count > 20 { undoStack.removeFirst(undoStack.count - 20) }
    }

    // MARK: Adjust list

    func effectiveFocusToken() -> String? {
        guard let plan = result?.plan else { return nil }
        if let explicit = draftState.focusToken,
           source?.events.contains(where: { $0.token == explicit && draftState.edits[explicit]?.hidden != true }) == true {
            return explicit
        }
        guard let focusIndex = plan.focusEventIndex else { return nil }
        let visibleTokens = visibleEventTokens()
        return visibleTokens.indices.contains(focusIndex) ? visibleTokens[focusIndex] : nil
    }

    private func visibleEventTokens() -> [String] {
        guard let source else { return [] }
        return source.events.filter { draftState.edits[$0.token]?.hidden != true }.map(\.token)
    }

    func adjustItems() -> (visible: [AdjustItem], hidden: [AdjustItem]) {
        guard let source else { return ([], []) }
        let focusToken = effectiveFocusToken()
        var shotByToken: [String: FootprintFilmShot] = [:]
        if let result, let plan = Optional(result.plan) {
            for binding in result.bindings {
                if let token = binding.token, plan.shots.indices.contains(binding.shotIndex) {
                    shotByToken[token] = plan.shots[binding.shotIndex]
                }
            }
        }
        var visible: [AdjustItem] = []
        var hidden: [AdjustItem] = []
        for raw in source.events {
            let edit = draftState.edits[raw.token]
            let isHidden = edit?.hidden == true
            let (action, _) = FootprintFilmPlanner.resolvedAction(for: raw, edit: edit)
            let allowed = FootprintFilmPlanner.allowedActions(for: raw)
            let title = copy.text(action.captionKey)
            let shot = shotByToken[raw.token]
            let detail = shot?.captionDetail ?? FootprintFilmPlanner.captionDetail(
                for: action, duration: raw.knownDuration, copy: copy)
            let item = AdjustItem(
                id: raw.token, token: raw.token, title: title, detail: detail, action: action,
                allowedActions: allowed, isHidden: isHidden, isFocus: !isHidden && focusToken == raw.token,
                isVisit: raw.isVisit, isCafeVisit: raw.isCafeVisit,
                shotIndex: isHidden ? nil : shot?.index,
                frame: shot.map { min($0.frames.upperBound - 1, $0.frames.lowerBound + min($0.frames.count / 3, 14)) })
            if isHidden { hidden.append(item) } else { visible.append(item) }
        }
        return (visible, hidden)
    }

    // MARK: Export

    func beginShare() {
        startExport(action: .share)
    }

    func beginSavePhotos() {
        guard !isSavedCurrent else { return }
        startExport(action: .photos)
    }

    private func startExport(action: ExportAction) {
        guard phase == .ready, let plan = result?.plan, !isExporting, !isSavingPhotos else { return }
        guard let identity = currentIdentity else { return }
        guard ensureFreshForHandoff() else { return }
        guard currentIdentity == identity else { return }
        if action == .photos, savedIdentity == identity { return }
        setPlaying(false)
        exportGeneration += 1
        let generation = exportGeneration
        exportIdentity = identity
        exportState = .preparing
        photosNotice = nil
        photosNoticeIsError = false
        qaMetrics = nil
        exportTask?.cancel()
        let forwarder = FilmExportProgressForwarder(model: self, generation: generation, identity: identity)
        exportTask = Task { [weak self] in
            do {
                let output = try await exportRunner(plan) { progress in
                    forwarder.send(progress)
                }
                await MainActor.run {
                    self?.exportFinished(output, action: action, generation: generation, identity: identity)
                }
            } catch {
                await MainActor.run {
                    self?.exportFailed(error: error, generation: generation)
                }
            }
        }
    }

    fileprivate func handleExportProgress(_ progress: FootprintFilmExportProgress, generation: Int,
                                      identity: RenderIdentity) {
        guard generation == exportGeneration, exportIdentity == identity, phase == .ready else { return }
        switch progress {
        case .preparing:
            exportState = .preparing
        case .writing(let value, let written, let total):
            exportState = .writing(progress: value, written: written, total: total)
        }
    }

    private func exportFinished(_ output: FootprintFilmExportResult, action: ExportAction,
                                generation: Int, identity: RenderIdentity) {
        guard generation == exportGeneration, exportIdentity == identity, phase == .ready else {
            FootprintFilmExporter.removeExport(at: output.url, directory: output.directory)
            return
        }
        guard recorder.journalSnapshot == draft.snapshot,
              let privacy = recorder.reloadPostcardPrivacy(for: draft.snapshot.journal),
              privacy == privacySnapshot, currentIdentity == identity else {
            FootprintFilmExporter.removeExport(at: output.url, directory: output.directory)
            exportState = .idle
            exportIdentity = nil
            if recorder.journalSnapshot != draft.snapshot {
                handleSnapshotChange(recorder.journalSnapshot)
            } else if recorder.reloadPostcardPrivacy(for: draft.snapshot.journal) == nil {
                discardPreviewForPrivacyFailure()
            } else if let latest = recorder.reloadPostcardPrivacy(for: draft.snapshot.journal), latest != privacySnapshot {
                privacySnapshot = latest
                rebuildSource(preserveState: true, banner: true)
            }
            return
        }
        exportState = .idle
        exportIdentity = nil
        exportTask = nil
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uiTestFootprintFilm") {
            qaMetrics = String(format: "QA · %d 帧 · %.2fs · 首帧 %.2fs · 峰值 %.1f MB · 热状态 %d · %.1f MB · %dx%d · %@",
                               output.frameCount, output.totalSeconds, output.firstFrameSeconds,
                               Double(output.peakFootprintBytes) / 1_048_576, output.thermalState,
                               Double(output.fileSize) / 1_048_576, output.width, output.height,
                               identity.mode.rawValue)
        }
        #endif
        switch action {
        case .share:
            pendingShareExport = output
            shareRequest = ShareRequest(url: output.url, directory: output.directory)
        case .photos:
            pendingPhotoExport = output
            isSavingPhotos = true
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.photoSaver(output.url)
                    guard self.currentIdentity == identity else {
                        FootprintFilmExporter.removeExport(at: output.url, directory: output.directory)
                        if self.pendingPhotoExport?.url == output.url { self.pendingPhotoExport = nil }
                        self.isSavingPhotos = false
                        return
                    }
                    self.savedIdentity = identity
                    self.photosNotice = self.copy.text("savedPhotos")
                    self.photosNoticeIsError = false
                    self.isSavingPhotos = false
                    FootprintFilmExporter.removeExport(at: output.url, directory: output.directory)
                    if self.pendingPhotoExport?.url == output.url { self.pendingPhotoExport = nil }
                } catch FootprintFilmPhotoError.denied {
                    guard self.currentIdentity == identity else {
                        FootprintFilmExporter.removeExport(at: output.url, directory: output.directory)
                        self.pendingPhotoExport = nil
                        self.isSavingPhotos = false
                        return
                    }
                    self.photosNotice = self.copy.text("photosDenied")
                    self.photosNoticeIsError = true
                    self.isSavingPhotos = false
                } catch {
                    FootprintFilmExporter.removeExport(at: output.url, directory: output.directory)
                    if self.pendingPhotoExport?.url == output.url { self.pendingPhotoExport = nil }
                    self.photosNotice = self.copy.text("exportFailed")
                    self.photosNoticeIsError = true
                    self.isSavingPhotos = false
                }
            }
        }
    }

    private func exportFailed(error: Error, generation: Int) {
        guard generation == exportGeneration else { return }
        if error is CancellationError || {
            if let exportError = error as? FootprintFilmExportError, case .cancelled = exportError { return true }
            return false
        }() {
            exportTask = nil
            exportState = .idle
            exportIdentity = nil
            return
        }
        exportState = .idle
        exportIdentity = nil
        exportTask = nil
        photosNotice = copy.text("exportFailed")
        photosNoticeIsError = true
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        exportGeneration += 1
        exportIdentity = nil
        exportState = .idle
        cancelPendingExports()
    }

    private func invalidateExportAndPending() {
        cancelExportInternal()
    }

    private func cancelExportInternal() {
        exportGeneration += 1
        exportTask?.cancel()
        exportTask = nil
        exportIdentity = nil
        exportState = .idle
        cancelPendingExports()
    }

    private func cancelPendingExports() {
        if let share = shareRequest {
            FootprintFilmExporter.removeExport(at: share.url, directory: share.directory)
            shareRequest = nil
        }
        if let pending = pendingShareExport {
            FootprintFilmExporter.removeExport(at: pending.url, directory: pending.directory)
            pendingShareExport = nil
        }
        if let pending = pendingPhotoExport {
            FootprintFilmExporter.removeExport(at: pending.url, directory: pending.directory)
            pendingPhotoExport = nil
        }
        isFileExporterPresented = false
        isSavingPhotos = false
    }

    func shareFinished(_ completed: Bool) {
        // The share sheet may clear the bound request before onDismiss runs, so
        // cleanup keys off the export owned by this handoff.
        if let share = shareRequest {
            FootprintFilmExporter.removeExport(at: share.url, directory: share.directory)
            shareRequest = nil
        }
        if let pending = pendingShareExport {
            FootprintFilmExporter.removeExport(at: pending.url, directory: pending.directory)
            pendingShareExport = nil
        }
    }

    func fileExportFinished(_ completed: Bool) {
        if let pending = pendingPhotoExport {
            FootprintFilmExporter.removeExport(at: pending.url, directory: pending.directory)
            pendingPhotoExport = nil
        }
        if completed {
            photosNotice = nil
            photosNoticeIsError = false
        }
    }

    var fileExportURL: URL? { pendingPhotoExport?.url }

    /// Diagnostics for the QA harness; never contains location or identity.
    func exportIdentityDigest() -> String {
        guard let plan, let identity = currentIdentity else { return "none" }
        return "rev=\(identity.planRevision) mode=\(plan.mode.rawValue) frames=\(plan.totalFrames) seed=\(plan.seed)"
    }
}


private final class FilmExportProgressForwarder: @unchecked Sendable {
    weak var model: FootprintFilmViewModel?
    let generation: Int
    let identity: FootprintFilmViewModel.RenderIdentity

    init(model: FootprintFilmViewModel, generation: Int, identity: FootprintFilmViewModel.RenderIdentity) {
        self.model = model
        self.generation = generation
        self.identity = identity
    }

    func send(_ progress: FootprintFilmExportProgress) {
        let generation = self.generation
        let identity = self.identity
        Task { @MainActor in
            self.model?.handleExportProgress(progress, generation: generation, identity: identity)
        }
    }
}
