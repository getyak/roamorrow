import SwiftUI

func tripText(_ key: String, _ fallback: String) -> String {
    NSLocalizedString("trip.\(key)", value: fallback, comment: "Multi-city trip")
}

func tripDateLabel(_ day: TripDay, _ template: String = "MMMd") -> String {
    let zone = TimeZone(identifier: day.city.timezone) ?? .gmt
    guard let date = TripPlan.date(day.date, zone: zone) else { return day.date }
    let format = DateFormatter()
    format.timeZone = zone
    format.setLocalizedDateFormatFromTemplate(template)
    return format.string(from: date)
}

private func tripDateRange(_ start: TripDay, _ end: TripDay) -> String {
    if start.date == end.date { return tripDateLabel(start, "yMMMd") }
    return "\(tripDateLabel(start)) – \(tripDateLabel(end, "yMMMd"))"
}

struct TripListRow: View {
    let record: TripRecord

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 13) {
            if !dynamicTypeSize.isAccessibilitySize {
                Image(systemName: "suitcase.rolling")
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 46, height: 50)
                    .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                if record.isExample {
                    Text(tripText("example", "Sample")).font(.caption.weight(.semibold))
                }
                Text(record.plan.title).font(.headline).foregroundStyle(CompanionHomeStyle.ink)
                Text(record.plan.cityRoute.joined(separator: " → ")).font(.subheadline)
                if let start = record.plan.days.first, let end = record.plan.days.last {
                    Text(tripDateRange(start, end))
                        .font(.caption)
                }
            }
            .foregroundStyle(CompanionHomeStyle.secondaryInk)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct TripDetailView: View {
    let workspace: TripWorkspace?
    let id: String
    @Environment(\.presentTripQuestion) private var presentQuestion
    private let previewRecord: TripRecord?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selection: String?
    @State private var handbook = false
    @State private var sheet: Sheet?
    @State private var error: String?
    @State private var didUndo = false
    @State private var library = TripVenueLibrary()
    @State private var removing: TripStop?
    @Environment(CompanionHomeStore.self) private var agent: CompanionHomeStore?
    @State private var askToWatch = false
    @State private var watching: String?
    @State private var check: TripQuestion?

    init(workspace: TripWorkspace, id: String) {
        self.workspace = workspace
        self.id = id
        self.previewRecord = nil
    }

    init(preview record: TripRecord) {
        self.workspace = nil
        self.id = record.id
        self.previewRecord = record
    }

    private enum Sheet: Identifiable {
        case order(TripDay), route(TripDay), city(TripDay), edit(TripDay, TripStop?)
        case place(TripPlaceTarget), proposal(TripProposal), muse, credit

        var id: String {
            switch self {
            case .order(let day): "order." + day.id
            case .route(let day): "route." + day.date
            case .city(let day): "city." + day.date
            case .edit(let day, let stop): "edit." + day.date + (stop?.id ?? "")
            case .place(let target): "place.\(target.id)"
            case .proposal: "proposal"
            case .muse: "muse"
            case .credit: "credit"
            }
        }
    }

    private var record: TripRecord? {
        if let previewRecord { return previewRecord }
        guard let workspace, workspace.scope == TripWorkspace.currentScope else { return nil }
        return workspace.trip(id)
    }

    private var chatLink: TripChatLink? {
        guard let presentQuestion, workspace != nil, let record else { return nil }
        return TripChatLink(record: record, open: { question in
            sheet = nil
            presentQuestion(question)
        }, review: { proposal in sheet = .proposal(proposal) })
    }

    private func selectedDay(in record: TripRecord) -> TripDay? {
        let initial = record.isExample && record.id == "example-japan" ? "2026-12-14" : nil
        let now = Date()
        return record.plan.days.first { $0.date == selection }
            ?? record.plan.days.first { $0.date == initial }
            ?? record.plan.days.first { TripPlan.formatter(TimeZone(identifier: $0.city.timezone) ?? .gmt).string(from: now) == $0.date }
            ?? record.plan.days.first
    }

    var body: some View {
        Group {
            if let record, let day = selectedDay(in: record) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 17) {
                        cover(record, day: day)
                        if previewRecord != nil {
                            Label(tripText("example.readOnly", "Sample itinerary · view only"), systemImage: "eye")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                                .accessibilityIdentifier("trip.example.readOnly")
                        }
                        if !record.plan.handbook.isEmpty || previewRecord != nil { controls }
                        if record.plan.days.count > 1 { dateRail(record, day: day) }
                        if let workspace, let summary = record.latestSummary, record.undo != nil {
                            HStack(alignment: .top, spacing: 12) {
                                Label(summary, systemImage: "checkmark.circle")
                                    .font(.footnote)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button(tripText("undo", "Undo")) {
                                    mutate { try workspace.undoTrip(id, expectedVersion: record.version); didUndo = true }
                                }
                                .font(.footnote.bold())
                                .accessibilityIdentifier("trip.undo")
                            }
                            .padding(12)
                            .background(CompanionHomeStyle.outgoing, in: RoundedRectangle(cornerRadius: 14))
                        } else if didUndo {
                            Label(tripText("undone", "Previous plan restored"), systemImage: "arrow.uturn.backward")
                                .font(.footnote)
                                .accessibilityIdentifier("trip.undone")
                        }
                        if watching == day.date, let agent, let link = chatLink {
                            TripWatchPanel(store: agent, link: link, day: day, question: check, disable: endWatch)
                        }
                        if handbook { guide(record, day: day) } else { schedule(record, day: day) }
                    }
                    .frame(maxWidth: 700, alignment: .leading)
                    .padding(.horizontal, 19)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
                .accessibilityIdentifier("trip.detail")
                .sheet(item: $sheet) { destination in
                    if self.record != nil {
                        switch destination {
                        case .order(let selectedDay):
                            TripDayOrder(record: record, day: selectedDay) { proposal in
                                guard let workspace else { return }
                                sheet = nil
                                mutate { checkEdit(try workspace.applyTrip(proposal)); didUndo = false }
                            }
                        case .route(let selectedDay):
                            TripRouteCanvas(day: selectedDay) { stop in
                                sheet = .place(.init(day: selectedDay, stop: stop))
                            }
                        case .city(let selectedDay):
                            NavigationStack {
                                ScrollView {
                                    TripVenueInfo(city: selectedDay.city.name, place: nil, kind: .visit, library: library, questionDay: selectedDay).padding()
                                }.navigationTitle(selectedDay.city.name)
                                    .toolbar { Button(tripText("done", "Done")) { sheet = nil } }
                            }
                        case .edit(let selectedDay, let stop):
                            TripStopEditor(record: record, day: selectedDay, existing: stop) { proposal in
                                guard let workspace else { return }
                                sheet = nil
                                mutate {
                                    checkEdit(try workspace.applyTrip(proposal))
                                    didUndo = false
                                    selection = proposal.plan.days.first { day in
                                        day.stops.contains { record.plan.plannedChanges[$0.id] != $0 }
                                    }?.date ?? selectedDay.date
                                }
                            }.id(destination.id)
                        case .place(let target):
                            if previewRecord != nil {
                                previewPlace(target)
                            } else {
                                TripPlaceSheet(target: target, record: record, library: library, edit: { stop in
                                    sheet = .edit(target.day, stop)
                                }, toggle: { stop in
                                    sheet = nil
                                    changeLock(stop, record: record)
                                }, onAdd: { place, time in
                                    add(place, at: time, on: target.day, in: record)
                                }, onProposal: { proposal in
                                    sheet = .proposal(proposal)
                                })
                            }
                        case .proposal(let proposal):
                            if let workspace {
                                NavigationStack {
                                    TripProposalReview(proposal: proposal, prior: record.plan,
                                                       title: tripText("review", "Review changes")) {
                                        mutate {
                                            try workspace.applyTrip(proposal)
                                            didUndo = false
                                            sheet = nil
                                        }
                                    }
                                    .toolbar {
                                        ToolbarItem(placement: .cancellationAction) {
                                            Button(tripText("edit.cancel", "Cancel")) { sheet = nil }
                                                .accessibilityIdentifier("trip.review.cancel")
                                        }
                                    }
                                }
                            }
                        case .muse:
                            if let workspace {
                                TripMuseHandoffView(workspace: workspace, record: record) { _ in didUndo = false }
                            }
                        case .credit:
                            NavigationStack {
                                List {
                                    Link("Rainy street, Kyoto — Tom Maisey · CC BY 2.0",
                                         destination: URL(string: "https://commons.wikimedia.org/wiki/File:Rainy_street,_Kyoto_(16683855248).jpg")!)
                                }
                                .navigationTitle(tripText("photo", "Cover photo"))
                                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(tripText("done", "Done")) { sheet = nil } } }
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView(tripText("unavailable", "Trip unavailable"), systemImage: "suitcase.rolling")
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .environment(\.tripLink, chatLink)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let record, let day = selectedDay(in: record), let link = chatLink {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { link.ask(day) } label: {
                        Label(tripText("ask.title", "Ask AI"), systemImage: "sparkles").labelStyle(.titleAndIcon)
                    }.accessibilityIdentifier("trip.ask.day")
                }
            }
            if let record, workspace != nil || record.id == "example-japan" {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if workspace != nil {
                            if agent != nil, let day = selectedDay(in: record) {
                                Button {
                                    if watching == day.date { endWatch() } else { askToWatch = true }
                                } label: {
                                    Label(watching == day.date ? tripText("watch.off", "Stop AI checks") : tripText("watch.on", "Check edits with AI"),
                                          systemImage: "sparkles")
                                }.accessibilityIdentifier("trip.watch.toggle")
                            }
                            Button { sheet = .muse } label: {
                                Label(tripText("muse.adjust", "Plan with Muse"), systemImage: "arrow.up.right")
                            }
                            .accessibilityIdentifier("trip.muse")
                        }
                        if record.plan.days.contains(where: { Self.isKyoto($0.city.name) }) || record.id == "example-japan" {
                            Button { sheet = .credit } label: { Label(tripText("photo", "Cover photo"), systemImage: "photo") }
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(tripText("options", "Trip options"))
                    .accessibilityIdentifier("trip.options")
                }
            }
        }
        .onChange(of: TripWorkspace.currentScope) { _, _ in sheet = nil; library = TripVenueLibrary(); endWatch() }
        .onChange(of: selection) { _, value in if value != watching { endWatch() } }
        .alert(tripText("watch.on", "Check edits with AI"), isPresented: $askToWatch) {
            Button(tripText("watch.enable", "Enable for this day")) {
                if let record { watching = selectedDay(in: record)?.date; check = nil }
            }
            Button(tripText("edit.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(tripText("watch.notice", "While this day is open, saving a stop or a new order sends a check to Companion chat. AI can read this day's names and times. Suggestions need your approval."))
        }
        .confirmationDialog(tripText("edit.remove", "Remove stop"),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { stop in
                Button(stop.title, role: .destructive) {
                    guard let record, let workspace, record.plan.plannedChanges[stop.id] == stop, !stop.locked else { return }
                    var plan = record.plan
                    for index in plan.days.indices { plan.days[index].stops.removeAll { $0.id == stop.id } }
                    mutate {
                        try workspace.applyTrip(.init(tripId: record.id, baseVersion: record.version,
                            summary: tripText("edit.remove", "Remove stop") + " · " + stop.title, plan: plan))
                        didUndo = false
                    }
                }
            }
        .alert(tripText("error.save", "Couldn’t save"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(tripText("done", "Done")) { error = nil }
        } message: { Text(error ?? "") }
    }

    static func isKyoto(_ name: String) -> Bool {
        ["京都", "京都市", "kyoto", "kyoto city", "kyōto"].contains(name.lowercased())
    }

    private func cover(_ record: TripRecord, day: TripDay) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let start = record.plan.days.first, let end = record.plan.days.last {
                Text(tripDateRange(start, end))
                    .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.92))
            }
            Text(record.plan.title).font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(day.city.name + "  ·  " + tripDateLabel(day, "EEEE"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(19)
        .frame(maxWidth: .infinity, minHeight: 157, alignment: .bottomLeading)
        .foregroundStyle(.white)
        .background {
            GeometryReader { geo in
                ZStack {
                    LinearGradient(colors: [Color(red: 0.30, green: 0.40, blue: 0.30), Color(red: 0.13, green: 0.23, blue: 0.19)],
                                   startPoint: .topTrailing, endPoint: .bottomLeading)
                    if Self.isKyoto(day.city.name), let image = Self.kyotoCover {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                        LinearGradient(colors: [.black.opacity(0.06), .black.opacity(0.74)], startPoint: .top, endPoint: .bottom)
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .clipShape(.rect(cornerRadius: 22))
        .overlay(alignment: .topTrailing) {
            Button { sheet = .city(day) } label: {
                Image(systemName: "photo.stack").font(.headline).foregroundStyle(.white)
                    .frame(width: 44, height: 44).background(.black.opacity(0.35), in: Circle())
            }.accessibilityLabel(tripText("venue.city", "City photos")).accessibilityIdentifier("trip.city.photos").padding(10)
        }
    }

    static let kyotoCover = Bundle.main.url(forResource: "TripCoverKyoto", withExtension: "jpg")
        .flatMap { UIImage(contentsOfFile: $0.path) }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { sectionButtons }
            VStack(spacing: 4) { sectionButtons }
        }
        .padding(4)
        .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var sectionButtons: some View {
        sectionButton(tripText("schedule", "Schedule"), guide: false)
        sectionButton(tripText("handbook", "Handbook"), guide: true)
    }

    private func sectionButton(_ title: String, guide: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { handbook = guide }
        } label: {
            Text(title).font(.subheadline.weight(handbook == guide ? .bold : .medium))
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(handbook == guide ? CompanionHomeStyle.ink : CompanionHomeStyle.secondaryInk)
                .background(handbook == guide ? CompanionHomeStyle.composerSurface : .clear, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(handbook == guide ? .isSelected : [])
        .accessibilityIdentifier(guide ? "trip.handbook" : "trip.schedule")
    }

    private func dateRail(_ record: TripRecord, day: TripDay) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(record.plan.days) { date in
                        Button {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.19)) { selection = date.id }
                        } label: {
                            VStack(spacing: 5) {
                                Text(tripDateLabel(date, "Md")).font(.subheadline.weight(.semibold)).monospacedDigit()
                                Text(date.city.name).font(.caption2).lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .frame(minWidth: 61, minHeight: 57)
                            .foregroundStyle(day.id == date.id ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
                            .background(day.id == date.id ? CompanionHomeStyle.ink : CompanionHomeStyle.incoming, in: .rect(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .id(date.id)
                        .accessibilityAddTraits(day.id == date.id ? .isSelected : [])
                        .accessibilityIdentifier("trip.day.\(date.id)")
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onAppear { proxy.scrollTo(day.id, anchor: .center) }
            .onChange(of: day.id) { _, new in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.19)) { proxy.scrollTo(new, anchor: .center) }
            }
        }
    }

    private func schedule(_ record: TripRecord, day: TripDay) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !day.stops.isEmpty {
                TripRouteStrip(day: day) { sheet = .route(day) }.padding(.bottom, 12)
                if let link = chatLink {
                    TripDayInsight(day: day, link: link)
                }
            }
            HStack {
                Text(tripText("schedule", "Schedule")).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if workspace != nil {
                    if day.stops.filter({ !$0.locked }).count > 1 {
                        Button { sheet = .order(day) } label: {
                            Image(systemName: "arrow.up.arrow.down").frame(width: 44, height: 44)
                        }.accessibilityLabel(tripText("order.title", "Reorder stops")).accessibilityIdentifier("trip.order")
                    }
                    Button { sheet = .edit(day, nil) } label: {
                        Label(tripText("edit.add", "Add stop"), systemImage: "plus")
                            .font(.subheadline.bold()).frame(minHeight: 44)
                    }.foregroundStyle(CompanionHomeStyle.accent).accessibilityIdentifier("trip.stop.add")
                }
            }
            if day.stops.isEmpty {
                Text(tripText("day.empty", "Room for something good. Add a place from your handbook."))
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).padding(.top, 12)
                if record.plan.handbook.contains(where: { $0.cityCode == day.city.code }) {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { handbook = true }
                    } label: {
                        Label(tripText("handbook", "Handbook"), systemImage: "book")
                            .frame(minHeight: 44)
                    }
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .accessibilityIdentifier("trip.day.empty.handbook")
                }
            }
            ForEach(Array(day.ordered.enumerated()), id: \.element.id) { i, stop in
                let next = day.ordered.dropFirst(i+1).first
                VStack(spacing: 0) {
                    HStack(spacing: 5) {
                        Button {
                            sheet = .place(.init(day: day, stop: stop))
                        } label: {
                            TripTimelineRow(stop: stop)
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("trip.stop.\(stop.id)")
                        if workspace != nil {
                            Menu { actions(stop, day, record) } label: {
                                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                            }.accessibilityLabel(tripText("edit.stop", "Edit stop")).accessibilityIdentifier("trip.actions.\(i)")
                        }
                    }.contextMenu { if workspace != nil { actions(stop, day, record) } }
                    if let next {
                        let gap = next.startMinute - stop.minutes.upperBound
                        HStack(spacing: 10) {
                            Rectangle().fill(CompanionHomeStyle.line).frame(width: 1.5, height: 24)
                            let caption = String(format: tripText("route.gap", "%d min between stops"), gap)
                            if let link = chatLink {
                                Button { link.ask(day, [stop, next], caption) } label: {
                                    Label(caption, systemImage: "sparkles").font(.caption).frame(minHeight: 36)
                                        .foregroundStyle(CompanionHomeStyle.accent).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("trip.ask.gap.\(i)")
                            } else if gap > 0 {
                                Text(caption).font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
                            }
                            Spacer()
                        }.padding(.leading, dynamicTypeSize.isAccessibilitySize ? 14 : 76)
                    }
                }
            }
            #if DEBUG
            if workspace != nil, record.isExample, let stop = day.stops.first(where: { $0.id == "jp-river" }),
               let proposal = TripAdviser.indoorAlternative(to: stop, day: day, in: record,
                    summary: tripText("rain.demo.summary", "Rain practice: move the walk and use a saved indoor stop.")) {
                Button { sheet = .proposal(proposal) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "cloud.rain")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tripText("rain.demo", "Practice a rain adjustment")).font(.subheadline.bold())
                            Text(tripText("rain.demo.note", "Simulated forecast · see what would move"))
                                .font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                        Spacer()
                        Image(systemName: "arrow.right").font(.footnote.weight(.semibold))
                    }
                    .padding(12)
                    .frame(minHeight: 50)
                    .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .padding(.top, 13)
                .accessibilityIdentifier("trip.rain.demo")
            }
            #endif
        }
    }

    @ViewBuilder
    private func actions(_ stop: TripStop, _ day: TripDay, _ record: TripRecord) -> some View {
        if let link = chatLink {
            Button { link.ask(day, [stop]) } label: { Label(tripText("ask.title", "Ask AI"), systemImage: "sparkles") }
                .accessibilityIdentifier("trip.ask.stop")
        }
        if !stop.locked {
            Button { sheet = .edit(day, stop) } label: { Label(tripText("edit.stop", "Edit stop"), systemImage: "pencil") }
        }
        Button { changeLock(stop, record: record) } label: {
            Label(stop.locked ? tripText("edit.unlock", "Unlock") : tripText("edit.lock", "Lock this stop"),
                  systemImage: stop.locked ? "lock.open" : "lock")
        }
        if !stop.locked {
            Button(role: .destructive) { removing = stop } label: { Label(tripText("edit.remove", "Remove stop"), systemImage: "trash") }
        }
    }

    private func changeLock(_ stop: TripStop, record: TripRecord) {
        guard let workspace else { return }
        let action = stop.locked ? tripText("edit.unlock", "Unlock") : tripText("locked", "Locked")
        mutate {
            try workspace.setStopLock(!stop.locked, stopID: stop.id, record: record, summary: action + " · " + stop.title)
            didUndo = false
        }
    }

    private func guide(_ record: TripRecord, day: TripDay) -> some View {
        let places = record.plan.handbook.filter { $0.cityCode == day.city.code }
        return VStack(alignment: .leading, spacing: 0) {
            Text(day.city.name).font(.title2.bold()).accessibilityAddTraits(.isHeader).padding(.bottom, 5)
            if places.isEmpty {
                Text(tripText("guide.empty", "No saved places for this city yet."))
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).padding(.vertical, 18)
            }
            ForEach(places) { entry in
                Button {
                    sheet = .place(.init(day: day, guide: entry))
                } label: {
                    item(symbol: entry.activity.symbol, title: entry.title,
                         subtitle: record.plan.plannedChanges[entry.id] == nil ? duration(entry.durationMinutes) : tripText("guide.scheduled", "On the schedule"),
                         time: nil)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("trip.guide.\(entry.id)")
                Divider().overlay(CompanionHomeStyle.line)
            }
        }
    }

    private func item(symbol: String, title: String, subtitle: String, time: String?) -> some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                if let time {
                    Text(time)
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minWidth: 44, alignment: .leading)
                }
                Image(systemName: symbol)
                    .font(.subheadline.weight(.medium))
                    .frame(width: 34, height: 34)
                    .background(CompanionHomeStyle.incoming, in: Circle())
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                if dynamicTypeSize.isAccessibilitySize, let time {
                    Text(time).font(.footnote.weight(.semibold).monospacedDigit())
                }
                Text(title).font(.body.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                .foregroundStyle(CompanionHomeStyle.secondaryInk).accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func previewPlace(_ target: TripPlaceTarget) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    Text(target.title).font(.system(.title, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text([target.day.city.name, target.stop?.time, target.stop.map { duration($0.durationMinutes) }
                          ?? target.guide.map { duration($0.durationMinutes) }].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    if let note = target.note {
                        Text(note).font(.body)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .navigationTitle(tripText("example", "Sample"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tripText("done", "Done")) { sheet = nil }
                }
            }
        }
    }

    private func duration(_ minutes: Int) -> String { String(format: tripText("minutes", "%d min"), minutes) }

    private func add(_ entry: TripGuidePlace, at time: String, on day: TripDay, in record: TripRecord) {
        guard let workspace, record.plan.plannedChanges[entry.id] == nil,
              let dayIndex = record.plan.days.firstIndex(where: { $0.id == day.id }) else { return }
        var plan = record.plan
        plan.days[dayIndex].stops.append(entry.stop(at: time))
        mutate {
            checkEdit(try workspace.applyTrip(.init(tripId: record.id, baseVersion: record.version,
                summary: String(format: tripText("guide.added", "Added %@"), entry.title), plan: plan)))
            didUndo = false
            handbook = false
            sheet = nil
        }
    }

    private func endWatch() {
        if let check, let agent, agent.isWorking, let entry = agent.entries.last(where: { $0.role == .user }),
           entry.tripFocus == check.focus, entry.text == check.reviewText {
            agent.cancel()
        }
        watching = nil
        check = nil
    }

    private func checkEdit(_ saved: TripRecord) {
        guard let watching, let before = saved.undo?.days.first(where: { $0.date == watching }),
              let day = saved.plan.days.first(where: { $0.date == watching }) else { return }
        let updated = day.ordered.filter { stop in
            let old = before.stops.first { $0.id == stop.id }
            return old?.time != stop.time || old?.title != stop.title || old?.durationMinutes != stop.durationMinutes
        }
        guard !updated.isEmpty else { return }
        check = TripQuestion(record: saved, day: day, stops: updated)
    }

    private func mutate(_ action: () throws -> Void) {
        guard record != nil else { return }
        do {
            try action()
            Haptics.notify(.success)
        } catch {
            self.error = tripText("error.retry", "Open the latest plan and try again.")
        }
    }
}

struct TripChatLink: Sendable {
    let record: TripRecord
    let open: @MainActor @Sendable (TripQuestion) -> Void
    let review: @MainActor @Sendable (TripProposal) -> Void

    @MainActor func ask(_ day: TripDay, _ stops: [TripStop] = [], _ detail: String = "") {
        open(TripQuestion(record: record, day: day, stops: stops, detail: detail))
    }
}

private struct TripLinkKey: EnvironmentKey {
    static let defaultValue: TripChatLink? = nil
}
extension EnvironmentValues {
    var tripLink: TripChatLink? {
        get { self[TripLinkKey.self] }
        set { self[TripLinkKey.self] = newValue }
    }
}

private struct TripDayInsight: View {
    let day: TripDay
    let link: TripChatLink
    @State private var dismissed: String?

    var body: some View {
        let stops = day.ordered
        let key = day.date + String(link.record.version)
        if dismissed != key {
            if let pair = zip(stops, stops.dropFirst()).first(where: {
                $0.minutes.upperBound == $1.startMinute && ($0.place == nil || $0.place != $1.place)
                && $0.dayKind != .free && $1.dayKind != .free
            }) {
                panel(key) {
                    TripLegInsight(day: day, from: pair.0, to: pair.1, minutes: nil, driving: false, link: link)
                }
            } else if let fixed = stops.first(where: { $0.locked && $0.place == nil && $0.dayKind != .free }) {
                let hint = String(format: tripText("ask.noPin", "%@ is fixed but has no address. Travel time is unknown."), fixed.title)
                panel(key) {
                    Button { link.ask(day, [fixed], hint) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(hint).font(.subheadline).multilineTextAlignment(.leading)
                            Label(tripText("ask.check", "Check with AI"), systemImage: "sparkles").font(.footnote.bold())
                        }
                    }.buttonStyle(.plain).accessibilityIdentifier("trip.ask.insight")
                }
            }
        }
    }

    private func panel(_ key: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .top) {
            content().padding(12)
            Spacer(minLength: 0)
            Button { dismissed = key } label: { Image(systemName: "xmark").font(.footnote).frame(width: 44, height: 44) }
                .accessibilityLabel(tripText("ask.dismiss", "Dismiss suggestion"))
        }.background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16)).padding(.bottom, 12)
    }
}

