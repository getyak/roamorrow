import CoreGraphics
import Foundation
import Observation

/// Native visibility is a bounded geometric observation, not a reading intent.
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
        }

        mutating func cancelForInteraction() {
            // A deferred automatic request must not revive after the gesture
            // finishes and following becomes eligible again.
            guard kind != .explicit, target != nil else { return }
            revision += 1
            target = nil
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
        current.target != nil && request.revision == current.revision && request.target != nil && permitsScroll(request.kind)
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
            // Restoring history can briefly report the initial bottom offset.
            // Keep the way back until a jump or a completed gesture resumes
            // following. Beginning a drag at the bottom still shows no control.
            let readingHistory = !intent.followsLatest && (!intent.isInteracting || !intent.nearLatest)
            showsLatest = intent.hasUnread || readingHistory
            hasUnread = intent.hasUnread
        }
    }

    @ObservationIgnored private(set) var intent: CompanionScrollIntent
    private(set) var request: CompanionScrollIntent.ScrollRequest
    private(set) var presentation: Presentation
    private(set) var pinsLatestDuringLayout: Bool
    private(set) var viewport = CGRect.zero
    @ObservationIgnored private var nativeViewportSize = CGSize.zero
    @ObservationIgnored private var awaitingKeyboardTail = false

    init(reading: CompanionConversationReadingState) {
        let intent = CompanionScrollIntent(reading: reading)
        self.intent = intent
        request = .initial(reading: reading)
        presentation = Presentation(intent)
        pinsLatestDuringLayout = intent.followsLatest && !intent.isInteracting
    }

    func restore(reading: CompanionConversationReadingState) {
        awaitingKeyboardTail = false
        intent = CompanionScrollIntent(reading: reading)
        if let target = reading.anchorID { request.enqueue(target: target, kind: .restoration) }
        publishPresentation()
    }

    func setInteraction(_ active: Bool) {
        guard intent.isInteracting != active else { return }
        intent.interactionChanged(active: active)
        if active {
            awaitingKeyboardTail = false
            request.cancelForInteraction()
        }
        publishPresentation()
    }

    func setNearLatest(_ near: Bool) {
        guard near != intent.nearLatest else { return }
        intent.visibilityChanged(nearLatest: near)
        publishPresentation()
    }

    func contentArrived(isUserAction: Bool) -> Bool {
        let follow = intent.contentArrived(isUserAction: isUserAction)
        publishPresentation()
        return follow
    }

    func revealLatest() { intent.revealLatest(); publishPresentation() }

    func enqueue(target: String? = "stream-bottom", animated: Bool = false,
                 kind: CompanionScrollIntent.ScrollRequestKind) {
        request.enqueue(target: target, animated: animated, kind: kind)
    }

    func consume(revision: Int) {
        guard request.revision == revision, request.target != nil else { return }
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

    /// A lazy stack can still report the pre-keyboard tail at didShow. Allow
    /// one correction if the final geometry loses it after sizing settles.
    func keyboardLayoutCompleted(showing: Bool, nativeSizing: Bool, reading: CompanionConversationReadingState) -> String? {
        awaitingKeyboardTail = showing && nativeSizing && intent.followsLatest && !intent.isInteracting && intent.nearLatest
        return intent.keyboardRestorationTarget(reading: reading, nativeSizing: nativeSizing)
    }

    func updateNativeViewport(_ size: CGSize, isActive: Bool = true) {
        if !isActive { awaitingKeyboardTail = false }
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            nativeViewportSize = .zero
            awaitingKeyboardTail = false
            return
        }
        let previous = nativeViewportSize
        nativeViewportSize = size
        guard previous.width > 0, previous.height > 0, previous != size || awaitingKeyboardTail, isActive,
              intent.followsLatest, !intent.isInteracting, !intent.nearLatest else { return }
        awaitingKeyboardTail = false
        guard previous != size || request.target == nil else { return }
        request.enqueue(kind: .following)
    }

    private func publishPresentation() {
        // Let the explicit jump position history before the size-change anchor
        // can move a distant lazy layout. Once pinned, keep it through resizing.
        let pinsLatest = intent.followsLatest && !intent.isInteracting
            && (pinsLatestDuringLayout || intent.nearLatest)
        if pinsLatest != pinsLatestDuringLayout { pinsLatestDuringLayout = pinsLatest }
        let updated = Presentation(intent)
        if updated != presentation { presentation = updated }
    }
}
