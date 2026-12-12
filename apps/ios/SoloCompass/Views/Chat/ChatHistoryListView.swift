import SwiftUI

/// Saved conversations open as read-only transcripts from Me. A chat host
/// can instead opt into restoring a session with its original scope.
@MainActor
public struct ChatHistoryListView: View {
    let store: ChatHistoryStore
    /// Called with a chosen session's id, restored messages, and the stored
    /// `scopedExperienceId` so the host can restore the conversation under the
    /// exact scope it was saved with (a place chat must not reopen as global).
    let onSelect: ((String, [VoiceAgentSession.Message], String?) -> Void)?
    let onDismiss: () -> Void

    @State private var sessions: [ChatSessionRecord] = []
    @State private var displayTitles: [String: String] = [:]
    @State private var selectedSessionID: String?
    @State private var pendingDeletionIds: [String] = []
    @State private var deleteFailed = false
    @State private var searchText = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(
        store: ChatHistoryStore,
        onSelect: ((String, [VoiceAgentSession.Message], String?) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.onSelect = onSelect
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack {
            Group {
                if sessions.isEmpty {
                    emptyState
                } else {
                    list
                }
            }
            .navigationTitle(Text(NSLocalizedString("chat.history.title", comment: "History")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(NSLocalizedString("common.done", comment: "Done"), action: onDismiss)
                }
            }
            .background(CompanionHomeStyle.paper)
            .navigationDestination(item: $selectedSessionID, destination: transcript)
        }
        .tint(CompanionHomeStyle.accent)
        .onAppear(perform: reload)
        .confirmationDialog(
            NSLocalizedString("chat.history.delete.confirm", comment: "Delete selected conversations?"),
            isPresented: Binding(get: { !pendingDeletionIds.isEmpty }, set: { if !$0 { pendingDeletionIds = [] } }),
            titleVisibility: .visible
        ) {
            Button(NSLocalizedString("itinerary.action.delete", comment: "Delete"), role: .destructive) {
                let ids = pendingDeletionIds
                pendingDeletionIds = []
                do {
                    for id in ids { try store.deletePersisted(sessionId: id) }
                    Haptics.impact(.soft)
                } catch {
                    deleteFailed = true
                }
                reload()
            }
            Button(NSLocalizedString("action.cancel", comment: "Cancel"), role: .cancel) { pendingDeletionIds = [] }
        }
        .alert(NSLocalizedString("chat.history.delete.failed", comment: "Conversation could not be deleted. Try again."), isPresented: $deleteFailed) {
            Button(NSLocalizedString("action.ok", comment: "OK"), role: .cancel) { }
        }
    }

    private var list: some View {
        let visible = ChatHistoryRows(sessions: sessions, titles: displayTitles, query: searchText)
        return List {
            ForEach(visible.sessions, id: \.id) { session in
                Button {
                    if let onSelect {
                        onSelect(session.id, store.messages(sessionId: session.id), session.scopedExperienceId)
                    } else {
                        selectedSessionID = session.id
                    }
                } label: {
                    row(for: session)
                }
                .listRowBackground(CompanionHomeStyle.composerSurface)
            }
            .onDelete { pendingDeletionIds = visible.ids(at: $0) }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .overlay {
            if visible.sessions.isEmpty { ContentUnavailableView.search(text: searchText) }
        }
        .searchable(text: $searchText, prompt: companionText("chat.history.searchRecent", "搜索最近的对话标题"))
    }

    private func transcript(_ sessionID: String) -> some View {
        let messages = store.messages(sessionId: sessionID).filter { $0.role == .user || $0.role == .assistant }
        return List(messages, id: \.id) { message in
            VStack(alignment: .leading, spacing: 6) {
                Text(message.role == .user
                     ? String(localized: "chat.archive.you")
                     : String(localized: "chat.archive.assistant"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
                Text(ChatDisplayText.removingContextEnvelopes(message.content ?? ""))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .lineSpacing(3)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 6)
            .listRowBackground(CompanionHomeStyle.composerSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(CompanionHomeStyle.paper)
        .navigationTitle(displayTitles[sessionID] ?? String(localized: "chat.history.title"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(for session: ChatSessionRecord) -> some View {
        let metadata = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 6))
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(displayTitles[session.id] ?? NSLocalizedString("chat.history.untitled", comment: "Untitled chat"))
                    .font(.body.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                metadata {
                    Text(Self.relativeDate(session.updatedAt))
                    if !typeSize.isAccessibilitySize { Text("·").accessibilityHidden(true) }
                    Text(String(
                        format: NSLocalizedString("chat.history.messageCount", comment: "%d messages"),
                        session.messageCount
                    ))
                }
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private var emptyState: some View {
        SoloEmptyState(
            systemImage: "clock.arrow.circlepath",
            title: NSLocalizedString("chat.history.empty.title", comment: "No conversations yet"),
            message: NSLocalizedString("chat.history.empty", comment: "Hint to start a conversation")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    private func reload() {
        sessions = store.recentSessions()
        // Legacy titles may have been truncated inside a context envelope.
        // Recover from the full first message without mutating stored history.
        displayTitles = Dictionary(uniqueKeysWithValues: sessions.map { session in
            let title = session.title ?? ""
            let recovered: String?
            if title.hasPrefix("<latest_context>") || title.hasPrefix("<solo:diagnostics>") {
                recovered = ChatHistoryStore.deriveTitle(from: store.messages(sessionId: session.id))
            } else {
                recovered = session.title
            }
            return (session.id, recovered ?? NSLocalizedString("chat.history.untitled", comment: "Untitled chat"))
        })
    }

    // MARK: - Helpers

    /// Format an ISO 8601 stamp as a short relative description ("2h ago").
    /// Falls back to the raw date if parsing fails.
    static func relativeDate(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return iso }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

/// Search the already-sanitized titles only. A swipe's offsets belong to this
/// rendered list, never to the account's unfiltered history.
struct ChatHistoryRows {
    let sessions: [ChatSessionRecord]

    init(sessions: [ChatSessionRecord], titles: [String: String], query: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessions = term.isEmpty ? sessions : sessions.filter {
            titles[$0.id]?.localizedStandardContains(term) == true
        }
    }

    func ids(at offsets: IndexSet) -> [String] {
        offsets.compactMap { sessions.indices.contains($0) ? sessions[$0].id : nil }
    }
}
