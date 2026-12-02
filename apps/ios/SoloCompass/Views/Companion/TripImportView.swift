import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct TripImportView: View {
    let workspace: TripWorkspace
    var existing: ImportedTrip? = nil
    var onSaved: ((UUID) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var showingFiles = false
    @State private var files: [URL] = []
    @State private var draft: ImportedTrip?
    @State private var operation: Task<Void, Never>?
    @State private var error: String?

    private var isCurrent: Bool { workspace.scope == TripWorkspace.currentScope }

    var body: some View {
        NavigationStack {
            Group {
                if let draft {
                    TripImportTimeline(trip: draft)
                        .safeAreaInset(edge: .bottom) {
                            Button(action: save) {
                                Label(tripText("import.save", "Save itinerary"), systemImage: "checkmark")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            .padding()
                            .background(.regularMaterial)
                            .accessibilityIdentifier("trip.import.save")
                        }
                } else {
                    selection
                }
            }
            .background(CompanionHomeStyle.paper)
            .navigationTitle(existing == nil ? tripText("import.action", "Import itinerary") : tripText("import.add", "Add files"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(draft == nil ? tripText("close", "Close") : tripText("back", "Back")) {
                        if draft != nil { draft = nil } else { dismiss() }
                    }
                }
            }
            .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    error = nil
                    guard urls.count <= 8 else {
                        error = tripText("import.tooMany", "Choose up to eight files at a time.")
                        return
                    }
                    files = urls
                case .failure:
                    error = tripText("import.chooseError", "Couldn’t open the selected files.")
                }
            }
            .alert(tripText("import.error", "Couldn’t complete import"), isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button(tripText("done", "Done"), role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
        .onChange(of: isCurrent) { _, current in if !current { operation?.cancel(); dismiss() } }
        .onDisappear { operation?.cancel() }
    }

    private var selection: some View {
        List {
            Section {
                Button { showingFiles = true } label: {
                    Label(tripText("import.select", "Choose files"), systemImage: "plus")
                        .frame(minHeight: 44, alignment: .leading)
                }
                .disabled(operation != nil)
                .accessibilityIdentifier("trip.import.chooseFiles")
                ForEach(files, id: \.self) { url in
                    Label(url.lastPathComponent, systemImage: "doc")
                        .lineLimit(2)
                }
            } header: {
                Text(tripText("import.files", "Travel documents"))
            } footer: {
                Text(tripText("import.consent", "Roamorrow sends readable text, or the selected originals when needed, to its AI provider to transcribe this itinerary. You review the result before saving."))
            }
            if !files.isEmpty {
                Section {
                    Button(action: transcribe) {
                        if operation != nil {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(tripText("import.reading", "Transcribing itinerary…"))
                            }
                        } else {
                            Label(tripText("import.transcribe", "Transcribe with Agent"), systemImage: "sparkles")
                        }
                    }
                    .disabled(operation != nil)
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("trip.import.transcribe")
                }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private func transcribe() {
        guard operation == nil, isCurrent, !files.isEmpty else { return }
        guard workspace.scope.isAccount else {
            error = tripText("import.signIn", "Sign in to use Agent transcription.")
            return
        }
        let selection = files
        operation = Task {
            defer { operation = nil }
            do {
                let imported = try await TripImportService.transcribe(selection, using: TravelGatewayClient(), isCurrent: { isCurrent })
                draft = existing?.adding(imported) ?? imported
            } catch is CancellationError {
                return
            } catch TripImportMarkdown.Failure.noReadableFiles {
                self.error = tripText("import.unreadable", "The selected files had no readable content. Try another copy or add a text version.")
            } catch TripImportMarkdown.Failure.noGroundedEvents {
                self.error = tripText("import.noEvents", "The Agent couldn’t find any itinerary entries it could verify in the files.")
            } catch let failure as TravelGatewayClient.Failure where failure.code == "rate_limited" {
                self.error = tripText("import.rateLimited", "The Agent is busy. Try your selected files again in a minute.")
            } catch {
                self.error = tripText("import.retry", "The Agent couldn’t complete this transcription. Your selection is ready to retry.")
            }
        }
    }

    private func save() {
        guard let draft, isCurrent else { return }
        do {
            try workspace.saveImport(draft, baseVersion: existing?.version)
            onSaved?(draft.id)
            dismiss()
        } catch {
            self.error = tripText("import.saveError", "Couldn’t save this itinerary. Reopen it and try again.")
        }
    }
}

@MainActor
struct ImportedTripDetail: View {
    let workspace: TripWorkspace
    let id: UUID

    @Environment(\.dismiss) private var dismiss
    @State private var addition: ImportedTrip?
    @State private var confirmingDelete = false
    @State private var deleteFailed = false

    private var trip: ImportedTrip? {
        guard workspace.scope == TripWorkspace.currentScope else { return nil }
        return workspace.importedTrip(id)
    }

    var body: some View {
        Group {
            if let trip { TripImportTimeline(trip: trip) }
        }
        .background(CompanionHomeStyle.paper)
        .navigationTitle(tripText("import.label", "Imported itinerary"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let trip {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { addition = trip } label: {
                        Label(tripText("import.add", "Add files"), systemImage: "plus")
                    }
                    .accessibilityIdentifier("trip.import.addFiles")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) { confirmingDelete = true } label: {
                            Label(tripText("delete", "Delete trip"), systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .accessibilityLabel(tripText("import.actions", "Itinerary actions"))
                    }
                }
            }
        }
        .sheet(item: $addition) { trip in TripImportView(workspace: workspace, existing: trip) }
        .onChange(of: trip == nil) { _, missing in if missing { dismiss() } }
        .confirmationDialog(tripText("delete.confirm", "Delete this trip?"), isPresented: $confirmingDelete) {
            Button(tripText("delete", "Delete trip"), role: .destructive) {
                guard let trip else { return }
                do { try workspace.deleteImport(id, expectedVersion: trip.version); dismiss() }
                catch { deleteFailed = true }
            }
        }
        .alert(tripText("delete.failed", "Couldn’t delete the trip"), isPresented: $deleteFailed) {
            Button(tripText("done", "Done"), role: .cancel) { }
        }
    }
}

private struct TripImportTimeline: View {
    let trip: ImportedTrip
    @State private var dateID: String?

    var body: some View {
        let days = trip.days
        let day = days.first { $0.id == dateID } ?? days.first
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(trip.title)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                if days.count > 1 {
                    dateSelector(days, selected: day?.id)
                }
                if let day { timeline(day) }
                if trip.skippedRows > 0 || !trip.unreadFiles.isEmpty || !trip.partialFiles.isEmpty {
                    warnings
                }
            }
            .padding(20)
        }
        .accessibilityIdentifier("trip.import.timeline")
    }

    private func dateSelector(_ days: [ImportedTrip.Day], selected: String?) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(days) { day in
                    Button {
                        dateID = day.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(dateLabel(day.date)).font(.subheadline.weight(.semibold))
                            Text(String.localizedStringWithFormat(tripText("import.eventCount", "%d activities"), day.events.count))
                                .font(.caption)
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 48, alignment: .leading)
                        .background(day.id == selected ? CompanionHomeStyle.outgoing : CompanionHomeStyle.incoming,
                                    in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(day.id == selected ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func timeline(_ day: ImportedTrip.Day) -> some View {
        let flagged = day.reviewIDs
        return VStack(alignment: .leading, spacing: 12) {
            Text(dateLabel(day.date, long: true))
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if !flagged.isEmpty {
                Label(tripText("import.conflict", "Some times overlap or differ between sources."), systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            ForEach(day.events) { event in
                eventRow(event, needsReview: flagged.contains(event.id))
            }
        }
    }

    private func eventRow(_ event: ImportedTrip.Event, needsReview: Bool) -> some View {
        let time = event.time.map { start in event.endTime.map { start + "–" + $0 } ?? start }
            ?? (event.allDay ? tripText("import.allDay", "All day") : tripText("import.unknownTime", "Time unspecified"))
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 5) {
                Label(event.sourceName, systemImage: "doc.text").font(.caption.weight(.medium))
                Text(event.excerpt).font(.subheadline).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(time)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(CompanionHomeStyle.accent)
                Text(event.title)
                    .font(.headline)
                    .foregroundStyle(CompanionHomeStyle.ink)
                if let place = event.location { Text(place).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk) }
                if event.time != nil {
                    Text(event.timezone ?? tripText("import.unknownZone", "Time zone unspecified"))
                        .font(.caption)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                if needsReview || event.sourceDetailsNeedReview == true {
                    Label(needsReview ? tripText("import.reviewTime", "Check source time")
                          : tripText("import.reviewDetails", "Check the details against the source"), systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
            }
            .padding(.vertical, 4)
        }
        .padding(12)
        .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 13))
    }

    private var warnings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tripText("import.reviewFiles", "Review import")).font(.headline)
            if trip.skippedRows > 0 {
                Text(String.localizedStringWithFormat(tripText("import.skipped", "%d entries could not be verified."), trip.skippedRows))
            }
            if !trip.unreadFiles.isEmpty {
                Text(tripText("import.unreadFiles", "Couldn’t read these files"))
                Text(trip.unreadFiles.joined(separator: " · "))
            }
            if !trip.partialFiles.isEmpty {
                Text(tripText("import.partialFiles", "Read only part of these files"))
                Text(trip.partialFiles.joined(separator: " · "))
            }
        }
        .font(.subheadline)
        .foregroundStyle(CompanionHomeStyle.secondaryInk)
    }

    private func dateLabel(_ value: String?, long: Bool = false) -> String {
        guard let value, let date = TripPlan.date(value, zone: .gmt) else {
            return tripText("import.undated", "Date unspecified")
        }
        let formatter = DateFormatter()
        formatter.timeZone = .gmt
        formatter.setLocalizedDateFormatFromTemplate(long ? "yMMMdEEEE" : "MMMd")
        return formatter.string(from: date)
    }
}
