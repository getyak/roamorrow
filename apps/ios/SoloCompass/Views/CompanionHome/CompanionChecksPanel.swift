import SwiftUI

struct CompanionChecksPanel: View {
    let checks: CompanionChecks
    let store: CompanionHomeStore
    var prompt: String?
    var target: String?
    /// Opened from the guide's "ask for a timely check-in": start on the
    /// sentence the traveler would type, not on an empty task list.
    var compose = false
    @State private var autoDraft = false
    @State private var openedDraft = false
    @Environment(\.dismiss) private var dismiss
    @State private var editing: CompanionCheckRule?
    @State private var reaction: CheckHistory?
    private let push = PushTokenService.shared
    @State private var removing: CompanionCheckRule?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { create("morning") } label: { Label(checkText("morning"), systemImage: "sunrise") }
                    Button { create("evening") } label: { Label(checkText("evening"), systemImage: "moon.stars") }
                    Button { create("journey") } label: { Label(checkText("journey"), systemImage: "figure.walk") }
                    Button { create("custom") } label: { Label(checkText("custom"), systemImage: "plus.circle.fill") }
                        .accessibilityIdentifier("checks.custom")
                } footer: { Text(checkText("intro")) }
                #if !targetEnvironment(macCatalyst)
                Section {
                    Toggle(checkText("remote"), isOn: Binding(get: { push.checkNotificationsEnabled }, set: { value in
                        busy = true
                        Task { await push.setCheckNotifications(value); busy = false }
                    }))
                    .accessibilityIdentifier("checks.push")
                    if push.checkDelivery == .leaseExpired || push.checkDelivery == .noDevice {
                        Button(checkText("remoteRenew")) {
                            busy = true
                            Task { await push.renewCheckDelivery(); busy = false }
                        }
                        .accessibilityIdentifier("checks.renew")
                    }
                    if let attempt = push.serverCheckDelivery?.lastAlert, attempt.reason != "queued" {
                        Text(checkText("lastAlert") + checkDeliveryReasonText(attempt.reason))
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("checks.lastAlert")
                    }
                } footer: { Text(checkText(pushStatus)) }
                #endif
                if let until = checks.items.compactMap(\.mutedUntil).filter({ $0 > .now }).max() {
                    Section {
                        Button(checkText("unmute")) {
                            busy = true
                            error = nil
                            Task {
                                defer { busy = false }
                                do { try await checks.unmute(store) }
                                catch { self.error = error.localizedDescription; await checks.refresh(store) }
                            }
                        }
                        .accessibilityIdentifier("checks.unmute")
                    } header: { Text(checkText("mutedToday")) } footer: {
                        Text(String(format: checkText("mutedUntil"), until.formatted(date: .omitted, time: .shortened)))
                    }
                }
                Section(checkText("tasks")) {
                    if let problem = error ?? checks.failure {
                        Text(problem).foregroundStyle(.red)
                        Button(checkText("retry")) { error = nil; Task { await checks.refresh(store) } }
                    } else if checks.items.isEmpty { Text(checkText("empty")).foregroundStyle(.secondary) }
                    ForEach(checks.items) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            Button { editing = item.rule } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(item.rule.goal).font(.headline).foregroundStyle(.primary)
                                    if let date = item.next {
                                        Label(date.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                                    }
                                    if let status = item.last { Text(checkText(status)) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                            HStack {
                                if !item.rule.enabled && item.rule.mode == "once" && (item.rule.at ?? .distantPast) <= .now {
                                    Button(checkText("reschedule")) { editing = item.rule }
                                } else {
                                    Button(checkText(item.rule.enabled ? "pause" : "resume")) { update(item.rule, delete: false) }
                                }
                                Spacer()
                                Button(checkText("delete"), role: .destructive) { removing = item.rule }
                            }
                        }.font(.subheadline).padding(.vertical, 5).buttonStyle(.borderless)
                    }
                }
                if !checks.history.isEmpty {
                    Section {
                        ForEach(checks.history) { message in
                            Button { reaction = message } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(message.text).foregroundStyle(.primary).lineLimit(3)
                                    HStack {
                                        Text(message.at, style: .date)
                                        Text(message.at, style: .time)
                                        Spacer()
                                        Text(checkText(message.feedback?.choice ?? "react"))
                                    }.font(.caption)
                                }
                            }
                        }
                    } header: { Text(checkText("feedback")) } footer: { Text(checkText("learn")) }
                }
            }
            .disabled(busy)
            .navigationTitle(checkText("title"))
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(checkText("close")) { dismiss() } } }
            .refreshable { await checks.refresh(store) }
            .task {
                await checks.refresh(store)
                await push.refreshCheckDelivery()
                guard !openedDraft else { return }
                if let target {
                    // An alert tap names one task. A task that no longer exists
                    // is reported instead of silently opening an empty list.
                    openedDraft = true
                    guard let rule = checks.items.first(where: { $0.id == target.lowercased() })?.rule else {
                        error = checkText("missing")
                        autoDraft = false
                        return
                    }
                    editing = rule
                } else if let prompt, !prompt.isEmpty {
                    openedDraft = true
                    autoDraft = true
                    create("custom")
                } else if compose {
                    openedDraft = true
                    create("custom")
                }
            }
            .sheet(item: $reaction) { message in
                CheckReactionEditor(message: message, choice: message.feedback?.choice ?? "",
                                    note: message.feedback?.note ?? "") { feedback in
                    try await checks.react(message.id, feedback: feedback, store: store)
                }
            }
            .sheet(item: $editing, onDismiss: { autoDraft = false }) { rule in
                CheckEditor(checks: checks, store: store, rule: rule,
                            island: checks.activeIsland == rule.id,
                            request: autoDraft ? prompt ?? "" : (rule.revision == 0 && rule.goal.isEmpty ? store.composerDraft : ""), autoDraft: autoDraft)
            }
            .confirmationDialog(checkText("confirmDelete"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { rule in
                Button(checkText("delete"), role: .destructive) { update(rule, delete: true) }
            }
        }
    }

    private var pushStatus: String {
        switch push.checkDelivery {
        case .ready: return "remoteReady"
        case .denied: return "permission"
        case .unavailable: return push.checkNotificationsEnabled ? "remoteUnavailable" : "revokeFailed"
        case .waitingForDevice: return "remoteWaiting"
        case .off: return "remoteInfo"
        case .noDevice: return "remoteNoDevice"
        case .leaseExpired: return "remoteExpired"
        case .senderUnavailable: return "remoteSenderOff"
        }
    }

    private func create(_ preset: String) {
        var rule = CompanionCheckRule(conversation: store.conversationID.lowercased())
        if preset == "evening" { rule.clock = "21:00" }
        if preset == "journey" { rule.mode = "journey" }
        if preset != "custom" { rule.goal = checkText(preset + "Goal") }
        editing = rule
    }

    private func update(_ input: CompanionCheckRule, delete: Bool) {
        var rule = input
        rule.enabled.toggle()
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await checks.save(rule, island: checks.activeIsland == rule.id, store: store, deleting: delete) }
            catch { self.error = error.localizedDescription; await checks.refresh(store) }
        }
    }
}

