import SwiftUI
import UIKit
import OSLog

@MainActor
struct CompanionComposer: View {
    @Binding var text: String
    let isWorking: Bool
    var isActive = true
    var desktop = false
    let onSend: () -> Void
    let onCancel: () -> Void
    var store: CompanionHomeStore? = nil
    var companionName = ""
    var onAddMedia: (() -> Void)? = nil
    var onOpenMedia: ((CompanionMediaAttachment) -> Void)? = nil
    var focusOnAppear = false
    var onFocusChange: ((Bool) -> Void)? = nil
    @Environment(CompanionAudioSession.self) private var audio
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var recordTask: Task<Void, Never>?
    @State private var transcriber = CompanionAudioTranscriber()
    @State private var transcriptionTask: Task<Void, Never>?
    @State private var transcribingID: UUID?
    @State private var transcriptionToken = UUID()
    @State private var notice: String?
    @FocusState private var mobileFocused: Bool
    @State private var desktopFocused = false
    @State private var isComposing = false

    private var isFocused: Bool {
        get { desktop ? desktopFocused : mobileFocused }
        nonmutating set {
            if desktop { desktopFocused = newValue }
            else { mobileFocused = newValue }
        }
    }

    private var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(store?.draftAttachments.isEmpty ?? true)
    }
    private var isLocalAgentSelected: Bool {
        #if targetEnvironment(macCatalyst)
        return store?.selectedLocalAgent != nil
        #else
        return false
        #endif
    }
    private var acceptsFollowUp: Bool {
        store?.acceptsNearbyFollowUp(text) == true
    }
    private var canSendText: Bool {
        #if targetEnvironment(macCatalyst)
        if isLocalAgentSelected, let store,
           !store.draftAttachments.isEmpty || store.nextTurnResearchReference != nil {
            return false
        }
        #endif
        return isActive && (!isWorking || acceptsFollowUp) && !isComposing && recordTask == nil
            && !audio.isRecording && transcribingID == nil && hasContent
    }

    private var keyboardHint: String {
        companionText("companion.desktop.composerKeys", "↩ 发送 · ⇧↩ 换行")
    }

    var body: some View {
        VStack(spacing: 8) {
            if let store, store.nextTurnUsesCurrentLocation {
                HStack(spacing: 8) {
                    Label(isLocalAgentSelected
                        ? companionText("acp.chat.nearby_chip", "使用当前位置查询，所选助手会收到地点结果")
                        : companionText("companion.location.nextMessage", "本条消息使用当前位置"), systemImage: "location.fill")
                        .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("companion.location.selected")
                    CompanionIconButton(symbol: "xmark", label: companionText("companion.location.remove", "取消使用当前位置")) {
                        store.nextTurnUsesCurrentLocation = false
                    }.accessibilityIdentifier("companion.location.remove")
                }
                .padding(.leading, 12)
                .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 16))
            }
            if let scopeName {
                HStack(spacing: 8) {
                    Image(systemName: store?.nextTurnPlace == nil ? "map" : "mappin")
                    Text(String(format: companionText("companion.scope.next", "本次关于：%@"), scopeName))
                        .font(.subheadline).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("companion.scope.next")
                    CompanionIconButton(symbol: "xmark", label: companionText("companion.scope.clear", "清除本次范围")) {
                        _ = store?.clearNextTurnScope()
                    }.accessibilityIdentifier("companion.scope.clear")
                }.padding(.leading, 12)
                    .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 16))
            }
            // Keep the original visible during transcription. Inserting this section
            // on permission dismissal can stall a long lazy conversation's layout.
            if let attachments = store?.draftAttachments, !attachments.isEmpty {
                if isFocused && typeSize.isAccessibilitySize {
                    Button {
                        traceComposer("focus-revoke-attachment-collapse")
                        isFocused = false
                    } label: {
                        Label(String(format: companionText("companion.media.draftCount", "%d 个附件 · 查看"), attachments.count), systemImage: "paperclip")
                            .font(.subheadline).frame(minHeight: 44)
                    }.buttonStyle(.plain)
                } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(attachments) { attachment in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .top, spacing: 2) {
                                    CompanionMediaTile(attachment: attachment, compact: true) { onOpenMedia?(attachment) }
                                    CompanionIconButton(symbol: "xmark.circle", label: companionText("companion.media.remove", "移除附件") + "，" + attachment.name) {
                                        if transcribingID == attachment.id { cancelTranscription() }
                                        store?.removeDraftAttachment(id: attachment.id)
                                    }.accessibilityIdentifier("companion.media.remove.\(attachment.id)")
                                }
                                if attachment.kind == .audio {
                                    Button {
                                        if transcribingID == attachment.id { cancelTranscription() } else { transcribe(attachment) }
                                    } label: {
                                        Label(transcribingID == attachment.id
                                            ? companionText("companion.media.cancelTranscribe", "取消转写")
                                            : companionText("companion.media.transcribe", "转写文字"), systemImage: "text.bubble")
                                            .font(.footnote).frame(minHeight: 44).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isComposing)
                                    if let transcript = attachment.extractedText {
                                        TextField(companionText("companion.media.editTranscript", "转写文字，可修改"), text: Binding(
                                            get: { store?.draftAttachments.first(where: { $0.id == attachment.id })?.extractedText ?? transcript },
                                            set: { _ = store?.setAttachmentTranscript(id: attachment.id, text: $0) }), axis: .vertical)
                                            .font(.subheadline).lineLimit(1...5)
                                            .accessibilityLabel(companionText("companion.media.editTranscript", "转写文字，可修改"))
                                    }
                                }
                            }.padding(6).frame(width: 245)
                                .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 17))
                        }
                    }
                }.scrollIndicators(.hidden).accessibilityIdentifier("companion.draft.media")
                }
            }
            if let message = notice ?? audio.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(CompanionHomeStyle.issue)
                        .accessibilityHidden(true)
                    Text(message).font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                    CompanionIconButton(symbol: "xmark", label: companionText("companion.dismiss_notice", "关闭提示")) { notice = nil; audio.clearError() }
                }
                .padding(.leading, 12)
                .background(CompanionHomeStyle.issue.opacity(0.08), in: .rect(cornerRadius: 16))
            }
            composerSurface
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(.horizontal, CompanionHomeStyle.inset).padding(.top, 5).padding(.bottom, isFocused ? 5 : 3)
        .onAppear {
            focusIfRequested()
            traceComposer("appeared")
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) {
            traceNativeEditing("native-field-begin", notification: $0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidEndEditingNotification)) {
            traceNativeEditing("native-field-end", notification: $0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) {
            traceNativeEditing("native-view-begin", notification: $0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) {
            traceNativeEditing("native-view-end", notification: $0)
        }
        #endif
        .onChange(of: focusOnAppear) { _, _ in focusIfRequested() }
        .onChange(of: isFocused) { _, focused in
            if !focused { isComposing = false }
            onFocusChange?(focused)
            traceComposer("focus-changed")
        }
        .onChange(of: isActive) { _, active in
            if !active { stopCapture(reason: "inactive") }
            else { focusIfRequested() }
            traceComposer("activity-changed")
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase == .inactive && audio.isRecording) {
                stopCapture(reason: phase == .background ? "scene-background" : "scene-inactive-recording")
            }
            traceComposer("scene-changed")
        }
        .onDisappear { stopCapture(reason: "disappear"); traceComposer("disappeared") }
        .accessibilityElement(children: .contain).accessibilityIdentifier("companion.input.area")
        .disabled(!isActive)
    }

    private func focusIfRequested() {
        guard focusOnAppear && isActive else { return }
        if isFocused { onFocusChange?(true) }
        else { isFocused = true }
    }

    private var composerSurface: some View {
        let shape = RoundedRectangle(cornerRadius: desktop ? 18 : (store?.draftQuote == nil ? 24 : 21), style: .continuous)
        return Group {
            if desktop {
                composerContents.background {
                    shape.fill(CompanionHomeStyle.desktopComposerSurface)
                        .shadow(color: .black.opacity(0.05), radius: 10, y: 3)
                }
            } else {
                composerContents.background(CompanionHomeStyle.composerSurface, in: shape)
            }
        }
        .overlay {
            shape.strokeBorder(composerBorder, lineWidth: contrast == .increased && isFocused ? 2 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isFocused)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: audio.isRecording)
    }

    private var composerBorder: Color {
        if contrast == .increased {
            return isFocused ? CompanionHomeStyle.ink : CompanionHomeStyle.secondaryInk
        }
        return isFocused ? CompanionHomeStyle.accent.opacity(0.62) : CompanionHomeStyle.accent.opacity(0.20)
    }

    private var composerContents: some View {
        VStack(spacing: 0) {
            if let quote = store?.draftQuote {
                quotePreview(quote)
                Rectangle().fill(CompanionHomeStyle.line)
                    .frame(height: 0.5).padding(.horizontal, 13)
                    .accessibilityHidden(true)
            }
            Group {
                if audio.isRecording {
                    CompanionVoiceRecordingBar(canSend: !isWorking, onPause: pauseRecording, onSend: sendRecording)
                } else if recordTask != nil {
                    pendingInput(companionText("companion.media.startingRecording", "正在开启麦克风…"),
                        cancelLabel: companionText("companion.media.cancelRecording", "取消录音")) { finishRecording() }
                } else if transcribingID != nil {
                    pendingInput(companionText("companion.media.transcribing", "正在转成文字…"),
                        cancelLabel: companionText("companion.media.cancelTranscribe", "取消转写"), action: cancelTranscription)
                } else if desktop {
                    desktopInput
                } else {
                    textInput
                }
            }
            .padding(.horizontal, desktop ? 0 : 3).padding(.vertical, desktop ? 0 : 2)
        }
    }

    private func quotePreview(_ quote: CompanionQuotedMessage) -> some View {
        let title = quote.role == .user
            ? companionText("companion.im.replyToSelf", "回复自己")
            : String(format: companionText("companion.im.replyToName", "回复 %@"), companionName)
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
                Text(quote.text)
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 10)
            .overlay(alignment: .leading) {
                Capsule().fill(CompanionHomeStyle.accent.opacity(0.65)).frame(width: 2)
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("companion.composer.quote")
            composerButton("xmark", label: companionText("companion.im.cancelReply", "取消引用")) { store?.setDraftQuote(nil) }
                .accessibilityIdentifier("companion.composer.cancelQuote")
        }
        .padding(.leading, 13).padding(.trailing, 3)
    }

    private var desktopInput: some View {
        let placeholder = companionText("companion.im.placeholder", "写消息…")
        return VStack(spacing: 2) {
            CompanionDesktopEditor(text: $text, isFocused: $desktopFocused, isComposing: $isComposing,
                isActive: isActive, maximumLines: typeSize.isAccessibilitySize ? 3 : 6,
                label: placeholder, keyboardHint: keyboardHint, onSend: sendText)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty && !isComposing {
                        Text(placeholder).font(.body).foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .padding(.leading, 15).padding(.top, 11)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            HStack(spacing: 2) {
                if !isLocalAgentSelected {
                    addMediaButton
                    if let store { locationButton(store) }
                    recordingButton.disabled(isWorking || isComposing)
                }
                #if targetEnvironment(macCatalyst)
                if let store {
                    CompanionLocalAgentMenu(store: store)
                        .disabled(isWorking || isComposing)
                }
                #endif
                Spacer(minLength: 8)
                if desktopFocused && !isWorking && !typeSize.isAccessibilitySize {
                    ViewThatFits(in: .horizontal) {
                        Text(keyboardHint).font(.caption2).foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .fixedSize().padding(.trailing, 6)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .accessibilityHidden(true)
                }
                if isWorking && !acceptsFollowUp {
                    stopButton
                } else {
                    desktopSendButton
                }
            }
            .padding(.horizontal, 8).padding(.bottom, 7)
            #if targetEnvironment(macCatalyst)
            if let store, let agent = store.selectedLocalAgent {
                localAgentNotice(agent: agent, store: store)
            }
            #endif
        }
    }

    #if targetEnvironment(macCatalyst)
    @ViewBuilder
    private func localAgentNotice(agent: LocalACPAgent, store: CompanionHomeStore) -> some View {
        let notice: String? = if !store.draftAttachments.isEmpty {
            companionText("acp.composer.attachments", "请移除附件或切换到 Roamorrow 后发送。")
        } else if !store.localAgentsAvailable.contains(agent) && store.activeLocalAgent == nil {
            String(format: companionText("acp.composer.unavailable", "%@ 在这台 Mac 上暂不可用。请检查本地助手设置。"), agent.name)
        } else {
            nil
        }
        if let notice {
            Text(notice)
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 15)
                .padding(.bottom, 9)
                .accessibilityIdentifier("companion.composer.agent.notice")
        }
    }
    #endif

    private var desktopSendButton: some View {
        let label = companionText("companion.send", "发送")
        return Button(action: sendText) {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 30, height: 30)
                .foregroundStyle(canSendText ? CompanionHomeStyle.paper : CompanionHomeStyle.secondaryInk)
                .background(canSendText ? CompanionHomeStyle.accent : CompanionHomeStyle.incoming, in: Circle())
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .disabled(!canSendText)
        .accessibilityLabel(label)
        .accessibilityIdentifier("companion.send")
        .help(label + " (" + keyboardHint + ")")
    }

    private var textInput: some View {
        VStack(spacing: 0) {
            if typeSize.isAccessibilitySize {
                messageField.padding(.horizontal, 13)
            }
            HStack(alignment: .bottom, spacing: 3) {
                addMediaButton
                if let store { locationButton(store) }
                if typeSize.isAccessibilitySize {
                    Spacer(minLength: 0)
                } else {
                    messageField
                }
                if isWorking && !acceptsFollowUp {
                    stopButton
                } else if hasContent {
                    Button(action: sendText) {
                        Image(systemName: "arrow.up").font(.system(size: 18, weight: .semibold))
                            .frame(width: 32, height: 32).foregroundStyle(CompanionHomeStyle.paper)
                            .background(CompanionHomeStyle.ink, in: Circle()).frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(companionText("companion.send", "发送"))
                        .accessibilityIdentifier("companion.send").disabled(!canSendText)
                } else {
                    recordingButton
                }
            }
        }
    }

    private var addMediaButton: some View {
        composerButton("plus", label: companionText("companion.media.add", "添加内容"), highlighted: true) {
            traceComposer("focus-revoke-add-media")
            isFocused = false; finishRecording(); onAddMedia?()
        }
        .disabled(onAddMedia == nil || transcribingID != nil || isComposing)
        .accessibilityIdentifier("companion.media.add")
    }

    private func locationButton(_ store: CompanionHomeStore) -> some View {
        let selected = store.nextTurnUsesCurrentLocation
        return composerButton(selected ? "location.fill" : "location",
                       label: selected ? companionText("companion.location.remove", "取消使用当前位置")
                           : companionText("companion.location.use", "使用当前位置"),
                       highlighted: selected) {
            store.nextTurnUsesCurrentLocation.toggle()
        }
        .accessibilityIdentifier("companion.location.use")
        .accessibilityAddTraits(store.nextTurnUsesCurrentLocation ? .isSelected : [])
        .disabled(isWorking)
    }

    private var recordingButton: some View {
        composerButton("mic", label: companionText("companion.media.recordVoice", "录制语音消息"), action: startRecording)
            .accessibilityIdentifier("companion.audio.record")
    }

    private var stopButton: some View {
        composerButton("stop.fill", label: companionText("companion.cancel_response", "停止回应"), highlighted: true, action: onCancel)
    }

    private func sendText() {
        guard canSendText else { return }
        finishRecording()
        cancelTranscription()
        onSend()
    }

    private var messageField: some View {
        let placeholder = companionText("companion.im.placeholder", "写消息…")
        return ZStack(alignment: .leading) {
            TextField("", text: $text, axis: .vertical)
                .font(.body)
                .lineLimit(1...(typeSize.isAccessibilitySize ? 1 : 5))
                .fixedSize(horizontal: false, vertical: true)
                .focused($mobileFocused)
                .submitLabel(.return)
                .accessibilityLabel(placeholder)
                .accessibilityIdentifier("companion.composer")
            if !isFocused && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded {
            if !isFocused { isFocused = true }
        })
    }

    private func composerButton(_ symbol: String, label: String, highlighted: Bool = false,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: desktop ? 15 : 17, weight: .medium))
                .foregroundStyle(highlighted ? CompanionHomeStyle.ink : CompanionHomeStyle.secondaryInk)
                .frame(width: desktop ? 28 : 32, height: desktop ? 28 : 32)
                .background(highlighted ? CompanionHomeStyle.accent.opacity(0.12) : Color.clear, in: Circle())
                .frame(width: desktop ? 34 : 44, height: desktop ? 34 : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }

    private func pendingInput(_ label: String, cancelLabel: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            ProgressView().padding(.leading, 12)
            Text(label).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            CompanionIconButton(symbol: "xmark", label: cancelLabel, action: action)
        }
        .frame(minHeight: 44).accessibilityIdentifier("companion.audio.pending")
    }
    private var scopeName: String? {
        if let place = store?.nextTurnPlace { return place.name }
        guard let scope = store?.nextTurnArea else { return nil }
        var labels = [scope.area.name]
        if let query = scope.query, !query.isEmpty { labels.append(query) }
        if let category = scope.category.flatMap(ExperienceCategory.init(rawValue:)) { labels.append(category.localizedTitle) }
        return labels.joined(separator: " · ")
    }

    private func startRecording() {
        guard isActive, recordTask == nil else { return }
        guard store?.canStartRecording == true else {
            notice = companionText("companion.media.recordLimit", "请先移除一份附件，或导出本机媒体后再录音。")
            return
        }
        traceComposer("focus-revoke-record-start")
        isFocused = false
        notice = nil
        recordTask = Task {
            await audio.startRecording()
            if !Task.isCancelled { recordTask = nil }
        }
    }
    @discardableResult
    private func finishRecording() -> CompanionMediaAttachment? {
        recordTask?.cancel(); recordTask = nil
        audio.cancelPendingPermission()
        if audio.isRecording, let recording = audio.finishRecording() {
            guard store?.stageAttachment(recording) == true else { notice = store?.errorMessage; return nil }
            return recording
        }
        return nil
    }
    private func pauseRecording() {
        guard let recording = finishRecording() else {
            notice = notice ?? companionText("companion.media.recordingTooShort", "录音太短，请再说一次。")
            return
        }
        transcribe(recording)
    }
    private func sendRecording() {
        guard !isWorking else { return }
        guard finishRecording() != nil else {
            notice = notice ?? companionText("companion.media.recordingTooShort", "录音太短，请再说一次。")
            return
        }
        onSend()
    }
    private func stopCapture(reason: String) {
        traceComposer("focus-revoke-" + reason)
        finishRecording(); cancelTranscription(); isFocused = false
    }
    private func cancelTranscription() {
        transcriptionToken = UUID()
        transcriptionTask?.cancel(); transcriptionTask = nil
        transcriber.cancel(); transcribingID = nil
    }
    private func transcribe(_ attachment: CompanionMediaAttachment) {
        cancelTranscription()
        let token = UUID(); transcriptionToken = token
        transcribingID = attachment.id
        transcriptionTask = Task {
            defer { if transcriptionToken == token { transcribingID = nil; transcriptionTask = nil } }
            do {
                let transcript = try await transcriber.transcribe(attachment)
                try Task.checkCancellation()
                guard isActive, transcriptionToken == token,
                      store?.draftAttachments.contains(where: { $0.id == attachment.id }) == true else { return }
                guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    notice = companionText("companion.media.transcriptEmpty", "没有识别到文字，录音已保留，可以重试或直接发送。")
                    return
                }
                guard store?.useVoiceTranscript(id: attachment.id, text: transcript) == true else {
                    notice = store?.errorMessage
                    return
                }
                if audio.playbackAttachmentID == attachment.id { audio.stopPlayback() }
                notice = nil
                isFocused = true
            } catch {
                if !Task.isCancelled, transcriptionToken == token {
                    notice = companionText("companion.media.transcriptFailed", "暂时无法转写，原始录音仍已保留，可以直接发送或打字补充。")
                }
            }
        }
    }

    /// Diagnose focus ownership without recording text, media, IDs or location.
    private func traceComposer(_ event: String) {
        #if DEBUG
        let focused = isFocused
        let active = isActive
        let phase = String(describing: scenePhase)
        let recording = audio.isRecording
        let requesting = recordTask != nil
        let transcribing = transcribingID != nil
        Self.composerLog.debug("event=\(event, privacy: .public) focused=\(focused) active=\(active) scene=\(phase, privacy: .public) recording=\(recording) requesting=\(requesting) transcribing=\(transcribing)")
        #endif
    }
    #if DEBUG
    /// Observe notification objects only; never request focus, read text or force layout.
    private func traceNativeEditing(_ event: String, notification: Notification) {
        guard let view = notification.object as? UIView else { return }
        let isField = view is UITextField
        let isTextView = view is UITextView
        guard isField || isTextView else { return }
        let className = NSStringFromClass(type(of: view))
        let isResponder = view.isFirstResponder
        let attached = view.window != nil
        let identifierMatches = view.accessibilityIdentifier == "companion.composer"
        Self.composerLog.debug("event=\(event, privacy: .public) class=\(className, privacy: .public) field=\(isField) textView=\(isTextView) firstResponder=\(isResponder) windowAttached=\(attached) composerIdentifierMatches=\(identifierMatches) focused=\(isFocused) active=\(isActive)")
    }
    private static let composerLog = Logger(subsystem: "com.solocompass.voice-composer", category: "focus")
    #endif
}

