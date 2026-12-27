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
    @State private var day = FootprintMapDay()
    @State private var memory = AutomaticMemory()
    @State private var loaded: Date?
    @State private var failed = false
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
            day: selected, journal: recorder.journalSnapshot, revision: recorder.revision,
            active: active && phase == .active, clock: clockRevision)
    }

    private func t(_ key: String) -> String { FootprintText.text(key) }
    private var dateTitle: String {
        selected == today ? t("today") : selected.formatted(.dateTime.year().month().day())
    }
    private var summary: String {
        if failed || recorder.storageFailed { return t("localUnavailable") }
        if loaded != selected { return t("localLoading") }
        if memory.isEmpty && day.stops.isEmpty { return t("empty") }
        var parts: [String] = []
        if !day.routes.isEmpty { parts.append(t("atlas.route")) }
        if !day.stops.isEmpty { parts.append(String(format: t("visitCount"), day.stops.count)) }
        if memory.photos > 0 { parts.append(String(format: t("photoCount"), memory.photos)) }
        return parts.isEmpty ? t("atlas.points") : parts.joined(separator: " · ")
    }

    var body: some View {
        ZStack {
            if loaded == selected && recorder.journalSnapshot != nil {
                AtlasMap(
                    day: day, online: recorder.atlasOnline, recenter: recenter,
                    active: query.active && destination == nil, open: { destination = .journal },
                    permissions: { destination = .settings }
                )
                .ignoresSafeArea()
            }
            VStack(spacing: 0) {
                toolbar.padding(.horizontal, 17).padding(.top, 6)
                Spacer()
                footer
            }
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .foregroundStyle(CompanionHomeStyle.ink)
        .buttonStyle(.plain)
        .task(id: query) { await reload(query) }
        .onChange(of: recorder.journalSnapshot) { _, _ in
            loaded = nil
            day = .init()
            memory = .init()
            destination = nil
        }
        .onChange(of: phase) { _, value in if value == .active { checkDate() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            checkDate()
            loaded = nil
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
            Button(action: standard) {
                Label(t("atlas.search"), systemImage: "magnifyingglass")
                    .font(.body.weight(.medium)).lineLimit(1)
                    .padding(.horizontal, 17).frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .background(.regularMaterial, in: Capsule())
            }.accessibilityIdentifier("atlas.search")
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
                Image(systemName: "book").font(.title3).frame(width: 48, height: 48)
                    .background(.regularMaterial, in: Circle())
            }.accessibilityLabel(t("atlas.menu")).accessibilityIdentifier("atlas.menu")
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            HStack(alignment: .bottom) {
                Text(verbatim: "© OpenStreetMap contributors · OpenFreeMap · © OpenMapTiles")
                    .font(.caption2).lineLimit(1).minimumScaleFactor(0.8).padding(4).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                Spacer()
                Button {
                    recenter += 1
                } label: {
                    Image(systemName: "scope").font(.title3).frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }.accessibilityLabel(t("atlas.center"))
            }.padding(.horizontal, 16)
            VStack(spacing: 0) {
                Capsule().fill(.secondary.opacity(0.35)).frame(width: 34, height: 4).padding(.top, 9)
                HStack {
                    Button {
                        move(-1)
                    } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(t("previous"))
                    Button {
                        destination = .journal
                    } label: {
                        VStack(spacing: 5) {
                            Text(dateTitle).font(.system(.title3, design: .serif, weight: .semibold))
                            Text(summary).font(.subheadline).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.accessibilityIdentifier("atlas.day")
                    Button {
                        move(1)
                    } label: {
                        Image(systemName: "chevron.right").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(t("next")).disabled(selected >= today)
                }.padding(.vertical, 8)
                Divider().padding(.horizontal, 16)
                HStack {
                    Button {
                        destination = recorder.hasStarted || recorder.isEnabled ? .settings : .setup
                    } label: {
                        Label(
                            recorder.hasStarted || recorder.isEnabled ? recorder.recordingStatus : t("atlas.enable"),
                            systemImage: recorder.isEnabled ? "location.circle" : "location"
                        )
                        .frame(minHeight: 44)
                    }.accessibilityIdentifier("atlas.recording")
                    Spacer()
                    if selected < today {
                        Button(t("today")) {
                            followsLatest = false
                            selected = today
                        }.frame(minHeight: 44).accessibilityIdentifier("atlas.today")
                    } else if recorder.isEnabled && recorder.authorization == .authorizedWhenInUse
                        && recorder.backgroundContinuousEnabled
                    {
                        Button(t("always")) { recorder.requestAlways() }.frame(minHeight: 44)
                    } else {
                        Button(t("atlas.memories")) { destination = .journal }.frame(minHeight: 44)
                    }
                }.font(.footnote.weight(.medium)).padding(.horizontal, 20)
            }
            .background(CompanionHomeStyle.paper, in: .rect(topLeadingRadius: 26, topTrailingRadius: 26))
            .background(alignment: .bottom) {
                CompanionHomeStyle.paper.frame(height: 90).offset(y: 89)
            }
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

    private func move(_ delta: Int) {
        followsLatest = false
        if let date = Calendar.current.date(byAdding: .day, value: delta, to: selected) { selected = min(today, date) }
    }
    private func checkDate() {
        let current = Calendar.current.startOfDay(for: .now)
        if selected == today || selected > current { selected = current }
        today = current
    }
    private func reload(_ key: Query) async {
        guard key.active, key.journal != nil else { return }
        do {
            if loaded == key.day { try await Task.sleep(for: .milliseconds(300)) }
            // A quiet day opens the most recent real memory instead of an empty form.
            // Once the traveler browses history, never jump under their finger.
            if followsLatest, destination == nil {
                let next = Calendar.current.date(byAdding: .day, value: 1, to: today) ?? today
                let recent = try await recorder.latestMemory(before: next)
                guard query == key, !Task.isCancelled else { return }
                let best = recent.map { Calendar.current.startOfDay(for: $0) } ?? today
                if followsLatest && best != selected {
                    selected = best
                    return
                }
            }
            let counts = try await recorder.memory(on: key.day)
            let result = try await recorder.journalDay(on: key.day, allowedEntryIDs: nil, preview: false)
            guard query == key, !Task.isCancelled else { return }
            memory = counts
            day = result.map
            loaded = key.day
            failed = false
        } catch {
            guard query == key, !Task.isCancelled else { return }
            failed = true
            day = .init()
            memory = .init()
            loaded = key.day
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
