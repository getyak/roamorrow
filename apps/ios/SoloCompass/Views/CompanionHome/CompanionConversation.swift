import SwiftUI
import UIKit
#if DEBUG
import OSLog
#endif

@MainActor
struct CompanionConversation: View {
    let store: CompanionHomeStore
    let desktop: Bool
    let isActive: Bool
    let onSources: (CompanionHomeEntry) -> Void
    let onPlace: (CompanionHomeEntry, String?) -> Void
    let onCommitments: () -> Void
    let onMedia: (CompanionMediaAttachment) -> Void
    let onPrompt: (String) -> Void
    let onQuote: (CompanionQuotedMessage) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    // Only the iOS 17 binding publishes this value. Modern visible-ID readback
    // records an ignored checkpoint without invalidating the whole lazy list.
    @State private var legacyAnchorID: String?
    @State private var scrolling: CompanionScrollState
    /// The last reply the traveler was told about — the arrival tap fires once.
    @State private var announcedEntryID: String?
    /// The empty state fades in once the transcript is ready.
    @State private var introductionVisible = false

    init(store: CompanionHomeStore, desktop: Bool, isActive: Bool,
         onSources: @escaping (CompanionHomeEntry) -> Void,
         onPlace: @escaping (CompanionHomeEntry, String?) -> Void,
         onCommitments: @escaping () -> Void, onMedia: @escaping (CompanionMediaAttachment) -> Void,
         onPrompt: @escaping (String) -> Void,
         onQuote: @escaping (CompanionQuotedMessage) -> Void) {
        self.store = store; self.desktop = desktop; self.isActive = isActive; self.onSources = onSources
        self.onPlace = onPlace; self.onCommitments = onCommitments; self.onMedia = onMedia
        self.onPrompt = onPrompt
        self.onQuote = onQuote
        _legacyAnchorID = State(initialValue: store.readingState.anchorID)
        _scrolling = State(initialValue: CompanionScrollState(reading: store.readingState))
    }

