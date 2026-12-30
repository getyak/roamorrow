import SwiftUI
import UIKit
#if DEBUG
import OSLog
#endif

@MainActor
struct CompanionConversation: View {
    let store: CompanionHomeStore
    let desktop: Bool
    let guideProgress: String?
    let isActive: Bool
    let onSources: (CompanionHomeEntry) -> Void
    let onResearch: (TravelResearchReference) -> Void
    let onPlace: (CompanionHomeEntry, String?) -> Void
    let onCommitments: () -> Void
    let onEditInvite: (CompanionHomeInvite) -> Void
    let onMedia: (CompanionMediaAttachment) -> Void
    let onQuote: (CompanionQuotedMessage) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    // iOS 17 binds this value. On newer systems only a deliberate restore
    // changes the measured row. Passive scrolling writes an ignored checkpoint.
    @State private var positionAnchorID: String?
    @State private var audioRetries = CompanionAudioRetries()
    @Environment(\.scenePhase) private var scenePhase
    @State private var scrolling: CompanionScrollState
    /// The last reply the traveler was told about — the arrival tap fires once.
    @State private var announcedEntryID: String?
    init(store: CompanionHomeStore, desktop: Bool, guideProgress: String?, isActive: Bool,
         onSources: @escaping (CompanionHomeEntry) -> Void,
         onResearch: @escaping (TravelResearchReference) -> Void,
         onPlace: @escaping (CompanionHomeEntry, String?) -> Void,
         onCommitments: @escaping () -> Void, onEditInvite: @escaping (CompanionHomeInvite) -> Void,
         onMedia: @escaping (CompanionMediaAttachment) -> Void,
         onQuote: @escaping (CompanionQuotedMessage) -> Void) {
        self.guideProgress = guideProgress
        self.store = store; self.desktop = desktop; self.isActive = isActive; self.onSources = onSources
        self.onPlace = onPlace; self.onCommitments = onCommitments; self.onMedia = onMedia
        self.onQuote = onQuote
        self.onResearch = onResearch
        self.onEditInvite = onEditInvite
        _positionAnchorID = State(initialValue: store.readingState.anchorID)
        _scrolling = State(initialValue: CompanionScrollState(reading: store.readingState))
    }

