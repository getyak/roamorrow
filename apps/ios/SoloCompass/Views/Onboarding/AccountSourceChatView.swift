import SwiftUI

@MainActor
struct AccountSourceChatView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var session: AccountSourceChatSession
    @FocusState private var questionFocused: Bool

    init(owner: EmailAccountService.Identity, generation: UInt64, allowsContext: Bool,
         account: EmailAccountService, client: TravelerHarnessClient) {
        _session = State(initialValue: AccountSourceChatSession(owner: owner, generation: generation,
            allowsContext: allowsContext, account: account, client: client))
    }

    private struct PollQuery: Equatable {
        let active: Bool
        let frequent: Bool
    }

    var body: some View {
        Group {
            if session.isCurrentAccount {
                conversation
                    .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            } else {
                Text(accountText("harness.error.signInRequired"))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .foregroundStyle(CompanionHomeStyle.ink)
        .tint(CompanionHomeStyle.accent)
        .navigationTitle(accountText("account.chatRuns.title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if session.isCurrentAccount {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(accountText("account.chatRuns.refresh"), systemImage: "arrow.clockwise") {
                        session.refreshNow()
                    }
                    .labelStyle(.iconOnly)
                    .disabled(session.refreshing || session.working)
                    .accessibilityIdentifier("account.chatRuns.refresh")
                }
            }
        }
        .task(id: PollQuery(active: scenePhase == .active, frequent: session.needsFrequentUpdates)) {
            guard scenePhase == .active else { return }
            session.open()
            await session.poll()
        }
        .onDisappear { session.close() }
        .onChange(of: session.isCurrentAccount) { _, isCurrent in
            if !isCurrent { session.close() }
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    Text(accountText("account.chatRuns.scope"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                    if !session.loaded && session.refreshNotice == nil {
                        ProgressView(accountText("account.chatRuns.loading"))
                    }
                    if let notice = session.refreshNotice { noticeLine(notice) }
                    ForEach(session.runs) { run in
                        AccountSourceRunRow(run: run, working: session.working, allowsContext: session.allowsContext,
                            cancel: { session.cancel(run) }, reconnect: { session.reconnect(run) })
                    }
                    if let pending = session.pending {
                        pendingRow(pending)
                    }
                    if let notice = session.actionNotice { noticeLine(notice) }
                    Color.clear.frame(height: 1).id("account.chatRuns.bottom")
                }
                .padding(20)
                .frame(maxWidth: 600)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: session.pending?.id ?? session.runs.last?.id) { old, current in
                if current != nil && old != current {
                    proxy.scrollTo("account.chatRuns.bottom", anchor: .bottom)
                }
            }
        }
    }

    private var composer: some View {
        @Bindable var session = session
        return VStack(alignment: .leading, spacing: 8) {
            if session.allowsContext {
                HStack(alignment: .bottom, spacing: 10) {
                    TextField(accountText("account.chatRuns.placeholder"), text: $session.question, axis: .vertical)
                        .lineLimit(1...(dynamicTypeSize.isAccessibilitySize ? 2 : 4))
                        .focused($questionFocused)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 18))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .strokeBorder(questionFocused ? CompanionHomeStyle.accent : CompanionHomeStyle.line,
                                              lineWidth: questionFocused ? 2 : 1)
                        }
                        .disabled(session.pending != nil)
                        .accessibilityIdentifier("account.chatRuns.question")

                    Button {
                        session.send()
                        questionFocused = false
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(session.canSend ? CompanionHomeStyle.paper : CompanionHomeStyle.secondaryInk)
                            .frame(width: 44, height: 44)
                            .background(session.canSend ? CompanionHomeStyle.accent : CompanionHomeStyle.incoming, in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!session.canSend)
                    .accessibilityLabel(accountText("account.chatRuns.send"))
                    .accessibilityIdentifier("account.chatRuns.send")
                }
                if session.questionTooLong { noticeLine(accountText("account.chatRuns.tooLong")) }
            } else {
                Label(accountText("account.chatRuns.consent"), systemImage: "hand.raised")
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
        }
        .padding(16)
        .frame(maxWidth: 600, alignment: .leading)
        .frame(maxWidth: .infinity)
        .background(CompanionHomeStyle.paper)
        .overlay(alignment: .top) { Divider() }
    }

    private func pendingRow(_ pending: AccountSourceChatSession.Submission) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AccountSourceQuestion(message: pending.message)
            noticeLine(accountText(session.working ? "account.chatRuns.sending" : "account.chatRuns.unconfirmed"))
            if !session.working && session.allowsContext {
                Button(accountText("account.chatRuns.retrySend")) { session.retrySubmission() }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("account.chatRuns.retrySend")
            }
        }
    }

    private func noticeLine(_ text: String) -> some View {
        Text(text)
            .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct AccountSourceQuestion: View {
    let message: String

    var body: some View {
        Text(message)
            .textSelection(.enabled)
            .padding(12)
            .background(CompanionHomeStyle.outgoing, in: .rect(cornerRadius: 12))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

@MainActor
private struct AccountSourceRunRow: View {
    let run: TravelerHarnessClient.ChatRun
    let working: Bool
    let allowsContext: Bool
    let cancel: () -> Void
    let reconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AccountSourceQuestion(message: run.message)
            VStack(alignment: .leading, spacing: 10) {
                activity
                if let error = run.error {
                    Label(errorText(error), systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(CompanionHomeStyle.issue)
                }
                if let result = run.result {
                    if !result.reply.isEmpty { Text(result.reply).textSelection(.enabled) }
                    let sources = result.sources.compactMap(sourceText)
                    if !sources.isEmpty {
                        let summary = String(format: accountText("account.chatRuns.sources"), ListFormatter.localizedString(byJoining: sources))
                        Label(summary, systemImage: "doc.text.magnifyingglass")
                            .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                }
                if run.status == .waiting && run.error == "reauthorization_required" && allowsContext {
                    Button(accountText("account.chatRuns.reconnect"), systemImage: "person.crop.circle.badge.checkmark", action: reconnect)
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                        .disabled(working)
                        .accessibilityIdentifier("account.chatRuns.reconnect")
                }
                if run.status.canCancel {
                    Button(accountText("account.chatRuns.cancel"), role: .destructive, action: cancel)
                        .frame(minHeight: 44)
                        .disabled(working)
                        .accessibilityIdentifier("account.chatRuns.cancel")
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 12))
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if run.status == .queued || run.status == .running { ProgressView().accessibilityHidden(true) }
                let key = run.status == .running ? "account.chatRuns.phase.\(run.phase.rawValue)" : "account.chatRuns.status.\(run.status.rawValue)"
                Text(accountText(key)).font(.subheadline.weight(.semibold))
            }
            if run.tool_calls > 0 {
                Text(String(format: accountText("account.chatRuns.toolCount"), run.tool_calls))
                    .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("account.chatRuns.status")
    }

    private func errorText(_ error: String) -> String {
        switch error {
        case "reauthorization_required": accountText("account.chatRuns.error.reauthorize")
        case "authorization_changed": accountText("account.chatRuns.error.authorizationChanged")
        case "execution_budget": accountText("account.chatRuns.error.budget")
        case "model_unavailable": accountText("account.chatRuns.error.model")
        case "checkpoint_unavailable": accountText("account.chatRuns.error.checkpoint")
        default: accountText("account.chatRuns.error.generic")
        }
    }

    private func sourceText(_ source: String) -> String? {
        switch source {
        case "traveler_profile": accountText("account.chatRuns.source.profile")
        case "google_calendar": accountText("account.calendar")
        case "google_mail": accountText("account.mail")
        default: nil
        }
    }
}
