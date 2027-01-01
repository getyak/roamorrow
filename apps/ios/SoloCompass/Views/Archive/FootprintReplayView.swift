import MapKit
import SwiftUI
import UIKit

struct FootprintReplayView: View {
    struct Draft: Identifiable {
        let id = UUID()
        let date: Date
        let day: FootprintMapDay
        let snapshot: FootprintJournalSnapshot
        let story: FootprintDayStory
        let allowedEntryIDs: Set<UUID>?
    }

    private enum Sheet: Identifiable {
        case postcard(FootprintPostcardSheet.Draft)
        case correction(FootprintReplay.Event)

        var id: String {
            switch self {
            case .postcard: "postcard"
            case .correction(let event): event.id
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var recorder = FootprintRecorder.shared
    @State private var replay: FootprintReplay
    @State private var elapsed = 0.0
    @State private var playing = false
    @State private var showsDayMap = false
    @State private var selectedID: String?
    @State private var sheet: Sheet?
    @State private var film: FootprintFilmDraft?
    @State private var filmInvalidated = false

    let draft: Draft

    init(draft: Draft) {
        self.draft = draft
        _replay = State(initialValue: FootprintReplay(day: draft.day, date: draft.date))
    }

    private var instant: Int64 { replay.start + Int64((elapsed * 1_000).rounded()) }

    private var selection: FootprintReplay.Event? {
        if let selectedID, let selected = replay.events.first(where: { $0.id == selectedID }) { return selected }
        return replay.event(at: instant)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    masthead
                    let selectedEvent = selection
                    VStack(spacing: 0) {
                        FootprintReplayMap(replay: replay, instant: instant, selection: selectedEvent,
                                           showsDayMap: $showsDayMap, animateStage: !reduceMotion)
                            .frame(height: 258)
                        player(selection: selectedEvent)
                    }
                    .background(FootprintPaperMap.sea)
                    .clipShape(.rect(cornerRadius: 26))
                    timeline(selection: selectedEvent)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .toolbarBackground(CompanionHomeStyle.paper, for: .navigationBar)
            .navigationTitle(FootprintReplayText.text("title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(FootprintText.text("film.entry"), systemImage: "play.rectangle") {
                        playing = false
                        film = FootprintFilmDraft.make(date: draft.date, day: draft.day, story: draft.story,
                                                       snapshot: draft.snapshot, allowedEntryIDs: draft.allowedEntryIDs,
                                                       inHistory: false, recorder: recorder)
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("footprints.replay.film")
                    .disabled(recorder.journalSnapshot != draft.snapshot)
                    Button(FootprintText.text("postcard.create"), systemImage: "square.and.arrow.up") {
                        playing = false
                        sheet = .postcard(.init(date: draft.date, day: draft.day, snapshot: draft.snapshot))
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("footprints.replay.postcard")
                    .disabled(recorder.journalSnapshot != draft.snapshot)
                }
            }
            .sheet(item: $sheet) { destination in
                switch destination {
                case .postcard(let postcard):
                    FootprintPostcardSheet(draft: postcard)
                case .correction(let event):
                    FootprintActivityCorrectionSheet(event: event) { activity in
                        guard recorder.setActivityCorrection(activity, eventID: event.id, snapshot: draft.snapshot) else {
                            return false
                        }
                        reloadCorrections()
                        return true
                    }
                }
            }
        }
        .tint(CompanionHomeStyle.accent)
        .task {
            guard recorder.journalSnapshot == draft.snapshot else {
                dismiss()
                return
            }
            reloadCorrections()
        }
        .task(id: playing) { if playing { await play() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { playing = false } }
        .onChange(of: recorder.journalSnapshot) { _, snapshot in
            if snapshot != draft.snapshot {
                if film == nil { dismiss() } else { filmInvalidated = true }
            }
        }
        .fullScreenCover(item: $film, onDismiss: { if filmInvalidated { dismiss() } }) { draft in
            FootprintFilmSheet(draft: draft)
        }
    }

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(draft.date.formatted(.dateTime.month(.wide).day().weekday(.wide)))
                .font(.system(.title2, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            Text(summary)
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .accessibilityIdentifier("footprints.replay.savedCounts")
        }
    }

    private var summary: String {
        let key: String
        switch (replay.pointCount == 1, replay.stops.count == 1) {
        case (true, true): key = "summaryOneOfEach"
        case (true, false): key = "summaryOneSample"
        case (false, true): key = "summaryOneVisit"
        case (false, false): key = "summary"
        }
        return String.localizedStringWithFormat(FootprintReplayText.text(key), replay.pointCount, replay.stops.count)
    }

    private func player(selection: FootprintReplay.Event?) -> some View {
        let accent = FootprintReplayStyle.mapInk(selection?.activity)
        let readout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Button {
                    if !playing {
                        selectedID = nil
                        if elapsed >= replay.duration { elapsed = 0 }
                    }
                    playing.toggle()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .foregroundStyle(FootprintPaperMap.sea)
                        .background(accent, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(replay.duration <= 0)
                .accessibilityLabel(FootprintReplayText.text(playing ? "pause" : "play"))
                .accessibilityIdentifier("footprints.replay.play")

                VStack(alignment: .leading, spacing: 0) {
                    readout {
                        Text(FootprintReplayText.time(instant)).fontWeight(.semibold)
                            .accessibilityIdentifier("footprints.replay.time")
                        if !typeSize.isAccessibilitySize { Spacer() }
                        Text(FootprintReplayText.time(replay.end)).foregroundStyle(FootprintPaperMap.paper.opacity(0.74))
                    }
                    .font(.caption.monospacedDigit())
                    Slider(value: Binding(get: { elapsed }, set: {
                        playing = false
                        selectedID = nil
                        elapsed = min($0, replay.duration)
                    }), in: 0...max(1, replay.duration))
                    .tint(accent)
                    .disabled(replay.duration <= 0)
                    .accessibilityLabel(FootprintReplayText.text("scrub"))
                    .accessibilityValue(FootprintReplayText.time(instant))
                    .accessibilityIdentifier("footprints.replay.scrub")
                    bands
                }
            }
            if let selection {
                readout {
                    Text(FootprintReplayText.detail(selection))
                        .foregroundStyle(FootprintPaperMap.paper.opacity(0.82))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let duration = FootprintReplayText.duration(selection) {
                        Text(duration)
                            .fontWeight(.semibold)
                            .foregroundStyle(accent)
                    }
                }
                .font(.footnote)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("footprints.replay.currentEvidence")
            }
        }
        .foregroundStyle(FootprintPaperMap.paper)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 16)
        .padding(.top, 9)
        .padding(.bottom, 13)
        .background(FootprintPaperMap.deepJade)
        .animation(playing && !reduceMotion ? .easeInOut(duration: 0.20) : nil, value: selection?.activity)
    }

    private var bands: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / max(1_000, Double(replay.end - replay.start))
            ZStack(alignment: .leading) {
                Capsule().fill(FootprintPaperMap.paper.opacity(0.22))
                ForEach(replay.events) { event in
                    if event.kind != .gap {
                        Capsule()
                            .fill(FootprintReplayStyle.mapInk(event.activity).opacity(event.activity == nil ? 0.52 : 1))
                            .frame(width: max(2, Double(event.end - event.start) * scale))
                            .offset(x: Double(event.start - replay.start) * scale)
                    }
                }
            }
            .clipped()
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }

    private func timeline(selection: FootprintReplay.Event?) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            Text(FootprintReplayText.text("timeline"))
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 6)
            ForEach(replay.events) { event in
                let active = selection?.id == event.id
                HStack(spacing: 2) {
                    Button { select(event) } label: {
                        eventLabel(event)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("footprints.replay.event." + event.kind.rawValue)
                    if !FootprintReplayText.choices(event).isEmpty {
                        Button {
                            select(event)
                            sheet = .correction(event)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(FootprintReplayText.text("editActivity"))
                        .accessibilityIdentifier("footprints.replay.edit." + (event.activity?.rawValue ?? event.kind.rawValue))
                    }
                }
                .background(active ? FootprintReplayStyle.tint(event.activity).opacity(0.11) : Color.clear,
                            in: .rect(cornerRadius: 14))
                .overlay {
                    if active {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(FootprintReplayStyle.tint(event.activity), lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                if event.id != replay.events.last?.id {
                    Rectangle().fill(CompanionHomeStyle.line)
                        .frame(height: 1)
                        .padding(.leading, 54)
                }
            }
        }
    }

    private func eventLabel(_ event: FootprintReplay.Event) -> some View {
        let tint = FootprintReplayStyle.tint(event.activity)
        let stacked = typeSize >= .xxLarge
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return layout {
            FootprintActivityStamp(symbol: event.activity?.symbol ?? event.kind.symbol, tint: tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(FootprintReplayText.title(event))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                Text(FootprintReplayText.detail(event))
                    .font(.caption)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            if !stacked { Spacer(minLength: 4) }
            VStack(alignment: stacked ? .leading : .trailing, spacing: 3) {
                Text(FootprintReplayText.time(event.start))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                if let duration = FootprintReplayText.duration(event) {
                    Text(duration)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.leading, 8)
        .padding(.trailing, 7)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .multilineTextAlignment(.leading)
        .contentShape(Rectangle())
    }

    private func select(_ event: FootprintReplay.Event) {
        playing = false
        showsDayMap = false
        selectedID = event.id
        let target = event.kind == .gap ? event.start + (event.end - event.start) / 2 : event.start
        elapsed = Double(target - replay.start) / 1_000
    }

    private func reloadCorrections() {
        let previousTime = instant
        replay = FootprintReplay(day: draft.day, date: draft.date, corrections: recorder.activityCorrections(for: draft.snapshot))
        elapsed = Double(min(replay.end, max(replay.start, previousTime)) - replay.start) / 1_000
    }

    private func play() async {
        let speed = max(15, replay.duration / 30)
        let clock = ContinuousClock()
        let start = clock.now
        let initial = elapsed
        while !Task.isCancelled && playing {
            do {
                try await clock.sleep(for: .milliseconds(reduceMotion ? 150 : 40))
            } catch {
                return
            }
            guard !Task.isCancelled && playing else { return }
            let delta = start.duration(to: clock.now).components
            elapsed = min(replay.duration, initial + (Double(delta.seconds) + Double(delta.attoseconds) / 1e18) * speed)
            if elapsed >= replay.duration { playing = false }
        }
    }
}

private struct FootprintActivityCorrectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var choiceHeight: CGFloat = 52
    @State private var activity: FootprintActivity?
    @State private var failed = false
    let event: FootprintReplay.Event
    let save: (FootprintActivity?) -> Bool

    init(event: FootprintReplay.Event, save: @escaping (FootprintActivity?) -> Bool) {
        self.event = event
        self.save = save
        _activity = State(initialValue: event.activity)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent(FootprintReplayText.title(event), value: FootprintReplayText.time(event.start))
                        .font(.subheadline)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .padding(.bottom, 6)
                    ForEach(FootprintReplayText.choices(event), id: \.self) { choice in
                        Button {
                            activity = choice
                            failed = false
                        } label: {
                            HStack(spacing: 10) {
                                FootprintActivityStamp(symbol: choice.symbol, tint: FootprintReplayStyle.tint(choice))
                                Text(choice.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(CompanionHomeStyle.ink)
                                Spacer()
                                if activity == choice {
                                    Image(systemName: "checkmark")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(CompanionHomeStyle.accent)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 9)
                            .frame(minHeight: 44)
                            .background(activity == choice ? CompanionHomeStyle.outgoing : Color.clear,
                                        in: .rect(cornerRadius: 14))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(activity == choice ? .isSelected : [])
                        .accessibilityIdentifier("footprints.replay.choice." + choice.rawValue)
                    }
                    if event.corrected {
                        Button(FootprintReplayText.text("restoreActivity")) { commit(nil) }
                            .font(.subheadline)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("footprints.replay.restoreActivity")
                    }
                    if failed { Text(FootprintText.text("storageError")).foregroundStyle(.secondary) }
                }
                .padding(20)
            }
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .toolbarBackground(CompanionHomeStyle.paper, for: .navigationBar)
            .navigationTitle(FootprintReplayText.text("editActivity"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(FootprintText.text("save")) { commit(activity) }
                        .disabled(activity == nil || (event.corrected && activity == event.activity))
                        .accessibilityIdentifier("footprints.replay.saveActivity")
                }
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(sheetHeight), .large])
    }

    private var sheetHeight: CGFloat {
        let rows = FootprintReplayText.choices(event).count + (event.corrected ? 1 : 0)
        return 119 + CGFloat(rows) * choiceHeight + (failed ? 44 : 0)
    }

    private func commit(_ value: FootprintActivity?) {
        if save(value) { dismiss() }
        else { failed = true }
    }
}

private enum FootprintReplayText {
    static func text(_ key: String) -> String { FootprintText.text("replay." + key) }

    static func time(_ instant: Int64) -> String {
        Date(timeIntervalSince1970: Double(instant) / 1_000).formatted(date: .omitted, time: .shortened)
    }

    static func choices(_ event: FootprintReplay.Event) -> [FootprintActivity] {
        if event.activity?.isStop == true { return [.stop, .cafe] }
        return switch event.kind {
        case .visit, .possibleStop: [.stop, .cafe]
        case .walk, .movement: [.walking, .stroll, .park, .transit, .boat, .flight, .movement]
        case .gap, .sample: []
        }
    }

    static func title(_ event: FootprintReplay.Event) -> String {
        if event.kind == .possibleStop && !event.corrected { return text("possibleStop") }
        return event.activity?.title ?? text(event.kind.rawValue)
    }

    static func duration(_ event: FootprintReplay.Event) -> String? {
        let key: String
        switch event.kind {
        case .visit: key = "recordedDuration"
        case .possibleStop: key = "observedDuration"
        default:
            guard event.activity?.isStop == true else { return nil }
            key = "observedDuration"
        }
        let seconds = (event.end - event.start) / 1_000
        guard seconds > 0 else { return nil }
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 60 ? [.seconds] : [.hours, .minutes]
        let amount = Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated))
        return String.localizedStringWithFormat(text(key), amount)
    }

    static func detail(_ event: FootprintReplay.Event) -> String {
        var parts: [String] = []
        if let place = event.entry?.label?.trimmingCharacters(in: .whitespacesAndNewlines), !place.isEmpty {
            parts.append(place)
        }
        if event.corrected {
            parts.append(text("corrected"))
        } else if event.kind == .gap, event.end - event.start >= 60_000 {
            let duration = Duration.seconds((event.end - event.start) / 1_000)
                .formatted(.units(allowed: [.hours, .minutes], width: .wide))
            parts.append(String.localizedStringWithFormat(text("gapDuration"), duration))
        } else if event.activity?.isStop == true && event.kind != .visit {
            parts.append(text("possibleStopDetail"))
        } else if let activity = event.activity, !activity.isStop, activity != .movement {
            parts.append(text(activity == .walking && event.kind == .walk ? "walkDetail" : "estimatedActivity"))
        } else if parts.isEmpty {
            parts.append(text(event.kind.rawValue + "Detail"))
        }
        return parts.joined(separator: " · ")
    }
}

struct FootprintActivityStamp: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .background(tint.opacity(0.13), in: Circle())
            .accessibilityHidden(true)
    }
}

enum FootprintReplayStyle {
    static func tint(_ activity: FootprintActivity?) -> Color {
        let light: UIColor
        let dark: UIColor
        switch activity {
        case .walking:
            light = UIColor(red: 0.63, green: 0.27, blue: 0.14, alpha: 1)
            dark = UIColor(red: 1, green: 0.66, blue: 0.48, alpha: 1)
        case .stroll:
            light = UIColor(red: 0.49, green: 0.36, blue: 0.13, alpha: 1)
            dark = UIColor(red: 0.99, green: 0.84, blue: 0.54, alpha: 1)
        case .cafe:
            light = UIColor(red: 0.52, green: 0.32, blue: 0.10, alpha: 1)
            dark = UIColor(red: 0.99, green: 0.82, blue: 0.54, alpha: 1)
        case .park:
            light = UIColor(red: 0.14, green: 0.41, blue: 0.31, alpha: 1)
            dark = UIColor(red: 0.57, green: 0.87, blue: 0.70, alpha: 1)
        case .transit:
            light = UIColor(red: 0.20, green: 0.36, blue: 0.63, alpha: 1)
            dark = UIColor(red: 0.64, green: 0.78, blue: 1, alpha: 1)
        case .boat:
            light = UIColor(red: 0.10, green: 0.36, blue: 0.59, alpha: 1)
            dark = UIColor(red: 0.62, green: 0.84, blue: 0.98, alpha: 1)
        case .flight:
            light = UIColor(red: 0.43, green: 0.32, blue: 0.64, alpha: 1)
            dark = UIColor(red: 0.85, green: 0.73, blue: 1, alpha: 1)
        case .running:
            light = UIColor(red: 0.62, green: 0.25, blue: 0.12, alpha: 1)
            dark = UIColor(red: 1, green: 0.62, blue: 0.42, alpha: 1)
        case .hiking:
            light = UIColor(red: 0.18, green: 0.40, blue: 0.30, alpha: 1)
            dark = UIColor(red: 0.62, green: 0.86, blue: 0.72, alpha: 1)
        case .cycling:
            light = UIColor(red: 0.12, green: 0.36, blue: 0.52, alpha: 1)
            dark = UIColor(red: 0.58, green: 0.84, blue: 0.96, alpha: 1)
        case .stop, .movement:
            return FootprintStyle.accent
        case nil:
            return .secondary
        }
        return Color(uiColor: UIColor { traits in traits.userInterfaceStyle == .dark ? dark : light })
    }

