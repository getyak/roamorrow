import CoreLocation
import MapKit
import SwiftUI

struct AtlasHome: View {
    let active: Bool
    let standard: () -> Void
    let trips: () -> Void
    let account: () -> Void
    let conversation: () -> Void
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
    @State private var footerHeight: CGFloat = 126
    @State private var destination: Destination?
    @State private var recenter = 0
    @State private var followsLatest = true
    @State private var clockRevision = 0
    @Environment(\.scenePhase) private var phase

    enum Destination: String, Identifiable {
        case journal, setup, settings
        var id: String { rawValue }
    }
    private struct Query: Equatable {
        let day: Date
        let journal: FootprintJournalSnapshot?
        let revision: Int
        let active: Bool
        let clock: Int
    }
    private var query: Query {
        Query(
            day: selected, journal: recorder.journalSnapshot, revision: refresh,
            active: active && phase == .active, clock: clockRevision)
    }

    private func t(_ key: String) -> String { FootprintText.text(key) }
    private var dateTitle: String {
        selected == today ? t("today") : selected.formatted(.dateTime.year().month().day())
    }
    private var page: AtlasDay? {
        guard let snapshot, snapshot == recorder.journalSnapshot else { return nil }
        return window.pages[selected] ?? (lastDate == selected ? lastPage : nil)
    }

