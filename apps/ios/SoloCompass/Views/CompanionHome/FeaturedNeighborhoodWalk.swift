import MapKit
import SwiftUI

enum FeaturedNeighborhoodWalk {
    static let id = "chiang-mai-old-city-park-to-wat-phra-singh"
    static let distanceMeters = 1_067.3
    static let durationMinutes = 14

    static var title: String { text("title", "Walk to Wat Phra Singh") }
    static var regionName: String { text("region", "Chiang Mai Old City") }
    static var startName: String { text("start", "Nong Buak Haad Park") }
    static var destinationName: String { text("destination", "Wat Phra Singh") }

    static let region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 18.78518, longitude: 98.98090),
        span: MKCoordinateSpan(latitudeDelta: 0.0104, longitudeDelta: 0.0073)
    )

    // FOSSGIS OSRM foot profile, 2026-12-07. The route finishes on the
    // Sam Lan Road side of Wat Phra Singh. OSRM reported 1,067.3 m / 855.6 s.
    // https://routing.openstreetmap.de/routed-foot/route/v1/driving/98.9793,18.7821;98.982328,18.788538?overview=full&geometries=geojson&steps=true&generate_hints=false
    // Coordinates below are converted from GeoJSON (longitude, latitude).
    // © OpenStreetMap contributors, ODbL: https://opendatacommons.org/licenses/odbl/1-0/
    private static let path: [(latitude: Double, longitude: Double)] = [
        (18.782090, 98.979271),
        (18.782073, 98.979280),
        (18.782060, 98.979298),
        (18.782055, 98.979322),
        (18.782060, 98.979341),
        (18.782074, 98.979359),
        (18.782063, 98.979371),
        (18.782051, 98.979386),
        (18.782039, 98.979400),
        (18.781968, 98.979485),
        (18.781839, 98.979644),
        (18.781826, 98.980013),
        (18.781815, 98.980258),
        (18.781833, 98.980328),
        (18.781861, 98.980365),
        (18.781895, 98.980385),
        (18.781946, 98.980403),
        (18.782009, 98.980413),
        (18.782141, 98.980415),
        (18.782406, 98.980417),
        (18.782444, 98.980405),
        (18.782484, 98.980386),
        (18.782531, 98.980348),
        (18.782545, 98.980397),
        (18.782546, 98.980422),
        (18.782548, 98.980462),
        (18.782743, 98.980462),
        (18.782835, 98.980473),
        (18.783102, 98.980505),
        (18.783232, 98.980515),
        (18.783313, 98.980504),
        (18.783359, 98.980446),
        (18.783400, 98.980337),
        (18.783823, 98.980347),
        (18.783836, 98.980744),
        (18.783888, 98.981094),
        (18.783916, 98.981351),
        (18.783882, 98.981797),
        (18.784056, 98.981813),
        (18.784236, 98.981830),
        (18.784658, 98.981883),
        (18.784703, 98.981888),
        (18.785216, 98.981960),
        (18.785262, 98.981968),
        (18.785316, 98.981976),
        (18.785746, 98.982058),
        (18.786183, 98.982134),
        (18.786353, 98.982164),
        (18.786868, 98.982255),
        (18.787297, 98.982330),
        (18.787412, 98.982351),
        (18.787538, 98.982373),
        (18.787612, 98.982386),
        (18.787809, 98.982421),
        (18.787854, 98.982429),
        (18.788136, 98.982478),
        (18.788351, 98.982516),
        (18.788531, 98.982533),
        (18.788541, 98.982379),
        (18.788538, 98.982328),
    ]

    static let coordinates = path.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }

    // Nong Buak Haad Park, OpenStreetMap way 23973788 (ODbL).
    static let parkBoundary: [CLLocationCoordinate2D] = [
        (18.782845, 98.980440), (18.782768, 98.980088), (18.782364, 98.978788),
        (18.782120, 98.978053), (18.782011, 98.978064), (18.781913, 98.978092),
        (18.781870, 98.978121), (18.781845, 98.978155), (18.781817, 98.978226),
        (18.781798, 98.978390), (18.781784, 98.978925), (18.781761, 98.979642),
        (18.781748, 98.980012), (18.781732, 98.980491)
    ].map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }

    static func text(_ key: String, _ fallback: String) -> String {
        companionText("companion.featuredWalk.\(key)", fallback)
    }

    static func distanceLabel(meters: Double) -> String {
        if meters < 1_000 {
            return Measurement(value: meters.rounded(), unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided))
        }
        return Measurement(value: (meters / 100).rounded() / 10, unit: UnitLength.kilometers)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided))
    }

    static func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        abs(coordinate.latitude - region.center.latitude) <= region.span.latitudeDelta / 2
            && abs(coordinate.longitude - region.center.longitude) <= region.span.longitudeDelta / 2
    }
}

