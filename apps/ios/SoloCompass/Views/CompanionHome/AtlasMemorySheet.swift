import SwiftUI

struct AtlasMemorySheet: View {
    let page: AtlasDay
    @Binding var selection: AtlasSelection
    let journal: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sharing = false
    @State private var editingStop: FootprintEntry?
    @State private var detent: PresentationDetent = .medium
    private func t(_ key: String) -> String { FootprintText.text("atlas." + key) }
    private var memory: AtlasMemory { page.memory }
    private var moment: FootprintDayStory.Moment? {
        page.story.markers.first { $0.anchor == selection.visit }
    }
    private var photo: FootprintEntry? {
        guard let id = selection.photo else { return nil }
        return page.map.photos.first { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let photo {
                        FootprintPhotoImage(entry: photo, isThumbnail: false)
                            .frame(maxWidth: .infinity, minHeight: 190, maxHeight: 440)
                            .accessibilityLabel(FootprintText.text("photo"))
                        Text(photo.date.formatted()).font(.subheadline).foregroundStyle(.secondary)
                        if let moment {
                            Button { selection.photo = nil } label: {
                                Label(t("returnVisit") + " · " + moment.title, systemImage: "arrow.uturn.backward")
                            }.accessibilityIdentifier("atlas.photo.return")
                        }
                    } else if let moment {
                        visit(moment)
                    } else if !selection.passages.isEmpty {
                        passages
                    } else if page.ids.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "calendar").font(.title).accessibilityHidden(true)
                            Text(memory.period == .day ? FootprintText.text("empty") : t("emptyRange"))
                                .font(.headline)
                            Text(FootprintText.text("emptyDetail"))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else {
                        overview
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .id(selection.photo ?? selection.visit)
            }
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .navigationTitle(photo != nil ? FootprintText.text("photo") : t("memories"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // A photo opened from a visit already shows the labeled
                // return action in the content, so the toolbar keeps one path.
                if selection != AtlasSelection(), !(photo != nil && moment != nil) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            selection = AtlasSelection()
                        } label: { Image(systemName: "chevron.backward") }
                        .accessibilityLabel(t("overview"))
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(NSLocalizedString("common.close", comment: ""))
                }
            }
        }
        .sheet(item: $editingStop) { FootprintStopEditor(entry: $0) }
        .sheet(isPresented: $sharing) {
            if let snapshot = FootprintRecorder.shared.journalSnapshot {
                WalkRecommendationEditor(page: page, initial: selection.visit, journal: snapshot)
            }
        }
        .tint(FootprintStyle.accent)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: selection.photo)
        .presentationDetents([.medium, .large], selection: $detent)
        .onChange(of: selection.photo, initial: true) { _, id in
            if id != nil { detent = .large }
        }
        .onChange(of: detent) { _, height in
            if height == .medium, moment != nil { selection.photo = nil }
        }
        .presentationDragIndicator(.visible)
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }

    private func visit(_ moment: FootprintDayStory.Moment) -> some View {
        Group {
            Label(moment.title, systemImage: moment.symbol).font(.title2.bold())
            Text(moment.start.formatted() + " · " + moment.subtitle).font(.subheadline)
            Text(moment.evidence).foregroundStyle(.secondary).font(.footnote)
            if let entry = moment.visit, !moment.uncertain {
                FootprintStopSuggestionCard(entry: entry, detail: true) { editingStop = entry }
                    .id(entry.id)
            }
            thumbnails(memory.visitPhotos(moment.anchor, on: selection.day))
            if let place = memory.place(for: moment.anchor), place.visits.count > 1 {
                Text(FootprintText.arrivals(place.visits.count)).font(.headline)
                ForEach(place.visits) { visit in
                    Button {
                        selection = memory.selection(for: visit.entry, within: selection)
                    } label: {
                        HStack {
                            Text(visit.entry.date.formatted())
                            Spacer()
                            if visit.id == moment.anchor { Image(systemName: "checkmark") }
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                }
            }
            shareButton
            journalButton(selection.day ?? moment.start)
        }
    }

    private var passages: some View {
        Group {
            Text(t("passages")).font(.title2.bold())
            ForEach(selection.passages) { passage in
                Button {
                    selection.passage = passage
                    selection.day = memory.calendar.startOfDay(for: passage.date)
                } label: {
                    HStack {
                        Label(passage.date.formatted(), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        Spacer()
                        if passage == selection.passage { Image(systemName: "checkmark") }
                    }.frame(minHeight: 44)
                }
            }
            if let passage = selection.passage { journalButton(passage.date) }
        }
    }

    private var overview: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if memory.period == .month && !memory.areas.isEmpty {
                Text(t("areas")).font(.headline)
                ForEach(memory.areas) { area in
                    Button {
                        selection = AtlasSelection(area: selection.area == area.id ? nil : area.id)
                    } label: {
                        HStack {
                            Text(area.id)
                            Spacer()
                            Text(String.localizedStringWithFormat(t("days"), area.dates.count))
                            if selection.area == area.id { Image(systemName: "checkmark") }
                        }.frame(minHeight: 44)
                    }
                }
            }
            shareButton
            let dates = memory.areas.first { $0.id == selection.area }?.dates ?? memory.days
            if memory.period != .day {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(dates, id: \.self) { date in
                            Button { selection.day = selection.day == date ? nil : date } label: {
                                Text(date.formatted(.dateTime.month().day()))
                                    .padding(.horizontal, 12).frame(minHeight: 44)
                                    .background(FootprintStyle.accent.opacity(selection.day == date ? 0.22 : 0.07), in: Capsule())
                            }
                        }
                    }
                }
            }
            let visible = page.map.photos.filter { matches($0) }
            thumbnails(visible)
            ForEach(memory.places) { place in
                if let visit = place.visits.first(where: { matches($0.entry) }) {
                    Button { selection = memory.selection(for: visit.entry, within: selection) } label: {
                        HStack {
                            Text(place.name ?? FootprintText.text("visit")).lineLimit(2)
                            Spacer()
                            Text(FootprintText.arrivals(place.visits.filter { matches($0.entry) }.count))
                            Image(systemName: "chevron.forward")
                        }.frame(minHeight: 44)
                    }
                }
            }
            if let date = selection.day ?? dates.first { journalButton(date) }
        }
    }

    private func matches(_ entry: FootprintEntry) -> Bool {
        memory.includes(entry, in: selection)
    }

    @ViewBuilder private func thumbnails(_ entries: [FootprintEntry]) -> some View {
        if !entries.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(entries.reversed()) { entry in
                        Button { selection = memory.selection(for: entry, within: selection) } label: {
                            FootprintPhotoImage(entry: entry, isThumbnail: true)
                                .frame(width: 94, height: 94)
                                .clipShape(.rect(cornerRadius: 12))
                        }.accessibilityLabel(entry.date.formatted())
                    }
                }
            }
        }
    }

    private var shareButton: some View {
        Button { sharing = true } label: {
            Label(FootprintText.text("walk.share"), systemImage: "figure.walk")
                .frame(minHeight: 44)
        }.accessibilityIdentifier("atlas.walk.share")
    }

    private func journalButton(_ date: Date) -> some View {
        Button { journal(date) } label: {
            Label(t("journalDay"), systemImage: "book").frame(minHeight: 44)
        }
    }
}
