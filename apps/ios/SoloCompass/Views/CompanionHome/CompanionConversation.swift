import SwiftUI
import UIKit
#if DEBUG
import OSLog
#endif

@MainActor
struct CompanionConversation: View {
    let store: CompanionHomeStore
    let scrolling: CompanionScrollState
    let desktop: Bool
    let isActive: Bool
    let onTranscriptTap: () -> Void
    let onSources: (CompanionHomeEntry) -> Void
    let onPlace: (CompanionHomeEntry, String?) -> Void
    let onCommitments: () -> Void
    let onMedia: (CompanionMediaAttachment) -> Void
    let onQuote: (CompanionQuotedMessage) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    // Only the iOS 17 binding publishes this value. Modern visible-ID readback
    // records an ignored checkpoint without invalidating the whole lazy list.
    @State private var legacyAnchorID: String?

    init(store: CompanionHomeStore, scrolling: CompanionScrollState, desktop: Bool, isActive: Bool,
         onTranscriptTap: @escaping () -> Void,
         onSources: @escaping (CompanionHomeEntry) -> Void,
         onPlace: @escaping (CompanionHomeEntry, String?) -> Void,
         onCommitments: @escaping () -> Void, onMedia: @escaping (CompanionMediaAttachment) -> Void,
         onQuote: @escaping (CompanionQuotedMessage) -> Void) {
        self.store = store; self.desktop = desktop; self.isActive = isActive; self.onSources = onSources
        self.scrolling = scrolling; self.onTranscriptTap = onTranscriptTap
        self.onPlace = onPlace; self.onCommitments = onCommitments; self.onMedia = onMedia
        self.onQuote = onQuote
        _legacyAnchorID = State(initialValue: store.readingState.anchorID)
    }