@MainActor
struct FeaturedNeighborhoodWalkView: View {
    let progress: FootprintWalkSession?
    let onStart: () -> Void
    let onEnd: () -> Void
    let onClose: () -> Void

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        FeaturedNeighborhoodWalkMap(isWalking: progress != nil)
                            .frame(height: min(max(geometry.size.height * 0.57, 300), 620))
                            .clipShape(.rect(cornerRadius: 22))
                            .padding(.horizontal, 12)
                        routeAttribution
                            .padding(.horizontal, 22)
                        Group {
                            if let progress {
                                walkStatus(progress)
                            } else {
                                routeSummary
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                    }
                }
                .scrollIndicators(.hidden)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    actionBar
                }
            }
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(FeaturedNeighborhoodWalk.regionName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                Text(FeaturedNeighborhoodWalk.title)
                    .font(.system(.largeTitle, design: .serif))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .frame(width: 44, height: 44)
                    .background(CompanionHomeStyle.outgoing, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(companionText("common.close", "Close"))
            .accessibilityIdentifier("companion.featuredWalk.close")
        }
        .padding(.horizontal, 22)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    private var routeAttribution: some View {
        HStack(spacing: 4) {
            if let copyright = URL(string: "https://www.openstreetmap.org/copyright") {
                Link(destination: copyright) {
                    Text(verbatim: "© OpenStreetMap contributors")
                        .frame(minHeight: 44)
                }
            }
            Spacer(minLength: 6)
            if let fixMap = URL(string: "https://www.openstreetmap.org/fixthemap?lat=18.78518&lon=98.98090&zoom=16") {
                Link(destination: fixMap) {
                    Image(systemName: "exclamationmark.bubble")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(FeaturedNeighborhoodWalk.text("fixMap", "Report a map issue"))
            }
        }
        .font(.caption)
        .foregroundStyle(CompanionHomeStyle.secondaryInk)
        .tint(CompanionHomeStyle.secondaryInk)
    }

    private var routeSummary: some View {
        VStack(alignment: .leading, spacing: 11) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    distanceAndEstimate
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) {
                    distanceAndEstimate
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(CompanionHomeStyle.secondaryInk)
            .accessibilityElement(children: .combine)
            routeStop(FeaturedNeighborhoodWalk.startName, systemImage: "circle.circle")
            routeStop(FeaturedNeighborhoodWalk.destinationName, systemImage: "flag.fill")
        }
    }

    @ViewBuilder
    private var distanceAndEstimate: some View {
        Label(
            FeaturedNeighborhoodWalk.distanceLabel(meters: FeaturedNeighborhoodWalk.distanceMeters),
            systemImage: "figure.walk"
        )
        let estimate = Duration.seconds(FeaturedNeighborhoodWalk.durationMinutes * 60)
            .formatted(.units(allowed: [.minutes], width: .abbreviated))
        Text(String(format: FeaturedNeighborhoodWalk.text("estimate", "About %@ on foot"), estimate))
    }

    private func routeStop(_ name: String, systemImage: String) -> some View {
        Label {
            Text(name).font(.subheadline.weight(.medium))
        } icon: {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(width: 18)
        }
        .foregroundStyle(CompanionHomeStyle.ink)
    }

    private func walkStatus(_ walk: FootprintWalkSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                WalkCompanionMark(size: 36)
                Text(walk.stage == .unknown
                    ? companionText("footprints.activity.recordingJourney", "Recording journey")
                    : FootprintActivity(walk.stage).title)
                    .font(.headline)
                    .accessibilityIdentifier("companion.featuredWalk.active")
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 30) {
                    walkMetrics(walk)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 12) {
                    walkMetrics(walk)
                }
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
    }

    @ViewBuilder
    private func walkMetrics(_ walk: FootprintWalkSession) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(FeaturedNeighborhoodWalk.text("elapsed", "Elapsed time"))
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            Text(walk.stageStartedAt, style: .timer)
                .font(.title3.monospacedDigit())
                .accessibilityIdentifier("companion.featuredWalk.elapsed")
        }
        .accessibilityElement(children: .combine)
        VStack(alignment: .leading, spacing: 3) {
            Text(FeaturedNeighborhoodWalk.text("distance", "Distance walked"))
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            Text(FeaturedNeighborhoodWalk.distanceLabel(meters: walk.distance))
                .font(.title3.monospacedDigit())
                .accessibilityIdentifier("companion.featuredWalk.distance")
        }
        .accessibilityElement(children: .combine)
    }

    private var actionBar: some View {
        Button(action: progress == nil ? onStart : onEnd) {
            Label(
                progress == nil
                    ? companionText("footprints.activity.startWalk", "Start walk")
                    : companionText("footprints.activity.endWalk", "End walk"),
                systemImage: progress == nil ? "figure.walk" : "stop.fill"
            )
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(CompanionHomeStyle.paper)
            .frame(maxWidth: .infinity, minHeight: 52)
            .padding(.horizontal, 12)
            .background(CompanionHomeStyle.ink, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(progress == nil ? "companion.featuredWalk.start" : "companion.featuredWalk.end")
        .padding(.horizontal, 22)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(CompanionHomeStyle.paper.ignoresSafeArea(edges: .bottom))
    }
}

@MainActor
private struct FeaturedNeighborhoodWalkMap: View {
    let isWalking: Bool

    @State private var camera: MapCameraPosition = .region(FeaturedNeighborhoodWalk.region)
    @State private var expiredFix: Date?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var recorder = FootprintRecorder.shared

    private let routeIvory = Color(red: 0.99, green: 0.94, blue: 0.82)
    private let routeOchre = Color(red: 0.51, green: 0.31, blue: 0.09)
    private let routeGold = Color(red: 0.90, green: 0.64, blue: 0.26)

    private var visibleFix: CLLocation? {
        guard isWalking, let fix = recorder.latestWalkLocation,
              fix.timestamp != expiredFix, (0..<65).contains(Date().timeIntervalSince(fix.timestamp)),
              FeaturedNeighborhoodWalk.contains(fix.coordinate) else { return nil }
        return fix
    }

    var body: some View {
        let route = FeaturedNeighborhoodWalk.coordinates
        let fix = visibleFix
        Map(position: $camera, interactionModes: [.pan, .zoom]) {
            MapPolygon(coordinates: FeaturedNeighborhoodWalk.parkBoundary)
                .foregroundStyle(Color(red: 0.36, green: 0.51, blue: 0.37).opacity(0.25))
            MapPolyline(coordinates: route)
                .stroke(routeIvory, style: StrokeStyle(lineWidth: 10, lineCap: .round, lineJoin: .round))
            MapPolyline(coordinates: route)
                .stroke(routeOchre, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round, dash: [7, 9]))
            MapPolyline(coordinates: route)
                .stroke(routeGold, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round, dash: [7, 9]))

            if let start = route.first, fix == nil {
                Annotation("", coordinate: start, anchor: UnitPoint(x: 0.5, y: 0.91)) {
                    VStack(spacing: 1) {
                        WalkCompanionMark(size: 42)
                        Circle()
                            .fill(CompanionHomeStyle.ink)
                            .frame(width: 10, height: 10)
                            .padding(3)
                            .background(routeIvory, in: Circle())
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(FeaturedNeighborhoodWalk.startName)
                }
            }
            if let finish = route.last {
                Annotation("", coordinate: finish, anchor: .center) {
                    Image(systemName: "flag.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(CompanionHomeStyle.paper)
                        .frame(width: 26, height: 26)
                        .background(CompanionHomeStyle.ink, in: Circle())
                        .padding(2)
                        .background(routeIvory, in: Circle())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(FeaturedNeighborhoodWalk.destinationName)
                }
            }
            if let fix {
                Annotation("", coordinate: fix.coordinate, anchor: UnitPoint(x: 0.5, y: 0.9)) {
                    VStack(spacing: 1) {
                        WalkCompanionMark(size: 42)
                        Circle().fill(routeGold)
                            .frame(width: 10, height: 10)
                            .padding(3)
                            .background(routeIvory, in: Circle())
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(FeaturedNeighborhoodWalk.text("location", "Your location"))
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
        .accessibilityIdentifier("companion.featuredWalk.map")
        .overlay(alignment: .topTrailing) {
            if camera.positionedByUser {
                resetRouteButton
                    .padding(12)
            }
        }
        .task(id: fix?.timestamp) {
            guard let timestamp = fix?.timestamp else { return }
            let expiration = timestamp.addingTimeInterval(65)
            do {
                try await Task.sleep(for: .seconds(max(0, expiration.timeIntervalSinceNow)))
                expiredFix = timestamp
            } catch {
                return
            }
        }
    }

    private var resetRouteButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                camera = .region(FeaturedNeighborhoodWalk.region)
            }
        } label: {
            Image(systemName: "viewfinder")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .frame(width: 44, height: 44)
                .background {
                    if reduceTransparency {
                        Circle().fill(CompanionHomeStyle.paper)
                    } else {
                        Circle().fill(.regularMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(FeaturedNeighborhoodWalk.text("recenter", "Show the whole route"))
        .accessibilityIdentifier("companion.featuredWalk.recenter")
    }
}
