import CoreLocation
import MapKit
import SwiftUI

enum AtlasTally {
    case days, stops, photos, visits

    func label(_ count: Int) -> String {
        let key: String
        switch self {
        case .days: key = count == 1 ? "atlas.oneDay" : "atlas.days"
        case .stops: key = count == 1 ? "atlas.oneStop" : "atlas.stops"
        case .photos: key = count == 1 ? "atlas.onePhoto" : "atlas.photos"
        case .visits: return Self.compact(FootprintText.arrivals(count))
        }
        return Self.compact(String.localizedStringWithFormat(FootprintText.text(key), count))
    }

    private static func compact(_ value: String) -> String {
        // Keep each short number and its unit together, even beside a thumbnail.
        return value.replacingOccurrences(of: " ", with: "\u{00a0}")
    }
}

struct AtlasHome: View {
    let active: Bool
    let nextStop: String?
    let revealRoute: () -> Void
    let standard: () -> Void
    let search: () -> Void
    let trips: () -> Void
    let account: () -> Void
    let conversation: () -> Void
    @Environment(UserPreferences.self) private var preferences
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var recorder = FootprintRecorder.shared
    @State private var selected = Calendar.current.startOfDay(for: .now)
    @State private var today = Calendar.current.startOfDay(for: .now)
    @State private var window = AtlasWindow()
    @State private var snapshot: FootprintJournalSnapshot?
    @State private var lastPage: AtlasDay?
    @State private var lastDate: Date?
    @State private var failed: Date?
    @State private var refresh = 0
    @State private var reading: Query?
    @State private var toolbarHeight: CGFloat = 50
    @State private var footerHeight: CGFloat = 126
    @State private var destination: Destination?
    @State private var recenter = 0
    @State private var period = AtlasPeriod.day
    @State private var selection = AtlasSelection()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clockRevision = 0
    @Environment(\.scenePhase) private var phase

    enum Destination: Hashable, Identifiable {
        case journal(Date), setup, settings, memories, street
        var id: Self { self }
    }
    private struct Query: Equatable {
        let period: AtlasPeriod
        let day: Date
        let journal: FootprintJournalSnapshot?
        let revision: Int
        let active: Bool
        let clock: Int
    }
    private var query: Query {
        Query(
            period: period, day: selected, journal: recorder.journalSnapshot, revision: refresh,
            active: active && phase == .active, clock: clockRevision)
    }

    private func t(_ key: String) -> String { FootprintText.text(key) }
    private var dateTitle: String {
        if period != .day, let dates = period.interval(through: selected, calendar: .current) {
            return dates.start.formatted(.dateTime.month().day()) + " – " + selected.formatted(.dateTime.month().day())
        }
        if selected == today { return t("today") }
        if Calendar.current.isDate(selected, equalTo: today, toGranularity: .year) {
            return selected.formatted(.dateTime.month().day())
        }
        return selected.formatted(.dateTime.year().month().day())
    }
#if DEBUG
    /// Synthetic day for visual QA of the atlas controls; never active in
    /// Release or without the explicit launch argument.
    private static func qaAtlasPage() -> AtlasDay {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let entries = FootprintRoutePreviewFixture.filmEntries(today: today)
        let map = FootprintMapDay(entries: entries.filter { calendar.isDate($0.date, inSameDayAs: today) })
        let interval = calendar.dateInterval(of: .day, for: today) ?? DateInterval(start: today, duration: 86_400)
        let story = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true)
        return AtlasDay(map, story: story, period: .day, calendar: calendar, interval: interval)
    }

    private var qaPage: AtlasDay? {
        ProcessInfo.processInfo.arguments.contains("-uiTestAtlasDesign") ? Self.qaAtlasPage() : nil
    }

    private var mapJournal: FootprintJournalSnapshot? {
        if let snapshot { return snapshot }
        guard qaPage != nil else { return nil }
        return FootprintJournalSnapshot(journal: FootprintJournalIdentity(scope: "qa", generation: 1),
                                        accessRevision: 1)
    }
#else
    private var mapJournal: FootprintJournalSnapshot? { snapshot }
