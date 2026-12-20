import MapKit
import SwiftUI

/// The compact view is a sequence diagram. The full screen uses only confirmed points.
struct TripRouteCanvas: View {
    let day: TripDay
    let open: (TripStop) -> Void
    @Environment(\.tripLink) private var chat
    @State private var expanded = false
    @State private var camera = TripPaperCamera()
    @GestureState private var movement = TripMapMotion()
    @State private var canvasSize: CGSize = .zero
    @State private var features: [FootprintPostcardMapFeature] = []
    @State private var street = false
    @State private var selected: String?
    @State private var routes: [String: TripLeg] = [:]
    @State private var lookup: Int?
    @State private var pending: Int?
    @State private var unavailable: String?
    @State private var loading = false
    @State private var prepared = false
    @State private var driving = false
    @State private var routeMode: Bool?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private var stops: [TripStop] { day.ordered }
    private var placed: [TripStop] { stops.filter { $0.place != nil } }
    private var overview: FootprintPostcardViewport? {
        FootprintPostcardViewport(coordinates: placed.compactMap { $0.place?.coordinate })
    }

    private var tiles: FootprintPostcardViewport? {
        guard let overview, canvasSize.width > 0 else { return nil }
        let view = camera.viewport(overview, size: canvasSize)
        return .init(center: .init(x: view.x, y: view.y),
                     span: min(MKMapSize.world.width, view.span * max(1.06, canvasSize.height / canvasSize.width / 0.63)))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker(tripText("route.mode", "Map style"), selection: $street) {
                    Text(tripText("route.paper", "Illustrated")).tag(false)
                    Text(tripText("route.street", "Directions")).tag(true)
                }.pickerStyle(.segmented).padding(.horizontal)
                if street {
                    roadMap
                } else {
                    illustration
                }
                if !placed.isEmpty {
                    if street {
                        Picker(tripText("route.travel", "Travel mode"), selection: $driving) {
                            Label(tripText("route.walk", "Walk"), systemImage: "figure.walk").tag(false)
                            Label(tripText("route.drive", "Drive"), systemImage: "car").tag(true)
                        }.pickerStyle(.segmented).padding(.horizontal)
                    } else {
                        VStack(spacing: 3) {
                            if routes.values.contains(where: { !$0.paper.isEmpty }) {
                                Text(tripText("route.drawn", "Solid line · route    Dashed line · stop order"))
                            } else {
                                Text(tripText("route.caption", "Dashed line shows order, not directions."))
                            }
                            if routes.values.contains(where: { $0.osm }) {
                                Link("OSRM · © OpenStreetMap contributors", destination: URL(string: "https://routing.openstreetmap.de/about.html")!)
                            }
                            if !features.isEmpty {
                                Link("© OpenStreetMap contributors · OpenFreeMap · © OpenMapTiles",
                                     destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                            }
                        }.font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if expanded && !street && !placed.isEmpty {
                    focusRail
                } else {
                    stopsRail
                }
            }
            .background(CompanionHomeStyle.paper)
            .interactiveDismissDisabled(expanded && !street)
            .navigationTitle(day.city.name + " · " + tripDateLabel(day))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let chat {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            let focus = selected.flatMap { id in stops.first { $0.id == id } } ?? (expanded ? placed.first : nil)
                            chat.ask(day, focus.map { [$0] } ?? [])
                        } label: {
                            Label(tripText("ask.title", "Ask AI"), systemImage: "sparkles").labelStyle(.titleAndIcon)
                        }.accessibilityIdentifier("trip.ask.map")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tripText("done", "Done")) { dismiss() }.accessibilityIdentifier("trip.route.done")
                }
            }
            .task(id: tiles) {
                guard let viewport = tiles else { return }
                if !features.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                guard !Task.isCancelled else { return }
                let data = try? await FootprintPostcardTiles.load(for: viewport)
                guard !Task.isCancelled else { return }
                if let data { features = data.filter { $0.layer != .building } }
            }
        }
    }

    @ViewBuilder private var illustration: some View {
        if let overview {
            GeometryReader { proxy in
                let size = proxy.size
                let current = camera.applying(movement, size: size)
                let viewport = current.viewport(overview, size: size)
                let rect = CGRect(origin: .zero, size: size)
                let pins = TripPaperPin.layout(points: placed.compactMap { stop in
                    stop.place.map { (stop.id, MKMapPoint($0.coordinate)) }
                }, viewport: viewport, size: size, selected: selected ?? placed.first?.id)
                ZStack {
                    Canvas { context, size in
                        FootprintPaperMap.drawField(in: context, size: size, dark: false)
                        for feature in features {
                            var path = Path()
                            for ring in feature.paths {
                                path.addLines(ring.map { viewport.position($0, in: size) })
                                if feature.layer != .roads { path.closeSubpath() }
                            }
                            if feature.layer == .roads {
                                context.stroke(path, with: .color(.white.opacity(0.82)), lineWidth: 1.8)
                            } else {
                                let water = Color(red: 0.48, green: 0.73, blue: 0.77)
                                context.fill(path, with: .color(feature.layer == .water ? water : .green.opacity(0.25)),
                                             style: .init(eoFill: true))
                            }
                        }
                        for (a,b) in zip(stops, stops.dropFirst()) {
                            guard let first = a.place, let second = b.place else { continue }
                            if let line = routes[a.id]?.paper, !line.isEmpty {
                                var path = Path()
                                path.addLines(line.map { viewport.position($0, in: size) })
                                context.stroke(path, with: .color(.white), lineWidth: 7)
                                context.stroke(path, with: .color(.init(red: 0.72, green: 0.32, blue: 0.18)),
                                               style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                                continue
                            }
                            let path = FootprintPaperMap.trail([first.coordinate, second.coordinate], viewport: viewport, in: rect)
                            context.stroke(path, with: .color(.white), lineWidth: 7)
                            context.stroke(path, with: .color(.init(red: 0.72, green: 0.32, blue: 0.18)),
                                           style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [6,6]))
                        }
                        // The route, streets and location dots share the same projection.
                        for pin in pins.values {
                            guard let label = pin.label else { continue }
                            var lead = Path()
                            lead.move(to: pin.anchor)
                            lead.addLine(to: label)
                            context.stroke(lead, with: .color(.white), lineWidth: 3)
                            context.stroke(lead, with: .color(FootprintPaperMap.ink), lineWidth: 1.3)
                        }
                    }
                    ForEach(Array(stops.enumerated()), id: \.element.id) { index, stop in
                        if let pin = pins[stop.id] {
                            pinView(pin, index: index, stop: stop)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onAppear { canvasSize = size }
                .onChange(of: size) { _, value in canvasSize = value }
                .simultaneousGesture(panZoom(size))
                .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { tap in
                    zoom(camera.zoom >= 8 ? 1 / camera.zoom : 2, at: tap.location, in: size)
                })
                .overlay(alignment: .topTrailing) { controls(size) }
            }
            .frame(minHeight: 196, idealHeight: expanded ? 480 : 245, maxHeight: expanded ? .infinity : 245)
            .layoutPriority(expanded ? 1 : 0)
            .clipShape(.rect(cornerRadius: expanded ? 0 : 20)).padding(.horizontal, expanded ? 0 : 16)
            .sensoryFeedback(.selection, trigger: selected)
        } else {
            ContentUnavailableView(tripText("route.empty", "No mapped stops yet"), systemImage: "map",
                description: Text(tripText("route.emptyHint", "Choose a stop below and match its location in Maps.")))
                .frame(maxHeight: 204)
        }
    }

    private func panZoom(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .simultaneously(with: MagnifyGesture())
            .updating($movement) { value, state, transaction in
                transaction.animation = nil
                state = TripMapMotion(value.first, value.second)
            }
            .onEnded { value in
                camera = camera.applying(TripMapMotion(value.first, value.second), size: size)
            }
    }

    private func zoom(_ factor: CGFloat, at point: CGPoint, in size: CGSize) {
        camera = camera.applying(.init(factor: factor, point: point), size: size)
    }

    private func controls(_ size: CGSize) -> some View {
        let middle = CGPoint(x: size.width/2, y: size.height/2)
        return VStack(spacing: 0) {
            mapControl("expand", expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       expanded ? tripText("map.collapse", "Show schedule") : tripText("map.expand", "Expand map")) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) { expanded.toggle() }
            }
            mapControl("plus", "plus", tripText("map.plus", "Zoom in")) { zoom(1.65, at: middle, in: size) }
            mapControl("minus", "minus", tripText("map.minus", "Zoom out")) { zoom(1/1.65, at: middle, in: size) }
            mapControl("reset", "scope", tripText("map.reset", "Fit all stops")) { camera = TripPaperCamera() }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .shadow(color: .black.opacity(0.12), radius: 5, y: 2)
        .padding(8)
        .accessibilityValue(String(format: "%.1f×", camera.zoom))
    }

    private func mapControl(_ id: String, _ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.medium)).frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label).accessibilityIdentifier("trip.map." + id)
    }

    private var focusRail: some View {
        let index = placed.firstIndex { $0.id == selected } ?? 0
        let stop = placed[index]
        return HStack(spacing: 4) {
            mapControl("previous", "chevron.left", tripText("map.prev", "Previous stop")) { center(placed[index - 1]) }
                .disabled(index == 0)
            HStack {
                Image(systemName: stop.dayKind.symbol)
                VStack(alignment: .leading) {
                    Text(stop.title).font(.headline).lineLimit(1)
                    Text(stop.time + " – " + stop.endLabel).font(.caption.monospacedDigit())
                }
            }
            .frame(maxWidth: .infinity, minHeight: 50).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 10).onEnded { drag in
                let dx = drag.translation.width
                guard abs(dx) > abs(drag.translation.height), abs(dx) > 30 else { return }
                let target = index + (dx < 0 ? 1 : -1)
                if placed.indices.contains(target) { center(placed[target]) }
            }.exclusively(before: TapGesture().onEnded { open(stop) }))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open(stop) }
            .accessibilityIdentifier("trip.map.focus")
            mapControl("next", "chevron.right", tripText("map.next", "Next stop")) { center(placed[index + 1]) }
                .disabled(index + 1 == placed.count)
        }.padding(.horizontal, 10).padding(.bottom, 8)
    }

    private func center(_ stop: TripStop) {
        guard let place = stop.place, let overview else { return }
        let point = MKMapPoint(place.coordinate)
        selected = stop.id
        camera.x = FootprintPostcardViewport.wrapped(point.x - overview.x) / overview.span
        camera.y = (point.y - overview.y) / overview.span
    }

    @ViewBuilder private func pinView(_ pin: TripPaperPin, index: Int, stop: TripStop) -> some View {
        let active = stop.id == (selected ?? placed.first?.id)
        let color = active ? Color.orange : FootprintPaperMap.ink
        Button { select(stop) } label: {
            Circle().fill(color).frame(width: 10, height: 10)
                .overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.18), radius: 1)
                .frame(width: 22, height: 22).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(stop.title)
        .accessibilityHidden(pin.label != nil)
        .accessibilityIdentifier("trip.route.anchor.\(index)")
        .position(pin.anchor).zIndex(active ? 2 : 1)
        if let label = pin.label {
            Button { select(stop) } label: {
                HStack(spacing: 5) {
                    Text("\(index + 1)").font(.subheadline.bold()).foregroundStyle(.white)
                        .frame(width: 25, height: 25).background(color, in: Circle())
                    Text(stop.title).font(.caption.bold()).lineLimit(1)
                        .foregroundStyle(FootprintPaperMap.ink)
                    if active {
                        SoloMascotView().scaleEffect(0.63).frame(width: 28, height: 28)
                            .accessibilityHidden(true).allowsHitTesting(false)
                    }
                }
                .padding(.leading, 4).padding(.trailing, active ? 5 : 10)
                .frame(maxWidth: TripPaperPin.width, minHeight: 34)
                .fixedSize(horizontal: true, vertical: false)
                .background(.white.opacity(0.96), in: Capsule())
                .overlay(Capsule().stroke(color.opacity(active ? 0.8 : 0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(index + 1), " + stop.title)
            .accessibilityIdentifier("trip.route.pin.\(index)")
            .position(label).zIndex(active ? 4 : 3)
        }
    }

    private var roadMap: some View {
        Map {
            if prepared {
                ForEach(Array(stops.enumerated()), id: \.element.id) { i, stop in
                    if let place = stop.place, let point = MapKitCoordinateSpace.shared.mapCoordinate(place.coordinate) {
                        Annotation(stop.title, coordinate: point) {
                            Button("\(i + 1)") { select(stop) }.font(.headline)
                                .foregroundStyle(.white).frame(width: 36, height: 36)
                                .background(selected == stop.id ? Color.orange : FootprintPaperMap.ink, in: Circle())
                        }
                    }
                    if let route = routes[stop.id] {
                        MapPolyline(route.polyline).stroke(.blue, lineWidth: 4)
                    }
                }
            }
        }
        .mapStyle(.standard(elevation: .flat))
        .frame(minHeight: 160, maxHeight: 330)
        .overlay(alignment: .topLeading) {
            if loading { ProgressView().padding(10).background(.regularMaterial, in: Circle()).padding() }
        }
        .task(id: driving) { await loadDirections() }
        .task(id: lookup) {
            guard let index = lookup, let a = stops[index].place, let b = stops[index+1].place else { return }
            let mode = driving
            let leg = try? await TripLeg.lookup(a, b, driving: mode)
            guard !Task.isCancelled, street, mode == driving else { return }
            if let leg { routes[stops[index].id] = leg }
            else { unavailable = stops[index].id }
            lookup = nil
        }
        .onChange(of: driving) { _, _ in lookup = nil; pending = nil; unavailable = nil }
        .onDisappear { lookup = nil; pending = nil; unavailable = nil }
        .alert(tripText("route.consent", "Send both coordinates to routing.openstreetmap.de?"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { index in
            Button(tripText("route.fetch", "Get route")) { unavailable = nil; lookup = index }
            Button(tripText("edit.cancel", "Cancel"), role: .cancel) {}
        } message: { index in Text(stops[index].title + " → " + stops[index+1].title) }
    }

    private var stopsRail: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(stops.enumerated()), id: \.element.id) { i, stop in
                        Button { open(stop) } label: {
                            HStack(spacing: 12) {
                                Text("\(i + 1)").font(.caption.bold()).frame(width: 28, height: 28)
                                    .background(CompanionHomeStyle.incoming, in: Circle())
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(stop.time + "   " + stop.title).font(.headline)
                                    Text(stop.place?.address ?? stop.place?.name ?? tripText("route.unplaced", "Location not set"))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption)
                            }.padding(11).background(selected == stop.id ? CompanionHomeStyle.outgoing : Color.clear, in: .rect(cornerRadius: 14))
                        }.buttonStyle(.plain).id(stop.id).accessibilityIdentifier("trip.route.stop.\(i)")
                        if street, let route = routes[stop.id], i + 1 < stops.count {
                            let minutes = Int(ceil(route.expectedTravelTime / 60))
                            let spare = stops[i+1].startMinute - stop.minutes.upperBound - minutes
                            HStack {
                                Image(systemName: driving ? "car" : "figure.walk")
                                Text(String(format: "%.1f km · ", route.distance / 1000) + String(format: tripText("minutes", "%d min"), minutes))
                                Spacer()
                                Text(String(format: spare < 0 ? tripText("route.short", "%d min short") : tripText("route.spare", "%d min spare"), abs(spare)))
                                    .foregroundStyle(spare < 0 ? Color.red : CompanionHomeStyle.accent)
                            }.font(.caption.bold()).padding(.horizontal, 16)
                            if let chat {
                                TripLegInsight(day: day, from: stop, to: stops[i+1], minutes: minutes,
                                               driving: driving, link: chat)
                            }
                            if route.osm {
                                HStack {
                                    Link("OSRM · © OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                                    Link(tripText("route.fix", "Fix map"), destination: URL(string: "https://www.openstreetmap.org/fixthemap")!)
                                }.font(.caption2).tint(CompanionHomeStyle.accent)
                            }
                        } else if street, !loading, i+1 < stops.count, stop.place != nil, stops[i+1].place != nil {
                            if lookup == i { ProgressView() }
                            else {
                                Button { pending = i } label: {
                                    Label(tripText("route.try", "Try OpenStreetMap for this leg"), systemImage: driving ? "car" : "figure.walk")
                                }.font(.footnote).buttonStyle(.bordered).disabled(lookup != nil)
                                    .accessibilityIdentifier("trip.route.lookup.\(i)")
                                if unavailable == stop.id { Text(tripText("route.partial", "Some legs are unavailable. Only verified routes are shown.")).font(.caption) }
                            }
                        }
                    }
                }.padding(.horizontal)
            }
            .onChange(of: selected) { _, id in
                if let id { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    private func select(_ stop: TripStop) {
        if selected == stop.id { open(stop) }
        else if expanded && !street { center(stop) }
        else { selected = stop.id }
    }

    private func loadDirections() async {
        if routeMode == driving && !loading { return }
        if routeMode != driving { routes = [:] }
        routeMode = driving
        loading = true
        prepared = false
        let space = MapKitCoordinateSpace.shared
        for stop in placed {
            if let point = stop.place?.coordinate { try? await space.prepare(near: point) }
            guard !Task.isCancelled else { return }
        }
        prepared = true
        for (a, b) in zip(stops, stops.dropFirst()) {
            if routes[a.id] != nil { continue }
            guard let from = a.place, let to = b.place,
                  let first = space.searchCoordinate(from.coordinate), let last = space.searchCoordinate(to.coordinate) else {
                continue
            }
            let request = MKDirections.Request()
            request.source = MKMapItem(placemark: MKPlacemark(coordinate: first))
            request.destination = MKMapItem(placemark: MKPlacemark(coordinate: last))
            request.transportType = driving ? .automobile : .walking
            let direction = MKDirections(request: request)
            let response = try? await direction.calculate()
            guard !Task.isCancelled else { return }
            if let route = response?.routes.first {
                let path = route.polyline
                let points = (0..<path.pointCount).compactMap { index in
                    space.canonicalMapCoordinate(path.points()[index].coordinate).map(MKMapPoint.init)
                }
                routes[a.id] = TripLeg(polyline: path, expectedTravelTime: route.expectedTravelTime,
                                       distance: route.distance, osm: false, paper: points.count == path.pointCount ? points : [])
            }
        }
        loading = false
    }
}

struct TripTimelineRow: View {
    let stop: TripStop
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if !typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(stop.time).font(.subheadline.bold())
                    Text(stop.endLabel).font(.caption).foregroundStyle(.secondary)
                }.monospacedDigit().frame(width: 48, alignment: .leading)
            }
            Image(systemName: stop.dayKind.symbol).font(.callout)
                .foregroundStyle(CompanionHomeStyle.accent).frame(width: 32, height: 32)
                .background(CompanionHomeStyle.incoming, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                if typeSize.isAccessibilitySize { Text(stop.time + " – " + stop.endLabel).font(.footnote.bold()) }
                HStack(spacing: 7) {
                    Text(stop.title).font(.headline)
                    if stop.locked {
                        Image(systemName: "lock.fill").font(.caption).accessibilityLabel(tripText("locked", "Locked"))
                    }
                }
                if let place = stop.place {
                    Text(place.name == stop.title ? place.address ?? stop.dayKind.label : place.name)
                        .lineLimit(2).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Label(tripText("route.unplaced", "Location not set"), systemImage: "mappin.slash")
                        .font(.caption).foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                if let note = stop.note, !note.isEmpty {
                    Text(note).font(.footnote).lineLimit(2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }.padding(.vertical, 9).contentShape(Rectangle()).multilineTextAlignment(.leading)
            .accessibilityElement(children: .combine)
    }
}

/// A schematic, also available before a stop has coordinates. No simulated streets.
struct TripRouteStrip: View {
    let day: TripDay
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 7) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(tripText("route.open", "Day map"), systemImage: "map").font(.headline)
                    Text(String(format: tripText("route.count", "%d of %d mapped"), day.stops.filter { $0.place != nil }.count, day.stops.count))
                        .font(.caption)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                Canvas { context, size in
                    let height = size.height
                    let width = size.width
                    var hills = Path()
                    hills.move(to: CGPoint(x: 0, y: height))
                    hills.addCurve(to: CGPoint(x: width, y: height * 0.43),
                        control1: .init(x: width * 0.24, y: -height * 0.76), control2: .init(x: width * 0.49, y: height * 1.58))
                    hills.addLine(to: .init(x: width, y: height))
                    hills.closeSubpath()
                    context.fill(hills, with: .color(Color(red: 0.73, green: 0.8, blue: 0.65)))
                    let sun = CGRect(x: width * 0.63, y: 5, width: 19, height: 19)
                    context.fill(Path(ellipseIn: sun), with: .color(Color(red: 0.97, green: 0.69, blue: 0.33)))
                    var path = Path()
                    let start = CGPoint(x: width * 0.08, y: height * 0.73)
                    let mid = CGPoint(x: width * 0.46, y: height * 0.37)
                    let end = CGPoint(x: width * 0.90, y: height * 0.57)
                    path.move(to: start)
                    path.addCurve(to: mid, control1: .init(x: width * 0.18, y: -5), control2: .init(x: width * 0.26, y: 12))
                    path.addCurve(to: end, control1: .init(x: width * 0.65, y: height * 0.85), control2: .init(x: width * 0.73, y: height))
                    context.stroke(path, with: .color(.white.opacity(0.87)), lineWidth: 6)
                    context.stroke(path, with: .color(FootprintPaperMap.ink), style: .init(lineWidth: 1.6, lineCap: .round, dash: [3,4]))
                    for (i, point) in [start, mid, end].enumerated() {
                        let dot = Path(ellipseIn: .init(x: point.x-6, y: point.y-6, width: 12, height: 12))
                        context.fill(dot, with: .color(i == 2 ? .orange : FootprintPaperMap.ink))
                        context.stroke(dot, with: .color(.white), lineWidth: 2)
                    }
                }.frame(width: 138, height: 68).accessibilityHidden(true)
                Image(systemName: "arrow.up.right").font(.subheadline.bold())
            }
            .padding(.horizontal, 16).frame(minHeight: 74)
            .foregroundStyle(FootprintPaperMap.ink)
            .background(FootprintPaperMap.paper, in: .rect(cornerRadius: 17))
        }.buttonStyle(.plain).accessibilityIdentifier("trip.route.open")
    }
}

