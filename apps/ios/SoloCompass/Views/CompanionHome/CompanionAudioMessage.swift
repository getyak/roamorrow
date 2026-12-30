import SwiftUI
import Speech

/// Transcription belongs to the visible conversation, not a transient row.
/// A lazy stack can recreate a bubble while a recognition request is in flight.
@MainActor @Observable
final class CompanionAudioRetries {
    struct Key: Hashable {
        let messageID: UUID
        let attachmentID: UUID
    }

    enum Status: Equatable {
        case working
        case updated
        case failed(String)
    }

    private struct Work {
        let task: Task<Void, Never>
        let stop: () -> Void
    }

    private(set) var status: [Key: Status] = [:]
    @ObservationIgnored private var work: [Key: Work] = [:]

    @discardableResult
    func start(_ key: Key, recognize: @escaping @MainActor () async throws -> CompanionRecognition,
               stop: @escaping () -> Void, save: @escaping (CompanionRecognition) -> Bool) -> Task<Void, Never>? {
        guard work[key] == nil else { return nil }
        status[key] = .working
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let result = try await recognize()
                guard !Task.isCancelled, let self else { return }
                work[key] = nil
                status[key] = save(result) ? .updated
                    : .failed(companionText("companion.voice.unsaved", "未能保存，已保留原来的文字。"))
            } catch {
                guard !Task.isCancelled, let self else { return }
                work[key] = nil
                status[key] = .failed((error as? CompanionVoiceFailure)?.errorDescription
                    ?? companionText("companion.audio.originalKept", "录音已保留。"))
            }
        }
        work[key] = Work(task: task, stop: stop)
        return task
    }

    func cancel(_ key: Key) {
        let current = work.removeValue(forKey: key)
        current?.task.cancel()
        current?.stop()
        status[key] = nil
    }

    func discardRemovedMessages(in projection: CompanionTimeline.Projection) {
        for key in status.keys {
            guard case .message(let entry) = projection.event(forID: "message:\(key.messageID)"),
                  entry.attachments?.contains(where: { $0.id == key.attachmentID && $0.kind == .audio }) == true
            else { cancel(key); continue }
        }
    }

    func cancelAll() {
        for key in status.keys { cancel(key) }
    }
}

/// Retrying changes the local transcript only. The user decides whether to
/// start a new turn by editing the text in the composer.
@MainActor
struct CompanionAudioMessage: View {
    let messageID: UUID
    let attachment: CompanionMediaAttachment
    let isActive: Bool
    var isPreparingReply = false
    let onTranscript: (CompanionRecognition, String?) -> Bool
    let onDraft: (String) -> Void
    let onOpen: () -> Void
    @Environment(CompanionAudioRetries.self) private var retries
    @State private var showsOptions = false
    @State private var expanded = false
    private var key: CompanionAudioRetries.Key { .init(messageID: messageID, attachmentID: attachment.id) }
    private var transcript: String? {
        attachment.extractedText.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    var body: some View {
        let status = retries.status[key]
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
            if status == .working || (isPreparingReply && transcript == nil) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(companionText("companion.audio.converting", "正在转文字…"))
                    if status == .working {
                        Button(companionText("companion.media.cancelTranscribe", "取消转写")) { retries.cancel(key) }
                            .buttonStyle(.plain).frame(minHeight: 44)
                    }
                }.font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .companionMessageControl().accessibilityIdentifier("companion.audio.transcribing.\(attachment.id)")
            } else {
                if case .failed(let failure) = status {
                    Text(failure).font(.footnote).foregroundStyle(CompanionHomeStyle.issue)
                } else if status == .updated {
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
        .onChange(of: status) { _, value in
            if value == .updated { expanded = true }
        }
    }

    private func recognize(_ mode: CompanionSpeechMode) {
        guard isActive, !isPreparingReply else { return }
        let transcriber = CompanionAudioTranscriber()
        let expected = attachment.extractedText
        retries.start(key, recognize: { [attachment] in
            try await transcriber.recognizeMessage(attachment, using: mode, forAgent: false)
        }, stop: { transcriber.cancel() }, save: { [onTranscript] result in onTranscript(result, expected) })
    }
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