    static func mapInk(_ activity: FootprintActivity?, dark: Bool = true) -> Color {
        guard dark else { return activity == nil ? FootprintPaperMap.ink : tint(activity) }
        return switch activity {
        case .walking: FootprintPaperMap.clay
        case .stroll: Color(red: 1, green: 0.86, blue: 0.57)
        case .cafe: FootprintPaperMap.gold
        case .park: Color(red: 0.63, green: 0.89, blue: 0.63)
        case .transit: Color(red: 0.64, green: 0.78, blue: 1)
        case .boat: Color(red: 0.53, green: 0.87, blue: 0.99)
        case .flight: Color(red: 0.85, green: 0.73, blue: 1)
        case .running: FootprintPaperMap.clay
        case .hiking: Color(red: 0.63, green: 0.89, blue: 0.63)
        case .cycling: Color(red: 0.64, green: 0.78, blue: 1)
        case .stop: FootprintPaperMap.mint
        default: FootprintPaperMap.paper
        }
    }

    static func dash(_ activity: FootprintActivity?) -> [CGFloat] {
        switch activity {
        case .walking: [2, 5]
        case .stroll: [1, 6]
        case .transit: [9, 5]
        case .boat: [9, 4, 2, 4]
        case .flight: [14, 6]
        default: []
        }
    }
}

private struct FootprintReplayMap: View {
    let replay: FootprintReplay
    let instant: Int64
    let selection: FootprintReplay.Event?
    @Binding var showsDayMap: Bool
    let animateStage: Bool