private struct TripLeg {
    let polyline: MKPolyline
    let expectedTravelTime: Double
    let distance: Double
    let osm: Bool
    let paper: [MKMapPoint]

    private struct Response: Decodable {
        struct Route: Decodable {
            struct Geometry: Decodable { let coordinates: [[Double]] }
            let distance, duration: Double
            let geometry: Geometry
        }
        let routes: [Route]
    }

    // The public FOSSGIS service permits one request per second. Never queue a whole day.
    @MainActor private static var lastRequest: ContinuousClock.Instant?
    @MainActor static func lookup(_ a: TripPlace, _ b: TripPlace, driving: Bool) async throws -> TripLeg? {
        while let lastRequest, lastRequest.duration(to: .now) < .seconds(1) {
            try await Task.sleep(until: lastRequest.advanced(by: .seconds(1)), clock: .continuous)
        }
        try Task.checkCancellation()
        lastRequest = .now
        let mode = driving ? "car" : "foot"
        let points = "\(a.longitude),\(a.latitude);\(b.longitude),\(b.latitude)"
        guard let url = URL(string: "https://routing.openstreetmap.de/routed-\(mode)/route/v1/driving/\(points)?overview=full&geometries=geojson") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Roamorrow/1.0 (iOS; itinerary)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let route = try JSONDecoder().decode(Response.self, from: data).routes.first,
              route.distance >= 0, route.duration >= 0, route.duration < Double(Int.max / 2) else { return nil }
        let pointsOnMap = route.geometry.coordinates.compactMap { pair -> CLLocationCoordinate2D? in
            guard pair.count == 2 else { return nil }
            let point = CLLocationCoordinate2D(latitude: pair[1], longitude: pair[0])
            guard CLLocationCoordinate2DIsValid(point) else { return nil }
            return MapKitCoordinateSpace.shared.mapCoordinate(point)
        }
        guard pointsOnMap.count > 1, pointsOnMap.count == route.geometry.coordinates.count else { return nil }
        return TripLeg(polyline: MKPolyline(coordinates: pointsOnMap, count: pointsOnMap.count),
                       expectedTravelTime: route.duration, distance: route.distance, osm: true,
                       paper: route.geometry.coordinates.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0[1], longitude: $0[0])) })
    }
}

