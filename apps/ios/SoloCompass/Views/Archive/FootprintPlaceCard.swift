import SwiftUI

struct FootprintRemoval: Equatable {
    let ids: [UUID]
    let kind: FootprintEntry.Kind
    let journal: FootprintJournalIdentity
    var isRoute = false

    var title: String {
        FootprintText.text(kind == .point ? (isRoute ? "removeRoute" : "removePoint") : kind == .photo ? "removePhoto" : "removeVisit")
    }

    var message: String {
        FootprintText.text(kind == .point ? (isRoute ? "removeRouteConfirm" : "removePointConfirm")
                           : kind == .photo ? "removePhotoConfirm" : "removeVisitConfirm")
    }
}

extension View {
    func footprintRemovalAlert(_ removal: Binding<FootprintRemoval?>,
                               onRemoved: @escaping (FootprintRemoval) -> Void = { _ in }) -> some View {
        modifier(FootprintRemovalAlert(removal: removal, onRemoved: onRemoved))
    }
}

private struct FootprintRemovalAlert: ViewModifier {
    @Binding var removal: FootprintRemoval?
    let onRemoved: (FootprintRemoval) -> Void
    @State private var failure = false

    func body(content: Content) -> some View {
        content
            .alert(removal?.title ?? "", isPresented: Binding(
                get: { removal != nil }, set: { if !$0 { removal = nil } }
            ), presenting: removal) { target in
                Button(target.title, role: .destructive) {
                    Task {
                        do {
                            try await FootprintRecorder.shared.removeEntries(target.ids, kind: target.kind, for: target.journal)
                            onRemoved(target)
                        } catch is CancellationError {
                            return
                        } catch {
                            failure = true
                        }
                    }
                }
                Button(FootprintText.text("cancel"), role: .cancel) {}
            } message: { target in
                Text(target.message)
            }
            .alert(FootprintText.text("storageError"), isPresented: $failure) {
                Button(NSLocalizedString("common.ok", comment: "OK")) {}
            }
    }
}

enum FootprintMapDetail: Identifiable {
    case place(FootprintReview.Place)
    case photo(FootprintEntry)

    var id: UUID {
        switch self {
        case .place(let place): place.mapID
        case .photo(let photo): photo.id
        }
    }

    var latestEntry: FootprintEntry {
        switch self {
        case .place(let place): place.latest.entry
        case .photo(let photo): photo
        }
    }
}

