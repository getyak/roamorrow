import CoreGraphics
import Foundation
import Observation

/// Native visibility is a bounded geometric observation, not a reading intent.
struct CompanionScrollWindow: Equatable {
    let size: CGSize
    let visibleRect: CGRect
    let contentHeight: CGFloat

    func offsetKeepingBottom(from previous: Self, allowClampingToTop: Bool = true) -> CGFloat? {
        guard size.width == previous.size.width,
              size.width > 0, size.height > 0, previous.size.height > 0,
              !visibleRect.isEmpty, !previous.visibleRect.isEmpty else { return nil }
        let proposedY = previous.visibleRect.maxY - visibleRect.height
        // A transient expansion can extend above the start of the transcript.
        // Wait for a usable viewport before positioning the lazy rows.
        guard allowClampingToTop || proposedY >= 0 else { return nil }
        let bottom = max(0, contentHeight - visibleRect.height)
        let y = min(max(0, proposedY), bottom)
        guard y.isFinite, abs(y - visibleRect.minY) >= 1 else { return nil }
        return y
    }
}

enum CompanionScrollVisibility {
    static func isNearLatest(contentHeight: CGFloat, visibleRect: CGRect) -> Bool {
        guard contentHeight.isFinite, contentHeight > 0,
              !visibleRect.isInfinite, !visibleRect.isNull,
              visibleRect.size.width > 0, visibleRect.size.height > 0,
              visibleRect.minX.isFinite, visibleRect.maxX.isFinite,
              visibleRect.minY.isFinite, visibleRect.maxY.isFinite,
              visibleRect.minY < contentHeight, visibleRect.maxY > 0 else { return false }
        return visibleRect.maxY >= contentHeight - 24
    }
}

/// User intent is independent of changing content height and layout estimates.
struct CompanionScrollIntent: Equatable {
    enum ScrollRequestKind: Equatable, Sendable { case following, explicit, restoration }

    struct ScrollRequest: Equatable, Sendable {
        var revision = 0
        var target: String? = "stream-bottom"
        var animated = false
        var kind: ScrollRequestKind = .following
        var verticalOffset: CGFloat?
        var hasDestination: Bool { target != nil || verticalOffset != nil }

        static func initial(reading: CompanionConversationReadingState) -> Self {
            guard !reading.followsLatest else { return Self() }
            return Self(revision: reading.anchorID == nil ? 0 : 1, target: reading.anchorID, kind: .restoration)
        }

        mutating func enqueue(target: String? = "stream-bottom", animated: Bool = false, kind: ScrollRequestKind) {
            // Working/content notifications can follow a send in the same
            // render turn. Preserve that explicit intent until it is consumed.
            let pendingSend = self.target != nil && self.target == target && self.kind == .explicit && kind == .following
            self = Self(revision: revision + 1, target: target, animated: animated, kind: pendingSend ? .explicit : kind)
        }

        mutating func consume(revision: Int) {
            guard self.revision == revision else { return }
            target = nil
            verticalOffset = nil
        }

        mutating func cancelForInteraction() {
            // A deferred automatic request must not revive after the gesture
            // finishes and following becomes eligible again.
            guard kind != .explicit, hasDestination else { return }
            revision += 1
            target = nil
            verticalOffset = nil
        }
    }
    private(set) var followsLatest: Bool
    private(set) var hasUnread: Bool
    private(set) var isInteracting = false
    private(set) var nearLatest: Bool
    private(set) var hasInteractedSinceRestore = false

    init(reading: CompanionConversationReadingState) {
        followsLatest = reading.followsLatest
        hasUnread = reading.hasUnread
        nearLatest = reading.followsLatest
    }

    mutating func interactionChanged(active: Bool) {
        guard isInteracting != active else { return }
        isInteracting = active
        if active { followsLatest = false; hasInteractedSinceRestore = true }
        else if nearLatest { revealLatest() }
    }

    mutating func visibilityChanged(nearLatest: Bool) {
        self.nearLatest = nearLatest
        // Layout/keyboard changes must not cancel a saved reading-history intent.
        if nearLatest && followsLatest && !isInteracting { hasUnread = false }
    }

