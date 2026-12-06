#if targetEnvironment(macCatalyst)
import SwiftUI

@MainActor
struct LocalACPView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var conversation = LocalACPConversation()
    @State private var agent = LocalACPAgent.codex
    @State private var code = ""
    @State private var draft = ""
    @FocusState private var composerFocused: Bool

    private var disconnected: Bool { conversation.phase == .disconnected }
    private var ready: Bool { conversation.phase == .ready }
    private var activeTurn: Bool { conversation.phase == .responding || conversation.phase == .stopping }
    private var trimmedCode: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool {
        ready && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.utf8.count <= 32_768
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if disconnected || conversation.phase == .connecting { connectionForm }
            transcript
            if let error = conversation.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 10)
                    .accessibilityIdentifier("acp.error")
            }
            if let permission = conversation.permissions.first { permissionCard(permission) }
            Divider()
            composer
        }
        .frame(minWidth: 470, idealWidth: 660, maxWidth: 820, minHeight: 460, idealHeight: 575)
        .background(CompanionHomeStyle.desktopCanvas)
        .tint(CompanionHomeStyle.accent)
        .onChange(of: ready) { _, isReady in
            if isReady { composerFocused = true }
        }
        .onDisappear { conversation.disconnect() }
        .accessibilityIdentifier("acp.panel")
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.title3.weight(.semibold))
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(width: 38, height: 38)
                .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("acp.title").font(.headline)
                HStack(spacing: 5) {
                    Circle()
                        .fill(ready || activeTurn ? CompanionHomeStyle.accent : Color.secondary)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("acp.status")
                }
            }
            Spacer()
            if !disconnected {
                Button("acp.disconnect") { conversation.disconnect() }
                    .accessibilityIdentifier("acp.disconnect")
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
            }
            .accessibilityLabel(Text("acp.close"))
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("acp.close")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var status: LocalizedStringKey {
        switch conversation.phase {
        case .disconnected: return "acp.status.disconnected"
        case .connecting: return "acp.status.connecting"
        case .ready: return "acp.status.ready"
        case .responding: return "acp.status.responding"
        case .stopping: return "acp.status.stopping"
        }
    }

    private var connectionForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("acp.agent", selection: $agent) {
                ForEach(LocalACPAgent.allCases) { agent in Text(agent.name).tag(agent) }
            }
            .pickerStyle(.segmented)
            .disabled(!disconnected)
            .accessibilityIdentifier("acp.agent")
            HStack {
                SecureField("acp.code", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(!disconnected)
                    .accessibilityIdentifier("acp.code")
                    .onSubmit(connect)
                Button("acp.connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .disabled(!disconnected || !LocalACPConversation.validCode(trimmedCode))
                    .accessibilityIdentifier("acp.connect")
            }
            Text("acp.setup")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("acp.local_access")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .background(CompanionHomeStyle.desktopComposerSurface)
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !disconnected, let workspace = conversation.workspace {
                        Label(workspace, systemImage: "folder")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(workspace)
                            .accessibilityIdentifier("acp.workspace")
                    }
                    if conversation.messages.isEmpty && ready {
                        Text("acp.empty")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(conversation.messages) { message in
                        messageRow(message)
                    }
                    if !conversation.tools.isEmpty {
                        DisclosureGroup("acp.activity") {
                            ForEach(conversation.tools) { tool in
                                Label(tool.title, systemImage: activityIcon(tool.status))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .font(.caption.weight(.medium))
                        .accessibilityIdentifier("acp.activity")
                    }
                    if let reason = conversation.stopReason {
                        stopLabel(reason)
                    }
                    Color.clear.frame(height: 1).id("transcript-end")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .onChange(of: conversation.messages.last?.text) { _, _ in
                scroll.scrollTo("transcript-end", anchor: .bottom)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func messageRow(_ message: LocalACPConversation.Message) -> some View {
        let streaming = message.text.isEmpty && activeTurn
        return VStack(alignment: .leading, spacing: 5) {
            if message.isReply {
                Text(conversation.transcriptAgent?.name ?? agent.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
            }
            if streaming {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(Text("acp.status.responding"))
            } else {
                Text(verbatim: message.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .accessibilityIdentifier(message.isReply ? "acp.reply" : "acp.prompt")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(message.isReply ? Color.clear : CompanionHomeStyle.outgoing,
                    in: RoundedRectangle(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: message.isReply ? .leading : .trailing)
    }

    @ViewBuilder
    private func stopLabel(_ reason: String) -> some View {
        switch reason {
        case "cancelled":
            Text("acp.result.cancelled").font(.caption).foregroundStyle(.secondary)
        case "max_tokens", "max_turn_requests":
            Text("acp.result.limit").font(.caption).foregroundStyle(.secondary)
        case "refusal":
            Text("acp.result.refused").font(.caption).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private func permissionCard(_ permission: LocalACPConversation.Permission) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("acp.permission", systemImage: "hand.raised")
                .font(.subheadline.weight(.semibold))
            if !permission.title.isEmpty {
                Text(verbatim: permission.title).font(.callout).textSelection(.enabled)
            }
            if let details = permission.details {
                ScrollView {
                    Text(verbatim: details)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 118)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(permission.choices) { option in
                        Button {
                            conversation.decide(permission.id, option: option.id)
                        } label: {
                            Text(verbatim: option.name)
                        }
                        .accessibilityIdentifier(option.allows ? "acp.permission.allow" : "acp.permission.deny")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: permission.choices.isEmpty ? 0 : 105)
            Button("acp.stop") { conversation.decide(permission.id, option: nil) }
                .accessibilityIdentifier("acp.permission.stop")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .accessibilityIdentifier("acp.permission")
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("acp.prompt", text: $draft, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .focused($composerFocused)
                .disabled(disconnected || conversation.phase == .connecting)
                .accessibilityIdentifier("acp.composer")
            if activeTurn {
                Button("acp.stop") { conversation.stop() }
                    .disabled(conversation.phase == .stopping)
                    .accessibilityIdentifier("acp.stop")
            } else {
                Button("acp.send") {
                    if conversation.send(draft) { draft = "" }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!canSend)
                .accessibilityIdentifier("acp.send")
            }
        }
        .padding(16)
        .background(CompanionHomeStyle.desktopComposerSurface)
    }

    private func connect() {
        guard disconnected, LocalACPConversation.validCode(trimmedCode) else { return }
        conversation.connect(agent: agent, code: trimmedCode)
    }

    private func activityIcon(_ status: String) -> String {
        switch status {
        case "completed": return "checkmark.circle"
        case "failed": return "xmark.circle"
        default: return "circle.dotted"
        }
    }
}
#endif