private struct CheckEditor: View {
    let checks: CompanionChecks
    let store: CompanionHomeStore
    @State var rule: CompanionCheckRule
    @State var island: Bool
    @State var request: String
    @State var autoDraft: Bool
    @State private var busy = false
    @State private var problem: String?
    @State private var previewed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(checkText("example"), text: $request, axis: .vertical)
                        .lineLimit(2...6).accessibilityIdentifier("checks.request")
                    Button { perform(preview: true) } label: {
                        Label(checkText(rule.revision == 0 ? "plan" : "modify"), systemImage: "sparkles")
                    }.disabled(request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if previewed { Text(checkText("preview")).foregroundStyle(.secondary) }
                } footer: { Text(checkText("approval")) }
                timing
                Section {
                    TextField(checkText("goal"), text: $rule.goal, axis: .vertical)
                        .lineLimit(2...8).accessibilityIdentifier("checks.goal")
                    if rule.mode == "once" { Toggle(checkText("fixed"), isOn: $rule.reminder) }
                    if !rule.reminder {
                        Toggle(checkText("calendar"), isOn: $rule.calendar)
                        Toggle(checkText("routes"), isOn: $rule.routes)
                        Toggle(checkText("travelTime"), isOn: Binding(get: { rule.travelTime == true }, set: { rule.travelTime = $0 ? true : nil }))
                        Toggle(checkText("web"), isOn: Binding(get: { rule.web == true }, set: { rule.web = $0 ? true : nil }))
                        if rule.mode == "journey" {
                            Toggle(checkText("nearby"), isOn: $rule.nearby)
                            Toggle(checkText("regions"), isOn: Binding(get: { rule.regions == true }, set: { rule.regions = $0 }))
                                .accessibilityIdentifier("checks.regions")
                            if rule.regions == true { Text(checkText("regionInfo")).font(.footnote).foregroundStyle(.secondary) }
                        }
                    }
                    Toggle(checkText("allow"), isOn: $rule.notify)
                    #if !targetEnvironment(macCatalyst)
                    if LiveActivityService.shared.isEnabled { Toggle(checkText("island"), isOn: $island) }
                    #endif
                } footer: {
                    Text(checkText(rule.reminder ? "delivery" : "privacy"))
                }
                if let problem { Text(problem).foregroundStyle(.red) }
                if busy { ProgressView() }
            }
            .disabled(busy)
            .task { if autoDraft { autoDraft = false; perform(preview: true) } }
            .navigationTitle(checkText(rule.revision == 0 ? "new" : "edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(checkText("cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(checkText("save")) { perform(preview: false) }
                        .disabled(busy || rule.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("checks.save")
                }
            }
        }
    }

    private var timing: some View {
        Section {
            Picker(checkText("frequency"), selection: $rule.mode) {
                ForEach(["once", "daily", "interval", "journey"], id: \.self) { mode in Text(checkText(mode)).tag(mode) }
            }.onChange(of: rule.mode) { _, mode in
                if mode != "once" { rule.at = nil; rule.reminder = false }
                else if rule.at == nil { rule.at = Date.now.addingTimeInterval(3600) }
                if mode == "interval" && rule.minutes < 1 { rule.minutes = 60 }
            }
            if rule.mode == "daily" {
                DatePicker(checkText("time"), selection: $rule.clockDate, displayedComponents: .hourAndMinute)
                    .environment(\.timeZone, rule.localZone)
            } else if rule.mode == "once" {
                DatePicker(checkText("time"), selection: Binding(get: { rule.at ?? Date.now }, set: { rule.at = $0 }), in: Date.now...)
                    .environment(\.timeZone, rule.localZone)
            } else if rule.mode == "interval" {
                LabeledContent(checkText("minutes")) {
                    TextField("", value: $rule.minutes, format: .number).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                }
            } else { Text(checkText("observation")).font(.footnote) }
            Picker(checkText("zone"), selection: $rule.zone) {
                ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + [rule.zone])).sorted(), id: \.self) { zone in Text(zone).tag(zone) }
            }.pickerStyle(.navigationLink)
        }
    }

    private func perform(preview: Bool) {
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                if preview {
                    rule = try await checks.preview(rule, text: request, store: store)
                    previewed = true
                } else {
                    rule.enabled = true
                    if rule.reminder { rule.calendar = false; rule.routes = false; rule.web = nil; rule.travelTime = nil }
                    if rule.mode != "journey" { rule.nearby = false; rule.regions = false }
                    try await checks.save(rule, island: island, store: store)
                    dismiss()
                }
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct CheckReactionEditor: View {
    let message: CheckHistory
    @State var choice: String
    @State var note: String
    let submit: (CheckFeedback) async throws -> Void
    @State private var error: String?
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section { Text(message.text) } header: { Text(message.at.formatted()) }
                Section {
                    ForEach(["helpful", "bad_time", "late", "less", "mute_today", "done"], id: \.self) { value in
                        Button { choice = value } label: {
                            HStack {
                                Text(checkText(value)).foregroundStyle(.primary)
                                Spacer()
                                if choice == value { Image(systemName: "checkmark") }
                            }
                        }
                        .accessibilityAddTraits(choice == value ? .isSelected : [])
                    }
                    TextField(checkText("note"), text: $note, axis: .vertical)
                        .lineLimit(2...6)
                    if note.unicodeScalars.count > 500 { Text("\(note.unicodeScalars.count) / 500").foregroundStyle(.red) }
                } footer: { Text(checkText("learn")) }
                if message.feedback != nil {
                    Button(checkText("clear"), role: .destructive) { save("clear") }
                }
                if let error { Text(error).foregroundStyle(.red) }
                if busy { ProgressView() }
            }
            .navigationTitle(checkText("react"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(checkText("cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(checkText("save")) { save(choice) }.disabled(choice.isEmpty || note.unicodeScalars.count > 500)
                }
            }
            .disabled(busy)
        }
    }

    private func save(_ value: String) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await submit(CheckFeedback(choice: value, note: value == "clear" ? nil : note))
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
