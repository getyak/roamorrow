import SwiftUI

enum DailyBriefPresentation: Identifiable {
    case overview
    case preview(DailyBriefScheduleDraft, sourceText: String)
    case report(UUID)

    var id: String {
        switch self {
        case .overview: return "overview"
        case .preview(let draft, _): return "preview-\(draft.id)"
        case .report(let id): return "report-\(id)"
        }
    }
}

@MainActor
struct DailyBriefPanel: View {
    private enum Screen: Hashable {
        case schedule(DailyBriefScheduleDraft)
        case generate(DailyBriefScheduleDraft)
        case report(UUID)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var account = EmailAccountService.shared
    @State private var priorOwnerID = EmailAccountService.shared.identity?.userID
    @State private var path: [Screen]
    @State private var schedules: [DailyBriefSchedule] = []
    @State private var reports: [DailyBriefReport] = []
    @State private var hasLoaded = false
    @State private var error: String?

    private let client = DailyBriefClient()
    private let presentation: DailyBriefPresentation
    private let destination: String
    private let canAsk: Bool
    private let onAsk: (String, UInt64) -> Void
    private let onChatScheduleSaved: (String) -> Void

    init(presentation: DailyBriefPresentation, destination: String, canAsk: Bool,
         onAsk: @escaping (String, UInt64) -> Void, onChatScheduleSaved: @escaping (String) -> Void) {
        self.presentation = presentation
        self.destination = destination
        self.canAsk = canAsk
        self.onAsk = onAsk
        self.onChatScheduleSaved = onChatScheduleSaved

        switch presentation {
        case .overview: _path = State(initialValue: [])
        case .preview(let draft, _): _path = State(initialValue: [.schedule(draft)])
        case .report(let id): _path = State(initialValue: [.report(id)])
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            overview
                .navigationTitle(dailyBriefText("title"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(dailyBriefText("close")) { dismiss() }
                    }
                }
                .navigationDestination(for: Screen.self) { screen in
                    switch screen {
                    case .schedule(let draft):
                        DailyBriefEditor(draft: draft, mode: .schedule, client: client,
                            onSaved: { saved in
                                if case .preview(let original, let sourceText) = presentation,
                                   saved.id == original.id { onChatScheduleSaved(sourceText) }
                            }, onGenerated: { _ in }, onDeleted: {
                                if path.last == screen { path.removeLast() }
                            })
                    case .generate(let draft):
                        DailyBriefEditor(draft: draft, mode: .generate, client: client,
                            onSaved: { _ in }, onGenerated: { report in path = [.report(report.id)] },
                            onDeleted: {})
                    case .report(let id):
                        DailyBriefReportScreen(reportID: id, client: client, canAsk: canAsk, onAsk: onAsk)
                    }
                }
        }
        .tint(CompanionHomeStyle.accent)
        .task(id: LoadScope(generation: account.identityGeneration, showsOverview: path.isEmpty)) {
            if path.isEmpty { await load() }
        }
        .onChange(of: account.identityGeneration) { _, _ in
            schedules = []
            reports = []
            hasLoaded = false
            error = nil
            let ownerID = account.identity?.userID
            if priorOwnerID != nil, ownerID != priorOwnerID { path = [] }
            priorOwnerID = ownerID
        }
    }

    private struct LoadScope: Hashable {
        let generation: UInt64
        let showsOverview: Bool
    }

