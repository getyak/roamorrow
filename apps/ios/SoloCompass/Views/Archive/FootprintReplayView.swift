import MapKit
import SwiftUI
import UIKit

struct FootprintReplayView: View {
    struct Draft: Identifiable {
        let id = UUID()
        let date: Date
        let day: FootprintMapDay
        let snapshot: FootprintJournalSnapshot
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var recorder = FootprintRecorder.shared
    @State private var elapsed = 0.0
    @State private var playing = false
    @State private var selectedID: String?
    @State private var postcard: FootprintPostcardSheet.Draft?

    let draft: Draft
    let replay: FootprintReplay

    init(draft: Draft) {
        self.draft = draft
        replay = FootprintReplay(day: draft.day, date: draft.date)
    }

    private var instant: Int64 { replay.start + Int64((elapsed * 1_000).rounded()) }

    private var selection: FootprintReplay.Event? {
        replay.events.first { $0.id == selectedID } ?? replay.event(at: instant)
    }

    private func text(_ key: String) -> String { FootprintText.text("replay." + key) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 19) {
                    masthead
                    VStack(spacing: 0) {
                        FootprintReplayMap(replay: replay, instant: instant, selection: selection)
                            .frame(height: 224)
                        player
                    }
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 18))
                    .clipShape(.rect(cornerRadius: 18))
                    timeline
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(text("title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(FootprintText.text("postcard.create"), systemImage: "square.and.arrow.up") {
                        playing = false
                        postcard = .init(date: draft.date, day: draft.day, snapshot: draft.snapshot)
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("footprints.replay.postcard")
                    .disabled(recorder.journalSnapshot != draft.snapshot)
                }
            }
            .sheet(item: $postcard) { FootprintPostcardSheet(draft: $0) }
        }
        .tint(FootprintStyle.accent)
        .task(id: playing) { if playing { await play() } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { playing = false } }
        .onChange(of: recorder.journalSnapshot) { _, snapshot in
            if snapshot != draft.snapshot { dismiss() }
        }
    }

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(draft.date.formatted(.dateTime.month(.wide).day().weekday(.wide)))
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(String.localizedStringWithFormat(text("summary"), replay.pointCount, replay.stops.count))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("footprints.replay.savedCounts")
        }
    }

    private var player: some View {
        VStack(alignment: .leading, spacing: 5) {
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
                        .foregroundStyle(.white)
                        .background(Color(red: 0.09, green: 0.35, blue: 0.32), in: .rect(cornerRadius: 11))
                }
                .buttonStyle(.plain)
                .disabled(replay.duration <= 0)
                .accessibilityLabel(text(playing ? "pause" : "play"))
                .accessibilityIdentifier("footprints.replay.play")

                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(time(instant))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .accessibilityIdentifier("footprints.replay.time")
                        Spacer()
                        Text(time(replay.end)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(get: { elapsed }, set: {
                        playing = false
                        selectedID = nil
                        elapsed = min($0, replay.duration)
                    }), in: 0...max(1, replay.duration))
                    .disabled(replay.duration <= 0)
                    .accessibilityLabel(text("scrub"))
                    .accessibilityValue(time(instant))
                    .accessibilityIdentifier("footprints.replay.scrub")
                    bands
                }
            }
            if let selection {
                Label(detail(selection), systemImage: selection.kind.symbol)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("footprints.replay.currentEvidence")
            }
        }
        .padding(13)
    }

    private var bands: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / max(1_000, Double(replay.end - replay.start))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.13))
                ForEach(replay.trails) { trail in
                    Capsule()
                        .fill(tint(trail.kind).opacity(0.65))
                        .frame(width: max(2, Double(trail.end - trail.start) * scale))
                        .offset(x: Double(trail.start - replay.start) * scale)
                }
            }
            .clipped()
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }

    private var timeline: some View {
        LazyVStack(alignment: .leading, spacing: 3) {
            Text(text("timeline"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 5)
            ForEach(replay.events) { event in
                Button {
                    playing = false
                    selectedID = event.id
                    let target = event.kind == .gap ? event.start + (event.end - event.start) / 2 : event.start
                    elapsed = Double(target - replay.start) / 1_000
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: event.kind.symbol)
                            .foregroundStyle(tint(event.kind))
                            .frame(width: 34, height: 34)
                            .background(tint(event.kind).opacity(0.12), in: .rect(cornerRadius: 9))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.entry.map(FootprintText.title) ?? text(event.kind.rawValue))
                                .font(.subheadline.weight(.semibold))
                            Text(detail(event))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Text(time(event.start))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .frame(minHeight: 48)
                    .background(selection?.id == event.id ? tint(event.kind).opacity(0.10) : .clear,
                                in: .rect(cornerRadius: 11))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection?.id == event.id ? .isSelected : [])
                .accessibilityIdentifier("footprints.replay.event." + event.kind.rawValue)
            }
        }
    }

    private func detail(_ event: FootprintReplay.Event) -> String {
        if event.kind == .visit, event.end - event.start >= 600_000 {
            return FootprintText.durationLabel(Int((event.end - event.start) / 60_000))
        }
        if event.kind == .gap && event.end - event.start >= 60_000 {
            let duration = Duration.seconds((event.end - event.start) / 1_000)
                .formatted(.units(allowed: [.hours, .minutes], width: .wide))
            return String.localizedStringWithFormat(text("gapDuration"), duration)
        }
        return text(event.kind.rawValue + "Detail")
    }

    private func tint(_ kind: FootprintReplay.Kind) -> Color {
        switch kind {
        case .walk: Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 1, green: 0.62, blue: 0.47, alpha: 1)
                : UIColor(red: 0.65, green: 0.28, blue: 0.16, alpha: 1)
        })
        case .gap, .sample: .secondary
        default: FootprintStyle.accent
        }
    }

    private func time(_ instant: Int64) -> String {
        Date(timeIntervalSince1970: Double(instant) / 1_000).formatted(date: .omitted, time: .shortened)
    }

    private func play() async {
        let speed = max(15, replay.duration / 30)
        let clock = ContinuousClock()
        let start = clock.now
        let initial = elapsed
        while !Task.isCancelled && playing {
            do {
                try await clock.sleep(for: .milliseconds(40))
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

private struct FootprintReplayMap: View {
    let replay: FootprintReplay
    let instant: Int64
    let selection: FootprintReplay.Event?

    var body: some View {
        Canvas { context, size in
            FootprintPaperMap.drawField(in: context, size: size, dark: true)
            guard let viewport = replay.viewport else { return }
            let width = min(size.width, size.height * 1.6)
            let viewportSize = CGSize(width: width, height: size.height)
            let xInset = (size.width - width) / 2
            func project(_ coordinate: CLLocationCoordinate2D) -> CGPoint {
                let point = viewport.position(MKMapPoint(coordinate), in: viewportSize)
                return CGPoint(x: point.x + xInset, y: point.y)
            }

            for trail in replay.trails {
                if trail.samples.count == 1 {
                    let point = project(trail.samples[0].coordinate)
                    ring(at: point, radius: 2.5, tint: FootprintPostcard.paper.opacity(0.7), in: context)
                    continue
                }
                let tint = trail.kind == .walk ? FootprintPaperMap.clay : FootprintPaperMap.mint
                stroke(trail.coordinates.map(project), tint: tint.opacity(0.34), width: 2.4, in: context)
                stroke(trail.travelled(at: instant).map(project), tint: tint, width: 3.4, in: context)
            }

            for stop in replay.stops {
                guard let coordinate = stop.coordinate else { continue }
                let active = stop.id == selection?.entry?.id
                ring(at: project(coordinate), radius: active ? 6 : 4,
                     tint: active ? FootprintPaperMap.gold : FootprintPostcard.paper, in: context)
            }

            let marker = selection?.kind == .visit ? selection?.entry?.coordinate : replay.position(at: instant)
            if selection?.kind != .gap, let marker {
                let point = project(marker)
                context.fill(Path(ellipseIn: bounds(around: point, radius: 13)), with: .color(FootprintPaperMap.mint.opacity(0.25)))
                context.fill(Path(ellipseIn: bounds(around: point, radius: 6)), with: .color(FootprintPaperMap.mint))
                ring(at: point, radius: 6, tint: FootprintPostcard.paper, in: context)
            }
        }
        .overlay(alignment: .topTrailing) {
            Image(systemName: "location.north.line")
                .font(.caption.weight(.semibold))
                .foregroundStyle(FootprintPostcard.paper.opacity(0.8))
                .padding(13)
                .accessibilityHidden(true)
        }
        .accessibilityLabel(FootprintText.text("replay.map"))
        .accessibilityIdentifier("footprints.replay.map")
    }

    private func stroke(_ points: [CGPoint], tint: Color, width: CGFloat, in context: GraphicsContext) {
        guard points.count > 1 else { return }
        var path = Path()
        path.addLines(points)
        context.stroke(path, with: .color(tint), style: .init(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    private func bounds(around point: CGPoint, radius: CGFloat) -> CGRect {
        CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
    }

    private func ring(at point: CGPoint, radius: CGFloat, tint: Color, in context: GraphicsContext) {
        context.stroke(Path(ellipseIn: bounds(around: point, radius: radius)), with: .color(tint), lineWidth: 1.35)
    }
}