/// Only this small view observes the live meter, keeping the conversation still.
@MainActor
private struct CompanionVoiceRecordingBar: View {
    let canSend: Bool
    let onPause: () -> Void
    let onSend: () -> Void
    @Environment(CompanionAudioSession.self) private var audio
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            Text(CompanionMediaTile.duration(audio.elapsed))
                .font(.subheadline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
                .frame(minWidth: 42).padding(.leading, 10)
                .accessibilityLabel(companionText("companion.media.recording", "录音中"))
                .accessibilityValue(CompanionMediaTile.duration(audio.elapsed))
                .accessibilityIdentifier("companion.audio.duration")
            waveform.frame(maxWidth: .infinity).frame(height: 32).accessibilityHidden(true)
            CompanionIconButton(symbol: "pause.fill", label: companionText("companion.media.pauseToText", "暂停并转成文字"), action: onPause)
                .accessibilityIdentifier("companion.audio.pause")
            Button(action: onSend) {
                Image(systemName: "arrow.up").font(.system(size: 18, weight: .semibold))
                    .frame(width: 34, height: 34).foregroundStyle(CompanionHomeStyle.paper)
                    .background(CompanionHomeStyle.ink, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!canSend)
                .accessibilityLabel(companionText("companion.media.sendVoice", "发送语音"))
                .accessibilityIdentifier("companion.audio.send")
        }.frame(minHeight: 44)
    }

    private var waveform: some View {
        let samples = Array(audio.recordingSamples.suffix(32))
        return GeometryReader { geometry in
            let count = max(1, min(32, Int(geometry.size.width / 5)))
            let visible = Array(samples.suffix(count))
            HStack(spacing: 2) {
                ForEach(0..<count, id: \.self) { index in
                    let sampleIndex = index - (count - visible.count)
                    let level = sampleIndex >= 0 ? CGFloat(visible[sampleIndex]) : 0
                    Capsule().fill(CompanionHomeStyle.accent)
                        .frame(maxWidth: .infinity).frame(height: max(3, min(1, level) * 30))
                }
            }.frame(height: geometry.size.height)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: audio.elapsed)
        }
    }
}