    var body: some View {
        let viewport = mapViewport
        ZStack {
            Canvas { context, size in
                FootprintPaperMap.drawField(in: context, size: size, dark: true)
            }
            .accessibilityHidden(true)
            if let viewport {
                stage(viewport)
                    .id(viewport)
                    .transition(.opacity)
            }
        }
        .animation(animateStage ? .easeInOut(duration: 0.24) : nil, value: viewport)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(FootprintReplayText.text("map"))
        .accessibilityValue(selection.map(FootprintReplayText.title) ?? "")
        .accessibilityIdentifier("footprints.replay.map")
        .overlay(alignment: .topLeading) {
            if let selection {
                Label(FootprintReplayText.title(selection), systemImage: selection.activity?.symbol ?? selection.kind.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FootprintReplayStyle.mapInk(selection.activity))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(FootprintPaperMap.deepJade, in: .capsule)
                    .lineLimit(2)
                    .padding(.leading, 12)
                    .padding(.trailing, 64)
                    .padding(.top, 14)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) {
            if replay.viewport != nil {
                Button {
                    showsDayMap.toggle()
                } label: {
                    Image(systemName: showsDayMap ? "scope" : "map")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(FootprintPaperMap.paper)
                        .frame(width: 36, height: 36)
                        .background(FootprintPaperMap.deepJade, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(8)
                .accessibilityLabel(FootprintReplayText.text(showsDayMap ? "followSegment" : "showDayMap"))
                .accessibilityIdentifier("footprints.replay.mapOverview")
            }
        }
    }

    private var mapViewport: FootprintPostcardViewport? {
        if showsDayMap { return replay.viewport }
        // During a recording gap, hold the preceding frame. No interpolation
        // connects independent recordings or moves the active stamp through a gap.
        let event = selection.flatMap { $0.coordinates.isEmpty ? nil : $0 }
            ?? replay.events.last { !$0.coordinates.isEmpty && $0.end <= (selection?.start ?? instant) }
            ?? replay.events.first { !$0.coordinates.isEmpty }
        return event.flatMap { FootprintPostcardViewport(coordinates: $0.coordinates) } ?? replay.viewport
    }

    private func stage(_ viewport: FootprintPostcardViewport) -> some View {
        ZStack {
            Canvas { context, size in
                let frame = drawingFrame(in: size)
                for trail in replay.trails {
                    let focused = trail.id.uuidString == selection?.id
                    let ink = FootprintReplayStyle.mapInk(trail.activity)
                    if trail.samples.count == 1 {
                        let point = FootprintPaperMap.position(trail.samples[0].coordinate, viewport: viewport, in: frame)
                        context.fill(Path(ellipseIn: square(at: point, radius: 3)), with: .color(ink.opacity(0.75)))
                    } else {
                        stroke(trail.coordinates, activity: trail.activity, viewport: viewport, frame: frame,
                               width: focused ? 3 : 1.9, opacity: showsDayMap || focused ? 0.82 : 0.33, in: context)
                    }
                }
                for event in replay.events where event.kind == .visit || event.kind == .possibleStop {
                    guard let coordinate = event.coordinate, event.id != selection?.id else { continue }
                    let point = FootprintPaperMap.position(coordinate, viewport: viewport, in: frame)
                    if CGRect(origin: .zero, size: size).insetBy(dx: -16, dy: -16).contains(point) {
                        marker(at: point, for: event, active: false, in: context)
                    }
                }
            }
            Canvas { context, size in
                guard let selection, selection.kind != .gap else { return }
                let frame = drawingFrame(in: size)
                let selectedTrail = replay.trails.first { $0.id.uuidString == selection.id }
                if let selectedTrail {
                    stroke(selectedTrail.travelled(at: instant), activity: selectedTrail.activity, viewport: viewport,
                           frame: frame, width: 4.6, opacity: 1, in: context)
                }
                let coordinate = selection.kind == .visit || selection.kind == .possibleStop || selection.activity?.isStop == true
                    ? selection.coordinate
                    : selectedTrail?.position(at: instant)
                if let coordinate {
                    let point = FootprintPaperMap.position(coordinate, viewport: viewport, in: frame)
                    marker(at: point, for: selection, active: true, in: context)
                }
            }
        }
        .clipped()
    }

    private func drawingFrame(in size: CGSize) -> CGRect {
        let topInset: CGFloat = 53
        let height = max(1, size.height - topInset - 18)
        let width = max(1, min(size.width - 28, height * 1.64))
        return CGRect(x: (size.width - width) / 2, y: topInset, width: width, height: height)
    }

    private func stroke(_ coordinates: [CLLocationCoordinate2D], activity: FootprintActivity?,
                        viewport: FootprintPostcardViewport, frame: CGRect, width: CGFloat, opacity: Double,
                        in context: GraphicsContext) {
        let path = FootprintPaperMap.trail(coordinates, viewport: viewport, in: frame)
        let ink = FootprintReplayStyle.mapInk(activity)
        context.stroke(path, with: .color(ink.opacity(opacity)), style: .init(
            lineWidth: width, lineCap: .round, lineJoin: .round, dash: FootprintReplayStyle.dash(activity)
        ))
    }

    private func square(at point: CGPoint, radius: CGFloat) -> CGRect {
        CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
    }

    private func marker(at point: CGPoint, for event: FootprintReplay.Event, active: Bool, in context: GraphicsContext) {
        let ink = FootprintReplayStyle.mapInk(event.activity)
        let radius: CGFloat = active ? 15 : 9.5
        if active {
            context.fill(Path(ellipseIn: square(at: point, radius: radius + 6)), with: .color(ink.opacity(0.20)))
        }
        let stamp = Path(roundedRect: square(at: point, radius: radius), cornerRadius: active ? 8 : 5)
        context.fill(stamp, with: .color(active ? ink : FootprintPaperMap.sea))
        context.stroke(stamp, with: .color(ink), lineWidth: 1.1)
        var glyph = context.resolve(Image(systemName: event.activity?.symbol ?? event.kind.symbol))
        glyph.shading = .color(active ? FootprintPaperMap.sea : ink)
        context.draw(glyph, in: square(at: point, radius: active ? 8 : 5))
    }
}
