import SwiftUI
import Speech

/// Retrying changes the local transcript only. The user decides whether to
/// start a new turn by editing the text in the composer.
@MainActor
struct CompanionAudioMessage: View {
    let attachment: CompanionMediaAttachment
    let isActive: Bool
    var isPreparingReply = false
    let onTranscript: (CompanionRecognition, String?) -> Bool
    let onDraft: (String) -> Void
    let onOpen: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var transcriber = CompanionAudioTranscriber()
    @State private var showsOptions = false
    @State private var retry: Task<Void, Never>?
    @State private var failure: String?
    @State private var expanded = false
    @State private var revised = false
    private var transcript: String? {
        attachment.extractedText.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 0) {
                CompanionMediaTile(attachment: attachment, compact: true, onOpen: onOpen)
                Button(action: onOpen) {
                    Image(systemName: "ellipsis").font(.body).frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(companionText("companion.media.audioDetails", "查看原件与文字"))
                    .accessibilityIdentifier("companion.audio.original.\(attachment.id)")
            }.companionMessageControl()
            if let transcript {
                Divider().padding(.bottom, 4)
                Text(transcript).font(.body).lineSpacing(4)
                    .lineLimit(!expanded && transcript.count > 120 ? 5 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("companion.audio.transcript.\(attachment.id)")
                if transcript.count > 120 {
                    Button(expanded ? companionText("companion.voice.less", "收起") : companionText("companion.voice.more", "展开全文")) {
                        expanded.toggle()
                    }.font(.footnote).buttonStyle(.plain).companionMessageControl()
                }
            }
            if retry != nil || (isPreparingReply && transcript == nil) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(companionText("companion.audio.converting", "正在转文字…"))
                    if retry != nil {
                        Button(companionText("companion.media.cancelTranscribe", "取消转写")) { cancel() }
                            .buttonStyle(.plain).frame(minHeight: 44)
                    }
                }.font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .companionMessageControl().accessibilityIdentifier("companion.audio.transcribing.\(attachment.id)")
            } else {
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(CompanionHomeStyle.issue)
                } else if revised {
                    Text(companionText("companion.voice.revised", "已更新文字，未重新发送。"))
                        .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                } else if transcript == nil {
                    Text(companionText("companion.audio.originalKept", "暂时无法转文字，录音已保留。"))
                        .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                HStack(spacing: 8) {
                    Button { showsOptions = true } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.clockwise")
                            Text(attachment.transcriptionSource.map { CompanionSpeechMode(id: $0).title }
                                 ?? companionText("companion.voice.retry", "重新转写"))
                                .multilineTextAlignment(.leading)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(companionText("companion.voice.retry", "重新转写"))
                    .accessibilityValue(attachment.transcriptionSource.map { CompanionSpeechMode(id: $0).title } ?? "")
                    .accessibilityIdentifier("companion.audio.retryTranscript.\(attachment.id)")
                    if let transcript {
                        Spacer(minLength: 0)
                        Button { onDraft(transcript) } label: {
                            Label(companionText("companion.voice.edit", "编辑后提问"), systemImage: "square.and.pencil")
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }.accessibilityIdentifier("companion.voice.edit.\(attachment.id)")
                    }
                }
                .disabled(!isActive || isPreparingReply).buttonStyle(.plain)
                .font(.footnote.weight(.medium)).foregroundStyle(CompanionHomeStyle.ink)
                .companionMessageControl()
            }
        }
        .sheet(isPresented: $showsOptions) { CompanionVoiceOptions(isRetry: true, select: recognize) }
        .onDisappear { cancel() }
        .onChange(of: isActive) { _, active in if !active { cancel() } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { cancel() } }
    }

    private func recognize(_ mode: CompanionSpeechMode) {
        guard isActive, !isPreparingReply, retry == nil else { return }
        let expected = attachment.extractedText
        failure = nil
        retry = Task {
            defer { if !Task.isCancelled { retry = nil } }
            do {
                let result = try await transcriber.recognizeMessage(attachment, using: mode, forAgent: false)
                try Task.checkCancellation()
                if onTranscript(result, expected) { revised = true; expanded = true }
                else { failure = companionText("companion.voice.unsaved", "未能保存，已保留原来的文字。") }
            } catch {
                guard !Task.isCancelled else { return }
                failure = (error as? CompanionVoiceFailure)?.errorDescription ?? companionText("companion.audio.originalKept", "录音已保留。")
            }
        }
    }
    private func cancel() { retry?.cancel(); retry = nil; transcriber.cancel() }
}