/// Collision handling may move or hide a caption, never the geographic anchor.
struct TripPaperPin {
    let anchor: CGPoint
    let label: CGPoint?
    static let width: CGFloat = 164

    static func layout(points: [(String, MKMapPoint)], viewport: FootprintPostcardViewport,
                       size: CGSize, selected: String?) -> [String: Self] {
        let bounds = CGRect(origin: .zero, size: size)
        let controls = CGRect(x: size.width - 57, y: 3, width: 54, height: 186)
        let visible = points.map { ($0.0, viewport.position($0.1, in: size)) }
            .filter { bounds.contains($0.1) }
        let prioritized = visible.filter { $0.0 == selected } + visible.filter { $0.0 != selected }
        var result: [String: Self] = [:]
        var occupied: [CGRect] = []
        for (id, point) in prioritized {
            // Nearby pairs fan out vertically, preserving the east/west order even at low zoom.
            let nearest = visible.filter { $0.0 != id }.min {
                hypot($0.1.x - point.x, $0.1.y - point.y) < hypot($1.1.x - point.x, $1.1.y - point.y)
            }
            let direction: CGFloat = (nearest?.1.y ?? size.height / 2) > point.y ? -1 : 1
            var label: CGPoint?
            for distance: CGFloat in [36, 82, 128] {
                for side in [direction, -direction] {
                    let y = point.y + distance * side
                    guard y >= 22, y <= size.height - 22 else { continue }
                    let clearance = max(0, y - controls.maxY - 22)
                    let right = min(size.width, controls.minX + clearance)
                    let margin = width / 2 + 4
                    let x = min(max(margin, point.x), right - margin)
                    let frame = CGRect(x: x - width / 2, y: y - 22, width: width, height: 44)
                    guard !occupied.contains(where: { $0.intersects(frame) }),
                          !visible.contains(where: { frame.insetBy(dx: -6, dy: -6).contains($0.1) }) else { continue }
                    occupied.append(frame)
                    label = CGPoint(x: x, y: y)
                    break
                }
                if label != nil { break }
            }
            result[id] = Self(anchor: point, label: label)
        }
        return result
    }
}