struct FootprintPlaceCard: View {
    let detail: FootprintMapDetail
    let category: ExperienceCategory?
    let open: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: open) {
                HStack(spacing: 12) {
                    artwork
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline).lineLimit(2)
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        Label(FootprintText.text(actionKey), systemImage: "arrow.up.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(FootprintStyle.accent)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("footprints.place.open")
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(FootprintText.text("done"))
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(CompanionHomeStyle.line, lineWidth: 1) }
        .shadow(color: .black.opacity(0.10), radius: 10, y: 3)
    }

    private var title: String {
        switch detail {
        case .place(let place): FootprintText.title(place.namedOrLatest.entry)
        case .photo: FootprintText.text("photo")
        }
    }

    private var actionKey: String {
        switch detail {
        case .place: "openVisits"
        case .photo: "openPhoto"
        }
    }

    private var subtitle: String {
        switch detail {
        case .place(let place):
            let seconds = place.totalSeconds
            let summary = [category?.localizedTitle, FootprintText.arrivals(place.visits.count),
                           seconds >= 60 ? FootprintText.durationLabel(seconds / 60) : nil]
            return summary.compactMap { $0 }.joined(separator: " · ")
        case .photo(let photo):
            return photo.date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    @ViewBuilder private var artwork: some View {
        switch detail {
        case .place(let place):
            let entry = place.namedOrLatest.entry
            FootprintMapMarker(icon: .displayed(for: entry, category: category), prominence: .selected)
                .accessibilityHidden(true)
        case .photo(let photo):
            FootprintPhotoImage(entry: photo, isThumbnail: true)
                .frame(width: 54, height: 54)
                .clipShape(.rect(cornerRadius: 12))
                .accessibilityHidden(true)
        }
    }
}

struct FootprintMapDetailSheet: View {
    let detail: FootprintMapDetail
    let photos: [FootprintEntry]
    let journal: FootprintJournalIdentity?
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = FootprintRecorder.shared
    @State private var removal: FootprintRemoval?
    @State private var naming: NameEdit?
    @State private var removed: Set<UUID> = []
    @State private var refreshedVisit: FootprintEntry?

    private struct VisitRequest: Equatable {
        let id: UUID
        let journal: FootprintJournalIdentity
        let revision: Int
    }

    private struct NameEdit: Identifiable {
        let entry: FootprintEntry
        var visitIDs: [UUID] = []
        var id: UUID { entry.id }
    }

    private var visiblePlace: FootprintReview.Place? {
        guard case .place(let place) = detail else { return nil }
        let visits = place.visits.filter { !removed.contains($0.id) }
        return visits.isEmpty ? nil : FootprintReview.Place(name: place.name, visits: visits)
    }

    var body: some View {
        let place = visiblePlace
        let original = place?.namedOrLatest.entry
        let entry = refreshedVisit?.id == original?.id ? refreshedVisit : original
        let request = journal.flatMap { journal in
            original.map { VisitRequest(id: $0.id, journal: journal, revision: recorder.revision) }
        }
        NavigationStack {
            List {
                if let place, let entry {
                    visits(place, entry: entry)
                } else if case .photo(let photo) = detail {
                    photoContent(photo)
                }
            }
            .navigationTitle(entry.map(FootprintText.title) ?? FootprintText.text("photo"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
            }
            .sheet(item: $naming) { FootprintStopEditor(entry: $0.entry, placeVisitIDs: $0.visitIDs) }
            .footprintRemovalAlert($removal) { removed.formUnion($0.ids) }
            .task(id: request) {
                guard let request else { return }
                let updated = await recorder.displayedVisit(id: request.id, journal: request.journal)
                guard !Task.isCancelled, request.journal == recorder.journalIdentity,
                      request.revision == recorder.revision else { return }
                refreshedVisit = updated
            }
            .onChange(of: recorder.journalIdentity) { _, current in
                if current != journal { dismiss() }
            }
            .onChange(of: removed) { _, ids in
                switch detail {
                case .place(let place) where place.visits.allSatisfy({ ids.contains($0.id) }): dismiss()
                case .photo(let photo) where ids.contains(photo.id): dismiss()
                default: break
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private func visits(_ place: FootprintReview.Place, entry: FootprintEntry) -> some View {
        let visits = place.visits
        let seconds = place.totalSeconds
        let edit = NameEdit(entry: entry, visitIDs: visits.map(\.id))
        Section {
            FootprintStopTools(entry: entry, edit: { naming = edit }, placeVisitIDs: edit.visitIDs)
        }
        FootprintNearbyPlaces(entry: entry) { naming = edit }
        Section {
            LabeledContent(FootprintText.text("openVisits"), value: FootprintText.arrivals(visits.count))
            if seconds >= 60 {
                LabeledContent(FootprintText.text("placeTotalStay"), value: FootprintText.durationLabel(seconds / 60))
            }
        }
        if !photos.isEmpty {
            Section(FootprintText.text("photosSection")) {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(photos.filter { !removed.contains($0.id) }) { photo in
                            NavigationLink {
                                List { photoContent(photo) }
                                    .navigationTitle(FootprintText.text("photo"))
                            } label: {
                                FootprintPhotoImage(entry: photo, isThumbnail: true)
                                    .frame(width: 68, height: 68)
                                    .clipShape(.rect(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(photo.date.formatted())
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        Section(FootprintText.text("openVisits")) {
            ForEach(visits) { visit in
                HStack {
                    NavigationLink {
                        FootprintJournalView(date: visit.entry.date, selectedID: visit.id, fixedDay: true, inHistory: true)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(visit.entry.date.formatted(date: .abbreviated, time: .omitted)).font(.headline)
                            Text(visitTime(visit)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            if let seconds = visit.durationSeconds, seconds >= 60 {
                                Text(FootprintText.durationLabel(seconds / 60))
                                    .font(.footnote).foregroundStyle(FootprintStyle.accent)
                            }
                        }
                    }
                    if journal != nil {
                        Menu {
                            Button(FootprintText.text("nameStop"), systemImage: "pencil") {
                                naming = NameEdit(entry: recorder.reviewPresentation(of: visit.entry))
                            }
                            removeButton(for: visit.entry)
                        } label: {
                            Image(systemName: "ellipsis").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(FootprintText.text("entryActions"))
                    }
                }
            }
        }
    }

    @ViewBuilder private func photoContent(_ photo: FootprintEntry) -> some View {
        if !removed.contains(photo.id) {
            FootprintPhotoImage(entry: photo, isThumbnail: false)
            Text(photo.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            removeButton(for: photo)
        }
    }

    private func visitTime(_ visit: FootprintReview.Visit) -> String {
        let start = visit.entry.date.formatted(date: .omitted, time: .shortened)
        guard let departure = visit.departure else { return start }
        let sameDay = Calendar.current.isDate(visit.entry.date, inSameDayAs: departure)
        let end = departure.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
        return String.localizedStringWithFormat(FootprintText.text("timeRange"), start, end)
    }

    @ViewBuilder private func removeButton(for entry: FootprintEntry) -> some View {
        if let journal {
            let target = FootprintRemoval(ids: [entry.id], kind: entry.kind, journal: journal)
            Button(role: .destructive) { removal = target } label: { Label(target.title, systemImage: "trash") }
        }
    }
}