    private var summary: String {
        if failed == selected || recorder.storageFailed { return t("localUnavailable") }
        guard let page else { return t("localLoading") }
        let day = page.map
        if day.entries.isEmpty { return t("empty") }
        var parts: [String] = []
        if let event = page.story.highlight, case .travel(let mode) = event.kind {
            parts.append(mode == .movement ? t("atlas.route") : event.title)
        }
        if page.story.stopCount > 0 { parts.append(String(format: t("visitCount"), page.story.stopCount)) }
        if !page.story.gaps.isEmpty { parts.append(t("story.gapShort")) }
        if page.photoCount > 0 { parts.append(String(format: t("photoCount"), page.photoCount)) }
        return parts.isEmpty ? t("atlas.points") : parts.joined(separator: " · ")
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let journal = recorder.journalSnapshot {
                    AtlasMap(
                        page: page, date: selected, scope: journal.journal.scope,
                        top: geometry.safeAreaInsets.top + 72, bottom: geometry.safeAreaInsets.bottom + footerHeight,
                        online: recorder.atlasOnline, recenter: recenter,
                        active: query.active && destination == nil, open: { destination = .journal },
                        permissions: { destination = .settings }
                    )
                    .id(journal)
                    .ignoresSafeArea()
                }
                VStack(spacing: 0) {
                    toolbar.padding(.top, 6)
                    Spacer(minLength: 4)
                    footer
                        .background(
                            GeometryReader { proxy in
                                Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                    footerHeight = height
                                }
                            })
                }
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
        .sheet(item: $destination) { destination in
            switch destination {
            case .journal: FootprintJournalView(date: selected)
            case .settings: NavigationStack { FootprintSettingsView(showsDone: true) }
            case .setup: FootprintRecordingWelcome(recorder: recorder)
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                destination = recorder.hasStarted || recorder.isEnabled ? .settings : .setup
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: recordingLive ? "location.fill" : "location.circle")
                        .foregroundStyle(recordingLive ? Color.teal : .primary)
                    Text(recordingLive ? t("atlas.live") : recordingLabel)
                        .lineLimit(2).minimumScaleFactor(0.8)
                }
                .font(.subheadline.weight(.semibold)).padding(.horizontal, 15)
                .frame(minHeight: 44).background(.regularMaterial, in: Capsule())
            }
            .accessibilityLabel(recordingLabel)
            .accessibilityIdentifier("atlas.recording")
            Spacer(minLength: 0)
            Button(action: standard) {
                Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }.accessibilityLabel(t("atlas.search")).accessibilityIdentifier("atlas.search")
            Menu {
                Button(t("atlas.memories"), systemImage: "book") { destination = .journal }
                Button(t("atlas.standard"), systemImage: "map", action: standard)
                Button(
                    NSLocalizedString("companion.tab.itinerary", comment: ""), systemImage: "calendar", action: trips)
                Button(t("recordSettings"), systemImage: "location.circle") { destination = .settings }
                Button(
                    NSLocalizedString("companion.tab.copilot", comment: ""), systemImage: "bubble.left",
                    action: conversation
                )
                .accessibilityIdentifier("companion.surface.now")
                Button(
                    NSLocalizedString("companion.tab.me", comment: ""), systemImage: "person.crop.circle",
                    action: account
                )
                .accessibilityIdentifier("companion.surface.me")
            } label: {
                Image(systemName: "ellipsis").font(.title3.weight(.medium)).frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }.accessibilityLabel(t("atlas.menu")).accessibilityIdentifier("atlas.menu")
        }
    }

    private var recordingLive: Bool {
        recorder.isEnabled && recorder.authorization == .authorizedAlways && recorder.backgroundContinuousEnabled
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
                            .background(.regularMaterial, in: Capsule())
                    }.accessibilityIdentifier("atlas.today")
                } else if recorder.isEnabled && recorder.authorization == .authorizedWhenInUse
                    && recorder.backgroundContinuousEnabled
                {
                    Button(t("always")) { recorder.requestAlways() }
                        .font(.footnote.weight(.medium)).padding(.horizontal, 14).frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                }
                Spacer()
                if page?.bounds != nil {
                    Button {
                        recenter += 1
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 44, height: 44).background(.regularMaterial, in: Circle())
                    }.accessibilityLabel(t("showFullDay")).accessibilityIdentifier("atlas.fit")
                }
            }
            VStack(spacing: 3) {
                Capsule().fill(.secondary.opacity(0.38)).frame(width: 32, height: 4).padding(.top, 8)
                HStack(spacing: 0) {
                    arrow(-1)
                    Button {
                        if failed == selected { refresh += 1 } else { destination = .journal }
                    } label: {
                        VStack(spacing: 4) {
                            Text(dateTitle).font(.headline).multilineTextAlignment(.center)
                            Text(summary).font(.subheadline).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        }.padding(.vertical, 6).frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
                    }.accessibilityHint(t("atlas.memories")).accessibilityIdentifier("atlas.day")
                    arrow(1).disabled(selected >= today)
                }
                Text(verbatim: "© OpenStreetMap contributors · OpenFreeMap · © OpenMapTiles")
                    .font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 10).padding(.bottom, 10)
            }
            .padding(.horizontal, 5)
            .background(.regularMaterial, in: .rect(cornerRadius: 26))
            .shadow(color: .black.opacity(0.09), radius: 8, y: 3)
            .highPriorityGesture(
                DragGesture(minimumDistance: 24).onEnded { gesture in
                    let value = gesture.translation
                    if abs(value.width) > abs(value.height) {
                        move(value.width < 0 ? 1 : -1)
                    } else if value.height < -30 {
                        destination = .journal
                    }
                })
        }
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
        followsLatest = false
        selected = date
    }

    private func move(_ delta: Int) {
        if let date = Calendar.current.date(byAdding: .day, value: delta, to: selected) { select(date) }
    }
    private func checkDate() {
        let current = Calendar.current.startOfDay(for: .now)
        if selected == today || selected > current { selected = current }
        today = current
    }
    private func reset() {
        window = AtlasWindow()
        lastPage = nil
        lastDate = nil
        failed = nil
    }

    private func advance() {
        guard window.revision != recorder.revision else { return }
        let changes = recorder.atlasChanges(since: window.revision)
        if let lastPage, !AtlasWindow.canKeepFrame(lastPage, after: changes) {
            self.lastPage = nil
            lastDate = nil
        }
        window.advance(to: recorder.revision, changes: changes, calendar: .current)
    }

    private func invalidateChangedDays() {
        guard window.revision != recorder.revision else { return }
        advance()
        if window.pages[selected] == nil || (followsLatest && selected != today) { refresh += 1 }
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
        guard key == query, failed == nil else { return }
        await preload(key)
    }

    private func loadSelected(_ key: Query) async {
        guard key.active, let journal = key.journal, journal == snapshot else { return }
        let calendar = Calendar.current
        advance()
        do {
            if followsLatest, destination == nil {
                if !window.hasLatest {
                    let next = calendar.date(byAdding: .day, value: 1, to: today) ?? today
                    let recent = try await recorder.latestMemory(before: next)
                    guard query == key, !Task.isCancelled else { return }
                    window.setLatest(recent.map { calendar.startOfDay(for: $0) })
                }
                let best = window.latest ?? today
                if followsLatest && best != selected {
                    selected = best
                    return
                }
            }
            if window.pages[key.day] == nil {
                let value = try await recorder.atlasDay(on: key.day, calendar: calendar)
                guard query == key, !Task.isCancelled else { return }
                window.insert(value, on: key.day, selected: key.day, calendar: calendar)
            }
            lastPage = window.pages[key.day]
            lastDate = key.day
            failed = nil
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
                Text(FootprintText.text("atlas.detail")).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