struct TripLegInsight: View {
    let day: TripDay
    let from: TripStop
    let to: TripStop
    let minutes: Int?
    let driving: Bool
    let link: TripChatLink

    var body: some View {
        let gap = to.startMinute - from.minutes.upperBound
        let mode = driving ? tripText("route.drive", "Drive") : tripText("route.walk", "Walk")
        let evidence = minutes.map { mode + " · " + String(format: tripText("minutes", "%d min"), $0)
            + " · " + String(format: tripText("route.gap", "%d min between stops"), gap) }
            ?? String(format: tripText("ask.tight", "No time between %@ and %@."), from.title, to.title)
        let title = minutes == nil ? tripText("ask.space", "Leave 15 min between stops") : tripText("ask.fix", "Allow for travel time")
        VStack(alignment: .leading, spacing: 6) {
            if minutes == nil { Text(evidence).font(.subheadline) }
            if let proposal = TripGapRepair.proposal(link.record, day: day, from: from, to: to,
                    requiredMinutes: minutes ?? 15, summary: title + " · " + evidence) {
                Button { link.review(proposal) } label: {
                    Label(title, systemImage: "clock.arrow.2.circlepath").font(.footnote.bold())
                }.accessibilityIdentifier("trip.ask.repair")
            }
            Button { link.ask(day, [from, to], evidence) } label: {
                Label(tripText("ask.leg", "Plan this leg with AI"), systemImage: "sparkles").font(.footnote)
            }.accessibilityIdentifier("trip.ask.leg")
        }.buttonStyle(.bordered).tint(CompanionHomeStyle.accent)
    }
}