    var body: some View {
        let projection = store.timelineProjection
        let notice = store.notice
        let inlineNoticeID = projection.failedReplyID(for: notice?.replyID)
        let retryBusy = store.isWorking
        let cardTurnIDs = nearbyCardTurnIDs()
        #if targetEnvironment(macCatalyst)
        // Observe the active session outside the lazy transcript's content closures.
        let activeLocalAgent = store.activeLocalAgent
        let localApproval = store.localACP.approval
        #endif
        return ZStack(alignment: .bottom) {
            ScrollView {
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
                    if projection.events.isEmpty {
                        introduction
                            .id("stream-introduction")
                            .opacity(introductionVisible ? 1 : 0)
                            .onAppear {
                                guard !introductionVisible else { return }
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.28)) {
                                    introductionVisible = true
                                }
                            }
                    }
                    ForEach(projection.rowIDs, id: \.self) { id in
                        VStack(alignment: .leading, spacing: 0) {
                            if let event = projection.event(forID: id) {
                                switch event {
                                case .message(let entry):
                                    if (desktop ? projection.timestampIDs : projection.dayStartIDs).contains(entry.id) {
                                        timestamp(entry.createdAt)
                                    }
                                    CompanionMessageRow(entry: entry,
                                        replyContext: projection.replyContexts[entry.id], isActive: isActive,
                                        desktop: desktop,
                                        replyNotice: inlineNoticeID == entry.id && notice?.requiresSignIn != true ? notice?.message : nil,
                                        showsRetry: notice?.replyID != entry.id || notice?.allowsRetry != false,
                                        retryBusy: retryBusy,
                                        onRetry: { Task { await store.retry(id: entry.id) } },
                                        onSources: { onSources(entry) },
                                        onPlace: { id in onPlace(entry, id) },
                                        onChooseSearchArea: { onPlace(entry, nil) },
                                        onRetryLocation: { Task { await store.retryLocation(replyID: entry.id) } },
                                        onMedia: onMedia, onQuote: onQuote,
                                        onReaction: { part, emoji in store.toggleReaction(entryID: entry.id, partIndex: part, emoji: emoji) },
                                        onTranscript: { attachmentID, text in
                                            store.setMessageTranscript(entryID: entry.id, attachmentID: attachmentID, text: text)
                                        })
                                    #if targetEnvironment(macCatalyst)
                                    if let proposal = store.localRouteProposal(for: entry) {
                                        CompanionLocalRouteCard(proposal: proposal, onPlace: { onPlace(entry, $0.id) })
                                            .padding(.top, 8)
                                    }
                                    #endif
                                    let preview = store.nearbyLocationPreview.flatMap { $0.turnID == entry.id ? $0 : nil }
                                    if entry.role == .user, entry.status != .working, let request = entry.nearbyRequest,
                                       request.state != .completed || preview != nil {
                                        CompanionNearbyLocationRequestCard(request: request, preview: preview,
                                            publicArea: store.selectedSearchArea, enabled: isActive && !store.isWorking,
                                            onLocate: { Task { await store.provideNearbyLocation(turnID: entry.id) } },
                                            onManual: { store.chooseNearbyManualArea(turnID: entry.id) },
                                            onArea: { name in Task { await store.submitNearbyManualArea(name, turnID: entry.id) } },
                                            onCancel: { _ = store.cancelNearbyRequest(turnID: entry.id) })
                                            .padding(.top, 8)
                                            .transition(.opacity)
                                    }
                                    if entry.role == .user, let card = store.nearbyCard(for: entry.id) {
                                        CompanionNearbyRouteCard(card: card, canChoose: isActive && !store.isWorking,
                                            canOpenMap: store.nearbyReply(for: entry.id) != nil,
                                            onChoose: { placeID in
                                                Task { await store.replanNearbyRoute(turnID: entry.id, placeID: placeID) }
                                            }, onMap: { placeID in
                                                if let reply = store.nearbyReply(for: entry.id) { onPlace(reply, placeID) }
                                            })
                                            .padding(.top, 8)
                                            .transition(.opacity)
                                    }
                                case .invite(let invite):
                                    CompanionInviteCard(invite: invite)
                                }
                            }
                        }
                        // A reply card fades in instead of popping into the transcript.
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.22),
                                  value: carriesNearbyCard(id, in: projection, cardTurnIDs: cardTurnIDs))
                        .id(id)
                    }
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
                .background {
                    if #unavailable(iOS 18.0) {
                        CompanionLegacyScrollProbe(isActive: isActive, onVisibility: observeNearLatest,
                            onInteraction: observeInteraction).frame(width: 0, height: 0)
                    }
                }
                .scrollTargetLayout()
                // The failure notice slides in rather than popping over the transcript.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: store.notice?.message)
                .padding(.top, desktop ? 10 : 20).padding(.bottom, 16)
                .frame(maxWidth: desktop ? .infinity : 640, alignment: .leading).frame(maxWidth: .infinity)
            }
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
            .modifier(CompanionScrollAnchors(scrolling: scrolling, isActive: isActive, desktop: desktop))
            .modifier(CompanionReadingPositionObserver(legacyID: $legacyAnchorID, isActive: isActive,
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
            .onChange(of: legacyAnchorID) { _, _ in
                if #unavailable(iOS 18.0) { saveReading() }
            }
            .onChange(of: projection.change) { old, new in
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
            .onChange(of: isActive) { _, active in if active { restoreReading() } }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in restoreAfterKeyboardLayout(source: "did-show", notification: notification) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { notification in restoreAfterKeyboardLayout(source: "did-hide", notification: notification) }
            .modifier(CompanionScrollExecution(scrolling: scrolling,
                isActive: isActive, reduceMotion: reduceMotion, trace: traceScroll))
            // A sibling keeps the control's accessibility frame separate
            // from the scroll view when returning from the map.
            CompanionScrollLatestControl(scrolling: scrolling, isActive: isActive) {
                scrolling.revealLatest()
                requestLatest(force: true)
                saveReading()
            }
        }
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
            CompanionWorkingIndicator(store: store, scrolling: scrolling, isActive: isActive)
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

    /// Whether the row currently carries a nearby reply card.
    private func carriesNearbyCard(_ id: String, in projection: CompanionTimeline.Projection,
                                   cardTurnIDs: Set<UUID>) -> Bool {
        guard let event = projection.event(forID: id),
              case .message(let entry) = event else { return false }
        return cardTurnIDs.contains(entry.id)
    }

    /// The turns that currently carry a nearby reply card.
    private func nearbyCardTurnIDs() -> Set<UUID> {
        var ids: Set<UUID> = []
        if let live = store.liveNearbyCard { ids.insert(live.id) }
        for entry in store.entries {
            if entry.nearbyRouteCard != nil, let turn = entry.replyToID { ids.insert(turn) }
        }
        return ids
    }

    private func saveReading(visibleAnchor: String? = nil) {
        // Scroll observation updates memory; tab/background transitions flush once.
        guard isActive else { return }
        let visible: String?
        if #available(iOS 18.0, *) { visible = visibleAnchor ?? store.readingState.anchorID }
        else { visible = legacyAnchorID }
        let anchor = scrolling.intent.anchorForSaving(visible: visible, saved: store.readingState.anchorID)
        guard scrolling.intent.followsLatest || anchor != "stream-bottom" else { return }
        store.noteReadingPosition(anchorID: anchor, followsLatest: scrolling.intent.followsLatest, hasUnread: scrolling.intent.hasUnread)
    }

    private func restoreReading() {
        legacyAnchorID = store.readingState.anchorID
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

    static var suggestions: [(text: String, symbol: String)] {
        [
            (companionText("companion.example.care", "在附近规划一条散步路线"), symbol: "figure.walk"),
            (companionText("companion.example.coffee", "找一家能安静坐会儿的咖啡馆"), symbol: "cup.and.saucer"),
            (companionText("companion.example.plan", "帮我理一理明天的行程"), symbol: "calendar")
        ]
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 8) {
                Text(Date.now, format: .dateTime.month(.wide).day().weekday(.wide))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                Text(companionText("companion.welcome.title", "今天想去哪儿？"))
                    .font(.largeTitle.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Self.suggestions, id: \.symbol) { item in
                    if item.symbol != Self.suggestions.first?.symbol { Divider().padding(.leading, 42) }
                    prompt(item.text, symbol: item.symbol)
                }
            }
            .padding(.horizontal, 16)
            .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22).strokeBorder(CompanionHomeStyle.line, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            Text(promptHint)
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .padding(.horizontal, 4)
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(.vertical, desktop ? 24 : 12)
    }

    private var promptHint: String {
        companionText("companion.welcome.hint", "轻点一句，直接发送。")
    }

    private func prompt(_ value: String, symbol: String) -> some View {
        Button { onPrompt(value) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 32, height: 32)
                    .background(CompanionHomeStyle.incoming, in: Circle())
                    .accessibilityHidden(true)
                Text(value).font(.body).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "paperplane")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isActive || store.isWorking)
        .accessibilityHint(promptHint)
        .accessibilityIdentifier("companion.prompt.\(symbol)")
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
    let scrolling: CompanionScrollState
    let isActive: Bool
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(progressText).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }
    private var progressText: String {
        switch store.workingProgress {
        case .thinking: return companionText("companion.progress.thinking", "正在整理回复…")
        case .authorizingLocation: return companionText("companion.nearby.authorizing", "正在等待定位授权…")
        case .locating: return companionText("companion.location.progress", "正在获取当前位置…")
        case .nearbyActivity, .locationPreview: return ""
        case .tool(let name):
            switch name {
            case "search_places": return companionText("companion.progress.search", "正在查找地点…")
            case "plan_route_from_current_location": return companionText("companion.location.planningRoute", "正在规划路线…")
            case "manage_follow_up": return companionText("companion.progress.followup", "正在记录待办…")
            default: return companionText("companion.progress.sources", "正在核对资料…")
            }
        }
    }

}