    var body: some View {
        let projection = store.timelineProjection
        let history = projection.history(focusing: nativeSizingEnabled ? positionAnchorID : nil)
        let notice = store.notice
        let inlineNoticeID = projection.failedReplyID(for: notice?.replyID)
        let retryBusy = store.isWorking
        let liveCardID = store.liveNearbyCard?.id
        #if targetEnvironment(macCatalyst)
        // Observe the active session outside the lazy transcript's content closures.
        let activeLocalAgent = store.activeLocalAgent
        let localApproval = store.localACP.approval
        #endif
        func rows(_ ids: ArraySlice<String>) -> some View {
            ForEach(ids, id: \.self) { id in
                eventRow(id, projection: projection, inlineNoticeID: inlineNoticeID,
                         retryBusy: retryBusy, liveCardID: liveCardID)
            }
        }
        return ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // Keep older rows lazy. The final messages and the footer
                    // share a measured stack. An estimated footer can leave
                    // the viewport empty when the keyboard or composer resizes.
                    if !history.before.isEmpty || !store.activeCommitments.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if !store.activeCommitments.isEmpty {
                                Button(action: onCommitments) {
                                    HStack(spacing: 10) {
                                        Image(systemName: "text.badge.checkmark")
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(String(format: companionText("companion.commitments.count", "%d 件待办"), store.activeCommitments.count))
                                                .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
                                            Text(store.activeCommitments.first?.title ?? "").lineLimit(2)
                                        }
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right").companionMetadata()
                                    }.font(.subheadline).frame(minHeight: 44).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                    .accessibilityIdentifier("companion.commitments")
                                    .id("stream-commitments")
                            }
                            rows(history.before)
                        }
                        .scrollTargetLayout()
                    }
                    if !history.focus.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            rows(history.focus)
                        }
                        .scrollTargetLayout()
                    }
                    if !history.after.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            rows(history.after)
                        }
                        .scrollTargetLayout()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        rows(projection.recentRowIDs)
                        #if targetEnvironment(macCatalyst)
                        activeReply(agent: activeLocalAgent, approval: localApproval)
                        #else
                        workingIndicator
                        #endif
                        if inlineNoticeID == nil, let notice, !notice.requiresSignIn {
                            HStack(spacing: 10) {
                                Image(systemName: "info.circle")
                                    .foregroundStyle(CompanionHomeStyle.issue)
                                    .accessibilityHidden(true)
                                Text(notice.message).font(.footnote)
                                Spacer(minLength: 0)
                                Button { store.clearError() } label: {
                                    Image(systemName: "xmark").frame(width: 44, height: 44)
                                }.accessibilityLabel(companionText("companion.dismiss_notice", "关闭提示"))
                            }
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .padding(.leading, 12)
                            .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 14))
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .id("stream-error")
                        }
                        Color.clear.frame(height: 1).id("stream-bottom")
                            .background {
                                if #unavailable(iOS 18.0) {
                                    GeometryReader { proxy in
                                        Color.clear.preference(key: CompanionConversationBottom.self, value: proxy.frame(in: .global).maxY)
                                    }
                                }
                            }
                    }
                    .scrollTargetLayout()
                }
                .background {
                    if #unavailable(iOS 18.0) {
                        CompanionLegacyScrollProbe(isActive: isActive, onVisibility: observeNearLatest,
                            onInteraction: observeInteraction).frame(width: 0, height: 0)
                    }
                }
                // The failure notice slides in rather than popping over the transcript.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: store.notice?.message)
                .padding(.top, desktop ? 10 : 20).padding(.bottom, 16)
                .frame(maxWidth: desktop ? .infinity : 640, alignment: .leading).frame(maxWidth: .infinity)
            }
            .environment(audioRetries)
            .accessibilityIdentifier("companion.stream")
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: CompanionConversationViewport.self, value: proxy.frame(in: .global))
                }
            }
            .onPreferenceChange(CompanionConversationViewport.self) { value in
                guard scrolling.viewport != value else { return }
                let resized = scrolling.viewport.height > 0 && scrolling.viewport.size != value.size
                scrolling.updateViewport(value, isActive: isActive, nativeSizing: nativeSizingEnabled)
                // Modern native sizing owns layout corrections. Legacy
                // execution and explicit history/user commands stay separate.
                if resized { traceScroll("viewport-resized") }
            }
            .contentMargins(.horizontal, CompanionHomeStyle.inset, for: .scrollContent)
            // Interactive dismissal keeps the transcript under the finger while
            // the keyboard slides away — the iOS-native habit for a chat list.
            .scrollDismissesKeyboard(.interactively)
            .modifier(CompanionScrollAnchors(scrolling: scrolling, isActive: isActive, desktop: desktop,
                hasMeasuredAnchor: !history.focus.isEmpty))
            .modifier(CompanionReadingPositionObserver(legacyID: $positionAnchorID, isActive: isActive,
                onVisibleIDs: observeVisibleIDs))
            .modifier(CompanionScrollInteractionObserver(isActive: isActive,
                onVisibility: observeNearLatest, onViewportSize: { size in
                    let revision = scrolling.request.revision
                    scrolling.updateNativeViewport(size, isActive: isActive)
                    if scrolling.request.revision != revision { traceScroll("native-viewport-resized") }
                }, action: observeInteraction))
            .onPreferenceChange(CompanionConversationBottom.self) { bottom in
                if #available(iOS 18.0, *) { return }
                guard isActive, scrolling.viewport.height > 0 else { return }
                let near = bottom <= scrolling.viewport.maxY + 24 && bottom >= scrolling.viewport.minY
                observeNearLatest(near)
            }
            .onChange(of: store.presentationRestoreToken) { _, _ in restoreReading() }
            .onChange(of: positionAnchorID) { _, _ in
                if #unavailable(iOS 18.0) { saveReading() }
            }
            .onChange(of: projection.change) { old, new in
                audioRetries.discardRemovedMessages(in: projection)
                if new.reset { restoreReading(); return }
                if new.contentRevision > old.contentRevision {
                    let userAction = new.userActionRevision > old.userActionRevision
                    if scrolling.contentArrived(isUserAction: userAction) {
                        requestLatest(force: userAction)
                    }
                } else if scrolling.intent.followsLatest && !scrolling.intent.isInteracting {
                    requestLatest()
                }
                saveReading()
            }
            .onChange(of: projection.rowIDs) { _, _ in announceNewReply() }
            .onChange(of: store.isWorking) { _, _ in
                if scrolling.intent.followsLatest && !scrolling.intent.isInteracting { requestLatest() }
            }
            .onChange(of: store.liveNearbyCard?.phase) { _, _ in
                if store.isWorking && scrolling.intent.followsLatest && !scrolling.intent.isInteracting { requestLatest() }
            }
            #if targetEnvironment(macCatalyst)
            .onChange(of: localApproval?.id) { _, approvalID in
                if isActive, approvalID != nil, scrolling.contentArrived(isUserAction: false) { requestLatest() }
            }
            #endif
            .onChange(of: isActive) { _, active in
                if active { restoreReading() } else { audioRetries.cancelAll() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { audioRetries.cancelAll() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in restoreAfterKeyboardLayout(source: "did-show", notification: notification) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { notification in restoreAfterKeyboardLayout(source: "did-hide", notification: notification) }
            .modifier(CompanionScrollExecution(scrolling: scrolling,
                isActive: isActive, reduceMotion: reduceMotion, trace: traceScroll))
            // Rebuild only the scroll container when switching measured layouts.
            // Modern passive visibility updates never change this identity, and
            // the legacy live scroll binding must not cause a remount on drag.
            .id(nativeSizingEnabled ? positionAnchorID : nil)
            .onDisappear { audioRetries.cancelAll() }
            // A sibling keeps the control's accessibility frame separate
            // from the scroll view when returning from the map.
            CompanionScrollLatestControl(scrolling: scrolling, isActive: isActive) {
                scrolling.revealLatest()
                requestLatest(force: true)
                saveReading()
            }
        }
    }

    private func eventRow(_ id: String, projection: CompanionTimeline.Projection, inlineNoticeID: UUID?,
                          retryBusy: Bool, liveCardID: UUID?) -> some View {
        let notice = store.notice
        return VStack(alignment: .leading, spacing: 0) {
            if let event = projection.event(forID: id) {
                switch event {
                case .message(let entry):
                    if (desktop ? projection.timestampIDs : projection.dayStartIDs).contains(entry.id) {
                        timestamp(entry.createdAt)
                    }
                    CompanionMessageRow(entry: entry, position: store.visiblePosition(for: entry),
                        replyContext: projection.replyContexts[entry.id], isActive: isActive,
                        desktop: desktop,
                        replyNotice: inlineNoticeID == entry.id && notice?.requiresSignIn != true ? notice?.message : nil,
                        showsRetry: notice?.permitsRetry(for: entry.id) != false,
                        retryBusy: retryBusy,
                        onRetry: { Task { await store.retry(id: entry.id) } },
                        onSources: { onSources(entry) }, onResearch: onResearch,
                        onPlace: { id in onPlace(entry, id) },
                        onChooseSearchArea: { onPlace(entry, nil) },
                        onRetryLocation: { Task { await store.retryLocation(replyID: entry.id) } },
                        onMedia: onMedia, onQuote: onQuote,
                        onReaction: { part, emoji in store.toggleReaction(entryID: entry.id, partIndex: part, emoji: emoji) },
                        onTranscript: { [store, id = entry.id] attachmentID, result, expected in
                            guard store.isTranscriptAccountCurrent else { return false }
                            return store.setMessageTranscript(entryID: id, attachmentID: attachmentID,
                                text: result.text, source: result.source, replacing: expected)
                        },
                        onVoiceDraft: { text in
                            guard store.isTranscriptAccountCurrent else { return }
                            store.composerDraft += (store.composerDraft.isEmpty ? "" : "\n") + text
                        })
                    if let input = entry.replyToID, entry.role == .companion,
                       entry.sourceTitles.contains(where: { $0.contains("draft_chat_trip") || $0.contains("edit_chat_trip") }) {
                        CompanionTripCard(store: store, message: input)
                    }
                    #if targetEnvironment(macCatalyst)
                    if let proposal = store.localRouteProposal(for: entry) {
                        CompanionLocalRouteCard(proposal: proposal, onPlace: { onPlace(entry, $0.id) })
                            .padding(.top, 8)
                    }
                    #endif
                    let preview = store.nearbyLocationPreview.flatMap { $0.turnID == entry.id ? $0 : nil }
                    if entry.role == .user, entry.status != .working, let request = entry.nearbyRequest,
                       (!request.state.isPending || projection.latestUserID == entry.id),
                       request.state != .completed || preview != nil {
                        CompanionNearbyLocationRequestCard(request: request, preview: preview,
                            publicArea: store.selectedSearchArea, enabled: isActive && !store.isWorking,
                            onLocate: { Task { await store.provideNearbyLocation(turnID: entry.id) } },
                            onManual: { store.chooseNearbyManualArea(turnID: entry.id) },
                            onArea: { name in Task { await store.submitNearbyManualArea(name, turnID: entry.id) } },
                            onCancel: { _ = store.cancelNearbyRequest(turnID: entry.id) },
                            isExternalAgent: entry.agentLoop != nil,
                            hasAccess: entry.agentLoop == nil && store.locationAccess.isEnabled)
                            .padding(.top, 8)
                            .transition(.opacity)
                    }
                    if entry.role == .user, let card = store.nearbyCard(for: entry.id) {
                        CompanionNearbyRouteCard(card: card, canChoose: isActive && !store.isWorking,
                            canOpenMap: projection.hasNearbyReply(for: entry.id),
                            onChoose: { placeID in
                                Task { await store.replanNearbyRoute(turnID: entry.id, placeID: placeID) }
                            }, onMap: { placeID in
                                if let reply = store.nearbyReply(for: entry.id) { onPlace(reply, placeID) }
                            }, locationAccess: entry.agentLoop == nil ? store.locationAccess : nil)
                            .padding(.top, 8)
                            .transition(.opacity)
                    }
                case .invite(let invite):
                    CompanionInviteCard(invite: invite) { onEditInvite(invite) }
                }
            }
        }
        // A reply card fades in instead of popping into the transcript.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22),
                  value: carriesNearbyCard(id, in: projection, liveCardID: liveCardID))
        .id(id)
    }

    #if targetEnvironment(macCatalyst)
    @ViewBuilder
    private func activeReply(agent: LocalACPAgent?, approval: LocalACPChatApproval?) -> some View {
        if let agent {
            CompanionLocalAgentActivity(store: store, agent: agent, approval: approval, isActive: isActive) {
                if !nativeSizingEnabled && scrolling.intent.followsLatest && !scrolling.intent.isInteracting {
                    requestLatest()
                }
            }
            .id("stream-local-agent-working")
        } else {
            workingIndicator
        }
    }
    #endif

    @ViewBuilder
    private var workingIndicator: some View {
        if store.isWorking && store.liveNearbyCard == nil {
            CompanionWorkingIndicator(store: store, guideProgress: guideProgress)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("companion.activity.working")
                .id("stream-working")
        }
    }

    /// One soft tap when a new reply lands, so the traveler knows the answer
    /// arrived without staring at the transcript.
    private func announceNewReply() {
        guard isActive else { return }
        let projection = store.timelineProjection
        guard let id = projection.rowIDs.last,
              let event = projection.event(forID: id),
              case .message(let entry) = event,
              entry.role == .companion, entry.status == .delivered else { return }
        guard announcedEntryID != id else { return }
        announcedEntryID = id
        Haptics.impact(.light)
    }

    private func carriesNearbyCard(_ id: String, in projection: CompanionTimeline.Projection,
                                   liveCardID: UUID?) -> Bool {
        guard case .message(let entry) = projection.event(forID: id), entry.role == .user else { return false }
        return liveCardID == entry.id || projection.hasNearbyReply(for: entry.id)
    }

    private func saveReading(visibleAnchor: String? = nil) {
        // Scroll observation updates memory; tab/background transitions flush once.
        guard isActive else { return }
        let visible: String?
        if #available(iOS 18.0, *) { visible = visibleAnchor ?? store.readingState.anchorID }
        else { visible = positionAnchorID }
        let anchor = scrolling.intent.anchorForSaving(visible: visible, saved: store.readingState.anchorID)
        guard scrolling.intent.followsLatest || anchor != "stream-bottom" else { return }
        store.noteReadingPosition(anchorID: anchor, followsLatest: scrolling.intent.followsLatest, hasUnread: scrolling.intent.hasUnread)
    }

    private func restoreReading() {
        positionAnchorID = store.readingState.anchorID
        scrolling.restore(reading: store.readingState)
        traceScroll("restore-presentation")
    }

    private func restoreAfterKeyboardLayout(source: String, notification: Notification) {
        guard isActive else { return }
        traceScroll("keyboard-completed")
        #if DEBUG
        let frame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        let frameKnown = frame != nil
        let height = Double(frame?.height ?? -1)
        let width = Double(frame?.width ?? -1)
        let minY = Double(frame?.minY ?? -1)
        Self.scrollLog.debug("event=keyboard-completed-detail source=\(source, privacy: .public) endFrameKnown=\(frameKnown) endHeight=\(height) endWidth=\(width) endMinY=\(minY) active=\(isActive)")
        #endif
        guard let target = scrolling.keyboardLayoutCompleted(
            showing: notification.name == UIResponder.keyboardDidShowNotification,
            nativeSizing: nativeSizingEnabled, reading: store.readingState) else { return }
        if scrolling.intent.followsLatest { requestLatest() }
        else {
            // The bound scroll position is also a command. Automatic layout
            // restoration must use the cancellable queue, then let the native
            // scroll view report its new visible ID.
            scrolling.enqueue(target: target, kind: .restoration)
        }
    }

    private var nativeSizingEnabled: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    private func requestLatest(force: Bool = false) {
        guard isActive else { return }
        // Restoring history splits the lazy rows around a measured message.
        // Leave that layout before jumping to the tail, or its height correction
        // can undo the first swipe back into history. The iOS 17 binding stays live.
        if force, nativeSizingEnabled, positionAnchorID != "stream-bottom" {
            // The outgoing scroll view may still be decelerating. Its final
            // phase callback is no longer guaranteed after the remount.
            scrolling.setInteraction(false)
            positionAnchorID = "stream-bottom"
        }
        scrolling.enqueue(kind: force ? .explicit : .following)
        traceScroll(force ? "request-explicit" : "request-following")
    }

    private func observeInteraction(_ active: Bool) {
        guard isActive, scrolling.intent.isInteracting != active else { return }
        scrolling.setInteraction(active)
        traceScroll(active ? "phase-interacting" : "phase-idle")
        saveReading()
    }

    private func observeNearLatest(_ near: Bool) {
        guard isActive, near != scrolling.intent.nearLatest else { return }
        scrolling.setNearLatest(near)
        saveReading()
    }

    private func observeVisibleIDs(_ ids: [String]) {
        guard isActive else { return }
        let anchor = store.timelineProjection.readingAnchor(visibleIDs: ids, retaining: store.readingState.anchorID)
        guard anchor != store.readingState.anchorID else { return }
        saveReading(visibleAnchor: anchor)
        traceScroll("visible-anchor-observed")
    }

    // Debug-only, constant-size state diagnostics. Never record message text,
    // identities, travel data or the scroll anchor itself.
    private func traceScroll(_ event: String) {
        #if DEBUG
        Self.scrollLog.debug("event=\(event, privacy: .public) follows=\(scrolling.intent.followsLatest) interacting=\(scrolling.intent.isInteracting) near=\(scrolling.intent.nearLatest) unread=\(scrolling.intent.hasUnread) kind=\(String(describing: scrolling.request.kind), privacy: .public) revision=\(scrolling.request.revision) targetNil=\(scrolling.request.target == nil) checkpointNil=\(store.readingState.anchorID == nil) savedBottom=\(store.readingState.anchorID == "stream-bottom")")
        #endif
    }
    #if DEBUG
    private static let scrollLog = Logger(subsystem: "com.solocompass.chat-scroll", category: "intent")
    #endif

    private func timestamp(_ date: Date) -> some View {
        let style = Date.FormatStyle(locale: locale, timeZone: timeZone).month(.abbreviated).day()
        return Text(date, format: desktop ? style.hour().minute() : style)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(CompanionHomeStyle.secondaryInk)
            .frame(maxWidth: .infinity)
            .padding(.top, desktop ? 8 : 11)
            .padding(.bottom, 3)
    }

}