struct TripMapMotion {
    var factor: CGFloat = 1
    var point: CGPoint?
    var translation: CGSize = .zero
    init(factor: CGFloat = 1, point: CGPoint? = nil) { self.factor = factor; self.point = point }
    init(_ drag: DragGesture.Value?, _ pinch: MagnifyGesture.Value?) {
        factor = pinch?.magnification ?? 1
        point = pinch?.startLocation
        if pinch == nil { translation = drag?.translation ?? .zero }
    }
}

/// Offsets are fractions of the original geographic span, independent of screen size.
struct TripPaperCamera {
    var zoom: CGFloat = 1
    var x: CGFloat = 0
    var y: CGFloat = 0

    func applying(_ motion: TripMapMotion, size: CGSize) -> Self {
        guard size.width > 0, size.height > 0, motion.factor.isFinite else { return self }
        var next = self
        next.zoom = min(64, max(0.55, zoom * motion.factor))
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let anchor = motion.point ?? center
        let scale = fit(size) / size.width
        let shift = (1 / zoom - 1 / next.zoom) * scale
        next.x += (anchor.x - center.x) * shift - motion.translation.width * scale / zoom
        next.y += (anchor.y - center.y) * shift - motion.translation.height * scale / zoom
        return next
    }

    private func fit(_ size: CGSize) -> CGFloat {
        size.height > 0 ? max(1, size.width / (1.55 * size.height)) : 1
    }

    func viewport(_ base: FootprintPostcardViewport, size: CGSize) -> FootprintPostcardViewport {
        let world = MKMapSize.world.width
        let cx = (base.x + x * base.span).truncatingRemainder(dividingBy: world)
        let cy = max(0, min(world, base.y + y * base.span))
        return .init(center: MKMapPoint(x: cx, y: cy), span: min(world, base.span * fit(size) / zoom))
    }
}