    var body: some View {
        let projection = store.timelineProjection
        let inlineNoticeID = replyNoticeID(in: projection)
        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !store.activeCommitments.isEmpty {
                        Button(action: onCommitments) {
                            HStack(spacing: 10) {
                                Image(systemName: "text.badge.checkmark")
                                    .foregroundStyle(CompanionHomeStyle.seal)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(String(format: companionText("companion.commitments.count", "%d 件待办"), store.activeCommitments.count))
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                                    Text(store.activeCommitments.first?.title ?? "")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(CompanionHomeStyle.ink)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                                    .accessibilityHidden(true)
                            }
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }.buttonStyle(.plain)
                            .accessibilityIdentifier("companion.commitments")
                            .id("stream-commitments")
                    }
                    if projection.events.isEmpty {
                        Color.clear.frame(height: 0)
                            .accessibilityHidden(true)
                            .id("stream-introduction")
                    }
                    ForEach(projection.rowIDs, id: \.self) { id in
                        VStack(alignment: .leading, spacing: 0) {
                            if let event = projection.event(forID: id) {
                                switch event {
                                case .message(let entry):
                                    if projection.timestampIDs.contains(entry.id) {
                                        timestamp(entry.createdAt)
                                    }
                                    CompanionMessageRow(entry: entry,
                                        replyContext: projection.replyContexts[entry.id], isActive: isActive,
                                        desktop: desktop,
                                        replyNotice: desktop && inlineNoticeID == entry.id ? store.errorMessage : nil,
                                        canRetry: !store.isWorking,
                                        isRetrying: store.retryingEntryID == entry.id,
                                        onRetry: { Task { await retryEntry(entry.id) } },
                                        onSources: { onSources(entry) },
                                        onPlace: { id in onPlace(entry, id) },
                                        onChooseSearchArea: { onPlace(entry, nil) },
                                        onRetryLocation: { Task { await store.retryLocation(replyID: entry.id) } },
                                        onMedia: onMedia, onQuote: onQuote,
                                        onReaction: { part, emoji in store.toggleReaction(entryID: entry.id, partIndex: part, emoji: emoji) },
                                        onTranscript: { attachmentID, text in
                                            store.setMessageTranscript(entryID: entry.id, attachmentID: attachmentID, text: text)
                                        })
                                    if entry.role == .user, entry.status != .working, let request = entry.nearbyRequest,
                                       request.state != .completed {
                                        CompanionNearbyLocationRequestCard(request: request, enabled: isActive && !store.isWorking,
                                            onLocate: { Task { await store.provideNearbyLocation(turnID: entry.id) } },
                                            onManual: { store.chooseNearbyManualArea(turnID: entry.id) },
                                            onArea: { name in Task { await store.submitNearbyManualArea(name, turnID: entry.id) } },
                                            onCancel: { _ = store.cancelNearbyRequest(turnID: entry.id) })
                                            .padding(.top, 8)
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
                                    }
                                case .invite(let invite):
                                    CompanionInviteCard(invite: invite)
                                }
                            }
                        }.id(id)
                    }
                    if store.isWorking && store.liveNearbyCard == nil && (desktop || store.retryingEntryID == nil) {
                        CompanionWorkingIndicator(store: store)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("companion.activity.working")
                        .id("stream-working")
                    }
                    if inlineNoticeID == nil, let error = store.errorMessage {
                        HStack(alignment: .top, spacing: 10) {
                            Text(error).companionMetadata()
                            Spacer(minLength: 0)
                            Button { store.clearError() } label: {
                                Image(systemName: "xmark").frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(companionText("companion.dismiss_notice", "关闭提示"))
                        }
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .padding(10)
                        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 12))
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
                .padding(.top, desktop ? 10 : 20).padding(.bottom, 16)
                .frame(maxWidth: desktop ? .infinity : 640, alignment: .leading)
                .padding(.horizontal, desktop ? 0 : CompanionHomeStyle.inset)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("companion.stream")
            .onTapGesture(perform: onTranscriptTap)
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
            .contentMargins(.horizontal, desktop ? CompanionHomeStyle.inset : 0, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
            .modifier(CompanionScrollAnchors(scrolling: scrolling, isActive: isActive, desktop: desktop))
            .modifier(CompanionReadingPositionObserver(legacyID: $legacyAnchorID, isActive: isActive,
                onVisibleIDs: observeVisibleIDs))
            .modifier(CompanionScrollInteractionObserver(isActive: isActive,
                onVisibility: observeNearLatest, onViewportSize: { size in
                    let revision = scrolling.request.revision
                    scrolling.updateNativeViewport(size, isActive: isActive)
                    if scrolling.request.revision != revision { traceScroll("native-viewport-resized") }
                }, onGeometry: { previous, current in
                    guard !desktop, isActive else { return }
                    scrolling.observeNativeWindow(from: previous, to: current)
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
            .onChange(of: store.isWorking) { _, _ in
                if scrolling.intent.followsLatest && !scrolling.intent.isInteracting { requestLatest() }
            }
            .onChange(of: store.liveNearbyCard?.phase) { _, _ in
                if store.isWorking && scrolling.intent.followsLatest && !scrolling.intent.isInteracting { requestLatest() }
            }
            .onChange(of: isActive) { _, active in
                if active { restoreReading() } else { scrolling.cancelKeyboardResize() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { notification in restoreAfterKeyboardLayout(source: "did-show", notification: notification) }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { notification in restoreAfterKeyboardLayout(source: "did-hide", notification: notification) }
            .modifier(CompanionScrollExecution(scrolling: scrolling,
                isActive: isActive, reduceMotion: reduceMotion, trace: traceScroll))
            CompanionScrollLatestControl(scrolling: scrolling, isActive: isActive) {
                scrolling.revealLatest()
                requestLatest(force: true)
                saveReading()
            }
        }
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
        // A native mobile resize keeps the actual reading edge, including
        // a partially visible long message. A row-ID restore would undo it.
        if !desktop && nativeSizingEnabled {
            scrolling.scheduleKeyboardResizeCompletion()
            if !scrolling.intent.followsLatest { return }
        }
        guard let target = scrolling.intent.keyboardRestorationTarget(reading: store.readingState,
            nativeSizing: nativeSizingEnabled) else { return }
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

    private func retryEntry(_ id: UUID) async {
        await store.retry(id: id)
        guard isActive, !scrolling.intent.isInteracting,
              store.nearbyRequest(for: id)?.state.isPending == true else { return }
        let target = "message:\(id)"
        if store.timelineProjection.rowIDs.last == target { requestLatest(force: true) }
        else { scrolling.revealEarlierEntry(target) }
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

    private func replyNoticeID(in projection: CompanionTimeline.Projection) -> UUID? {
        guard let id = store.notice?.replyID,
              case .message(let entry) = projection.event(forID: "message:\(id)"),
              entry.role == .user, entry.status == .failed else { return nil }
        return id
    }

    private func timestamp(_ date: Date) -> some View {
        HStack(spacing: 12) {
            timestampRule
            Text(date, format: Date.FormatStyle(locale: locale, timeZone: timeZone).month().day().hour().minute())
                .font(desktop ? .caption : .footnote)
                .monospacedDigit()
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .layoutPriority(1)
            timestampRule
        }
        .padding(.top, desktop ? 8 : 14)
        .padding(.bottom, 8)
    }

    private var timestampRule: some View {
        Rectangle()
            .fill(CompanionHomeStyle.line)
            .frame(maxWidth: .infinity)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

@MainActor
struct CompanionProactiveCard: View {
    let suggestion: CompanionHomeAgent.ProactiveSuggestion
    let onOpenPlace: () -> Void
    let onFollowUp: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: suggestion.symbol)
                    .accessibilityHidden(true)
                Text(suggestion.usedAgent ? companionText("companion.proactive.agent", "旅伴推荐")
                     : companionText("companion.proactive.local", "现在建议"))
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(companionText("companion.proactive.dismiss", "关闭建议"))
                .accessibilityIdentifier("companion.proactive.dismiss")
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(CompanionHomeStyle.seal)

            Text(suggestion.title)
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(suggestion.reason)
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { actions }
                VStack(alignment: .leading, spacing: 0) { actions }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(CompanionHomeStyle.line)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.proactive.card")
    }

    @ViewBuilder private var actions: some View {
        if suggestion.placeID != nil {
            Button(action: onOpenPlace) {
                Label(companionText("companion.place.open", "查看地点"), systemImage: "map")
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("companion.proactive.place")
            .buttonStyle(.plain)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(CompanionHomeStyle.accent)
        }
        Button(action: onFollowUp) {
            Label(companionText("companion.proactive.followUp", "继续聊"), systemImage: "arrow.up.left")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("companion.proactive.followUp")
        .buttonStyle(.plain)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(CompanionHomeStyle.accent)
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
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, CompanionHomeStyle.inset)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .background(CompanionHomeStyle.paper)
            .overlay(alignment: .top) {
                Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
                    .padding(.horizontal, CompanionHomeStyle.inset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .accessibilityIdentifier("companion.stream.latest")
        }
    }
}

@MainActor
private struct CompanionWorkingIndicator: View {
    let store: CompanionHomeStore
    @Environment(UserPreferences.self) private var preferences

    var body: some View {
        HStack(spacing: 8) {
            CompanionPortrait(style: preferences.agentIdentity.portrait, size: 24)
            ProgressView()
                .controlSize(.small)
                .tint(CompanionHomeStyle.seal)
                .accessibilityHidden(true)
            Text(progressText)
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .padding(.vertical, 4)
    }
    private var progressText: String {
        switch store.workingProgress {
        case .thinking: return companionText("companion.progress.thinking", "正在整理回复…")
        case .authorizingLocation: return companionText("companion.nearby.authorizing", "正在等待定位授权…")
        case .locating: return companionText("companion.location.progress", "正在获取当前位置…")
        case .nearbyActivity: return ""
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