    /// True requests one coalesced scroll, not an animation through history.
    mutating func contentArrived(isUserAction: Bool) -> Bool {
        if isUserAction { revealLatest(); return true }
        guard followsLatest && !isInteracting else { hasUnread = true; return false }
        return true
    }

    mutating func revealLatest() {
        followsLatest = true
        hasUnread = false
    }

    mutating func revealHistory() {
        followsLatest = false
        nearLatest = false
    }

    /// Keyboard/layout-driven binding updates are observations, not a new
    /// reading intention. Only native user scrolling may move a history anchor.
    func anchorForSaving(visible: String?, saved: String?) -> String? {
        if followsLatest { return "stream-bottom" }
        return isInteracting ? visible : saved
    }

    func permitsScroll(_ kind: ScrollRequestKind) -> Bool {
        switch kind {
        case .explicit: return true
        case .restoration: return !isInteracting
        case .following: return followsLatest && !isInteracting
        }
    }

    func permitsScroll(_ request: ScrollRequest, current: ScrollRequest) -> Bool {
        current.hasDestination && request.revision == current.revision && request.hasDestination && permitsScroll(request.kind)
    }

    func keyboardRestorationTarget(reading: CompanionConversationReadingState, nativeSizing: Bool = false) -> String? {
        guard !isInteracting else { return nil }
        if followsLatest { return nativeSizing && nearLatest ? nil : "stream-bottom" }
        // A row ID does not encode a reader's position inside a tall message.
        // Native manual scrolling relinquishes layout restoration until the
        // next explicit map/tab restore constructs a fresh intent.
        guard !hasInteractedSinceRestore else { return nil }
        // A tall row can leave the persisted ID temporarily behind the native
        // offset. Keyboard layout must never promote current history intent
        // from a stale latest checkpoint or reset its unread state.
        guard let anchor = reading.anchorID, anchor != "stream-bottom" else { return nil }
        return anchor
    }
}


/// Scroll policy is independent of raw geometry. Only its small control,
/// sizing and execution projections publish to their respective child views.
@MainActor
@Observable
final class CompanionScrollState {
    struct Presentation: Equatable {
        var showsLatest: Bool
        var hasUnread: Bool
        init(_ intent: CompanionScrollIntent) {
            showsLatest = intent.hasUnread || (!intent.followsLatest && !intent.nearLatest)
            hasUnread = intent.hasUnread
        }
    }

    @ObservationIgnored private(set) var intent: CompanionScrollIntent
    private(set) var request: CompanionScrollIntent.ScrollRequest
    private(set) var presentation: Presentation
    private(set) var pinsLatestDuringLayout: Bool
    private(set) var viewport = CGRect.zero
    @ObservationIgnored private var nativeViewportSize = CGSize.zero
    @ObservationIgnored private var nativeWindow: CompanionScrollWindow?
    @ObservationIgnored private var keyboardReadingWindow: CompanionScrollWindow?
    @ObservationIgnored private var keyboardResizeCompletion: Task<Void, Never>?

    init(reading: CompanionConversationReadingState) {
        let intent = CompanionScrollIntent(reading: reading)
        self.intent = intent
        request = .initial(reading: reading)
        presentation = Presentation(intent)
        pinsLatestDuringLayout = intent.followsLatest && !intent.isInteracting
    }

    func restore(reading: CompanionConversationReadingState) {
        intent = CompanionScrollIntent(reading: reading)
        cancelKeyboardResize()
        if let target = reading.anchorID { request.enqueue(target: target, kind: .restoration) }
        publishPresentation()
    }

    func setInteraction(_ active: Bool) {
        guard intent.isInteracting != active else { return }
        intent.interactionChanged(active: active)
        if active {
            cancelKeyboardResize()
            request.cancelForInteraction()
        }
        publishPresentation()
    }

    func setNearLatest(_ near: Bool) {
        // A briefly enlarged viewport can expose the latest row during keyboard layout.
        // Keep the history control in place while restoring the original reading edge.
        guard keyboardReadingWindow == nil, near != intent.nearLatest else { return }
        intent.visibilityChanged(nearLatest: near)
        publishPresentation()
    }

