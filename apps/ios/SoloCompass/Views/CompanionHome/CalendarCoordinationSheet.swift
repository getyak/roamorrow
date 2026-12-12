import SwiftUI

enum CalendarCoordinationPresentation {
    case overview
    case draft(sourceText: String, address: String?)
    case request(String)

    var id: String {
        switch self {
        case .overview: "coordination"
        case .draft: "coordination-draft"
        case .request(let id): id
        }
    }
}

@MainActor
struct CalendarCoordinationSheet: View {
    let onCreated: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var api: CalendarCoordinationClient
    @State private var requestID: String?
    @State private var status: CalendarCoordinationStatus?
    @State private var address: CalendarCoordinationClient.Address?
    @State private var approval: CalendarCoordinationClient.Approval?
    @State private var hasRead = false
    @State private var hasWrite = false
    @State private var hasAgent = false
    @State private var agentRequest: CalendarCoordinationStatus?
    @State private var busy = false
    @State private var issue: String?
    @State private var editingRequest: Bool
    @State private var settings = false
    @State private var showingRevoke = false
    @State private var peerAddress = ""
    @State private var start: Date
    @State private var end: Date
    @State private var revision: UInt64 = 0
    private let zone: TimeZone

    init(_ presentation: CalendarCoordinationPresentation, onCreated: @escaping () -> Void = {}) {
        self.onCreated = onCreated
        let zone = TimeZone.current
        let window = CalendarCoordinationRange.followingWeek(zone: zone)
        self.zone = zone
        _api = State(initialValue: CalendarCoordinationClient())
        _start = State(initialValue: window.start)
        _end = State(initialValue: window.end)
        switch presentation {
        case .overview: _editingRequest = State(initialValue: false)
        case .draft(_, let address):
            _editingRequest = State(initialValue: true)
            _peerAddress = State(initialValue: address ?? "")
        case .request(let id):
            _requestID = State(initialValue: id)
            _editingRequest = State(initialValue: false)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if !api.isCurrent {
                    Section {
                        Text(calendarCoordinationText("signIn"))
                        Button(calendarCoordinationText("account")) { settings = true }
                    }
                } else if let status, status.id == requestID {
                    requestSections(status)
                } else if requestID == nil {
                    if let pending = api.pendingDraft {
                        Section {
                            Button(calendarCoordinationText("retryCreate")) {
                                createRequest(address: pending.address, range: pending.range)
                            }.disabled(busy)
                        }
                    } else if editingRequest {
                        createSection
                    } else {
                        overviewSections
                    }
                }
                if busy { ProgressView() }
                if let issue {
                    Section {
                        Text(issue).foregroundStyle(.secondary)
                        if requestID != nil && status == nil {
                            Button(calendarCoordinationText("refresh")) { run { try await reloadCurrent() } }
                        }
                    }
                } else if requestID != nil && status == nil && api.isCurrent && !busy {
                    ProgressView()
                }
            }
            .navigationTitle(calendarCoordinationText("title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(companionText("companion.common.done", "完成")) { dismiss() }
                }
                if requestID != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(calendarCoordinationText("overview")) {
                            status = nil
                            requestID = nil
                            editingRequest = false
                            issue = nil
                        }.disabled(busy)
                    }
                }
            }
            .sheet(isPresented: $settings, onDismiss: { run { try await reloadCurrent() } }) {
                AccountSetupView(isSettings: true)
            }
            .sheet(item: $agentRequest) { item in
                CalendarCoordinationAgentSheet(requestID: item.id, api: api)
            }
            .sheet(item: $approval) { item in
                approvalSheet(item)
                    .interactiveDismissDisabled(busy)
            }
            .confirmationDialog(calendarCoordinationText("revokePrompt"), isPresented: $showingRevoke, titleVisibility: .visible) {
                Button(calendarCoordinationText("revoke"), role: .destructive) {
                    guard let id = status?.id else { return }
                    run { status = try await api.revoke(id) }
                }
            }
        }
        .task(id: requestID) {
            guard let id = requestID, api.isCurrent else { return }
            for attempt in 0..<6 {
                do {
                    if attempt > 0 { try await Task.sleep(for: .seconds(12)) }
                    guard scenePhase == .active, requestID == id, !busy else { continue }
                    let before = revision
                    let value = try await api.status(id)
                    guard !Task.isCancelled, before == revision, requestID == id else { continue }
                    status = value
                    issue = nil
                    if attempt == 0 {
                        let capabilities = try await api.capabilities()
                        guard !Task.isCancelled, before == revision, requestID == id else { continue }
                        hasRead = capabilities.read
                        hasWrite = capabilities.write
                        hasAgent = capabilities.agent
                    }
                    if value.bothBooked || value.state == .expired || value.state == .revoked { return }
                } catch {
                    if !Task.isCancelled, requestID == id, status == nil {
                        issue = message(for: error)
                    }
                    return
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, api.isCurrent, requestID != nil, !busy {
                run { try await reloadCurrent() }
            }
        }
    }

    private var overviewSections: some View {
        Group {
            Section {
                Button(calendarCoordinationText("new"), systemImage: "calendar.badge.plus") { editingRequest = true }
                    .accessibilityIdentifier("calendarCoordination.new")
                if let id = api.lastRequestID {
                    Button(calendarCoordinationText("resume"), systemImage: "clock.arrow.circlepath") { requestID = id }
                }
            }
            Section {
                if let address, let expiresAt = TravelIdentity.instant(address.expiresAt), expiresAt > Date() {
                    ShareLink(item: address.address) {
                        Label(calendarCoordinationText("shareAddress"), systemImage: "square.and.arrow.up")
                    }.accessibilityIdentifier("calendarCoordination.shareAddress")
                    Text(expiresAt, format: .dateTime.month().day().hour().minute())
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Button(calendarCoordinationText("getAddress"), systemImage: "person.crop.circle.badge.plus") {
                        run { address = try await api.address() }
                    }.accessibilityIdentifier("calendarCoordination.getAddress")
                }
            } footer: {
                Text(calendarCoordinationText("addressHelp"))
            }
        }.disabled(busy)
    }

    private var invalidRange: Bool {
        let duration = end.timeIntervalSince(start)
        return duration < 1_800 || duration > 14 * 86_400 || start > Date().addingTimeInterval(14 * 86_400)
    }

    private var createSection: some View {
        Group {
            Section(calendarCoordinationText("peerAddress")) {
                TextField(calendarCoordinationText("pasteAddress"), text: $peerAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("calendarCoordination.peerAddress")
                if !trimmedAddress.isEmpty && !CalendarCoordinationLink.isAddress(trimmedAddress) {
                    Label(calendarCoordinationText("invalidAddress"), systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(CompanionHomeStyle.issue)
                }
            }
            Section {
                DatePicker(calendarCoordinationText("start"), selection: $start)
                DatePicker(calendarCoordinationText("end"), selection: $end)
                Label(zone.identifier, systemImage: "globe").font(.footnote).foregroundStyle(.secondary)
                if invalidRange {
                    Label(calendarCoordinationText("invalidRange"), systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(CompanionHomeStyle.issue)
                }
            } header: {
                Text(calendarCoordinationText("range"))
            } footer: {
                Text(calendarCoordinationText("rangeHelp"))
            }
            Section {
                Button(calendarCoordinationText("create")) {
                    createRequest(address: trimmedAddress, range: .init(start: start, end: end, zone: zone))
                }
                    .disabled(!CalendarCoordinationLink.isAddress(trimmedAddress) || invalidRange)
                    .accessibilityIdentifier("calendarCoordination.create")
                Button(calendarCoordinationText("overview")) { editingRequest = false }
            }
        }.disabled(busy)
    }

    @ViewBuilder
    private func requestSections(_ value: CalendarCoordinationStatus) -> some View {
        Section {
            if let interval = value.slot?.interval {
                Label(calendarCoordinationText("slotFound"), systemImage: "calendar.badge.clock")
                    .font(.headline)
                Text(interval.start..<interval.end, format: intervalFormat(value.range.timezone))
                Text(value.range.timezone).font(.footnote).foregroundStyle(.secondary)
            } else {
                Text(calendarCoordinationText("state." + value.state.rawValue))
                    .font(.headline)
                if let interval = value.range.interval, value.state != .revoked {
                    Text(interval.start..<interval.end, format: intervalFormat(value.range.timezone))
                    Text(value.range.timezone).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        Section(calendarCoordinationText("booking")) {
            LabeledContent(calendarCoordinationText("mine"), value: calendarCoordinationText("booking." + value.yourBooking.rawValue))
            LabeledContent(calendarCoordinationText("peer"), value: calendarCoordinationText("booking." + value.peerBooking.rawValue))
            if value.bothBooked {
                Label(calendarCoordinationText("bothBooked"), systemImage: "checkmark.circle")
            }
        }
        Section {
            if value.state != .expired && value.state != .revoked && !value.bothBooked {
                if value.organizer, let url = CalendarCoordinationLink.requestURL(value.id) {
                    ShareLink(item: url) {
                        Label(calendarCoordinationText("shareInvite"), systemImage: "square.and.arrow.up")
                    }.accessibilityIdentifier("calendarCoordination.shareInvite")
                }
                if !hasRead {
                    Button(calendarCoordinationText("connectRead")) {
                        run { try await api.connectGoogle(write: false); try await reloadCurrent() }
                    }
                    Button(calendarCoordinationText("account")) { settings = true }
                } else if value.state == .awaitingYourAvailability || value.state == .refreshRequired {
                    Button(calendarCoordinationText(value.state == .refreshRequired ? "renew" : "shareBusy")) {
                        run { status = try await api.share(value.id) }
                    }.accessibilityIdentifier("calendarCoordination.shareBusy")
                }
                if value.state == .slotFound && value.yourBooking != .booked {
                    if hasWrite {
                        Button(calendarCoordinationText("previewWrite")) { run { approval = try await api.preview(value) } }
                            .accessibilityIdentifier("calendarCoordination.preview")
                    } else {
                        Button(calendarCoordinationText("connectWrite")) {
                            run { try await api.connectGoogle(write: true); try await reloadCurrent() }
                        }
                    }
                }
                Button(calendarCoordinationText("revoke"), role: .destructive) { showingRevoke = true }
            }
            if value.yourBooking == .unverified, value.yourOperationId != nil {
                Button(calendarCoordinationText("recheck")) {
                    run { try await api.reconcile(value); try await reloadCurrent() }
                }
            }
            if hasAgent && value.state != .revoked && value.state != .expired {
                Button(calendarCoordinationText("agent.title"), systemImage: "link") { agentRequest = value }
                    .accessibilityIdentifier("calendarCoordination.agent")
            }
            if value.slot != nil || value.yourBooking == .booked || value.peerBooking == .booked {
                ShareLink(item: handoffText(value)) {
                    Label(calendarCoordinationText("shareResult"), systemImage: "square.and.arrow.up")
                }.accessibilityIdentifier("calendarCoordination.shareResult")
            }
            Button(calendarCoordinationText("refresh"), systemImage: "arrow.clockwise") {
                run { try await reloadCurrent() }
            }.accessibilityIdentifier("calendarCoordination.refresh")
        } footer: {
            if value.state == .awaitingYourAvailability || value.state == .refreshRequired {
                Text(calendarCoordinationText("shareScope"))
                if !value.organizer { Text(calendarCoordinationText("trustedInviter")) }
            }
        }
        .disabled(busy)
    }

    private func approvalSheet(_ item: CalendarCoordinationClient.Approval) -> some View {
        NavigationStack {
            Form {
                Section(calendarCoordinationText("primaryCalendar")) {
                    if let interval = item.slot.interval {
                        Text(interval.start..<interval.end, format: intervalFormat(status?.range.timezone ?? zone.identifier))
                    }
                }
                Section {
                    Button(calendarCoordinationText("confirmWrite")) {
                        run {
                            do {
                                try await api.confirm(item)
                            } catch {
                                approval = nil
                                try? await reloadCurrent()
                                throw error
                            }
                            approval = nil
                            try await reloadCurrent()
                        }
                    }.disabled(busy).accessibilityIdentifier("calendarCoordination.confirm")
                } footer: {
                    Text(calendarCoordinationText("writeScope"))
                }
            }
            .navigationTitle(calendarCoordinationText("previewWrite"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(companionText("companion.common.cancel", "取消")) { approval = nil }.disabled(busy)
                }
            }
        }
    }

    private func handoffText(_ value: CalendarCoordinationStatus) -> String {
        var lines: [String] = []
        if let interval = value.slot?.interval {
            lines.append(intervalFormat(value.range.timezone).format(interval.start..<interval.end) + " (" + value.range.timezone + ")")
        }
        if value.bothBooked { lines.append(calendarCoordinationText("bothBooked")) }
        lines.append(String(format: calendarCoordinationText("handoff.sender"), calendarCoordinationText("booking." + value.yourBooking.rawValue)))
        lines.append(String(format: calendarCoordinationText("handoff.recipient"), calendarCoordinationText("booking." + value.peerBooking.rawValue)))
        if let url = CalendarCoordinationLink.requestURL(value.id) { lines.append(url.absoluteString) }
        return lines.joined(separator: "\n")
    }

    private func intervalFormat(_ identifier: String) -> Date.IntervalFormatStyle {
        .init(date: .abbreviated, time: .shortened, timeZone: TimeZone(identifier: identifier) ?? zone)
    }

    private var trimmedAddress: String { peerAddress.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func createRequest(address: String, range: CalendarCoordinationRange) {
        run {
            status = try await api.create(address: address, range: range)
            requestID = status?.id
            editingRequest = false
            onCreated()
            try await reloadCurrent()
        }
    }

    private func reloadCurrent() async throws {
        guard let id = requestID, api.isCurrent else { return }
        status = try await api.status(id)
        let capabilities = try await api.capabilities()
        hasRead = capabilities.read
        hasWrite = capabilities.write
        hasAgent = capabilities.agent
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, api.isCurrent else { return }
        busy = true
        revision &+= 1
        issue = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch {
                if api.isCurrent, !Task.isCancelled { issue = message(for: error) }
            }
        }
    }

    private func message(for error: Error) -> String {
        switch (error as? TravelGatewayClient.Failure)?.code {
        case "not_found": calendarCoordinationText("error.notFound")
        case "permission_required", "scope_changed": calendarCoordinationText("error.permission")
        case "proposal_expired", "version_conflict": calendarCoordinationText("error.changed")
        case "invalid_arguments": calendarCoordinationText("error.invalid")
        case "operation_uncertain": calendarCoordinationText("booking.unverified")
        default: calendarCoordinationText("error.unavailable")
        }
    }
}

func calendarCoordinationText(_ key: String) -> String {
    NSLocalizedString("calendarCoordination.\(key)", comment: "Calendar coordination")
}