private struct CompanionConversationViewport: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

private struct CompanionConversationBottom: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}


@MainActor
private struct CompanionScrollLatestControl: View {
    let scrolling: CompanionScrollState
    let isActive: Bool
    let onLatest: () -> Void
    var body: some View {
        if isActive && scrolling.presentation.showsLatest {
            Button(action: onLatest) {
                Label(scrolling.presentation.hasUnread ? companionText("companion.new_content", "有新内容")
                    : companionText("companion.scroll.latest", "回到最新"), systemImage: "arrow.down")
                    .font(.subheadline.weight(.medium)).padding(.horizontal, 16).frame(minHeight: 44)
                    .background(.regularMaterial, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, CompanionHomeStyle.inset)
            .accessibilityIdentifier("companion.stream.latest")
            .padding(.bottom, 8)
        }
    }
}

@MainActor
private struct CompanionWorkingIndicator: View {
    let store: CompanionHomeStore
    let guideProgress: String?
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(progressText).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }
    private var progressText: String {
        switch store.workingProgress {
        case .working(let calls):
            if let guideProgress { return guideProgress }
            return String(format: companionText("companion.progress.calls", "正在处理 · 已调用工具 %d 次"), calls)
        case .thinking: return guideProgress ?? companionText("companion.progress.thinking", "正在整理回复…")
        case .authorizingLocation: return companionText("companion.nearby.authorizing", "正在等待定位授权…")
        case .locating: return companionText("companion.location.progress", "正在获取当前位置…")
        case .nearbyActivity, .locationPreview: return ""
        case .tool(let name):
            switch name {
            case "search_places": return companionText("companion.progress.search", "正在查找地点…")
            case "plan_route", "plan_route_from_current_location": return companionText("companion.location.planningRoute", "正在规划路线…")
            case "check_visit_history": return companionText("companion.progress.visits", "正在本机核对到访记录…")
            case "manage_follow_up": return companionText("companion.progress.followup", "正在记录待办…")
            default: return companionText("companion.progress.sources", "正在核对资料…")
            }
        }
    }

}
