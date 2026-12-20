import SwiftUI

@MainActor
struct TripHistoryPicker: View {
    let store: CompanionHomeStore

    var body: some View {
        if let message = TripHistoryRequest.shared.pending, store.researchAdmission(for: message) != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(tripText("pace.ask", "What should inform this trip?")).font(.headline)
                Text(tripText("pace.explain", "Only send this turn’s model typical daily stop counts and recent stay lengths. No place names or GPS."))
                    .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                HStack {
                    choice(.trips, message, "trips", "Plans")
                    choice(.visits, message, "visits", "Stays")
                    choice(.both, message, "both", "Both")
                    choice(.skip, message, "skip", "Skip")
                }
                .buttonStyle(.bordered)
                .font(.subheadline)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
            .padding(.horizontal)
        }
    }

    private func choice(_ value: TripHistoryRequest.Choice, _ id: UUID, _ key: String, _ fallback: String) -> some View {
        Button(tripText("pace." + key, fallback)) {
            if store.researchAdmission(for: id) != nil { TripHistoryRequest.shared.answer(value, message: id) }
        }
        .accessibilityIdentifier("trip.pace." + key)
    }
}

@MainActor
struct CompanionTripCard: View {
    let store: CompanionHomeStore
    let message: UUID
    @Environment(\.presentTripQuestion) private var presentTripQuestion
    @State private var reviewing: ChatTrip?
    @State private var detail = false
    @State private var failed = false

    private var tripSession: String {
        let session = store.agentSession.id
        return store.entries.first(where: { $0.id == message })?.tripFocus?.key(session) ?? session
    }

    var body: some View {
        if store.isTranscriptAccountCurrent,
           let workspace = try? TripWorkspace.open(scope: TripWorkspace.currentScope),
           let card = workspace.chatTrip(tripSession), card.message == message {
            content(workspace, card: card, session: tripSession)
        }
    }

    @ViewBuilder
    private func content(_ workspace: TripWorkspace, card: ChatTrip, session: String) -> some View {
        let saved = card.savedID.flatMap(workspace.trip)
        if let plan = card.draft?.plan ?? saved?.plan {
            VStack(alignment: .leading, spacing: 10) {
                Label(card.draft == nil ? tripText("chat.saved", "Saved in My Trips") : tripText("chat.preview", "Draft · not saved"),
                      systemImage: card.draft == nil ? "checkmark.circle.fill" : "calendar")
                    .font(.subheadline.weight(.medium)).foregroundStyle(CompanionHomeStyle.accent)
                Text(plan.title).font(.title3.bold())
                if let first = plan.days.first, let last = plan.days.last {
                    Text([first.date, first.date == last.date ? nil : last.date].compactMap { $0 }.joined(separator: " – "))
                        .font(.subheadline.monospacedDigit())
                }
                if let draft = card.draft {
                    Text(draft.summary).font(.subheadline)
                    Button(draft.tripId == nil ? tripText("chat.review", "Review itinerary") : tripText("chat.changes", "Review changes")) {
                        reviewing = card
                    }
                    .buttonStyle(.borderedProminent).tint(CompanionHomeStyle.ink)
                    .accessibilityIdentifier("trip.chat.review")
                    HStack {
                        if let input = store.entries.first(where: { $0.id == message })?.tripFocus,
                           let trip = workspace.trip(input.tripID),
                           let day = trip.plan.days.first(where: { $0.date == input.date }) {
                            Button(tripText("ask.refine", "Refine draft")) {
                                let selected = day.ordered.filter { input.stopIDs.contains($0.id) }
                                presentTripQuestion?(TripQuestion(record: trip, day: day, stops: selected))
                            }
                        } else {
                        Button(tripText("chat.later", "Start later")) {
                            store.composerDraft = tripText("chat.laterPrompt", "Start an hour later on the first day. Keep fixed stops.")
                        }.disabled(!store.composerDraft.isEmpty)
                        }
                        Spacer()
                        Button(tripText("chat.discard", "Discard draft")) {
                            guard current(workspace, session) else { return }
                            do { try workspace.discardChat(card, session: session) } catch { failed = true }
                        }
                    }.font(.subheadline)
                } else if let saved {
                    Button(tripText("chat.open", "Open trip")) { detail = true }
                        .buttonStyle(.bordered).accessibilityIdentifier("trip.chat.open")
                        .sheet(isPresented: $detail) {
                            NavigationStack {
                                TripDetailView(workspace: workspace, id: saved.id)
                                    .environment(\.presentTripQuestion, { question in
                                        detail = false
                                        presentTripQuestion?(question)
                                    })
                                    .toolbar { Button(tripText("chat.close", "Close")) { detail = false } }
                            }
                        }
                }
                if failed {
                    Text(tripText("chat.failed", "Couldn’t apply this version. Ask to read the latest trip and try again.")).font(.footnote)
                }
            }
            .disabled(store.isWorking)
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 18))
            .padding(.top, 8)
            .sheet(item: $reviewing) { selected in
                if let draft = selected.draft {
                    NavigationStack {
                        TripProposalReview(proposal: draft, prior: draft.tripId.flatMap(workspace.trip)?.plan,
                                           title: tripText("chat.review", "Review itinerary")) {
                            reviewing = nil
                            guard current(workspace, session) else { failed = true; return }
                            do {
                                let record = try workspace.approveChat(selected, session: session)
                                failed = workspace.trip(record.id) != record
                            } catch { failed = true }
                        }
                        .toolbar { Button(tripText("chat.back", "Keep editing")) { reviewing = nil } }
                    }
                }
            }
        }
    }

    private func current(_ workspace: TripWorkspace, _ session: String) -> Bool {
        store.isTranscriptAccountCurrent && workspace.scope == TripWorkspace.currentScope &&
        tripSession == session && !store.isWorking && store.entries.contains { $0.id == message }
    }
}