    func contentArrived(isUserAction: Bool) -> Bool {
        if isUserAction { cancelKeyboardResize() }
        let follow = intent.contentArrived(isUserAction: isUserAction)
        publishPresentation()
        return follow
    }

    func revealLatest() {
        cancelKeyboardResize()
        intent.revealLatest()
        publishPresentation()
    }

    func revealEarlierEntry(_ id: String) {
        cancelKeyboardResize()
        intent.revealHistory()
        request.enqueue(target: id, animated: true, kind: .explicit)
        publishPresentation()
    }

    func enqueue(target: String? = "stream-bottom", animated: Bool = false,
                 kind: CompanionScrollIntent.ScrollRequestKind) {
        request.enqueue(target: target, animated: animated, kind: kind)
    }

    func consume(revision: Int) {
        guard request.revision == revision, request.hasDestination else { return }
        request.consume(revision: revision)
    }

    func updateViewport(_ value: CGRect, isActive: Bool = true, nativeSizing: Bool = false) {
        guard viewport != value else { return }
        let resized = viewport.height > 0 && viewport.size != value.size
        viewport = value
        // Legacy follows the SwiftUI frame; modern native container bounds
        // arrive through their own size-only channel.
        if !nativeSizing, resized, value.height > 0, value.width > 0, isActive,
           intent.followsLatest, !intent.isInteracting {
            request.enqueue(kind: .following)
        }
    }

    /// Native scroll bounds can shrink while the surrounding SwiftUI frame
    /// stays unchanged. Size changes are layout events, never reading intent.
    func updateNativeViewport(_ size: CGSize, isActive: Bool = true) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            nativeViewportSize = .zero
            return
        }
        let previous = nativeViewportSize
        nativeViewportSize = size
        guard previous.width > 0, previous.height > 0, previous != size, isActive,
              intent.followsLatest, !intent.isInteracting else { return }
        request.enqueue(kind: .following)
    }

    func beginKeyboardResize() {
        guard !intent.followsLatest, !intent.isInteracting, keyboardReadingWindow == nil else { return }
        keyboardReadingWindow = nativeWindow
    }

    func observeNativeWindow(from previous: CompanionScrollWindow, to current: CompanionScrollWindow) {
        nativeWindow = current
        guard previous.size != current.size, let baseline = keyboardReadingWindow else { return }
        if keyboardResizeCompletion != nil { scheduleKeyboardResizeCompletion() }
        preserveHistoryBottom(from: baseline, to: current, allowClampingToTop: false)
    }

    func scheduleKeyboardResizeCompletion() {
        guard keyboardReadingWindow != nil else { return }
        keyboardResizeCompletion?.cancel()
        // Keyboard notifications can precede the final SwiftUI layout.
        // Retain the original reading edge until the viewport settles.
        keyboardResizeCompletion = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            self?.finishKeyboardResize()
        }
    }

    func finishKeyboardResize() {
        guard let baseline = keyboardReadingWindow, let nativeWindow else { return }
        cancelKeyboardResize()
        preserveHistoryBottom(from: baseline, to: nativeWindow)
    }

    func cancelKeyboardResize() {
        keyboardResizeCompletion?.cancel()
        keyboardResizeCompletion = nil
        keyboardReadingWindow = nil
    }

    func preserveHistoryBottom(from previous: CompanionScrollWindow, to current: CompanionScrollWindow,
                               allowClampingToTop: Bool = true) {
        guard !intent.followsLatest, !intent.isInteracting,
              !(request.hasDestination && request.kind == .explicit),
              let y = current.offsetKeepingBottom(from: previous, allowClampingToTop: allowClampingToTop) else { return }
        if request.verticalOffset == y { return }
        request = .init(revision: request.revision + 1, target: nil, kind: .restoration, verticalOffset: y)
    }

    private func publishPresentation() {
        let pinsLatest = intent.followsLatest && !intent.isInteracting
        if pinsLatest != pinsLatestDuringLayout { pinsLatestDuringLayout = pinsLatest }
        let updated = Presentation(intent)
        if updated != presentation { presentation = updated }
    }
}