@MainActor
struct CompanionVoiceOptions: View {
    let isRetry: Bool
    let select: (CompanionSpeechMode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var languages: [String]?
    @State private var local: [String] = []
    @State private var remember = false
    @State private var owner = CompanionSpeechMode.key
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                if isRetry {
                    Toggle(companionText("companion.voice.remember", "新语音也用此设置"), isOn: $remember)
                }
                Section {
                    if let languages {
                        if languages.isEmpty {
                            Text(companionText("companion.voice.disabled", "当前账户或网络暂时无法使用豆包。"))
                                .foregroundStyle(.secondary)
                        } else { choices(languages, cloud: true) }
                    } else { ProgressView() }
                } header: {
                    Text(companionText("companion.voice.doubao", "豆包"))
                } footer: {
                    Text(companionText("companion.voice.disclosure", "选择豆包会将录音经 Roamorrow 发送到火山引擎转写。中英自动也支持部分方言。"))
                }
                Section {
                    choices(local, cloud: false)
                } header: {
                    Text(companionText("companion.voice.apple", "Apple 本机识别"))
                } footer: {
                    Text(companionText("companion.voice.offline", "仅使用设备提供的语言模型。原始语音不会上传。"))
                }
            }
            .searchable(text: $query, prompt: companionText("companion.voice.search", "搜索语言"))
            .navigationTitle(isRetry ? companionText("companion.voice.retry", "重新转写") : companionText("companion.voice.settings", "新语音的识别方式"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(companionText("common.cancel", "取消")) { dismiss() }
                }
            }
            .task {
                async let options = try? TravelerHarnessClient().voiceOptions()
                let supported = SFSpeechRecognizer.supportedLocales()
                local = supported.compactMap {
                    guard let r = SFSpeechRecognizer(locale: $0), r.supportsOnDeviceRecognition else { return nil }
                    return $0.identifier.replacingOccurrences(of: "_", with: "-")
                }.sorted()
                let remote = await options
                languages = remote?.doubao == true ? remote?.languages : []
            }
        }
    }

    @ViewBuilder private func choices(_ codes: [String], cloud: Bool) -> some View {
        if query.isEmpty && (cloud || !codes.isEmpty) {
            row(.init(cloud: cloud), title: companionText("companion.voice.auto", "中英自动"))
        }
        let matches = codes.filter { code in
            query.isEmpty || [name(code), Locale(identifier: code).localizedString(forIdentifier: code) ?? "", code]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
        if query.isEmpty {
            DisclosureGroup(companionText("companion.voice.choose", "指定语言")) {
                ForEach(matches, id: \.self) { code in row(.init(cloud: cloud, language: code), title: name(code)) }
            }
        } else {
            ForEach(matches, id: \.self) { code in row(.init(cloud: cloud, language: code), title: name(code)) }
        }
    }

    private func name(_ code: String) -> String { Locale.current.localizedString(forIdentifier: code) ?? code }
    private func row(_ mode: CompanionSpeechMode, title: String) -> some View {
        Button {
            guard owner == CompanionSpeechMode.key else { dismiss(); return }
            if isRetry && remember { UserDefaults.standard.set(mode.id, forKey: owner) }
            dismiss()
            select(mode)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if mode == .current { Image(systemName: "checkmark") }
            }.contentShape(Rectangle())
        }.accessibilityIdentifier("companion.voice.mode.\(mode.id)")
    }
}