    private var overview: some View {
        List {
            if account.identity == nil {
                dailyBriefSignIn
            } else {
                Section {
                    Button(dailyBriefText("newSchedule"), systemImage: "clock.badge.plus") {
                        path.append(.schedule(.init(destination: destination)))
                    }
                    .accessibilityIdentifier("dailyBrief.newSchedule")
                    Button(dailyBriefText("generate"), systemImage: "doc.text.magnifyingglass") {
                        path.append(.generate(.init(destination: destination)))
                    }
                    .accessibilityIdentifier("dailyBrief.generate")
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        Button(dailyBriefText("retry")) { Task { await load() } }
                    }
                } else if !hasLoaded {
                    ProgressView().frame(maxWidth: .infinity)
                }
                if !schedules.isEmpty {
                    Section(dailyBriefText("schedules")) {
                        ForEach(schedules) { schedule in
                            NavigationLink(value: Screen.schedule(.init(schedule: schedule))) {
                                Label {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(schedule.localTime).font(.headline).monospacedDigit()
                                        Text(schedule.destination.isEmpty ? dailyBriefText("noDestination") : schedule.destination)
                                            .font(.subheadline)
                                        Text(schedule.timeZone)
                                            .font(.footnote).foregroundStyle(.secondary)
                                        if !schedule.enabled {
                                            Text(dailyBriefText("paused")).font(.footnote.weight(.medium))
                                                .foregroundStyle(CompanionHomeStyle.issue)
                                        }
                                    }
                                } icon: {
                                    Image(systemName: schedule.enabled ? "clock" : "pause.circle")
                                        .foregroundStyle(schedule.enabled ? CompanionHomeStyle.accent : CompanionHomeStyle.issue)
                                        .accessibilityHidden(true)
                                }
                                .padding(.vertical, 3)
                                .accessibilityElement(children: .combine)
                            }
                            .accessibilityIdentifier("dailyBrief.schedule")
                        }
                    }
                }
                if !reports.isEmpty {
                    Section(dailyBriefText("history")) {
                        ForEach(reports) { report in
                            NavigationLink(value: Screen.report(report.id)) {
                                Label {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(report.destination.isEmpty ? report.timeZone : report.destination)
                                            .font(.headline)
                                        Text(report.localDate)
                                            .font(.subheadline).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "doc.text")
                                        .foregroundStyle(CompanionHomeStyle.accent)
                                        .accessibilityHidden(true)
                                }
                                .padding(.vertical, 3)
                                .accessibilityElement(children: .combine)
                            }
                            .accessibilityIdentifier("dailyBrief.historyReport")
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(CompanionHomeStyle.paper)
        .refreshable { await load() }
    }

    private func load() async {
        guard account.identity != nil else { return }
        let generation = account.identityGeneration
        error = nil
        do {
            let capabilities = try await client.capabilities()
            guard capabilities.available else { throw DailyBriefClient.Failure.unavailable }
            let schedules = try await client.schedules()
            let reports = try await client.reports()
            guard !Task.isCancelled, generation == account.identityGeneration else { return }
            self.schedules = schedules
            self.reports = reports
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            guard generation == account.identityGeneration else { return }
            self.error = error.localizedDescription
        }
    }
}

@MainActor
private struct DailyBriefEditor: View {
    enum Mode {
        case schedule, generate
    }

    @State private var account = EmailAccountService.shared
    @State private var pushService = PushTokenService.shared
    @State private var draft: DailyBriefScheduleDraft
    @State private var capabilities: DailyBriefCapabilities?
    @State private var requestID = UUID()
    @State private var lastRequestedDraft: DailyBriefScheduleDraft?
    @State private var receipt: DailyBriefSchedule?
    @State private var working = false
    @State private var confirmDeletion = false
    @State private var error: String?

    let mode: Mode
    let client: DailyBriefClient
    let onSaved: (DailyBriefSchedule) -> Void
    let onGenerated: (DailyBriefReport) -> Void
    let onDeleted: () -> Void

    init(draft: DailyBriefScheduleDraft, mode: Mode, client: DailyBriefClient,
         onSaved: @escaping (DailyBriefSchedule) -> Void,
         onGenerated: @escaping (DailyBriefReport) -> Void,
         onDeleted: @escaping () -> Void) {
        _draft = State(initialValue: draft)
        self.mode = mode
        self.client = client
        self.onSaved = onSaved
        self.onGenerated = onGenerated
        self.onDeleted = onDeleted
    }

    var body: some View {
        Form {
            if account.identity == nil { dailyBriefSignIn }
            if mode == .schedule { scheduleFields }
            reportFields
            if mode == .schedule { reminderFields }
            if let receipt, draft == DailyBriefScheduleDraft(schedule: receipt) { confirmation(receipt) }
            Section {
                Button(dailyBriefText(mode == .generate ? "generate" : "confirm")) {
                    Task { await submit() }
                }
                .disabled(working || capabilities?.available != true || destinationTooLong ||
                          receipt.map { DailyBriefScheduleDraft(schedule: $0) == draft } == true)
                .accessibilityIdentifier("dailyBrief.confirm")
                if working { ProgressView() }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                    if capabilities?.available != true && account.identity != nil {
                        Button(dailyBriefText("retry")) { Task { await loadCapabilities() } }
                    }
                }
            }
            if mode == .schedule, draft.expectedRevision > 0 {
                Section {
                    Button(dailyBriefText("delete"), role: .destructive) { confirmDeletion = true }
                        .disabled(working || capabilities?.available != true)
                        .accessibilityIdentifier("dailyBrief.delete")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(CompanionHomeStyle.paper)
        .navigationTitle(dailyBriefText(mode == .generate ? "generate" : "preview"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(dailyBriefText("deleteTitle"), isPresented: $confirmDeletion, titleVisibility: .visible) {
            Button(dailyBriefText("delete"), role: .destructive) { Task { await delete() } }
        } message: {
            Text(dailyBriefText("deleteDetail"))
        }
        .task(id: account.identityGeneration) {
            capabilities = nil
            receipt = nil
            await loadCapabilities()
        }
    }

    private var scheduleFields: some View {
        Section(dailyBriefText("schedule")) {
            Picker(dailyBriefText("hour"), selection: wallClock(index: 0)) {
                ForEach(0..<24) { value in Text(verbatim: String(format: "%02d", value)).tag(value) }
            }
            .accessibilityIdentifier("dailyBrief.hour")
            Picker(dailyBriefText("minute"), selection: wallClock(index: 1)) {
                ForEach(0..<60) { value in Text(verbatim: String(format: "%02d", value)).tag(value) }
            }
            .accessibilityIdentifier("dailyBrief.minute")
            Toggle(dailyBriefText("enabled"), isOn: $draft.enabled)
                .accessibilityIdentifier("dailyBrief.enabled")
        }
        .disabled(working)
    }

    private var destinationTooLong: Bool {
        draft.destination.trimmingCharacters(in: .whitespacesAndNewlines).count > 120
    }

    private var reportFields: some View {
        Section {
            Picker(dailyBriefText("timeZone"), selection: $draft.timeZone) {
                ForEach(timeZones, id: \.self) { zone in Text(verbatim: zone).tag(zone) }
            }
            .pickerStyle(.navigationLink)
            .accessibilityIdentifier("dailyBrief.timeZone")
            TextField(dailyBriefText("destination"), text: $draft.destination)
                .textContentType(.addressCity)
                .accessibilityIdentifier("dailyBrief.destination")
            if destinationTooLong {
                Label(dailyBriefText("destinationTooLong"), systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(CompanionHomeStyle.issue)
            }
            Toggle(dailyBriefText("includeFootprints"), isOn: $draft.includeFootprints)
                .accessibilityIdentifier("dailyBrief.includeFootprints")
        } header: {
            Text(dailyBriefText("content"))
        } footer: {
            Text(dailyBriefText("sourceExplanation"))
        }
        .disabled(working)
    }

    private var reminderFields: some View {
        Section {
            Toggle(dailyBriefText("notifications"), isOn: $draft.notify)
                .disabled(capabilities?.push == false && !draft.notify)
                .accessibilityIdentifier("dailyBrief.notify")
            if draft.notify, capabilities?.push == true, draft.expectedRevision > 0,
               pushService.dailyBriefDelivery != .ready {
                Button(dailyBriefText("enableOnDevice")) {
                    Task { await pushService.enableDailyBriefNotifications() }
                }
                .disabled(pushService.dailyBriefDelivery == .waitingForDevice)
            }
        } footer: {
            if draft.notify || capabilities?.push == false { Text(deliveryMessage) }
        }
        .disabled(working)
    }

    private func confirmation(_ schedule: DailyBriefSchedule) -> some View {
        Section {
            Label(dailyBriefText(schedule.enabled ? "saved" : "paused"), systemImage: "checkmark.circle")
                .accessibilityIdentifier("dailyBrief.saved")
            if let next = schedule.nextRunAt {
                Text(dailyBriefText("nextRun") + " " + dailyBriefDate(next, timeZone: schedule.timeZone))
                    .accessibilityIdentifier("dailyBrief.nextRun")
            }
        }
    }

    private var deliveryMessage: String {
        guard capabilities?.push == true else { return dailyBriefText("pushUnavailable") }
        switch pushService.dailyBriefDelivery {
        case .off: return dailyBriefText("pushOff")
        case .waitingForDevice: return dailyBriefText("pushPending")
        case .ready: return dailyBriefText("pushRegistered")
        case .denied: return dailyBriefText("pushDenied")
        case .unavailable: return dailyBriefText("pushRegistrationUnavailable")
        case .noDevice, .leaseExpired, .senderUnavailable:
            // Only the check registration ever reports these, so the brief
            // cannot be in them. If it somehow is, registration is not working.
            return dailyBriefText("pushRegistrationUnavailable")
        }
    }

    private var timeZones: [String] {
        Array(Set(TimeZone.knownTimeZoneIdentifiers + [draft.timeZone, "UTC"])).sorted()
    }

    private func wallClock(index: Int) -> Binding<Int> {
        Binding {
            let parts = draft.localTime.split(separator: ":").map { Int($0) ?? 0 }
            return parts.indices.contains(index) ? parts[index] : 0
        } set: { value in
            let parts = draft.localTime.split(separator: ":").map { Int($0) ?? 0 }
            let hour = index == 0 ? value : parts.first ?? 9
            let minute = index == 1 ? value : parts.last ?? 0
            draft.localTime = String(format: "%02d:%02d", hour, minute)
        }
    }

    private func loadCapabilities() async {
        guard account.identity != nil else { return }
        let generation = account.identityGeneration
        error = nil
        do {
            let result = try await client.capabilities()
            guard !Task.isCancelled, generation == account.identityGeneration else { return }
            capabilities = result
            if !result.available { error = dailyBriefText("unavailable") }
        } catch is CancellationError {
            return
        } catch {
            if generation == account.identityGeneration { self.error = error.localizedDescription }
        }
    }

    private func submit() async {
        guard !working else { return }
        let generation = account.identityGeneration
        working = true
        error = nil
        defer { working = false }
        do {
            var submitted = draft
            submitted.destination = submitted.destination.trimmingCharacters(in: .whitespacesAndNewlines)
            switch mode {
            case .schedule:
                let saved = try await client.save(submitted)
                guard generation == account.identityGeneration else { return }
                draft = .init(schedule: saved)
                receipt = saved
                onSaved(saved)
                if saved.notify, saved.enabled, capabilities?.push == true, pushService.dailyBriefDelivery == .off {
                    await pushService.enableDailyBriefNotifications()
                }
            case .generate:
                if lastRequestedDraft != submitted {
                    lastRequestedDraft = submitted
                    requestID = UUID()
                }
                let report = try await client.generate(requestID: requestID, options: submitted)
                guard generation == account.identityGeneration else { return }
                onGenerated(report)
            }
        } catch is CancellationError {
            return
        } catch {
            if generation == account.identityGeneration { self.error = error.localizedDescription }
        }
    }

    private func delete() async {
        guard !working else { return }
        let generation = account.identityGeneration
        working = true
        error = nil
        defer { working = false }
        do {
            try await client.delete(draft)
            if generation == account.identityGeneration { onDeleted() }
        } catch is CancellationError {
            return
        } catch {
            if generation == account.identityGeneration { self.error = error.localizedDescription }
        }
    }
}

@MainActor
private struct DailyBriefReportScreen: View {
    @State private var account = EmailAccountService.shared
    @State private var report: DailyBriefReport?
    @State private var reportGeneration: UInt64?
    @State private var error: String?

    let reportID: UUID
    let client: DailyBriefClient
    let canAsk: Bool
    let onAsk: (String, UInt64) -> Void

    // A saved report is opened from history, possibly long after another
    // conversation. Match the language of the panel that opened it.
    var body: some View {
        List {
            if account.identity == nil {
                dailyBriefSignIn
            } else if let report, let reportGeneration, reportGeneration == account.identityGeneration {
                DailyBriefReportSections(report: report, canAsk: canAsk) { prompt in
                    onAsk(prompt, reportGeneration)
                }
            } else if let error {
                Text(error).foregroundStyle(.secondary)
                Button(dailyBriefText("retry")) { Task { await load() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(dailyBriefText("title"))
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(CompanionHomeStyle.paper)
        .accessibilityIdentifier("dailyBrief.report")
        .task(id: account.identityGeneration) { await load() }
    }

    private func load() async {
        report = nil
        reportGeneration = nil
        error = nil
        guard account.identity != nil else { return }
        let generation = account.identityGeneration
        do {
            let result = try await client.report(reportID)
            if generation == account.identityGeneration {
                report = result
                reportGeneration = generation
            }
        } catch is CancellationError {
            return
        } catch {
            if generation == account.identityGeneration { self.error = error.localizedDescription }
        }
    }
}

struct DailyBriefReportSections: View {
    let report: DailyBriefReport
    let canAsk: Bool
    let onAsk: (String) -> Void

    var body: some View {
        let omitted = report.content.missing.contains("footprints_opt_out")
        let suggestions = report.additionalSuggestions
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(report.localDate + "  ·  " + report.timeZone, systemImage: "sunrise")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                if !report.destination.isEmpty {
                    Text(report.destination)
                        .font(.system(.title, design: .serif, weight: .medium))
                        .foregroundStyle(CompanionHomeStyle.ink)
                        .accessibilityAddTraits(.isHeader)
                }
            }
            .padding(.vertical, 8)
            .listRowBackground(CompanionHomeStyle.incoming)
            Button {
                onAsk(report.walkRequest)
            } label: {
                HStack(spacing: 14) {
                    Text(report.walkRequest)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "paperplane.fill").accessibilityHidden(true)
                }
                .frame(minHeight: 44)
            }
            .disabled(!canAsk)
            .accessibilityHint(dailyBriefText("sendWalkRequest"))
            .accessibilityIdentifier("dailyBrief.askWalk")
        } footer: {
            if omitted { Text(dailyBriefText("coverageNotRequested")) }
            if report.content.cafes.isEmpty {
                Text(dailyBriefText(cafeStatusKey(report.content.missing)))
            }
        }
        if !suggestions.isEmpty {
            Section(dailyBriefText("today")) {
                ForEach(Array(suggestions.enumerated()), id: \.offset) { _, suggestion in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(suggestion.text)
                        if let source = suggestion.source, !source.isEmpty {
                            Text(source).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        if !report.content.cafes.isEmpty {
            Section {
                ForEach(report.content.cafes) { cafe in
                    VStack(alignment: .leading, spacing: 6) {
                        if let url = cafe.safeMapsURL {
                            Link(destination: url) {
                                Label(cafe.name, systemImage: "map").font(.headline)
                            }
                        } else {
                            Text(cafe.name).font(.headline)
                        }
                        if let address = cafe.address, !address.isEmpty { Text(address).font(.subheadline) }
                        if let attribution = cafe.attributionURL.flatMap(DailyBriefReport.Cafe.safeMapsURL) {
                            Link(destination: attribution) {
                                Label(cafe.source, systemImage: "arrow.up.right")
                                    .font(.footnote)
                            }
                        } else {
                            Text(cafe.source).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 4)
                }
            } header: {
                Text(dailyBriefText("cafes"))
            } footer: {
                Text(dailyBriefText("checkHours"))
            }
        }
        if !omitted {
            Section(dailyBriefText("yesterday") + " " + report.content.yesterday.date) {
                ForEach(report.content.footprintCoverageKeys, id: \.self) { key in
                    Text(dailyBriefText(key)).font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(Array(report.content.yesterday.visits.enumerated()), id: \.offset) { _, visit in
                    visitRow(visit, timeZone: report.timeZone)
                }
            }
        }
    }

    private func visitRow(_ visit: DailyBriefReport.Visit, timeZone: String) -> some View {
        let labels = [visit.city, visit.district].compactMap { $0 }.filter { !$0.isEmpty }
        return VStack(alignment: .leading, spacing: 4) {
            Text(labels.isEmpty ? dailyBriefText("unnamedVisit") : labels.joined(separator: " · "))
            if let started = visit.startedAt {
                let locale = LanguageService.shared.effectiveLocale
                let times = [started, visit.endedAt].compactMap { $0 }
                    .map { dailyBriefDate($0, timeZone: timeZone, locale: locale) }
                Text(times.joined(separator: " – ") + " · " + dailyBriefText("estimated"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func cafeStatusKey(_ missing: [String]) -> String {
        if missing.contains("cafe_provider_unavailable") { return "cafeSourceUnavailable" }
        if missing.contains("destination_not_selected") { return "cafeNeedsDestination" }
        if missing.contains("destination_ambiguous") || missing.contains("destination_unmatched") {
            return "cafeDestinationNeedsDetail"
        }
        return "noCafes"
    }
}

@MainActor
private var dailyBriefSignIn: some View {
    Section {
        NavigationLink {
            AccountSetupView(isSettings: true)
        } label: {
            Label(dailyBriefText("signInAction"), systemImage: "person.crop.circle")
        }
    } footer: {
        Text(dailyBriefText("signIn"))
    }
}

private func dailyBriefDate(_ value: String, timeZone: String, locale: Locale = .current) -> String {
    let iso = ISO8601DateFormatter()
    iso.formatOptions.insert(.withFractionalSeconds)
    var date = iso.date(from: value)
    if date == nil {
        iso.formatOptions.remove(.withFractionalSeconds)
        date = iso.date(from: value)
    }
    guard let date, let zone = TimeZone(identifier: timeZone) else { return value }
    let formatter = DateFormatter()
    formatter.locale = locale
    formatter.timeZone = zone
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}