extension ChatTrip: Identifiable {
    var id: String { revision }
}

struct TripQuestion: Identifiable {
    let id = UUID()
    let focus: TripChatFocus
    let heading: String
    let detail: String
    let suggestions: [String]
    let scope: TravelScope

    @MainActor init(record: TripRecord, day: TripDay, stops: [TripStop] = [], detail: String = "") {
        scope = TripWorkspace.currentScope
        focus = TripChatFocus(tripID: record.id, version: record.version, date: day.date, stopIDs: stops.map(\.id))
        heading = [day.city.name, day.date, stops.map { $0.time + " " + $0.title }.joined(separator: " → ")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        self.detail = detail
        if stops.count == 1, let stop = stops.first {
            var options = [tripText("ask.fit", "Does this fit between the other stops?")]
            if !stop.locked { options.insert(tripText("ask.later", "Move only this stop 15 minutes later."), at: 0) }
            if stop.dayKind == .stay || stop.dayKind == .food {
                options.append(tripText("ask.branch", "What should I verify about this branch before booking?"))
            }
            suggestions = options
        } else if stops.count == 2 {
            suggestions = [tripText("ask.buffer", "Adjust only this leg to leave a 15-minute buffer."),
                           tripText("ask.compare", "Is there time to walk between these stops?")]
        } else {
            suggestions = [tripText("ask.day", "Check this day and propose the smallest useful change."),
                           tripText("ask.slow", "Make this day more relaxed. Keep fixed times.")]
        }
    }
}

private struct TripQuestionKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (TripQuestion) -> Void)? = nil
}
extension EnvironmentValues {
    var presentTripQuestion: (@MainActor @Sendable (TripQuestion) -> Void)? {
        get { self[TripQuestionKey.self] }
        set { self[TripQuestionKey.self] = newValue }
    }
}

struct TripQuestionComposer: View {
    let store: CompanionHomeStore
    let original: TripQuestion
    let active: Bool
    let desktop: Bool
    @Binding var focused: Bool
    let close: () -> Void
    @State private var text = ""
    @State private var sent = false
    @State private var problem = false
    @State private var refreshed: TripQuestion?
    @Environment(\.scenePhase) private var scenePhase

    private var question: TripQuestion { refreshed ?? original }
    private var current: TripRecord? {
        guard question.scope == TripWorkspace.currentScope else { return nil }
        return (try? TripWorkspace.open(scope: question.scope))?.trip(question.focus.tripID)
    }

    // Keep typed follow-ups, but never carry a route estimate or address across revisions.
    private var replacement: TripQuestion? {
        let focus = question.focus
        guard let current, let day = current.plan.days.first(where: { $0.date == focus.date }) else { return nil }
        let stops = day.ordered.filter { focus.stopIDs.contains($0.id) }
        guard stops.count == focus.stopIDs.count else { return nil }
        return TripQuestion(record: current, day: day, stops: stops)
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 9) {
                Image(systemName: "sparkles")
                VStack(alignment: .leading, spacing: 2) {
                    Text(question.heading).font(.footnote.weight(.semibold)).lineLimit(2)
                        .accessibilityIdentifier("trip.ask.scope")
                    if !question.detail.isEmpty {
                        Text(question.detail).font(.caption).lineLimit(3)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityIdentifier("trip.ask.close").accessibilityLabel(tripText("ask.close", "Leave trip chat"))
            }.padding(.leading, 12).background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 14))
                .padding(.horizontal, 12)
            if problem || current?.version != question.focus.version {
                if let replacement {
                    Button {
                        refreshed = replacement
                        sent = false
                        problem = false
                    } label: {
                        Label(tripText("ask.refresh", "Plan changed · Use latest times"), systemImage: "arrow.clockwise")
                            .font(.footnote.bold()).frame(minHeight: 44)
                    }.accessibilityIdentifier("trip.ask.refresh")
                } else {
                    Text(tripText("ask.changed", "The plan changed. Reopen it to select the latest version.")).font(.footnote)
                }
            } else if !sent && !store.isWorking && text.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(question.suggestions.enumerated()), id: \.offset) { index, label in
                            Button(label) { text = label }
                                .font(.footnote).buttonStyle(.bordered).accessibilityIdentifier("trip.ask.idea.\(index)")
                        }
                    }.padding(.horizontal, 12)
                }.scrollIndicators(.hidden)
            }
            CompanionComposer(text: $text, isWorking: store.isWorking, isActive: active, desktop: desktop,
                              onSend: send, onCancel: { store.cancel() }, focusOnAppear: !sent,
                              onFocusChange: { focused = $0 })
        }
    }

    private func send() {
        let question = self.question
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, scenePhase == .active, !words.isEmpty, !store.isWorking else { return }
        guard question.scope == TripWorkspace.currentScope, store.isTranscriptAccountCurrent,
              let workspace = try? TripWorkspace.open(scope: question.scope),
              workspace.trip(question.focus.tripID)?.version == question.focus.version else { problem = true; return }
        let message = [question.heading, question.detail, words].filter { !$0.isEmpty }.joined(separator: "\n")
        let session = store.agentSession
        text = ""
        sent = true
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        Task {
            guard store.agentSession == session, question.scope == TripWorkspace.currentScope else { return }
            await store.sendTrip(message, focus: question.focus)
        }
    }
}