#endif

    private var page: AtlasDay? {
#if DEBUG
        if let qaPage { return qaPage }
#endif
        guard let snapshot, snapshot == recorder.journalSnapshot else { return nil }
        return window.pages[selected] ?? (lastDate == selected ? lastPage : nil)
    }

    private var summary: String {
        if failed == selected || recorder.storageFailed { return t("localUnavailable") }
        guard let page else { return t("localLoading") }
        let day = page.map
        if page.ids.isEmpty { return t(period == .day ? "empty" : "atlas.emptyRange") }
        if period != .day {
            let counts = AtlasTally.days.label(page.memory.days.count)
            if period == .month, let area = page.memory.areas.first {
                return counts + " · " + area.id
            }
            if let place = page.memory.places.filter({ $0.name != nil }).max(by: { $0.visits.count < $1.visits.count }),
               let name = place.name {
                return counts + " · " + name + " · " + AtlasTally.visits.label(place.visits.count)
            }
            return counts + " · " + AtlasTally.stops.label(day.stops.count)
        }
        var parts: [String] = []
        if let stop = page.story.markers.last(where: { $0.kind == .visit && !$0.uncertain && $0.visit?.displayedMinutes != nil }) {
            parts.append(stop.title)
            parts.append(stop.subtitle(includingFixes: false))
        } else if let event = page.story.highlight, case .travel(let mode) = event.kind {
            parts.append(mode == .movement ? t("atlas.route") : event.title)
        }
        if parts.count < 2 && page.story.stopCount > 0 { parts.append(AtlasTally.stops.label(page.story.stopCount)) }
        if !page.story.gaps.isEmpty { parts.append(t("story.gapShort")) }
        if page.photoCount > 0 { parts.append(AtlasTally.photos.label(page.photoCount)) }
        return parts.isEmpty ? t("atlas.points") : parts.joined(separator: " · ")
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let journal = mapJournal {
                    AtlasMap(
                        page: page, date: selected, scope: journal.journal.scope,
                        top: geometry.safeAreaInsets.top + toolbarHeight + 16,
                        bottom: geometry.safeAreaInsets.bottom + footerHeight,
                        online: recorder.atlasOnline, recenter: recenter,
                        active: query.active && (destination == nil || destination == .memories),
                        selection: selection, open: showMemory,
                        permissions: { destination = .settings }
                    )
                    .id(journal)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .ignoresSafeArea()
                }
                if geometry.safeAreaInsets.top > 0 {
                    LinearGradient(colors: [CompanionHomeStyle.paper, CompanionHomeStyle.paper.opacity(0.75), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: geometry.safeAreaInsets.top + 32)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .ignoresSafeArea(edges: .top)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                VStack(spacing: 0) {
                    toolbar.padding(.top, 6)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                    toolbarHeight = height
                                }
                            }
                        }
                    Spacer(minLength: 4)
                    footer
                        .background(
                            GeometryReader { proxy in
                                Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                    footerHeight = height
                                }
                            })
                }
                // Leave the map usable on short screens. The full-size labels
                // remain available through the large content viewer and journal.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .padding(.horizontal, 16)
                .frame(maxWidth: 620)
                .padding(.bottom, 8)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .buttonStyle(.plain)
        .onChange(of: recorder.journalSnapshot, initial: true) { _, value in
            reset()
            snapshot = value
            refresh += 1
            destination = nil
        }
        .onChange(of: recorder.revision) { _, _ in
            if reading != query { invalidateChangedDays() }
        }
        .task(id: query) { await reload(query) }
        .onChange(of: phase) { _, value in if value == .active { checkDate() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            checkDate()
            reset()
            clockRevision += 1
        }
        .sheet(item: $destination, onDismiss: {
            selection = AtlasSelection()
        }) { destination in
            switch destination {
            case .street: FriendStreetView(incoming: nil)
            case .journal(let date): FootprintJournalView(date: date)
            case .memories:
                if let page {
                    AtlasMemorySheet(page: page, selection: $selection) { date in
                        self.destination = .journal(date)
                    }
                } else { ProgressView() }
            case .settings: NavigationStack { FootprintSettingsView(showsDone: true) }
            case .setup: FootprintRecordingWelcome(recorder: recorder)
            }
        }
    }

    private func showMemory(_ value: AtlasSelection?) {
        guard let value else {
            if destination == .memories { destination = nil }
            selection = AtlasSelection()
            return
        }
        selection = value
        destination = .memories
    }

    private var periodPicker: some View {
        HStack(spacing: 2) {
            ForEach(AtlasPeriod.allCases, id: \.self) { item in
                Button {
                    guard period != item else { return }
                    reset()
                    period = item
                } label: {
                    Text(item == .day ? (selected == today ? t("today") : t("atlas.day")) :
                            t(item == .week ? "atlas.week" : "atlas.month"))
                        .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(period == item ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
                        .background(period == item ? CompanionHomeStyle.accent : .clear,
                                    in: .rect(cornerRadius: 13))
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(period == item ? .isSelected : [])
                .accessibilityIdentifier("atlas.period.\(item.rawValue)")
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: period)
        .background(CompanionHomeStyle.secondaryInk.opacity(0.08), in: .rect(cornerRadius: 14))
        .padding(.horizontal, 6)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                destination = recorder.hasStarted || recorder.isEnabled ? .settings : .setup
            } label: {
                HStack(spacing: 6) {
                    if recordingLive {
                        Image(decorative: "CompanionCharacter")
                            .resizable().scaledToFit()
                            .frame(width: 32, height: 32)
                    } else {
                        Image(systemName: recorder.recordingSymbol)
                            .foregroundStyle(.secondary)
                    }
                    Text(recordingLive && recorder.walkSession == nil ? t("atlas.live") : recordingLabel)
                        .lineLimit(2).minimumScaleFactor(0.8)
                }
                .font(.subheadline.weight(.medium))
                .padding(.leading, recordingLive ? 7 : 14).padding(.trailing, 15)
                .frame(minHeight: 44).companionGlass(in: Capsule())
                .contentShape(Rectangle())
            }
            .accessibilityShowsLargeContentViewer { Label(recordingLabel, systemImage: recorder.recordingSymbol) }
            .accessibilityLabel(recordingLabel)
            .accessibilityHint(recorder.hasStarted || recorder.isEnabled ? t("recordSettings") : "")
            .accessibilityIdentifier("atlas.recording")
            Spacer(minLength: 0)
            Button(action: search) {
                Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                    .companionGlass(in: Circle())
                    .contentShape(Rectangle())
            }.accessibilityLabel(t("atlas.search")).accessibilityIdentifier("atlas.search")
            Menu {
                if failed == selected {
                    Button(t("atlas.memories"), systemImage: "book") { destination = .journal(selected) }
                }
                if let page, !page.ids.isEmpty {
                    Button(t("atlas.overview"), systemImage: "photo.on.rectangle") { showMemory(AtlasSelection()) }
                }
                Button(t("street.title"), systemImage: "storefront") { destination = .street }
                    .accessibilityIdentifier("atlas.street")
                Divider()
                Button(t("atlas.standard"), systemImage: "map", action: standard)
                    .accessibilityIdentifier("atlas.standard")
                Button(
                    NSLocalizedString("companion.tab.itinerary", comment: ""), systemImage: "calendar", action: trips
                )
                .accessibilityIdentifier("companion.surface.itinerary")
                Button(
                    NSLocalizedString("companion.tab.me", comment: ""), systemImage: "person.crop.circle",
                    action: account
                )
                .accessibilityIdentifier("companion.surface.me")
                if !recorder.hasStarted && !recorder.isEnabled {
                    Divider()
                    Button(t("recordSettings"), systemImage: "shoeprints.fill") { destination = .settings }
                }
            } label: {
                Image(systemName: "ellipsis").font(.title3.weight(.medium)).frame(width: 44, height: 44)
                    .companionGlass(in: Circle())
                    .contentShape(Rectangle())
            }.accessibilityLabel(t("atlas.menu")).accessibilityIdentifier("atlas.menu")
        }
    }

    private var recordingLive: Bool {
        recorder.walkSession != nil ||
            (recorder.isEnabled && recorder.authorization == .authorizedAlways && recorder.backgroundContinuousEnabled)
    }

    private var recordingLabel: String {
        recorder.hasStarted || recorder.isEnabled ? recorder.recordingStatus : t("atlas.enable")
    }

    private var footer: some View {
        VStack(spacing: 8) {
            HStack {
                if selected < today {
                    Button {
                        select(today)
                    } label: {
                        Label(t("today"), systemImage: "calendar")
                            .font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(minHeight: 44)
                            .companionGlass(in: Capsule())
                            .contentShape(Rectangle())
                    }.accessibilityIdentifier("atlas.today")
                } else if period == .day, let nextStop {
                    Button(action: revealRoute) {
                        Label(t("atlas.nextStop") + " · " + nextStop, systemImage: "figure.walk")
                            .font(.subheadline.weight(.medium)).lineLimit(1).padding(.horizontal, 14)
                            .frame(minHeight: 44).companionGlass(in: Capsule())
                            .contentShape(Rectangle())
                    }
                } else if active, period == .day, NotificationService.shared.showsWalkingHint(at: .now) {
                    TimelineView(.periodic(from: .now, by: 10)) { tick in
                        if NotificationService.shared.showsWalkingHint(at: tick.date) {
                            HStack(spacing: 4) {
                                Button {
                                    NotificationService.shared.dismissWalkingHint()
                                    search()
                                } label: {
                                    Label(t("atlas.rest"), systemImage: "cup.and.saucer")
                                        .font(.subheadline.weight(.medium)).padding(.leading, 12)
                                }
                                Button { NotificationService.shared.dismissWalkingHint() } label: {
                                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                                }.accessibilityLabel(NSLocalizedString("common.close", comment: ""))
                            }.companionGlass(in: Capsule(), interactive: false)
                        }
                    }
                } else if period == .day, page?.ids.isEmpty == true, let latest = window.latest, latest < today {
                    Button { select(latest) } label: {
                        Label(t("atlas.recent") + " · " + latest.formatted(.dateTime.month().day()), systemImage: "clock")
                            .font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(minHeight: 44)
                            .companionGlass(in: Capsule())
                            .contentShape(Rectangle())
                    }.accessibilityIdentifier("atlas.recent")
                } else if recorder.isEnabled && recorder.authorization == .authorizedWhenInUse
                    && recorder.backgroundContinuousEnabled
                {
                    Button(t("always")) { recorder.requestAlways() }
                        .font(.footnote.weight(.medium)).padding(.horizontal, 14).frame(minHeight: 44)
                        .companionGlass(in: Capsule())
                        .contentShape(Rectangle())
                }
                Spacer()
                if page?.bounds != nil {
                    Button {
                        recenter += 1
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 44, height: 44).companionGlass(in: Circle())
                            .contentShape(Rectangle())
                    }.accessibilityLabel(t("atlas.fit")).accessibilityIdentifier("atlas.fit")
                }
            }
            VStack(spacing: 5) {
                Capsule().fill(CompanionHomeStyle.secondaryInk.opacity(0.34))
                    .frame(width: 32, height: 4).padding(.top, 8)
                    .accessibilityHidden(true)
                periodPicker
                HStack(spacing: 0) {
                    arrow(-1)
                    if period == .day, let photo = page?.coverPhoto {
                        Button { showMemory(page?.memory.selection(for: photo)) } label: {
                            FootprintPhotoImage(entry: photo, isThumbnail: true)
                                .frame(width: 44, height: 44).clipShape(.rect(cornerRadius: 10))
                        }.padding(.trailing, 8).accessibilityLabel(t("photo"))
                    }
                    dayButton
                    if selected < today { arrow(1) }
                    Divider().frame(height: 32).padding(.horizontal, 6).accessibilityHidden(true)
                    conversationButton
                }
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: "© OpenStreetMap contributors · OpenFreeMap · © OpenMapTiles")
                        .fixedSize()
                    Text(verbatim: "© OpenStreetMap contributors\nOpenFreeMap · © OpenMapTiles")
                }
                .font(.caption2)
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.bottom, 11)
            }
            .padding(.horizontal, 8)
            .foregroundStyle(CompanionHomeStyle.ink)
            .background(CompanionHomeStyle.paper.opacity(reduceTransparency ? 1 : 0.94), in: .rect(cornerRadius: 26))
            .shadow(color: .black.opacity(0.1), radius: 12, y: 4)
            .highPriorityGesture(
                DragGesture(minimumDistance: 24).onEnded { gesture in
                    let value = gesture.translation
                    if abs(value.width) > abs(value.height) {
                        move(value.width < 0 ? 1 : -1)
                    } else if value.height < -30 {
                        destination = period == .day ? .journal(selected) : .memories
                    }
                })
        }
    }

    private var dayButton: some View {
        Button {
            if failed == selected { refresh += 1 }
            else if period == .day { destination = .journal(selected) }
            else if page != nil { showMemory(AtlasSelection()) }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(dateTitle)
                        .font(.system(.title3, design: .serif, weight: .semibold))
                        .lineLimit(2).minimumScaleFactor(0.85)
                    if period == .day && selected == today && !typeSize.isAccessibilitySize {
                        Text(selected, format: .dateTime.month().day())
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                }
                Text(summary).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .lineLimit(3)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityShowsLargeContentViewer { Text(dateTitle + "\n" + summary) }
        .accessibilityHint(failed == selected ? NSLocalizedString("common.retry", comment: "") : t("atlas.memories"))
        .accessibilityIdentifier("atlas.day")
    }

    private var conversationButton: some View {
        let title = NSLocalizedString("companion.tab.copilot", comment: "")
        return Button(action: conversation) {
            VStack(spacing: 0) {
                CompanionPortrait(style: preferences.agentIdentity.portrait, size: 36)
                if !typeSize.isAccessibilitySize {
                    Text(title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .frame(minWidth: 54, minHeight: 54)
            .padding(.horizontal, 5)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: "bubble.left") }
        .accessibilityIdentifier("companion.surface.now")
    }

    private func arrow(_ amount: Int) -> some View {
        Button {
            move(amount)
        } label: {
            Image(systemName: amount < 0 ? "chevron.backward" : "chevron.forward")
                .font(.body.weight(.semibold)).frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel(t(amount < 0 ? "previous" : "next"))
            .accessibilityIdentifier(amount < 0 ? "atlas.previous" : "atlas.next")
    }

    private func select(_ date: Date) {
        guard date <= today else { return }
        if period != .day { reset() }
        selected = date
    }

    private func move(_ delta: Int) {
        if let date = Calendar.current.date(byAdding: .day, value: delta, to: selected) { select(date) }
    }
    private func checkDate() {
        let current = Calendar.current.startOfDay(for: .now)
        if selected == today || selected > current { selectForMidnight(current) }
        today = current
    }
    private func selectForMidnight(_ date: Date) {
        if period != .day && selected != date { reset() }
        selected = date
    }
    private func reset() {
        selection = AtlasSelection()
        window = AtlasWindow()
        lastPage = nil
        lastDate = nil
        failed = nil
    }

    private func advance() {
        guard window.revision != recorder.revision else { return }
        let changes = recorder.atlasChanges(since: window.revision)
        if changes == nil ||
            [selection.visit, selection.photo].compactMap({ $0 }).contains(where: { changes?.ids.contains($0) == true }) {
            selection = AtlasSelection()
            if destination == .memories { destination = nil }
        }
        if let lastPage, !AtlasWindow.canKeepFrame(lastPage, after: changes) {
            self.lastPage = nil
            lastDate = nil
        }
        if period != .day {
            window = AtlasWindow()
        }
        window.advance(to: recorder.revision, changes: changes, calendar: .current)
    }

    private func invalidateChangedDays() {
        guard window.revision != recorder.revision else { return }
        advance()
        if window.pages[selected] == nil { refresh += 1 }
    }

    private func reload(_ key: Query) async {
        guard key.active, key.journal != nil, key.journal == snapshot else { return }
        reading = key
        await loadSelected(key)
        // Retain a completed first frame even during continuous GPS writes. Only
        // follow up if a write during this read actually touched the selected day.
        guard !Task.isCancelled, query == key else { return }
        reading = nil
        invalidateChangedDays()
        guard key == query, failed == nil, period == .day else { return }
        await preload(key)
    }

    private func loadSelected(_ key: Query) async {
        guard key.active, let journal = key.journal, journal == snapshot else { return }
        let calendar = Calendar.current
        advance()
        do {
            if window.pages[key.day] == nil {
                let value = try await recorder.atlasDay(on: key.day, calendar: calendar, period: key.period)
                guard query == key, !Task.isCancelled else { return }
                window.insert(value, on: key.day, selected: key.day, calendar: calendar)
            }
            if let updated = window.pages[key.day] {
                selection = updated.restored(selection)
            }
            lastPage = window.pages[key.day]
            lastDate = key.day
            failed = nil
            if key.day == today, key.period == .day, lastPage?.ids.isEmpty == true, !window.hasLatest {
                let recent = try? await recorder.latestMemory(before: today)
                guard query == key, !Task.isCancelled else { return }
                window.setLatest(recent.map { calendar.startOfDay(for: $0) })
            }
        } catch {
            guard query == key, !Task.isCancelled else { return }
            lastPage = nil
            lastDate = nil
            failed = key.day
        }
    }

    private func preload(_ key: Query) async {
        let calendar = Calendar.current
        // Preload local geometry only. Never send a request for an unvisited day.
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        try? await Task.sleep(for: .milliseconds(180))
        for date in AtlasWindow.neighbors(of: key.day, through: today, calendar: calendar) {
            guard !Task.isCancelled, query == key, destination == nil else { return }
            guard window.pages[date] == nil else { continue }
            let revision = recorder.revision
            if let value = try? await recorder.atlasDay(on: date, calendar: calendar),
                !Task.isCancelled, query == key, revision == recorder.revision
            {
                window.insert(value, on: date, selected: key.day, calendar: calendar)
            }
        }
    }
}

struct AtlasAccess: View {
    let recorder: FootprintRecorder
    var body: some View {
        Toggle(isOn: Binding(get: { recorder.atlasOnline }, set: { recorder.setAtlasOnline($0) })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(FootprintText.text("atlas.online"))
                Text(FootprintText.text("atlas.detail"))
                    .font(.footnote)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
