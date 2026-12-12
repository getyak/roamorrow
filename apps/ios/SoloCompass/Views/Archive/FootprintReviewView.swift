import CoreLocation
import MapKit
import SwiftUI
import UIKit

enum FootprintReviewPage: String, CaseIterable, Identifiable {
    case yesterday, position, recent, longest

    var id: String { rawValue }
    var title: String { FootprintText.text("review." + rawValue) }

    var icon: String {
        switch self {
        case .yesterday: "calendar"
        case .position: "clock"
        case .recent: "mappin.and.ellipse"
        case .longest: "chart.bar.xaxis"
        }
    }
}

struct FootprintReviewLinks: View {
    var inList = true

    var body: some View {
        ForEach(FootprintReviewPage.allCases) { page in
            NavigationLink {
                FootprintReviewView(page: page)
            } label: {
                HStack {
                    Label(page.title, systemImage: page.icon)
                    if !inList {
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("footprints.review." + page.rawValue)
        }
    }
}

private struct FootprintReviewAccess: Equatable {
    let journal: FootprintJournalIdentity?
    let historyRevision: UInt64

    @MainActor init(_ recorder: FootprintRecorder) {
        journal = recorder.journalIdentity
        historyRevision = recorder.reviewAccessRevision
    }
}

@MainActor
private struct FootprintReviewView: View {
    let page: FootprintReviewPage
    @Environment(\.scenePhase) private var scenePhase
    @State private var recorder = FootprintRecorder.shared
    @State private var loaded: Loaded?
    @State private var loadFailed = false
    @State private var retry = 0

    private struct Loaded {
        let access: FootprintReviewAccess
        let review: FootprintReview
    }

    private struct Query: Equatable {
        let access: FootprintReviewAccess
        let revision: Int
        let retry: Int
    }

    private var query: Query {
        Query(access: FootprintReviewAccess(recorder), revision: recorder.revision, retry: retry)
    }

    var body: some View {
        List {
            if let loaded, loaded.access == query.access {
                content(loaded.review, access: loaded.access)
            } else if loadFailed {
                ContentUnavailableView {
                    Label(t("loadFailed"), systemImage: "exclamationmark.circle")
                } actions: {
                    Button(FootprintText.text("filterRetry")) { retry += 1 }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            retry += 1
        }
        .task(id: scenePhase == .active ? query : nil) {
            if scenePhase == .active { await load(query) }
        }
    }

    private func load(_ requested: Query) async {
        loadFailed = false
        let now = Date()
        let calendar = Calendar.current
        do {
            let review: FootprintReview
            #if DEBUG
            if FootprintRoutePreviewFixture.isEnabled {
                review = FootprintReview(entries: FootprintRoutePreviewFixture.entries(today: calendar.startOfDay(for: now)),
                                         now: now, calendar: calendar)
            } else {
                review = try await recorder.reviewHistory(now: now, calendar: calendar)
            }
            #else
            review = try await recorder.reviewHistory(now: now, calendar: calendar)
            #endif
            guard !Task.isCancelled, query == requested else { return }
            loaded = Loaded(access: requested.access, review: review)
        } catch {
            guard !Task.isCancelled, query == requested else { return }
            loaded = nil
            loadFailed = true
        }
    }

    @ViewBuilder private func content(_ review: FootprintReview, access: FootprintReviewAccess) -> some View {
        switch page {
        case .yesterday:
            yesterday(review, access: access)
        case .position:
            FootprintTimeLookup(review: review)
        case .recent, .longest:
            places(page == .longest ? review.longestPlaces : review.recentPlaces, window: review.window, access: access)
        }
    }

    @ViewBuilder private func yesterday(_ review: FootprintReview, access: FootprintReviewAccess) -> some View {
        Section {
            if review.yesterdayVisits.isEmpty {
                Text(t("noVisits")).foregroundStyle(.secondary)
            }
            ForEach(review.yesterdayVisits) { visit in
                NavigationLink {
                    ScopedFootprintDetail(access: access) {
                        FootprintVisitDetail(visit: visit, windowLabel: t("yesterdayDuration"))
                    }
                } label: {
                    FootprintVisitSummary(visit: visit, showsName: true, duration: visit.secondsInWindow)
                }
            }
            NavigationLink {
                ScopedFootprintDetail(access: access) {
                    FootprintJournalView(date: review.window.yesterday, fixedDay: true, inHistory: true)
                }
            } label: {
                Label(t("dayMap"), systemImage: "map")
            }
            .accessibilityIdentifier("footprints.review.dayMap")
        } header: {
            Text(review.window.yesterday.formatted(date: .complete, time: .omitted))
        } footer: {
            Text(t("recordedOnly"))
        }

        if !review.yesterdayGaps.isEmpty {
            Section(t("routeGaps")) {
                ForEach(review.yesterdayGaps) { gap in
                    Label(timeRange(gap.start, gap.end), systemImage: "line.diagonal")
                        .accessibilityIdentifier("footprints.review.routeGap")
                }
            }
        }
    }

    private func places(_ places: [FootprintReview.Place], window: FootprintReview.Window,
                        access: FootprintReviewAccess) -> some View {
        Section {
            if places.isEmpty {
                Text(t(page == .longest ? "noTimedVisits" : "noVisits")).foregroundStyle(.secondary)
            }
            let unresolved = places.filter { $0.name == nil }
            ForEach(places.filter { $0.name != nil }) { rowForPlace($0, access: access) }
            if !unresolved.isEmpty {
                DisclosureGroup(FootprintText.text("recognition.unresolved")) {
                    ForEach(unresolved) { rowForPlace($0, access: access) }
                }
            }
        } header: {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("recentWindow"))
                Text(Date.IntervalFormatStyle().month().day().format(window.recentStart..<window.now))
            }
            .textCase(nil)
        } footer: {
            Text(t(page == .longest ? "rankingCoverage" : "recordedOnly"))
        }
    }

    private func rowForPlace(_ place: FootprintReview.Place, access: FootprintReviewAccess) -> some View {
        NavigationLink {
            ScopedFootprintDetail(access: access) {
                FootprintPlaceDetail(place: place, showsTotal: page == .longest, access: access)
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(place.name ?? t("unnamed"))
                if let area = areaLabel(place.latest.entry) {
                    Text(area).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(page == .longest
                     ? formatted("total", durationLabel(place.totalSeconds))
                     : formatted("lastVisit", stamp(place.latest.entry.date)))
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(visitCount(place.visits.count)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("footprints.review.place")
    }

}

private struct FootprintTimeLookup: View {
    let review: FootprintReview
    @State private var dayOffset = -1
    @State private var time: Date

    init(review: FootprintReview) {
        self.review = review
        let yesterday = review.window.yesterday
        let calendar = review.window.calendar
        _time = State(initialValue: calendar.date(bySettingHour: 12, minute: 0, second: 0, of: yesterday) ?? yesterday)
    }

    private var day: Date { dayOffset == -1 ? review.window.yesterday : review.window.dayBefore }

    private var selectedTime: Date? {
        let calendar = review.window.calendar
        let components = calendar.dateComponents([.hour, .minute], from: time)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day, matchingPolicy: .strict)
            .flatMap { calendar.isDate($0, inSameDayAs: day) ? $0 : nil }
    }

    var body: some View {
        Section {
            Picker(t("lookupDay"), selection: $dayOffset) {
                Text(t("dayYesterday")).tag(-1)
                Text(t("dayBefore")).tag(-2)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("footprints.review.lookupDay")
            DatePicker(t("lookupTime"), selection: $time, displayedComponents: .hourAndMinute)
                .accessibilityIdentifier("footprints.review.lookupTime")
        } header: {
            Text(day.formatted(date: .complete, time: .omitted))
        }
        Section {
            if let selectedTime {
                result(at: selectedTime)
            } else {
                Label(t("invalidTime"), systemImage: "exclamationmark.circle")
            }
        } header: {
            if let selectedTime { Text(stamp(selectedTime)) }
        }
    }

    @ViewBuilder private func result(at selectedTime: Date) -> some View {
        switch review.position(at: selectedTime) {
        case .visit(let entry):
            evidence(entry, title: entry.label == nil ? areaLabel(entry) ?? FootprintText.title(entry) : FootprintText.title(entry),
                     status: t("recordedVisit"))
        case .sample(let entry):
            evidence(entry, title: areaLabel(entry) ?? t("approximate"),
                     status: formatted("sampleTime", stamp(entry.date)))
        case .missing(let before, let after):
            Label(t(before == nil && after == nil ? "noLocation" : "locationGap"),
                  systemImage: "exclamationmark.circle")
                .font(.headline)
                .accessibilityIdentifier("footprints.review.locationGap")
            if let before { LabeledContent(t("beforeGap"), value: stamp(before)) }
            if let after { LabeledContent(t("afterGap"), value: stamp(after)) }
        }
    }

    @ViewBuilder private func evidence(_ entry: FootprintEntry, title: String, status: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline)
            Text(status).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("footprints.review.positionResult")
        FootprintReviewMap(entry: entry, title: title)
    }
}

private struct FootprintPlaceDetail: View {
    let place: FootprintReview.Place
    let showsTotal: Bool
    let access: FootprintReviewAccess
    @State private var recorder = FootprintRecorder.shared
    @State private var showEditor = false

    private var entry: FootprintEntry { recorder.reviewPresentation(of: place.namedOrLatest.entry) }

    var body: some View {
        List {
            Section {
                FootprintStopTools(entry: entry, edit: { showEditor = true }, placeVisitIDs: place.visits.map(\.id))
            }
            if showsTotal {
                Section {
                    Text(formatted("total", durationLabel(place.totalSeconds))).font(.headline)
                    if let longest = place.longestVisit, let seconds = longest.secondsInWindow {
                        Text(formatted("biggestVisit", durationLabel(seconds), stamp(longest.entry.date)))
                    }
                } footer: {
                    Text(t("rankingCoverage"))
                }
            }
            Section(visitCount(place.visits.count)) {
                ForEach(place.visits) { visit in
                    NavigationLink {
                        ScopedFootprintDetail(access: access) {
                            FootprintVisitDetail(visit: visit, windowLabel: showsTotal ? t("recentDuration") : nil)
                        }
                    } label: {
                        FootprintVisitSummary(visit: visit, showsName: false, duration: visit.durationSeconds)
                    }
                    .accessibilityIdentifier("footprints.review.visit")
                }
            }
            FootprintNearbyPlaces(entry: entry) { showEditor = true }
        }
        .sheet(isPresented: $showEditor) {
            FootprintStopEditor(entry: entry, placeVisitIDs: place.visits.map(\.id))
        }
        .navigationTitle(FootprintText.title(entry))
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct ScopedFootprintDetail<Content: View>: View {
    let access: FootprintReviewAccess
    @ViewBuilder let content: () -> Content
    @State private var recorder = FootprintRecorder.shared

    var body: some View {
        if FootprintReviewAccess(recorder) == access {
            content()
        } else {
            ContentUnavailableView(t("accountChanged"), systemImage: "lock")
        }
    }
}

@MainActor
private struct FootprintVisitDetail: View {
    @State private var showEditor = false
    @State private var updatedEntry: FootprintEntry?
    @State private var recorder = FootprintRecorder.shared
    let visit: FootprintReview.Visit
    let windowLabel: String?

    private var entry: FootprintEntry { updatedEntry ?? visit.entry }

    var body: some View {
        List {
            Section { FootprintStopTools(entry: entry) { showEditor = true } }
            Section {
                LabeledContent(t("arrived"), value: stamp(entry.date))
                LabeledContent(t("departed"), value: visit.departure.map(stamp) ?? t("unknown"))
                LabeledContent(t("stayed"), value: visit.durationSeconds.map(durationLabel) ?? t("unknown"))
                if let windowLabel, let duration = visit.secondsInWindow, duration != visit.durationSeconds {
                    LabeledContent(windowLabel, value: durationLabel(duration))
                }
            } footer: {
                FootprintStopSuggestionCard(entry: entry) { showEditor = true }
                    .textCase(nil)
            }
            FootprintNearbyPlaces(entry: entry) { showEditor = true }
            if let accuracy = entry.accuracy, accuracy.isFinite, (0...100_000).contains(accuracy) {
                Text(formatted("accuracy", Int(accuracy.rounded()).formatted()))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .toolbar {
            Button(FootprintText.text("nameStop"), systemImage: "pencil") { showEditor = true }
                .accessibilityIdentifier("footprints.recognition.edit")
        }
        .sheet(isPresented: $showEditor, onDismiss: refreshEntry) { FootprintStopEditor(entry: entry) }
        .task(id: recorder.revision) { refreshEntry() }
        .navigationTitle(FootprintText.title(entry))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func refreshEntry() {
        if let updated = recorder.displayedVisit(id: visit.id), updated != entry { updatedEntry = updated }
    }
}

private struct FootprintVisitSummary: View {
    let visit: FootprintReview.Visit
    let showsName: Bool
    let duration: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsName {
                Text(FootprintText.title(visit.entry)).font(.headline)
                if let area = areaLabel(visit.entry) {
                    Text(area).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Text(visit.departure.map { timeRange(visit.entry.date, $0) } ?? stamp(visit.entry.date))
                .font(.subheadline)
            Text(duration.map { formatted("estimatedDuration", durationLabel($0)) } ?? t("unknownDuration"))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

@MainActor
private struct FootprintReviewMap: View {
    let entry: FootprintEntry
    let title: String
    @State private var space = MapKitCoordinateSpace.shared

    var body: some View {
        if let coordinate = entry.coordinate {
            Section {
                if let display = space.renderProjection().coordinate(for: coordinate) {
                    Map(initialPosition: .region(.init(center: display, latitudinalMeters: 550, longitudinalMeters: 550)),
                        interactionModes: []) {
                        Marker(title, coordinate: display).tint(FootprintStyle.accent)
                    }
                    .id(entry.id)
                    .frame(height: 180)
                    .listRowInsets(EdgeInsets())
                } else {
                    Label(t("mapUnavailable"), systemImage: "map")
                }
                if let accuracy = entry.accuracy, accuracy.isFinite, (0...100_000).contains(accuracy) {
                    Text(formatted("accuracy", Int(accuracy.rounded()).formatted()))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .task(id: MapCalibrationTarget.targets(for: [coordinate])) {
                await MapCalibrationTarget.refresh(MapCalibrationTarget.targets(for: [coordinate]), using: space)
            }
        }
    }
}

private func t(_ key: String) -> String { FootprintText.text("review." + key) }

private func formatted(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: t(key), locale: .current, arguments: arguments)
}

private func stamp(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

private func timeRange(_ start: Date, _ end: Date) -> String {
    let departure = end.formatted(date: Calendar.current.isDate(start, inSameDayAs: end) ? .omitted : .abbreviated,
                                  time: .shortened)
    return formatted("timeRange", stamp(start), departure)
}

private func durationLabel(_ seconds: Int) -> String {
    let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
    return Duration.seconds(seconds).formatted(.units(allowed: units, width: .wide))
}

private func areaLabel(_ entry: FootprintEntry) -> String? {
    let parts = [entry.district, entry.city].compactMap { $0 }.filter { !$0.isEmpty }
    return parts.isEmpty ? nil : parts.joined(separator: ", ")
}

private func visitCount(_ count: Int) -> String {
    String.localizedStringWithFormat(t("visitCount"), count)
}
