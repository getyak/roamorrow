import CoreLocation
import MapKit
import SwiftUI

/// Full-screen 3D street walk. Native MapKit realistic elevation supplies the
/// 3D city; the route's recorded segments are drawn as separate polylines and
/// the camera follows at a tilted street scale with play, scrub and speed.
struct FootprintStreetWalkView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let draft: FootprintStreetWalkDraft
    @State private var model: FootprintStreetWalkModel
    @State private var qaApplied = false

    init(draft: FootprintStreetWalkDraft) {
        self.draft = draft
        _model = State(initialValue: FootprintStreetWalkModel(route: draft.route))
    }

    private var routeColor: Color { Color(red: 0.86, green: 0.32, blue: 0.15) }

    private var sample: FootprintStreetWalkRoute.Sample? { model.currentSample }

    private var stops: [FootprintEntry] {
        draft.day.stops.filter { $0.coordinate != nil }
    }

    private struct Stroke: Identifiable {
        let id: String
        let coordinates: [CLLocationCoordinate2D]
        let color: Color
        let width: CGFloat
    }

    private var strokes: [Stroke] {
        var result: [Stroke] = []
        for (index, leg) in draft.route.legs.enumerated() {
            result.append(Stroke(id: "casing-\(index)-\(leg.id.uuidString)", coordinates: leg.coordinates,
                                 color: .white.opacity(0.92), width: 8.5))
        }
        for (index, leg) in draft.route.legs.enumerated() {
            result.append(Stroke(id: "route-\(index)-\(leg.id.uuidString)", coordinates: leg.coordinates,
                                 color: routeColor, width: 4.6))
        }
        return result
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            map
                .ignoresSafeArea()
            VStack(spacing: 0) {
                header
                Spacer(minLength: 0)
                if model.showsGapNotice {
                    gapNotice
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                player
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .background(FootprintPaperMap.deepJade.ignoresSafeArea())
        .onAppear { applyQAStateIfNeeded() }
        .onDisappear { model.shutdown() }
    }

    private var map: some View {
        Map(position: Binding(get: { model.camera }, set: { model.camera = $0 }),
            interactionModes: model.playing ? [] : [.pan, .zoom, .rotate]) {
            ForEach(strokes) { stroke in
                MapPolyline(coordinates: stroke.coordinates, contourStyle: .straight)
                    .stroke(stroke.color, lineWidth: stroke.width)
            }
            ForEach(stops, id: \.id) { stop in
                if let coordinate = stop.coordinate {
                    Annotation("", coordinate: coordinate, anchor: .center) {
                        FootprintMapMarker(icon: FootprintStopIcon.displayed(for: stop), prominence: .saved)
                            .accessibilityLabel(stop.label ?? FootprintText.text("streetWalk.stop"))
                    }
                }
            }
            if let sample {
                Annotation("", coordinate: sample.coordinate, anchor: .center) {
                    StreetWalkPuck(activity: sample.activity)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic))
        .environment(\.colorScheme, .light)
        .mapControlVisibility(.hidden)
        .accessibilityIdentifier("footprints.streetWalk.map")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(FootprintPaperMap.ink)
                    .frame(width: 44, height: 44)
                    .background(reduceTransparency ? FootprintPaperMap.paper : FootprintPaperMap.paper.opacity(0.94), in: Circle())
                    .overlay(Circle().strokeBorder(FootprintPaperMap.ink.opacity(0.16), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.14), radius: 8, y: 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(FootprintText.text("streetWalk.close")))
            .accessibilityIdentifier("footprints.streetWalk.close")

            VStack(alignment: .leading, spacing: 2) {
                Text(FootprintText.text("streetWalk.title"))
                    .font(.system(.subheadline, design: .serif, weight: .semibold))
                    .foregroundStyle(FootprintPaperMap.ink)
                    .lineLimit(1)
                Text(draft.date.formatted(.dateTime.month().day().weekday(.abbreviated)))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(FootprintPaperMap.ink.opacity(0.68))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(reduceTransparency ? FootprintPaperMap.paper : FootprintPaperMap.paper.opacity(0.94), in: Capsule())
            .overlay(Capsule().strokeBorder(FootprintPaperMap.ink.opacity(0.16), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 2)
            Spacer(minLength: 0)
        }
        .padding(.top, 6)
    }

    private var gapNotice: some View {
        Label(FootprintText.text("streetWalk.gap"), systemImage: "wifi.exclamationmark")
            .font(.caption.weight(.semibold))
            .foregroundStyle(FootprintPaperMap.deepJade)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(FootprintPaperMap.gold, in: Capsule())
            .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
            .accessibilityIdentifier("footprints.streetWalk.gap")
    }

    private var player: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(activityTitle, systemImage: sample?.activity?.symbol ?? "figure.walk")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(FootprintPaperMap.paper)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(distanceText)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(FootprintPaperMap.paper.opacity(0.78))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityIdentifier("footprints.streetWalk.distance")
            }
            HStack(spacing: 12) {
                Button { model.togglePlay() } label: {
                    Image(systemName: playSymbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(FootprintPaperMap.sea)
                        .frame(width: 46, height: 46)
                        .background(FootprintPaperMap.gold, in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(FootprintText.text(playKey)))
                .accessibilityIdentifier("footprints.streetWalk.play")

                Slider(value: Binding(get: { model.distance }, set: { model.seek(to: $0) }),
                       in: 0...max(1, draft.route.totalDistance))
                    .tint(FootprintPaperMap.gold)
                    .accessibilityLabel(Text(FootprintText.text("streetWalk.scrub")))
                    .accessibilityValue(Text(distanceText))
                    .accessibilityIdentifier("footprints.streetWalk.scrub")

                Button { model.toggleSpeed() } label: {
                    Text(speedText)
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(FootprintPaperMap.paper)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(FootprintPaperMap.paper.opacity(0.12), in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(FootprintText.text("streetWalk.speed")))
                .accessibilityValue(Text(speedText))
                .accessibilityIdentifier("footprints.streetWalk.speed")
            }
            HStack(spacing: 6) {
                Text(FootprintText.text(model.isAtEnd ? "streetWalk.finished" : "streetWalk.hint"))
                    .font(.caption2)
                    .foregroundStyle(model.isAtEnd ? FootprintPaperMap.gold : FootprintPaperMap.paper.opacity(0.62))
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .background(reduceTransparency ? FootprintPaperMap.deepJade : FootprintPaperMap.deepJade.opacity(0.94),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.6))
        .shadow(color: .black.opacity(0.25), radius: 18, y: 8)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("footprints.streetWalk.player")
    }

    private func applyQAStateIfNeeded() {
        #if DEBUG
        guard !qaApplied else { return }
        qaApplied = true
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-uiTestStreetWalkProgress"), index + 1 < arguments.count,
           let fraction = Double(arguments[index + 1]) {
            model.seek(to: draft.route.totalDistance * min(max(fraction, 0), 1))
        }
        if arguments.contains("-uiTestStreetWalkPlay") {
            model.start()
        }
        #endif
    }

    private var activityTitle: String {
        sample?.activity?.title ?? FootprintText.text("streetWalk.title")
    }

    private var playSymbol: String {
        if model.playing { return "pause.fill" }
        return model.isAtEnd ? "arrow.counterclockwise" : "play.fill"
    }

    private var playKey: String {
        if model.playing { return "streetWalk.pause" }
        return model.isAtEnd ? "streetWalk.replay" : "streetWalk.play"
    }

    private var speedText: String {
        String(format: "%.0f×", model.speedMultiplier)
    }

    private var distanceText: String {
        FootprintText.text("streetWalk.distance") + " " + quantity(model.distance)
            + " / " + quantity(draft.route.totalDistance)
    }

    private func quantity(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f", meters / 1000) + " " + FootprintText.text("streetWalk.km")
        }
        return String(format: "%.0f", meters) + " " + FootprintText.text("streetWalk.m")
    }
}

private struct StreetWalkPuck: View {
    let activity: FootprintActivity?

    var body: some View {
        ZStack {
            Circle()
                .fill(.white.opacity(0.95))
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
            Circle()
                .fill(FootprintPaperMap.deepJade)
                .frame(width: 32, height: 32)
                .overlay(Circle().strokeBorder(FootprintPaperMap.gold.opacity(0.9), lineWidth: 2))
            Image(systemName: activity?.symbol ?? "figure.walk")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(FootprintPaperMap.gold)
        }
        .accessibilityHidden(true)
    }
}