private extension TripQuestion {
    var reviewText: String {
        heading + "\n" + tripText("watch.prompt", "Review this edit against the adjacent stops. Only propose a local correction if there is a timing problem. Keep locked stops. No outside research.")
    }
}

/// Runs only after an explicit opt-in and a manual save. Approvals and undo do not re-trigger it.
private struct TripWatchPanel: View {
    let store: CompanionHomeStore
    let link: TripChatLink
    let day: TripDay
    let question: TripQuestion?
    let disable: () -> Void
    @State private var submitted: UUID?
    @State private var busy = false

    private var input: CompanionHomeEntry? {
        guard let question, question.focus.version == link.record.version else { return nil }
        return store.entries.last { $0.tripFocus == question.focus && $0.text == question.reviewText }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(tripText("watch.active", "AI checks this day’s edits"), systemImage: "sparkles").font(.subheadline.bold())
                    .accessibilityIdentifier("trip.watch.panel")
                Spacer()
                Button(action: disable) {
                    Text(tripText("watch.stop", "Stop")).font(.subheadline.weight(.medium))
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.accessibilityIdentifier("trip.watch.stop")
            }
            if let input {
                if let answer = store.entries.last(where: { $0.replyToID == input.id && $0.role == .companion }) {
                    Text(answer.text).font(.footnote).textSelection(.enabled)
                    if let focus = input.tripFocus,
                       let workspace = try? TripWorkspace.open(scope: TripWorkspace.currentScope),
                       let card = workspace.chatTrip(focus.key(store.agentSession.id)), card.message == input.id, card.draft != nil {
                        CompanionTripCard(store: store, message: input.id)
                    }
                } else if store.isWorking {
                    ProgressView().controlSize(.small)
                    TripHistoryPicker(store: store)
                } else {
                    Button(tripText("ask.check", "Check with AI")) { if let question { link.open(question) } }
                }
            } else if busy {
                Text(tripText("watch.busy", "Chat is busy. This edit wasn’t sent.")).font(.footnote)
                if let question { Button(tripText("ask.check", "Check with AI")) { link.open(question) } }
            } else {
                Text(tripText("watch.ready", "Save a time change or reorder stops to check the fit.")).font(.footnote)
            }
        }
        .padding(13).frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
        .task(id: question?.id) {
            guard let question, question.id != submitted, input == nil,
                  question.scope == TripWorkspace.currentScope,
                  question.focus.version == link.record.version, question.focus.date == day.date,
                  store.isTranscriptAccountCurrent, !Task.isCancelled else { return }
            submitted = question.id
            busy = store.isWorking
            if !busy { await store.sendTrip(question.reviewText, focus: question.focus) }
        }
    }
}
