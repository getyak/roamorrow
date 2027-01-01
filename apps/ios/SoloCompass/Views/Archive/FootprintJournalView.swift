import CoreLocation
import MapKit
import Photos
import SwiftUI
import UIKit

enum FootprintText {
    static func text(_ key: String) -> String {
        let qualifiedKey = "footprints." + key
        return NSLocalizedString(qualifiedKey, comment: "")
    }
}

enum FootprintStyle {
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.40, green: 0.83, blue: 0.80, alpha: 1)
            : UIColor(red: 0.05, green: 0.40, blue: 0.41, alpha: 1)
    })
}


extension FootprintText {
    static func arrivals(_ count: Int) -> String {
        count == 1 ? text("oneVisit") : String.localizedStringWithFormat(text("placeVisitCount"), count)
    }

    static func title(_ entry: FootprintEntry) -> String {
        if entry.kind == .photo { return text("photo") }
        if let label = entry.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty { return label }
        return text("visit")
    }

    static func timeLabel(_ entry: FootprintEntry) -> String {
        let start = entry.date.formatted(date: .omitted, time: .shortened)
        guard entry.displayedMinutes != nil, let end = entry.end else { return start }
        let departure = Date(timeIntervalSince1970: Double(end) / 1000)
        let sameDay = Calendar.current.isDate(entry.date, inSameDayAs: departure)
        let finish = departure.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
        return String.localizedStringWithFormat(text("timeRange"), start, finish)
    }

    static func durationLabel(_ minutes: Int) -> String {
        let duration = Duration.seconds(minutes * 60)
            .formatted(.units(allowed: [.hours, .minutes], width: .wide))
        return String.localizedStringWithFormat(text("estimatedDuration"), duration)
    }

}

extension FootprintStyle {
    static func entryTint(_ entry: FootprintEntry) -> Color { entry.kind == .photo ? .pink : accent }
}

extension MapCameraPosition {
    var footprintDrawingBounds: MKMapRect? { rect ?? region?.mapRectForDrawing }
}

struct FootprintMapDay: Sendable {
    private let entryGroups: [[FootprintEntry]]
    var entries: [FootprintEntry] {
        entryGroups.count == 1 ? entryGroups[0] : entryGroups.flatMap { $0 }
    }
    let rows: [FootprintEntry]
    let anchorTimes: [Int64]
    let stops: [FootprintEntry]
    let photos: [FootprintEntry]
    static let photoMarkerLimit = 96
    static let routeLimit = 72
    static let routePointLimit = 128
    private let routeBounds: [MKMapRect]
    private let routeBlocks: [[MKMapRect]]
    private static let blockSize = 64
    let routes: [[CLLocationCoordinate2D]]
    let recordedSegments: [[FootprintEntry]]
    let routeSamples: [[FootprintEntry]]
    let postcardRedactions: [CLLocationCoordinate2D]
    let isolatedPoints: [CLLocationCoordinate2D]
    let routeEndpoint: CLLocationCoordinate2D?
    let calibrationCoordinates: [CLLocationCoordinate2D]

    init(entries: [FootprintEntry] = [], breakBefore: Set<UUID> = [], allowedEntryIDs: Set<UUID>? = nil) {
        let included = allowedEntryIDs == nil && !entries.contains(where: { $0.deleted == true })
            ? entries : entries.filter { $0.deleted != true && (allowedEntryIDs?.contains($0.id) ?? true) }
        entryGroups = [included]
        rows = included.filter { $0.kind != .point }
        anchorTimes = (rows.map(\.at) + rows.compactMap(\.end)).sorted()
        stops = rows.filter { $0.kind == .visit }
        photos = rows.filter { $0.kind == .photo && $0.coordinate != nil }
        let routeEnds = [
            entries.first { $0.kind == .point && $0.coordinate != nil },
            entries.last { $0.kind == .point && $0.coordinate != nil },
        ].compactMap { $0?.coordinate }
        let excludedVisits = allowedEntryIDs.map { ids in
            entries.filter { $0.kind == .visit && !ids.contains($0.id) }.compactMap(\.coordinate)
        } ?? []
        postcardRedactions = routeEnds + excludedVisits
        var segments: [[FootprintEntry]] = []
        var indices: [UUID: Int] = [:]
        var legacyIndex: Int?
        for entry in entries where entry.kind == .point {
            if entry.segment != nil { legacyIndex = nil }
            let previousIndex: Int?
            if let id = entry.segment {
                previousIndex = indices[id]
            } else {
                previousIndex = legacyIndex
            }
            let isIncluded = allowedEntryIDs?.contains(entry.id) ?? true
            guard isIncluded, entry.deleted != true, entry.coordinate != nil else {
                if let id = entry.segment { indices.removeValue(forKey: id) }
                else { legacyIndex = nil }
                continue
            }
            let index: Int
            if let previousIndex, let previous = segments[previousIndex].last,
               !breakBefore.contains(entry.id), !entry.breaksRoute(from: previous) {
                index = previousIndex
                segments[index].append(entry)
            } else {
                index = segments.count
                segments.append([entry])
            }
            if let id = entry.segment { indices[id] = index }
            else { legacyIndex = index }
        }
        segments.sort { ($0.last?.at ?? .min) < ($1.last?.at ?? .min) }
        recordedSegments = segments
        routeSamples = segments.filter { $0.count > 1 }
        routes = routeSamples.map { $0.compactMap(\.coordinate) }
        let blocks = routes.map { route -> [MKMapRect] in
            var result: [MKMapRect] = []
            var bounds = MKMapRect.null
            for (index, coordinate) in route.enumerated() {
                let point = MKMapPoint(coordinate)
                let rect = MKMapRect(x: point.x, y: point.y, width: 1, height: 1)
                bounds = bounds.union(rect)
                if (index + 1).isMultiple(of: Self.blockSize) && index + 1 < route.count {
                    result.append(bounds)
                    bounds = rect // include the edge crossing the block boundary
                }
            }
            result.append(bounds)
            return result
        }
        routeBlocks = blocks
        routeBounds = blocks.map { $0.reduce(.null) { $0.union($1) } }
        isolatedPoints = segments.compactMap { $0.count == 1 ? $0.first?.coordinate : nil }
        routeEndpoint = segments.last.flatMap { $0.count > 1 ? $0.last?.coordinate : nil }
        calibrationCoordinates = Self.representatives(entries.lazy.compactMap(\.coordinate))
    }

    /// Independent days share the original segment buffers. Only the small
    /// lists used by MapKit are assembled when a day changes.
    init(joining maps: [Self]) {
        entryGroups = maps.flatMap(\.entryGroups)
        rows = maps.flatMap(\.rows)
        anchorTimes = maps.flatMap(\.anchorTimes).sorted()
        stops = maps.flatMap(\.stops)
        photos = maps.flatMap(\.photos)
        recordedSegments = maps.flatMap(\.recordedSegments)
        routeSamples = maps.flatMap(\.routeSamples)
        routes = maps.flatMap(\.routes)
        routeBounds = maps.flatMap(\.routeBounds)
        routeBlocks = maps.flatMap(\.routeBlocks)
        isolatedPoints = maps.flatMap(\.isolatedPoints)
        routeEndpoint = recordedSegments.last.flatMap { $0.count > 1 ? $0.last?.coordinate : nil }
        postcardRedactions = [maps.lazy.compactMap { $0.postcardRedactions.first }.first,
                              maps.reversed().lazy.compactMap { $0.postcardRedactions.last }.first].compactMap { $0 }
        calibrationCoordinates = Self.representatives(maps.lazy.flatMap(\.calibrationCoordinates))
    }

    private static func representatives(_ coordinates: some Sequence<CLLocationCoordinate2D>) -> [CLLocationCoordinate2D] {
        var cells = Set<Int>()
        return coordinates.filter { coordinate in
            let cell = Int(floor(coordinate.latitude * 10)) * 4096 + Int(floor(coordinate.longitude * 10))
            return cells.insert(cell).inserted
        }
    }

    /// Keep a single representative per part of the visible map. Zooming or
    /// panning recalculates these cells against the full photo catalogue.
    func photoMarkers(in bounds: MKMapRect) -> [FootprintEntry] {
        let columns = 8
        let rows = Self.photoMarkerLimit / columns
        let world = MKMapRect.world.width
        let width = min(bounds.width, world)
        guard width > 0, bounds.height > 0, bounds.minX.isFinite, bounds.minY.isFinite else { return [] }
        var visible: [FootprintEntry] = []
        var cells = Set<Int>()
        for photo in photos.reversed() {
            if Task.isCancelled { return [] }
            guard let coordinate = photo.coordinate, CLLocationCoordinate2DIsValid(coordinate) else { continue }
            let point = MKMapPoint(coordinate)
            let wrapped = (point.x - bounds.minX).truncatingRemainder(dividingBy: world)
            let x = wrapped < 0 ? wrapped + world : wrapped
            let y = point.y - bounds.minY
            guard x < width, y >= 0, y < bounds.height else { continue }
            let column = min(columns - 1, Int(x / width * Double(columns)))
            let row = min(rows - 1, Int(y / bounds.height * Double(rows)))
            if cells.insert(row * columns + column).inserted {
                visible.append(photo)
                if visible.count == Self.photoMarkerLimit { break }
            }
        }
        return visible
    }

    struct Drawing: Sendable {
        struct Trail: Identifiable, Sendable {
            let id: Int
            let coordinates: [CLLocationCoordinate2D]
            let isLatest: Bool
            var sourceRange: ClosedRange<Int>?
            var sourceIndices: [Int]?
        }

        let trails: [Trail]
        let isolatedPoints: [CLLocationCoordinate2D]
        let stops: [FootprintEntry]
        let photos: [FootprintEntry]
        let endpoint: CLLocationCoordinate2D?

        static let empty = Self(trails: [], isolatedPoints: [], stops: [], photos: [], endpoint: nil)
    }

    func drawing(in bounds: MKMapRect, sections: [Int: [FootprintDayStory.Section]] = [:]) -> Drawing {
        let world = MKMapRect.world.width
        let copies = [bounds, bounds.offsetBy(dx: -world, dy: 0), bounds.offsetBy(dx: world, dy: 0)]
        func isVisible(_ point: CLLocationCoordinate2D) -> Bool {
            let nativePoint = MKMapPoint(point)
            return copies.contains { $0.contains(nativePoint) }
        }
        let dots = Array(isolatedPoints.reversed().lazy.filter(isVisible).prefix(96))
        let visits = Array(stops.reversed().lazy.filter { $0.coordinate.map(isVisible) ?? false }.prefix(96))
        let endpoint = routeEndpoint.flatMap { isVisible($0) ? $0 : nil }
        return Drawing(trails: drawableTrails(in: copies, sections: sections), isolatedPoints: dots, stops: visits,
                       photos: photoMarkers(in: bounds), endpoint: endpoint)
    }

    func journalDrawing(in bounds: MKMapRect, projection: MapKitCoordinateSpace.RenderProjection)
        -> (drawing: ProjectedFootprintDrawing, preview: FootprintRoutePreviewData?) {
        let visible = drawing(in: bounds)
        let projected = ProjectedFootprintDrawing(visible, projection: projection)
        return (projected, projected.routePreview(for: visible.trails, in: bounds))
    }

    func previewTrails(including visible: [Drawing.Trail]) -> [Drawing.Trail] {
        let missing = Self.routeLimit - visible.count
        guard missing > 0 else { return visible }
        let ids = Set(visible.map(\.id))
        let other = drawableTrails(in: [.world]).reversed().lazy.filter { !ids.contains($0.id) }.prefix(missing)
        return (visible + other).sorted { $0.id < $1.id }
    }

    private func drawableTrails(in bounds: [MKMapRect], sections: [Int: [FootprintDayStory.Section]] = [:]) -> [Drawing.Trail] {
        var trails: [Drawing.Trail] = []
        for index in routes.indices.reversed() {
            if Task.isCancelled || trails.count == Self.routeLimit { break }
            guard bounds.contains(where: { $0.intersects(routeBounds[index]) }) else { continue }
            let route = routes[index]
            var first = 0
            var last = route.count - 1
            if route.count > Self.routePointLimit {
                let all = bounds.contains { $0.contains(routeBounds[index]) }
                let blocks = routeBlocks[index]
                if !all {
                    let visible = blocks.indices.filter { i in bounds.contains { $0.intersects(blocks[i]) } }
                    guard let start = visible.first, let end = visible.last else { continue }
                    first = max(0, start * Self.blockSize - 1)
                    last = min(last, (end + 1) * Self.blockSize - 1)
                }
            }
            trails.append(FootprintTrailGeometry.trail(id: index, in: self, range: first...last,
                                                       limit: Self.routePointLimit, sections: sections[index] ?? []))
        }
        return trails.reversed()
    }

    func liveRegion(centeredOn position: CLLocationCoordinate2D) -> MKCoordinateRegion {
        let here = CLLocation(latitude: position.latitude, longitude: position.longitude)
        let nearby = routes.last?.suffix(Self.routePointLimit).reduce(CLLocationDistance.zero) { furthest, point in
            let distance = here.distance(from: CLLocation(latitude: point.latitude, longitude: point.longitude))
            return distance <= 2_000 ? max(distance, furthest) : furthest
        } ?? 0
        let span = max(1_200, min(4_800, nearby * 2.7))
        return MKCoordinateRegion(center: position, latitudinalMeters: span, longitudinalMeters: span)
    }

    /// Prefer the live camera on entry only when it actually includes a recorded route.
    func localRouteRegion(near position: CLLocationCoordinate2D) -> MKCoordinateRegion? {
        let region = liveRegion(centeredOn: position)
        let bounds = region.mapRectForDrawing
        let world = MKMapRect.world.width
        let copies = [bounds, bounds.offsetBy(dx: -world, dy: 0), bounds.offsetBy(dx: world, dy: 0)]
        for index in routes.indices.reversed() where copies.contains(where: { $0.intersects(routeBounds[index]) }) {
            if routes[index].contains(where: { coordinate in copies.contains { $0.contains(MKMapPoint(coordinate)) } }) {
                return region
            }
        }
        return nil
    }

    var latestTrailFrame: CameraFrame? {
        guard let latest = routes.last else { return nil }
        return Self.frame(latest, focus: nil)
    }

    var hasMap: Bool {
        !routes.isEmpty || !isolatedPoints.isEmpty || !photos.isEmpty || stops.contains { $0.coordinate != nil }
    }

    var cameraPosition: MapCameraPosition? {
        cameraPosition(focusRecent: false)
    }

    func cameraPosition(focusRecent: Bool) -> MapCameraPosition? {
        cameraFrame(focusRecent: focusRecent)?.position
    }

    enum CameraFrame: Sendable {
        case rect(MKMapRect)
        case region(MKCoordinateRegion)

        var position: MapCameraPosition {
            switch self {
            case .rect(let rect): .rect(rect)
            case .region(let region): .region(region)
            }
        }
    }

    func cameraFrame(focusRecent: Bool) -> CameraFrame? {
        if !focusRecent {
            var rect = routeBounds.reduce(MKMapRect.null) { $0.union($1) }
            for coordinate in rows.compactMap(\.coordinate) + isolatedPoints {
                let point = MKMapPoint(coordinate)
                rect = rect.union(.init(x: point.x, y: point.y, width: 1, height: 1))
            }
            guard !rect.isNull else { return nil }
            if rect.width - 1 <= MKMapRect.world.width / 2 {
                return .rect(rect.insetBy(dx: -max(rect.width * 0.15, 1_600), dy: -max(rect.height * 0.17, 1_600)))
            }
        }
        let coordinates = routes.flatMap { $0 } + rows.compactMap(\.coordinate) + isolatedPoints
        guard !coordinates.isEmpty else { return nil }
        let focus = focusRecent
            ? rows.lazy.reversed().compactMap(\.coordinate).first ?? entries.lazy.reversed().compactMap(\.coordinate).first
            : nil
        return Self.frame(coordinates, focus: focus)
    }

    private static func frame(_ coordinates: [CLLocationCoordinate2D], focus: CLLocationCoordinate2D?) -> CameraFrame {
        let points = coordinates.map(MKMapPoint.init)
        let world = MKMapRect.world.width
        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 0
        let crossesDateLine = maxX - minX > world / 2
        var cut = 0.0
        if crossesDateLine {
            let longitudes = points.map(\.x).sorted()
            var largestGap = minX + world - maxX
            for (left, right) in zip(longitudes, longitudes.dropFirst()) where right - left > largestGap {
                largestGap = right - left
                cut = right
            }
        }
        var rect = MKMapRect.null
        for point in points {
            let x = point.x < cut ? point.x + world : point.x
            rect = rect.union(.init(x: x, y: point.y, width: 1, height: 1))
        }
        // At world scale the portrait map can make every recorded place hard
        // to see. Start over recent activity while leaving the full map live.
        if let focus, rect.width > world / 4 || rect.height > world / 3 {
            let center = CLLocation(latitude: focus.latitude, longitude: focus.longitude)
            let nearby = coordinates.filter {
                abs($0.latitude - focus.latitude) < 0.7 &&
                    center.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) <= 75_000
            }
            return Self.frame(nearby.isEmpty ? [focus] : nearby, focus: nil)
        }
        let padded = rect.insetBy(dx: -max(rect.width * 0.15, 1_600), dy: -max(rect.height * 0.17, 1_600))
        if crossesDateLine {
            let center = MKMapPoint(x: padded.midX.truncatingRemainder(dividingBy: world), y: padded.midY).coordinate
            let north = MKMapPoint(x: 0, y: max(0, padded.minY)).coordinate.latitude
            let south = MKMapPoint(x: 0, y: min(world, padded.maxY)).coordinate.latitude
            let span = MKCoordinateSpan(latitudeDelta: min(170, north - south),
                                        longitudeDelta: min(359, padded.width / world * 360))
            return .region(MKCoordinateRegion(center: center, span: span))
        }
        return .rect(padded)
    }
}

struct ProjectedFootprintDrawing: Sendable {
    struct Marker: Identifiable, Sendable {
        let entry: FootprintEntry
        let coordinate: CLLocationCoordinate2D
        var placeID: UUID? = nil
        var visitCount = 1
        var id: UUID { placeID ?? entry.id }
    }

    let trails: [FootprintMapDay.Drawing.Trail]
    let isolatedPoints: [CLLocationCoordinate2D]
    let markers: [Marker]
    let endpoint: CLLocationCoordinate2D?
    private let hasUnverifiedTrail: Bool

    static let empty = Self()

    private init() {
        trails = []
        isolatedPoints = []
        markers = []
        endpoint = nil
        hasUnverifiedTrail = false
    }

    init(_ drawing: FootprintMapDay.Drawing, projection: MapKitCoordinateSpace.RenderProjection,
         places: [FootprintReview.Place]? = nil, in bounds: MKMapRect = .world) {
        var renderedTrails: [FootprintMapDay.Drawing.Trail] = []
        var unverifiedTrail = false
        for trail in drawing.trails {
            if Task.isCancelled { break }
            var run: [CLLocationCoordinate2D] = []
            var part = 0
            func finishRun() {
                if run.count > 1 {
                    let id = trail.id * FootprintMapDay.routePointLimit + part
                    renderedTrails.append(.init(id: id, coordinates: run, isLatest: trail.isLatest))
                }
                part += 1
                run.removeAll(keepingCapacity: true)
            }
            for point in trail.coordinates {
                if let coordinate = projection.coordinate(for: point) { run.append(coordinate) }
                else {
                    unverifiedTrail = true
                    finishRun()
                }
            }
            finishRun()
        }
        trails = renderedTrails
        hasUnverifiedTrail = unverifiedTrail
        isolatedPoints = drawing.isolatedPoints.compactMap(projection.coordinate)
        let entries = places == nil ? drawing.stops + drawing.photos : drawing.photos
        let individual = entries.compactMap { entry -> Marker? in
            guard let coordinate = entry.coordinate.flatMap(projection.coordinate) else { return nil }
            return Marker(entry: entry, coordinate: coordinate)
        }
        let world = MKMapRect.world.width
        let visibleBounds = [bounds, bounds.offsetBy(dx: -world, dy: 0), bounds.offsetBy(dx: world, dy: 0)]
        let grouped = (places ?? []).lazy.compactMap { place -> Marker? in
            var entry = place.latest.entry
            guard let location = entry.coordinate, visibleBounds.contains(where: { $0.contains(MKMapPoint(location)) }),
                  let coordinate = projection.coordinate(for: location) else { return nil }
            entry.label = place.name
            entry.stopIcon = place.namedOrLatest.entry.stopIcon ?? entry.stopIcon
            entry.suggestedStopIcon = place.namedOrLatest.entry.suggestedStopIcon ?? entry.suggestedStopIcon
            return Marker(entry: entry, coordinate: coordinate, placeID: place.mapID, visitCount: place.visits.count)
        }
        markers = Array(grouped.prefix(96)) + individual
        endpoint = drawing.endpoint.flatMap(projection.coordinate)
    }

    func routePreview(for trails: [FootprintMapDay.Drawing.Trail], in bounds: MKMapRect,
                      hasOtherUnverifiedTrails: Bool = false) -> FootprintRoutePreviewData? {
        guard (hasUnverifiedTrail || hasOtherUnverifiedTrails), !trails.isEmpty,
              bounds.width > 0, bounds.height > 0 else { return nil }
        return FootprintRoutePreviewData(trails: trails, bounds: bounds)
    }
}

struct FootprintMapContent: MapContent {
    let drawing: ProjectedFootprintDrawing
    let selectedID: UUID?
    let title: (FootprintEntry) -> String
    let selectionHint: String
    let select: (UUID) -> Void

    var body: some MapContent {
        ForEach(drawing.trails) { trail in
            MapPolyline(coordinates: trail.coordinates)
                .stroke(CompanionHomeStyle.desktopComposerSurface.opacity(0.90),
                        style: StrokeStyle(lineWidth: trail.isLatest ? 7 : 4.5, lineCap: .round, lineJoin: .round))
            MapPolyline(coordinates: trail.coordinates)
                .stroke(trail.isLatest ? FootprintStyle.accent : CompanionHomeStyle.accent.opacity(0.75),
                        style: StrokeStyle(lineWidth: trail.isLatest ? 4 : 2.5, lineCap: .round, lineJoin: .round))
        }
        ForEach(Array(drawing.isolatedPoints.enumerated()), id: \.offset) { _, coordinate in
            Annotation("", coordinate: coordinate, anchor: .center) {
                Circle().fill(CompanionHomeStyle.accent.opacity(0.72))
                    .overlay(Circle().strokeBorder(CompanionHomeStyle.desktopComposerSurface.opacity(0.90), lineWidth: 1))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
        }
        if let routeEndpoint = drawing.endpoint {
            Annotation("", coordinate: routeEndpoint, anchor: .center) {
                Circle().fill(FootprintStyle.accent)
                    .overlay(Circle().strokeBorder(CompanionHomeStyle.desktopComposerSurface.opacity(0.90), lineWidth: 1.5))
                    .frame(width: 9, height: 9)
                    .accessibilityHidden(true)
            }
        }
        ForEach(drawing.markers.filter { $0.id != selectedID }) { marker in
            annotation(marker, selected: false)
        }
        if let marker = drawing.markers.first(where: { $0.id == selectedID }) {
            annotation(marker, selected: true)
        }
    }

    private func annotation(_ marker: ProjectedFootprintDrawing.Marker, selected: Bool) -> some MapContent {
        let entry = marker.entry
        let isPhoto = entry.kind == .photo
        let icon = FootprintStopIcon.displayed(for: entry)
        // Offset grouped stops above the user's location dot so both remain visible.
        return Annotation(selected && entry.label != nil ? title(entry) : "",
                          coordinate: marker.coordinate, anchor: marker.placeID == nil ? .center : .bottom) {
            Button { select(marker.id) } label: {
                FootprintMapMarker(icon: icon, prominence: selected ? .selected : .saved, isPhoto: isPhoto)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title(entry))
            .accessibilityValue(accessibilityValue(for: marker, icon: icon))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(FootprintText.text(selectionHint))
            .accessibilityIdentifier("footprints.marker.\(marker.id.uuidString)")
        }
    }

    private func accessibilityValue(for marker: ProjectedFootprintDrawing.Marker, icon: FootprintStopIcon) -> String {
        guard marker.entry.kind != .photo else { return "" }
        if marker.visitCount <= 1 { return icon.title }
        return icon.title + " · " + FootprintText.arrivals(marker.visitCount)
    }
}

@MainActor
struct FootprintCalendar: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var date: Date

    private func t(_ key: String) -> String { FootprintText.text(key) }

    var body: some View {
        NavigationStack {
            ScrollView {
                DatePicker(t("day"), selection: $date, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                    .padding(.horizontal, 16)
            }
            .navigationTitle(t("day"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("today")) {
                        date = Date()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("done")) { dismiss() }
                        .accessibilityIdentifier("footprints.calendarDone")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

}

@MainActor
struct FootprintSession: ViewModifier {
    var ready: Bool
    @Environment(\.scenePhase) private var phase
    @Environment(ExperienceService.self) private var experiences
    @State private var recorder = FootprintRecorder.shared
    @State private var account = EmailAccountService.shared
    @State private var network = NetworkMonitor.shared

    func body(content: Content) -> some View {
        content
            .onChange(of: ready, initial: true) { _, _ in update() }
            .onChange(of: phase) { _, _ in update() }
            .onChange(of: experiences.allExperiences) { _, items in recorder.useJourneyCatalog(items) }
            .onChange(of: account.identityGeneration) { _, _ in update() }
            .onChange(of: network.isConnected) { _, online in
                if ready && online { recorder.networkRestored() }
            }
    }

    private func update() {
        guard ready else { return }
        recorder.useJourneyCatalog(experiences.allExperiences)
        recorder.refresh(foreground: phase == .active)
    }
}

/// Opened explicitly from the companion or journal, never over the first conversation.
private struct JournalLeaf: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        if !typeSize.isAccessibilitySize && verticalSizeClass != .compact {
            Image("JournalLeaf")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 270)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
        }
    }
}

private struct RecordingIntroduction: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            JournalLeaf()
            Text(FootprintText.text("setupTitle"))
                .font(.system(.title, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            Text(FootprintText.text("setupDetail"))
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A draft has no effect until Start. It belongs to the account that saw
/// the disclosure, including when an OS permission sheet interrupts setup.
@MainActor
private struct RecordingSyncDraft {
    private var generation: UInt64?
    private var choice: Bool?

    private var selection: Bool? {
        generation == EmailAccountService.shared.identityGeneration ? choice : nil
    }

    func enabled(_ recorder: FootprintRecorder) -> Bool {
        recorder.isAccountReady && !Secrets.usesLocalOnlyRuntime &&
            (selection ?? recorder.recordingSyncSuggestion)
    }

    mutating func choose(_ value: Bool) {
        generation = EmailAccountService.shared.identityGeneration
        choice = value
    }

    func apply(_ recorder: FootprintRecorder, requested: Bool) {
        guard recorder.isAccountReady, requested == enabled(recorder) else { return }
        if selection != nil || (requested && !recorder.cloudEnabled) {
            recorder.setCloud(requested, keepReading: recorder.automaticallyReadsCloud)
        }
    }
}

@MainActor
private struct RecordingSyncToggle: View {
    let recorder: FootprintRecorder
    @Binding var draft: RecordingSyncDraft

    var body: some View {
        Toggle(isOn: Binding(get: { draft.enabled(recorder) }, set: { draft.choose($0) })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(FootprintText.text("cloud"))
                Text(FootprintText.text("cloudDetail")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("footprints.setup.sync")
    }
}

@MainActor
struct FootprintRecordingWelcome: View {
    let recorder: FootprintRecorder
    @Environment(\.dismiss) private var dismiss

    @Environment(NotificationService.self) private var notifications
    @State private var favorites = false
    @State private var reminders = false
    @State private var starting = false
    @State private var syncDraft = RecordingSyncDraft()

    private var willSync: Bool { syncDraft.enabled(recorder) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                RecordingIntroduction()
                VStack(alignment: .leading, spacing: 14) {
                    AtlasAccess(recorder: recorder)
                    Divider()
                    Toggle(FootprintText.text("favorites"), isOn: $favorites)
                        .accessibilityIdentifier("footprints.setup.favorites")
                    if recorder.isAccountReady && !Secrets.usesLocalOnlyRuntime {
                        Divider()
                        RecordingSyncToggle(recorder: recorder, draft: $syncDraft)
                        if !willSync { FootprintCloudReadingToggle(recorder: recorder) }
                        Divider()
                        Toggle(isOn: $reminders) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(NSLocalizedString("settings.companionEvents", comment:""))
                                Text(NSLocalizedString("settings.companionEvents.detail", comment:"")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }.disabled(!willSync)
                            .accessibilityIdentifier("settings.companionEvents")
                    }
                }
                .padding(16)
                .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 20))
            }
            .foregroundStyle(CompanionHomeStyle.ink)
            .frame(maxWidth: 540)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper)
        .tint(CompanionHomeStyle.accent)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Button {
                    guard !starting else { return }
                    starting = true
                    let generation = EmailAccountService.shared.identityGeneration
                    let includeFavorites = favorites
                    let sync = willSync
                    let remind = reminders && sync
                    Task { @MainActor in
                        defer { starting = false }
                        if remind { await notifications.requestAuthorization() }
                        guard generation == EmailAccountService.shared.identityGeneration else { return }
                        if includeFavorites && PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                        }
                        guard generation == EmailAccountService.shared.identityGeneration else { return }
                        if recorder.isAccountReady {
                            syncDraft.apply(recorder, requested: sync)
                            ProactiveNudgeScheduler.shared.setCompanionEventsEnabled(remind && recorder.cloudEnabled && notifications.isAuthorized)
                        }
                        recorder.enable(favorites: includeFavorites)
                        dismiss()
                    }
                } label: {
                    Text(FootprintText.text(willSync ? "enableAndSync" : "enable"))
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(CompanionHomeStyle.paper)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(CompanionHomeStyle.accent)
                .accessibilityIdentifier("footprints.setup.enable")
                Button(FootprintText.text("later")) { dismiss() }.frame(minHeight: 44)
                    .accessibilityIdentifier("footprints.setup.later")
            }
            .frame(maxWidth: 540)
            .padding(.horizontal, 24)
            .padding(.top, 10)
            .frame(maxWidth: .infinity)
            .background(CompanionHomeStyle.paper)
        }
        .disabled(starting)
        .interactiveDismissDisabled(starting)
        .presentationDragIndicator(.visible)
        .onAppear { recorder.deferSetup() }
        .onChange(of: EmailAccountService.shared.identityGeneration) {
            syncDraft = RecordingSyncDraft()
            reminders = false
        }
    }
}

@MainActor
struct FootprintReminderToggle: View {
    let recorder: FootprintRecorder
    @Environment(NotificationService.self) private var notifications
    @State private var requesting = false
    @State private var denied = false

    var body: some View {
        let reminders = ProactiveNudgeScheduler.shared
        Toggle(isOn: Binding(get: { reminders.companionEventsEnabled }, set: { enabled in
            denied = false
            guard enabled else { reminders.setCompanionEventsEnabled(false); return }
            let generation = EmailAccountService.shared.identityGeneration
            requesting = true
            Task {
                defer { requesting = false }
                await notifications.requestAuthorization()
                guard generation == EmailAccountService.shared.identityGeneration,
                      recorder.isAccountReady, recorder.cloudEnabled else { return }
                denied = !notifications.isAuthorized
                if notifications.isAuthorized { reminders.setCompanionEventsEnabled(true) }
            }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(NSLocalizedString("settings.companionEvents", comment: ""))
                Text(NSLocalizedString("settings.companionEvents.detail", comment: ""))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .disabled(requesting || (!reminders.companionEventsEnabled && (!recorder.isAccountReady || !recorder.cloudEnabled)))
        .accessibilityIdentifier("settings.companionEvents")
        if denied {
            Link(FootprintText.text("settings"), destination: URL(string: UIApplication.openSettingsURLString)!)
        }
    }
}

@MainActor
struct FootprintJournalView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var recorder = FootprintRecorder.shared
    @State private var date: Date
    @State private var day = FootprintMapDay()
    @State private var story = FootprintDayStory()
    @State private var loadedQuery: JournalQuery?
    @State private var loadedRevision: Int?
    @State private var drawingRevision = 0
    @State private var renderedDrawing = ProjectedFootprintDrawing.empty
    @State private var routePreview: FootprintRoutePreviewData?
    @State private var presentedRoutePreview: FootprintRoutePreviewData?
    @State private var loadingDay = true
    @State private var camera: MapCameraPosition = .automatic
    @State private var cameraPresentation = MapCoordinatePresentation(allowUnalignedFraming: true)
    @State private var coordinateSpace = MapKitCoordinateSpace.shared
    @State private var framedDay = false
    @State private var selectedID: UUID?
    @State private var favorites = false
    @State private var setupSync = RecordingSyncDraft()
    @State private var showingCalendar = false
    @State private var showingSettings = false
    @State private var selectedPhoto: FootprintEntry?
    @State private var namingStop: FootprintEntry?
    @State private var postcard: FootprintPostcardSheet.Draft?
    @State private var replay: FootprintReplayView.Draft?
    @State private var film: FootprintFilmDraft?
    @State private var streetWalk: FootprintStreetWalkDraft?
    @State private var showingRoutes = false
    @State private var removal: FootprintRemoval?
    @State private var walkStartFailed = false
    @State private var pendingJourneyPermission = false
    private let fixedDay: Bool
    private let allowedEntryIDs: Set<UUID>?
    private let inHistory: Bool

    private enum Target: Hashable { case map, entry(UUID) }

    private func t(_ key: String) -> String { FootprintText.text(key) }
    init(date: Date = Date(), selectedID: UUID? = nil, fixedDay: Bool = false,
         allowedEntryIDs: Set<UUID>? = nil, inHistory: Bool = false) {
        _date = State(initialValue: date)
        _selectedID = State(initialValue: selectedID)
        self.fixedDay = fixedDay
        self.allowedEntryIDs = allowedEntryIDs
        self.inHistory = inHistory
    }

    private var isToday: Bool { Calendar.current.isDateInToday(date) }

    var body: some View {
        presentation
        .tint(CompanionHomeStyle.accent)
        .onChange(of: recorder.canStartWalk) { _, authorized in
            guard authorized, pendingJourneyPermission else { return }
            pendingJourneyPermission = false
            walkStartFailed = !recorder.startWalk()
        }
        .onChange(of: recorder.authorization) { _, authorization in
            if authorization == .denied || authorization == .restricted { pendingJourneyPermission = false }
        }
        .onChange(of: coordinateSpace.revision) { _, _ in
            guard let anchor = camera.coordinateCenter else { return }
            if let recovered = cameraPresentation.recover(camera, fallback: anchor, space: coordinateSpace) {
                camera = .region(recovered)
            }
        }
        .task(id: calibrationTargets) {
            await MapCalibrationTarget.refresh(calibrationTargets, using: coordinateSpace)
        }
        .task(id: drawingKey) { await projectDrawing() }
        .task(id: scenePhase == .active ? journalQuery : nil) {
            if scenePhase == .active { await refreshEntries() }
        }
        .onChange(of: date) { old, new in
            guard !Calendar.current.isDate(old, inSameDayAs: new) else { return }
            loadedQuery = nil
            loadedRevision = nil
            showDay(FootprintMapDay())
            loadingDay = true
            selectedID = nil
            framedDay = false
            requestCamera(.automatic)
        }
        .onChange(of: recorder.journalSnapshot) { previous, snapshot in
            pendingJourneyPermission = false
            guard loadedQuery?.snapshot != snapshot || snapshot == nil else { return }
            loadedQuery = nil
            loadedRevision = nil
            showDay(FootprintMapDay())
            selectedPhoto = nil
            selectedID = nil
            namingStop = nil
            postcard = nil
            replay = nil
            if previous?.journal != snapshot?.journal {
                showingRoutes = false
                removal = nil
            }
            framedDay = false
            requestCamera(.automatic)
        }
    }

    @ViewBuilder private var presentation: some View {
        if inHistory {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if recorder.scopeNeedsSetup && recorder.hasStarted && !ProcessInfo.processInfo.isMac {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(t("deviceSetup")).font(.headline)
                            Text(t("deviceSetupDetail")).font(.subheadline).foregroundStyle(.secondary)
                            Toggle(t("favorites"), isOn: $favorites)
                            if recorder.isAccountReady && !Secrets.usesLocalOnlyRuntime {
                                RecordingSyncToggle(recorder: recorder, draft: $setupSync)
                            }
                            HStack {
                                Button(t(setupSync.enabled(recorder) ? "enableAndSync" : "enable")) { startRecording() }
                                    .buttonStyle(.borderedProminent)
                                Button(t("later")) { recorder.deferSetup() }.frame(minHeight: 44)
                            }
                        }
                        .accessibilityIdentifier("footprints.deviceSetup")
                    }
                    if recorder.hasStarted || FootprintRoutePreviewFixture.isEnabled {
                        journal(scroll: scroll)
                    } else if ProcessInfo.processInfo.isMac {
                        macJournalEmptyState
                    } else if !isToday {
                        dayHeader
                        emptyDay
                    } else {
                        setup
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: 660)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
        }
        .background(CompanionHomeStyle.paper)
        .navigationTitle(t("title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !inHistory {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("done")) { dismiss() }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                FootprintSyncControl()
                Button(t("recordSettings"), systemImage: "slider.horizontal.3") { showingSettings = true }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("footprints.recordSettings")
            }
        }
        .sheet(item: $postcard) { FootprintPostcardSheet(draft: $0) }
        .sheet(item: $replay) { FootprintReplayView(draft: $0) }
        .fullScreenCover(item: $film) { FootprintFilmSheet(draft: $0) }
        .fullScreenCover(item: $streetWalk) { FootprintStreetWalkView(draft: $0) }
        .sheet(item: $presentedRoutePreview) {
            FootprintRoutePreviewSheet(data: $0, accessibilityID: "footprints.journal.routePreview")
        }
        .sheet(item: $namingStop) { entry in
            FootprintStopEditor(entry: entry)
        }
        .sheet(isPresented: $showingCalendar) { FootprintCalendar(date: $date) }
        .sheet(isPresented: $showingSettings) {
            NavigationStack { FootprintSettingsView(showsDone: true) }
        }
        .sheet(item: $selectedPhoto) { photo in
            photoPreview(photo)
        }
        .sheet(isPresented: $showingRoutes) {
            FootprintRecordedRoutes(routes: day.recordedSegments, journal: recorder.journalIdentity)
        }
        .footprintRemovalAlert($removal) { target in
            if let selectedID, target.ids.contains(selectedID) { self.selectedID = nil }
        }
    }

    private var macJournalEmptyState: some View {
        ContentUnavailableView {
            Label(t("filterEmpty"), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
        } description: {
            Text(t(recorder.hasAccount ? "macJournalSyncDetail" : "syncSignInDetail"))
        } actions: {
            if recorder.hasAccount {
                if recorder.isSyncing {
                    ProgressView().accessibilityLabel(t("syncing"))
                } else {
                    Button(t("recordSettings")) { showingSettings = true }
                }
            } else {
                NavigationLink(t("signIn")) { AccountSetupView(isSettings: true) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("footprints.signIn")
            }
        }
        .padding(.vertical, 22)
    }

    @ViewBuilder private func journal(scroll: ScrollViewProxy) -> some View {
        let dayRows = day.rows
        dayHeader
        if isToday, !inHistory, recorder.canStartWalk || recorder.walkSession != nil ||
            (!ProcessInfo.processInfo.isMac && recorder.authorization == .notDetermined) {
            walkControl
            recognitionCard
        }
        if !story.moments.isEmpty, !inHistory, allowedEntryIDs == nil {
            DayStoryTimeline(story: story)
                .id(Calendar.current.startOfDay(for: date))
        }
        if !inHistory {
            VStack(alignment: .leading, spacing: 0) {
                FootprintReviewLinks(inList: false)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 18))
        }
        if day.hasMap {
            routeMap { id in
                selectedID = id
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                    scroll.scrollTo(Target.entry(id), anchor: .center)
                }
            }
            .id(Target.map)
        }
        if !day.recordedSegments.isEmpty || day.stops.contains(where: { $0.coordinate != nil }) {
            replayButton
            if hasStreetWalk {
                streetWalkButton
            }
            filmButton
        }
        if !day.recordedSegments.isEmpty, recorder.journalIdentity != nil {
            Button {
                showingRoutes = true
            } label: {
                Label(t("recordedRoutes"), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("footprints.recordedRoutes")
        }
        if !day.rows.isEmpty { postcardButton }
        if day.entries.isEmpty && loadingDay {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 14)
        } else if day.entries.isEmpty {
            emptyDay
        } else if dayRows.isEmpty {
            if recorder.isEnabled && isToday {
                Label(t("pointsOnly"), systemImage: "mappin")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(dayRows) { entry in
                    journalRow(entry) {
                        guard let coordinate = entry.coordinate else { return }
                        selectedID = entry.id
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                            requestCamera(.region(.init(center: coordinate, latitudinalMeters: 550, longitudinalMeters: 550)))
                            scroll.scrollTo(Target.map, anchor: .top)
                        }
                    }
                    .id(Target.entry(entry.id))
                    if entry.id != dayRows.last?.id { Divider().padding(.leading, 54) }
                }
            }
            .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 21))
        }
    }

    private var replayButton: some View {
        Button {
            guard loadedQuery == journalQuery, let snapshot = loadedQuery?.snapshot else { return }
            replay = .init(date: date, day: day, snapshot: snapshot, story: story, allowedEntryIDs: allowedEntryIDs)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(FootprintPaperMap.sea)
                    .frame(width: 42, height: 42)
                    .background(FootprintPaperMap.mint, in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("replay.title")).font(.system(.headline, design: .serif, weight: .semibold))
                    Text(t("replay.openDetail")).font(.footnote).foregroundStyle(FootprintPaperMap.paper.opacity(0.82))
                }
                Spacer(minLength: 4)
                Image(systemName: "arrow.right").font(.footnote.weight(.semibold)).accessibilityHidden(true)
            }
            .foregroundStyle(FootprintPaperMap.paper)
            .padding(14)
            .background(FootprintPaperMap.sea, in: .rect(cornerRadius: 20))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loadedQuery?.snapshot == nil || loadedQuery != journalQuery)
        .accessibilityIdentifier("footprints.replay.open")
    }

    private func walkStatusTitle(_ walk: FootprintWalkSession) -> String {
        if let stop = recorder.activeStop {
            if let role = recorder.privateRole(for: stop) { return role.title }
            if let label = stop.label { return label }
        }
        return walk.stage == .unknown ? t("activity.recordingJourney") : FootprintActivity(walk.stage).title
    }

    @ViewBuilder private var recognitionCard: some View {
        if isToday, let current = recorder.activeStop {
            FootprintStopSuggestionCard(entry: current, live: true) { namingStop = current }
                .id(current.id)
        } else if let entry = day.stops.reversed().first(where: {
            $0.label == nil && $0.displayedMinutes != nil && (1...65).contains($0.accuracy ?? 0)
        }) {
            FootprintStopSuggestionCard(entry: entry) { namingStop = entry }
                .id(entry.id)
        }
    }

    private func journeyMetrics(_ walk: FootprintWalkSession) -> some View {
        let since = String(format: t("activity.since"),
                           walk.stageStartedAt.formatted(date: .omitted, time: .shortened))
        let distance = Measurement(value: walk.distance, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided))
        return ViewThatFits(in: .horizontal) {
            Text(verbatim: "\(since)  ·  \(distance)").fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                Text(since)
                Text(distance)
            }
        }
        .font(.footnote)
        .foregroundStyle(FootprintPostcard.paper.opacity(0.85))
    }

    private var walkControl: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        return VStack(alignment: .leading, spacing: 10) {
            layout {
                if let walk = recorder.walkSession {
                    if walk.stage == .unknown {
                        Image(decorative: "CompanionCharacter")
                            .resizable().scaledToFit().frame(width: 48, height: 48)
                    } else {
                        Image(systemName: FootprintActivity(walk.stage).symbol)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(FootprintPaperMap.gold)
                            .frame(width: 48, height: 48)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(walkStatusTitle(walk))
                            .font(.headline)
                        journeyMetrics(walk)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("footprints.walk.status")
                    Button {
                        recorder.endWalk()
                        walkStartFailed = false
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "stop.fill")
                                .font(.caption2).foregroundStyle(FootprintPaperMap.gold)
                            Text(t("activity.endShort")).font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(.white.opacity(0.1), in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t("activity.endJourney"))
                    .accessibilityIdentifier("footprints.walk.end")
                } else {
                    Button {
                        if recorder.authorization == .notDetermined {
                            pendingJourneyPermission = true
                            recorder.requestWalkLocationPermission()
                        } else {
                            walkStartFailed = !recorder.startWalk()
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(decorative: "CompanionCharacter")
                                .resizable().scaledToFit()
                                .frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t("activity.startJourney")).font(.headline)
                                Text(t("activity.startJourneyDetail"))
                                    .font(.footnote)
                                    .foregroundStyle(FootprintPostcard.paper.opacity(0.85))
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "play.fill")
                                .font(.subheadline)
                                .foregroundStyle(FootprintPaperMap.gold)
                                .frame(width: 32, height: 32)
                                .background(.white.opacity(0.1), in: Circle())
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("footprints.walk.start")
                }
            }
            if let stop = recorder.activeStop, stop.label == nil, recorder.privateRole(for: stop) == nil,
               recorder.activeStopSuggestion?.places.isEmpty != false {
                Button(t("nameStop"), systemImage: "mappin") { namingStop = stop }
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
            }
            if walkStartFailed {
                Text(t("storageError")).font(.footnote)
            }
        }
        .padding(12)
        .foregroundStyle(FootprintPostcard.paper)
        .background(FootprintPaperMap.sea, in: .rect(cornerRadius: 15))
    }

    private var hasStreetWalk: Bool {
        day.recordedSegments.contains { segment in
            segment.reduce(0) { $0 + ($1.coordinate == nil ? 0 : 1) } >= 2
        }
    }

    private var streetWalkButton: some View {
        Button {
            guard loadedQuery == journalQuery, loadedQuery?.snapshot != nil else { return }
            streetWalk = FootprintStreetWalkDraft(date: date, day: day)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "figure.walk")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(FootprintPaperMap.paper)
                    .frame(width: 42, height: 42)
                    .background(FootprintPaperMap.sea, in: .rect(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("streetWalk.entry"))
                        .font(.system(.headline, design: .serif, weight: .semibold))
                        .foregroundStyle(CompanionHomeStyle.ink)
                    Text(t("streetWalk.entryDetail"))
                        .font(.footnote)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15).stroke(CompanionHomeStyle.line, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loadedQuery?.snapshot == nil || loadedQuery != journalQuery)
        .accessibilityIdentifier("footprints.streetWalk.open")
    }

    private var filmButton: some View {
        Button {
            guard loadedQuery == journalQuery, let snapshot = loadedQuery?.snapshot else { return }
            film = FootprintFilmDraft.make(date: date, day: day, story: story, snapshot: snapshot,
                                           allowedEntryIDs: allowedEntryIDs, inHistory: inHistory,
                                           recorder: recorder)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(FootprintPaperMap.sea)
                    .frame(width: 42, height: 42)
                    .background(FootprintPaperMap.gold, in: .rect(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("film.entry"))
                        .font(.system(.headline, design: .serif, weight: .semibold))
                        .foregroundStyle(CompanionHomeStyle.ink)
                    Text(t("film.entryDetail"))
                        .font(.footnote)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(12)
            .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 15))
            .overlay {
                RoundedRectangle(cornerRadius: 15).stroke(CompanionHomeStyle.line, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loadedQuery?.snapshot == nil || loadedQuery != journalQuery)
        .accessibilityIdentifier("footprints.film.create")
    }

    private var postcardButton: some View {
        Button {
            guard loadedQuery == journalQuery, let snapshot = loadedQuery?.snapshot else { return }
            postcard = .init(date: date, day: day, snapshot: snapshot)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "map.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(FootprintPostcard.ink)
                    .frame(width: 45, height: 42)
                    .background(FootprintPostcard.paper, in: .rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 4) {
                    Text(t("postcard.create")).font(.headline).foregroundStyle(.primary)
                    Text(t("postcard.createDetail")).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 15))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(loadedQuery?.snapshot == nil || loadedQuery != journalQuery)
        .accessibilityIdentifier("footprints.postcard.create")
    }

    private var emptyDay: some View {
        VStack(spacing: 12) {
            JournalLeaf()
            Text(t("empty"))
                .font(.system(.title3, design: .serif, weight: .medium))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            if isToday {
                Text(t("emptyDetail"))
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            } else if !fixedDay {
                Button { showingCalendar = true } label: {
                    Label(t("chooseDay"), systemImage: "calendar")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .padding(.horizontal, 16)
                        .background(CompanionHomeStyle.incoming, in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(CompanionHomeStyle.accent)
                .accessibilityIdentifier("footprints.chooseDay")
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private var dayHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            if fixedDay {
                dateHeading
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        datePickerButton.fixedSize()
                        Spacer(minLength: 0)
                        dayNavigation.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        datePickerButton
                        dayNavigation
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if recorder.storageFailed {
                Label(t("storageError"), systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else if isToday {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { recordingControls }
                    VStack(alignment: .leading, spacing: 5) { recordingControls }
                }
            }
            if !recorder.storageFailed && !day.entries.isEmpty { daySummary }
        }
    }

    private var datePickerButton: some View {
        Button { showingCalendar = true } label: {
            dateHeading
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(t("day"))
        .accessibilityValue(date.formatted(date: .complete, time: .omitted))
        .accessibilityIdentifier("footprints.date")
    }

    private var dayNavigation: some View {
        HStack(spacing: 8) {
            if !isToday {
                Button(t("today")) { date = Date() }
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("footprints.returnToToday")
            }
            HStack(spacing: 0) {
                dayArrow(-1, icon: "chevron.backward", label: "previous")
                if !isToday {
                    Divider().frame(height: 16)
                    dayArrow(1, icon: "chevron.forward", label: "next")
                }
            }
            .background(CompanionHomeStyle.desktopComposerSurface, in: Capsule())
        }
    }

    private var dateHeading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(date.formatted(.dateTime.weekday(.wide)))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 7) {
                Text(date.formatted(.dateTime.year().month(.abbreviated).day()))
                    .font(.system(.title, design: .serif, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                if !fixedDay {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    @ViewBuilder private var recordingControls: some View {
        Button { showingSettings = true } label: {
            Label(recorder.recordingStatus, systemImage: recorder.recordingSymbol)
                .font(.footnote.weight(.medium))
                .foregroundStyle(recorder.authorization == .authorizedAlways && recorder.isEnabled ? FootprintStyle.accent : Color.secondary)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(t("recordSettings"))
        if recorder.isEnabled && recorder.favoritesEnabled && recorder.photosAuthorization == .notDetermined &&
            (recorder.authorization == .authorizedAlways || recorder.authorization == .authorizedWhenInUse) {
            Button {
                Task { await recorder.requestPhotos() }
            } label: {
                Text(t("allowPhotos"))
                    .font(.footnote.weight(.medium))
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
        }
    }

    private var daySummary: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 13) { dayMetrics }.fixedSize()
            VStack(alignment: .leading, spacing: 7) { dayMetrics }
        }
        .font(.footnote.monospacedDigit())
        .foregroundStyle(CompanionHomeStyle.secondaryInk)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var dayMetrics: some View {
        let visits = day.rows.count { $0.kind == .visit }
        let photos = day.rows.count { $0.kind == .photo }
        if !day.routes.isEmpty { metric(day.routes.count, key: "segmentCount", icon: "point.topleft.down.to.point.bottomright.curvepath") }
        if day.routes.isEmpty && !day.isolatedPoints.isEmpty {
            metric(day.isolatedPoints.count, key: "pointCount", icon: "circle.dotted")
        }
        if visits > 0 { metric(visits, key: "visitCount", icon: "mappin") }
        if photos > 0 { metric(photos, key: "photoCount", icon: "heart") }
    }

    private func metric(_ count: Int, key: String, icon: String) -> some View {
        Label(String.localizedStringWithFormat(t(key), count), systemImage: icon)
    }

    private func dayArrow(_ delta: Int, icon: String, label: String) -> some View {
        Button {
            if let target = Calendar.current.date(byAdding: .day, value: delta, to: date) {
                date = min(Date(), target)
            }
        } label: {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(t(label))
    }

    private var calibrationTargets: [MapCalibrationTarget] {
        guard scenePhase == .active, !FootprintRoutePreviewFixture.skipsCalibration else { return [] }
        return MapCalibrationTarget.targets(for: day.calibrationCoordinates)
    }

    private func routeMap(select: @escaping (UUID) -> Void) -> some View {
        Map(position: Binding(get: { cameraPresentation.position }, set: { position in
            cameraPresentation.updateDisplayedPosition(position)
        })) {
            FootprintMapContent(drawing: renderedDrawing, selectedID: selectedID, title: title,
                                selectionHint: "showInJournal", select: select)
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted))
        .onMapCameraChange(frequency: .onEnd) { context in
            if cameraPresentation.finish(context.region, space: coordinateSpace) != nil,
               let bounds = coordinateSpace.canonicalRect(context.rect) {
                camera = .rect(bounds)
            } else if cameraPresentation.isGestureCamera {
                // This approximate viewport only chooses samples. Pins still require verified projection.
                camera = .rect(context.rect)
            }
        }
        .accessibilityIdentifier("footprints.journal.basemap")
        #if DEBUG
        .accessibilityValue(Text(verbatim: String(renderedDrawing.trails.count)))
        #endif
        .frame(height: 307)
        .overlay(alignment: .bottom) {
            if let routePreview {
                FootprintRoutePreviewButton(accessibilityID: "footprints.journal.preview.open") {
                    presentedRoutePreview = routePreview
                }
                .padding(12)
            } else if renderedDrawing.trails.isEmpty, let anchor = camera.coordinateCenter,
                      coordinateSpace.mapCoordinate(anchor) == nil {
                Text(t("mapUnavailable")).font(.caption)
                    .padding(8).background(.regularMaterial, in: Capsule()).padding(12)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                selectedID = nil
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) { frameDay() }
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .padding(10)
            .accessibilityLabel(t("showFullDay"))
            .accessibilityIdentifier("footprints.fullDay")
        }
        .clipShape(.rect(cornerRadius: 23))
    }

    private func title(_ entry: FootprintEntry) -> String {
        FootprintText.title(entry)
    }

    private func journalRow(_ entry: FootprintEntry, focus: @escaping () -> Void) -> some View {
        HStack(spacing: 0) {
            Button {
                if entry.kind == .photo { selectedPhoto = entry } else { focus() }
            } label: {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                layout {
                    FootprintGlyph(icon: .displayed(for: entry), isPhoto: entry.kind == .photo)
                        .foregroundStyle(FootprintStyle.entryTint(entry))
                        .frame(width: 32, height: 32)
                        .background(FootprintStyle.entryTint(entry).opacity(0.11), in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title(entry))
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(FootprintText.timeLabel(entry))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if let minutes = entry.displayedMinutes {
                            Text(FootprintText.durationLabel(minutes))
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(FootprintStyle.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(FootprintStyle.accent.opacity(0.09), in: Capsule())
                        } else if entry.kind == .photo && entry.coordinate == nil {
                            Text(t("noPhotoLocation")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if entry.kind == .photo {
                        FootprintPhotoImage(entry: entry, isThumbnail: true)
                            .frame(width: 64, height: 53)
                            .clipShape(.rect(cornerRadius: 8))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, 12)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(entry.kind != .photo && entry.coordinate == nil)
            .accessibilityAddTraits(selectedID == entry.id ? .isSelected : [])
            .accessibilityHint(t(entry.kind == .photo ? "openPhoto" : "locate"))
            .accessibilityIdentifier("footprints.entry.\(entry.id.uuidString)")

            if entry.kind == .visit || entry.coordinate != nil || recorder.journalIdentity != nil {
                Menu {
                    if entry.coordinate != nil { Button(t("locate"), systemImage: "location", action: focus) }
                    if entry.kind == .visit {
                        Button(t("nameStop"), systemImage: "pencil") { namingStop = entry }
                    }
                    if let journal = recorder.journalIdentity {
                        let target = FootprintRemoval(ids: [entry.id], kind: entry.kind, journal: journal)
                        Button(role: .destructive) { removal = target } label: { Label(target.title, systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(t("entryActions"))
                .accessibilityIdentifier("footprints.actions.\(entry.id.uuidString)")
            }
        }
        .padding(.trailing, 4)
        .background(selectedID == entry.id ? FootprintStyle.entryTint(entry).opacity(0.08) : .clear)
        .clipShape(.rect(cornerRadius: 17))
        .overlay {
            if selectedID == entry.id {
                RoundedRectangle(cornerRadius: 17)
                    .strokeBorder(FootprintStyle.entryTint(entry), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func photoPreview(_ entry: FootprintEntry) -> some View {
        NavigationStack {
            VStack(spacing: 14) {
                FootprintPhotoImage(entry: entry, isThumbnail: false)
                    .accessibilityLabel(t("photo"))
                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(18)
            .navigationTitle(t("photo"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("done")) { selectedPhoto = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func startRecording() {
        setupSync.apply(recorder, requested: setupSync.enabled(recorder))
        recorder.enable(favorites: favorites)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 21) {
            if !ProcessInfo.processInfo.isMac, recorder.canStartWalk || recorder.authorization == .notDetermined {
                walkControl
                recognitionCard
            }
            RecordingIntroduction()

            VStack(alignment: .leading, spacing: 0) {
                Toggle(isOn: $favorites) {
                    Label(t("favorites"), systemImage: "heart")
                }
                .padding(14)

                if recorder.isAccountReady && !Secrets.usesLocalOnlyRuntime {
                    Divider().padding(.leading, 14)
                    RecordingSyncToggle(recorder: recorder, draft: $setupSync).padding(14)
                } else if !recorder.hasAccount {
                    Divider().padding(.leading, 14)
                    NavigationLink {
                        AccountSetupView(isSettings: true)
                    } label: {
                        Label(t("signIn"), systemImage: "envelope")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .accessibilityIdentifier("footprints.signIn")
                }
            }
            .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 20))

            VStack(spacing: 9) {
                Button(action: startRecording) {
                    Text(t(setupSync.enabled(recorder) ? "enableAndSync" : "enable"))
                        .fontWeight(.semibold).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("footprints.enable")

                Button(t("later")) { recorder.deferSetup(); dismiss() }
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("footprints.setup.later")
            }
        }
    }

    private struct JournalQuery: Equatable {
        let date: Date
        let snapshot: FootprintJournalSnapshot?
    }

    private var journalQuery: JournalQuery {
        JournalQuery(date: date, snapshot: recorder.journalSnapshot)
    }

    private func refreshEntries() async {
        #if DEBUG
        if FootprintRoutePreviewFixture.filmEnabled {
            let calendar = Calendar.current
            let entries = FootprintRoutePreviewFixture.filmEntries(today: calendar.startOfDay(for: Date()))
            let map = FootprintMapDay(entries: entries.filter { calendar.isDate($0.date, inSameDayAs: date) })
            let interval = calendar.dateInterval(of: .day, for: date) ?? DateInterval(start: date, duration: 86400)
            let fixtureStory = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true)
            showDay(map, story: fixtureStory)
            loadedQuery = journalQuery
            loadingDay = false
            frameDay()
            return
        }
        if FootprintRoutePreviewFixture.isEnabled {
            let calendar = Calendar.current
            let entries = FootprintRoutePreviewFixture.entries(today: calendar.startOfDay(for: Date()))
            let map = FootprintMapDay(entries: entries.filter { calendar.isDate($0.date, inSameDayAs: date) })
            let interval = calendar.dateInterval(of: .day, for: date) ?? DateInterval(start: date, duration: 86400)
            let fixtureStory = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true)
            showDay(map, story: fixtureStory)
            loadedQuery = journalQuery
            loadingDay = false
            frameDay()
            return
        }
        #endif
        let query = journalQuery
        guard query.snapshot != nil else {
            loadingDay = false
            return
        }
        if loadedQuery != query {
            showDay(FootprintMapDay())
            loadedRevision = nil
            loadingDay = true
        }
        while !Task.isCancelled && journalQuery == query {
            let revision = recorder.revision
            if loadedRevision != revision {
                var preview = loadedRevision == nil && day.entries.isEmpty
                repeat {
                    let result = try? await recorder.journalDay(on: query.date, allowedEntryIDs: allowedEntryIDs, preview: preview)
                    guard !Task.isCancelled, query == journalQuery else { return }
                    guard let result else { break }
                    showDay(result.map, story: result.story)
                    loadedQuery = query
                    if !framedDay { frameDay() }
                    if !result.hasMore {
                        loadedRevision = revision
                        break
                    }
                    preview = false
                } while !Task.isCancelled
                loadingDay = false
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private struct DrawingKey: Equatable {
        let day: Int
        let calibration: UInt
        let camera: MapCameraPosition
    }

    private var drawingKey: DrawingKey {
        .init(day: drawingRevision, calibration: coordinateSpace.revision, camera: camera)
    }

    private func showDay(_ value: FootprintMapDay, story: FootprintDayStory = .init()) {
        self.story = story
        day = value
        if !value.hasMap {
            renderedDrawing = .empty
            routePreview = nil
            presentedRoutePreview = nil
        }
        drawingRevision &+= 1
    }

    private func projectDrawing() async {
        let key = drawingKey
        let day = day
        let projection = coordinateSpace.renderProjection()
        if !day.hasMap { return }
        let bounds = camera.footprintDrawingBounds ?? .world
        let task = Task.detached(priority: .userInitiated) {
            day.journalDrawing(in: bounds, projection: projection)
        }
        let (drawing, preview) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, key == drawingKey else { return }
        renderedDrawing = drawing
        routePreview = preview
    }

    private func requestCamera(_ position: MapCameraPosition) {
        camera = position
        guard let anchor = position.coordinateCenter else {
            cameraPresentation.position = .automatic
            return
        }
        cameraPresentation.request(position, fallback: anchor, space: coordinateSpace)
    }

    private func frameDay() {
        if let position = day.cameraPosition {
            requestCamera(position)
            framedDay = true
        }
    }

}

@MainActor
struct FootprintStopEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = FootprintRecorder.shared
    @State private var journal = FootprintRecorder.shared.journalIdentity
    @State private var name: String
    @State private var selectedPlace: FootprintPlaceCandidate?
    @State private var suggestion = FootprintStopSuggestion()
    @State private var loading = true
    @State private var privateChoice: FootprintPrivatePlace?
    @State private var saveFailed = false
    @State private var privacySaveFailed = false
    let entry: FootprintEntry
    let placeVisitIDs: [UUID]

    init(entry: FootprintEntry, placeVisitIDs: [UUID] = []) {
        self.entry = entry
        self.placeVisitIDs = placeVisitIDs
        _name = State(initialValue: entry.label ?? "")
    }

    private var privateRole: FootprintPrivatePlace? { recorder.privateRole(for: entry) }

    var body: some View {
        NavigationStack {
            Form {
                let suggestions = suggestion.places
                if !suggestions.isEmpty {
                    Section(FootprintText.text("suggestedPlaces")) {
                        ForEach(suggestions) { candidate in
                            Button {
                                name = candidate.name
                                selectedPlace = candidate
                                saveFailed = false
                            } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(candidate.name).foregroundStyle(.primary)
                                        let distance = Measurement(value: candidate.distance.rounded(), unit: UnitLength.meters)
                                        let detail = [candidate.address, distance.formatted(.measurement(width: .abbreviated))]
                                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if selectedPlace?.id == candidate.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                                }
                            }
                            .accessibilityAddTraits(selectedPlace?.id == candidate.id ? .isSelected : [])
                        }
                    }
                }

                if loading && entry.label == nil && privateRole == nil && entry.coordinate != nil {
                    ProgressView().accessibilityLabel(FootprintText.text("recognition.looking"))
                }
                if privateRole == nil {
                    Section {
                        TextField(FootprintText.text("placeName"), text: Binding(get: { name }, set: { value in
                            name = value
                            selectedPlace = nil
                            saveFailed = false
                        }))
                        .accessibilityIdentifier("footprints.stopName")
                        .submitLabel(.done)
                        .onSubmit(save)
                    }
                }
                privatePlaceSection
                privacySection
                if saveFailed { Text(FootprintText.text("storageError")).foregroundStyle(.secondary) }
            }
            .navigationTitle(FootprintText.text("nameStop"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if privateRole == nil {
                        Button(FootprintText.text("save"), action: save).accessibilityIdentifier("footprints.saveStop")
                    }
                }
            }
        }
        .task {
            defer { loading = false }
            if let journal {
                _ = recorder.reloadPostcardPrivacy(for: journal)
                suggestion = await recorder.stopSuggestions(for: entry, journal: journal, includeNamed: true)
            }
        }
        .onChange(of: recorder.journalIdentity) { _, current in if current != journal { dismiss() } }
    }

    @ViewBuilder private var privatePlaceSection: some View {
        if let journal, entry.coordinate != nil, (1...60).contains(entry.accuracy ?? 0) {
            Section {
                if let privateRole {
                    Label(privateRole.title, systemImage: privateRole.symbol)
                    Button(FootprintText.text("recognition.removePrivate"), role: .destructive) {
                        if recorder.setPrivatePlace(nil, for: entry, journal: journal) { dismiss() }
                        else { saveFailed = true }
                    }
                } else {
                    ForEach(FootprintPrivatePlace.allCases) { role in
                        Button(FootprintText.text("recognition.mark." + role.rawValue), systemImage: role.symbol) {
                            privateChoice = role
                        }
                        .accessibilityIdentifier("footprints.recognition.mark." + role.rawValue)
                    }
                }
            } footer: {
                Text(FootprintText.text("recognition.privateDetail"))
            }
            .confirmationDialog(FootprintText.text("recognition.privateConfirm"), isPresented: Binding(
                get: { privateChoice != nil }, set: { if !$0 { privateChoice = nil } }
            ), presenting: privateChoice) { role in
                Button(FootprintText.text("recognition.mark." + role.rawValue)) {
                    if recorder.setPrivatePlace(role, for: entry, journal: journal) { dismiss() }
                    else { saveFailed = true }
                }
            }
        }
    }

    @ViewBuilder private var privacySection: some View {
        if let journal {
            if recorder.postcardPrivacy(for: journal) != nil {
                let protected = recorder.postcardPrivacy(for: journal)?.protects(entry.id) == true
                if entry.coordinate != nil || protected {
                    Section {
                        Toggle(FootprintText.text("protectStop"), isOn: Binding(
                            get: { recorder.postcardPrivacy(for: journal)?.protects(entry.id) == true },
                            set: { value in
                                privacySaveFailed = !recorder.setPostcardProtection(value, for: entry, journal: journal)
                            }
                        ))
                        .accessibilityIdentifier("footprints.protectStop")
                        if privacySaveFailed {
                            Text(FootprintText.text("storageError")).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text(FootprintText.text("protectStopDetail"))
                    }
                }
            } else if entry.coordinate != nil {
                Section { Text(FootprintText.text("storageError")).foregroundStyle(.secondary) }
            }
        }
    }

    private func save() {
        if selectedPlace == nil {
            let typed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let role = FootprintPrivatePlace.allCases.first {
                typed == $0.title.lowercased() || typed == $0.rawValue || typed == ($0 == .home ? "家" : "公司")
            }
            if let role { privateChoice = role; return }
        }
        if let journal, recorder.journalIdentity == journal,
           recorder.confirmStop(entry, name: name, remember: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                isCafe: selectedPlace?.isCafe == true, suggestedIcon: selectedPlace?.icon,
                                placeVisitIDs: placeVisitIDs,
                                journal: journal) { dismiss() }
        else { saveFailed = true }
    }
}

struct FootprintPhotoRequest: Equatable {
    let id: UUID
    let version: Int64
    let journal: FootprintJournalIdentity?

    init(entry: FootprintEntry, journal: FootprintJournalIdentity?) {
        id = entry.id
        version = entry.version
        self.journal = journal
    }
}

struct FootprintPhotoImage: View {
    let entry: FootprintEntry
    let isThumbnail: Bool
    @State private var loaded: (request: FootprintPhotoRequest, image: UIImage?)?

    var body: some View {
        let recorder = FootprintRecorder.shared
        let request = FootprintPhotoRequest(entry: entry, journal: recorder.journalIdentity)
        Group {
            if loaded?.request == request, let image = loaded?.image {
                Image(uiImage: image).resizable()
                    .aspectRatio(contentMode: isThumbnail ? .fill : .fit)
            } else if request.journal != nil && loaded?.request != request && !isThumbnail {
                ProgressView()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(FootprintStyle.accent.opacity(0.08))
            }
        }
        .task(id: request) {
            loaded = nil
            guard let journal = request.journal, recorder.journalIdentity == journal else { return }
            let data = await recorder.photoPreview(for: entry)
            guard !Task.isCancelled, recorder.journalIdentity == journal else { return }
            loaded = (request, data.flatMap { UIImage(data: $0) })
        }
    }
}

@MainActor
extension FootprintRecorder {
    var recordingSymbol: String {
        if walkSession != nil { return "shoeprints.fill" }
        guard hasStarted || isEnabled else { return "leaf" }
        guard isEnabled else { return "pause.circle" }
        switch authorization {
        case .denied, .restricted: return "exclamationmark.circle"
        case .authorizedAlways where backgroundContinuousEnabled: return "leaf.fill"
        default: return "leaf"
        }
    }

    var recordingStatus: String {
        if walkSession != nil { return FootprintText.text("activity.recordingJourney") }
        guard isEnabled else { return FootprintText.text("paused") }
        return switch authorization {
        case .authorizedAlways: FootprintText.text(backgroundContinuousEnabled ? "background" : "foreground")
        case .authorizedWhenInUse: FootprintText.text("foreground")
        case .denied, .restricted: FootprintText.text("locationOff")
        default: FootprintText.text("awaiting")
        }
    }
}

@MainActor
struct FootprintSyncControl: View {
    var showsStatusText = false
    @State private var service = FootprintRecorder.shared
    @State private var showsDetails = false

    var body: some View {
        let status = service.syncIndicator
        let label = FootprintText.text(status?.labelKey ?? "deviceOnly")
        if Secrets.usesLocalOnlyRuntime {
            if showsStatusText { Text(FootprintText.text("deviceOnly")).font(.footnote) }
        } else {
            Button { showsDetails = true } label: {
                HStack(spacing: 7) {
                    Image(systemName: status?.symbol ?? "person.crop.circle")
                        .font(.system(size: 17, weight: .medium))
                    if showsStatusText {
                        Text(label).font(.footnote.weight(.medium)).lineLimit(1)
                    }
                }
                .padding(.horizontal, showsStatusText ? 11 : 0)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(FootprintText.text("syncTitle"))
            .accessibilityValue(label)
            .accessibilityIdentifier("footprints.syncStatus")
            .help(label)
            .sheet(isPresented: $showsDetails) { FootprintSyncDetail() }
        }
    }
}

extension FootprintSyncIndicator {
    var symbol: String {
        switch self {
        case .syncing: "arrow.triangle.2.circlepath"
        case .synced: "checkmark.icloud"
        case .readOnly: "icloud.and.arrow.down"
        case .waitingForNetwork, .paused: "icloud.slash"
        case .retrying, .needsLogin, .partial: "exclamationmark.icloud"
        }
    }

    var labelKey: String {
        switch self {
        case .syncing: "syncing"
        case .synced: "syncComplete"
        case .readOnly: "syncReadOnly"
        case .waitingForNetwork: "syncOffline"
        case .retrying: "syncRetrying"
        case .paused: "syncPaused"
        case .needsLogin: "syncNeedsLogin"
        case .partial: "syncPartial"
        }
    }
}

@MainActor
private struct FootprintCloudReadingToggle: View {
    let recorder: FootprintRecorder

    var body: some View {
        if !recorder.cloudEnabled {
            Toggle(FootprintText.text("cloudRead"), isOn: Binding(
                get: { recorder.automaticallyReadsCloud },
                set: { recorder.setCloudReading($0) }
            ))
            .accessibilityIdentifier("footprints.cloudRead")
        }
    }
}

@MainActor
private struct FootprintSyncDetail: View {
    @Environment(\.dismiss) private var dismiss
    @State private var service = FootprintRecorder.shared
    @State private var account = EmailAccountService.shared

    private func t(_ key: String) -> String { FootprintText.text(key) }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let status = service.syncIndicator {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 9) {
                            Image(systemName: status.symbol)
                                .font(.title2).foregroundStyle(CompanionHomeStyle.accent)
                                .accessibilityHidden(true)
                            Text(t(status.labelKey))
                                .font(.system(.largeTitle, design: .serif))
                                .accessibilityAddTraits(.isHeader)
                            Text(t(detailKey(for: status)))
                                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                            if service.isSyncing && service.receivedThisSync > 0 {
                                Text(String.localizedStringWithFormat(t("receivedThisSync"), service.receivedThisSync))
                                    .font(.subheadline.monospacedDigit())
                                    .accessibilityIdentifier("footprints.receivedThisSync")
                            }
                        }
                        VStack(alignment: .leading, spacing: 13) {
                            detailRow(t("syncDevice"), value: t(ProcessInfo.processInfo.isMac ? "thisMac" : "thisiPhone"))
                            if let email = account.identity?.email {
                                Divider()
                                detailRow(t("syncAccount"), value: email)
                            }
                            if let date = service.lastSyncedAt {
                                Divider()
                                detailRow(t("lastSync"), value: date.formatted(date: .abbreviated, time: .shortened))
                            }
                            if let date = service.lastUpload {
                                Divider()
                                detailRow(t("lastLocalUpload"), value: date.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))

                        if status == .needsLogin {
                            NavigationLink(t("syncSignInAgain")) {
                                AccountSetupView(isSettings: true, reauthenticate: true)
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Toggle(isOn: Binding(get: { service.cloudEnabled }, set: { service.setCloud($0) })) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(t("cloud")).font(.subheadline.weight(.semibold))
                                    Text(t("cloudDetail")).font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                                }
                            }
                            .accessibilityIdentifier("footprints.syncDetailCloud")
                            FootprintCloudReadingToggle(recorder: service)
                            if service.cloudEnabled || service.automaticallyReadsCloud {
                                Button(t("syncNow"), systemImage: "arrow.clockwise") {
                                    service.syncNow(retryRejected: true)
                                }
                                .disabled(service.isSyncing)
                                .accessibilityIdentifier("footprints.syncDetailNow")
                            }
                        }
                    }
                    .padding(24).frame(maxWidth: 520).frame(maxWidth: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(t("deviceOnly"))
                            .font(.system(.largeTitle, design: .serif))
                            .accessibilityAddTraits(.isHeader)
                        Text(t("syncSignInDetail"))
                            .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        NavigationLink(t("signIn")) { AccountSetupView(isSettings: true) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("footprints.syncDetailSignIn")
                    }
                    .padding(24).frame(maxWidth: 520, alignment: .leading).frame(maxWidth: .infinity)
                }
            }
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .foregroundStyle(CompanionHomeStyle.ink)
            .tint(CompanionHomeStyle.accent)
            .navigationTitle(t("syncTitle"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("done")) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func detailKey(for status: FootprintSyncIndicator) -> String {
        if service.automaticallyReadsCloud {
            if status == .syncing { return "syncReadingDetail" }
        }
        return status.labelKey + "Detail"
    }

    private func detailRow(_ label: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(label).foregroundStyle(CompanionHomeStyle.secondaryInk)
                Spacer(minLength: 0)
                Text(value)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(CompanionHomeStyle.secondaryInk)
                Text(value)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct FootprintSettingsView: View {
    private let showsDone: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var recorder = FootprintRecorder.shared
    @State private var account = EmailAccountService.shared
    @State private var status: FootprintCloudStatus?
    @State private var statusOwner: String?
    @State private var statusUnavailable = false
    @State private var statusRefresh = 0
    @State private var localStatus: FootprintLocalSummary?
    @State private var localStatusIdentity: FootprintJournalIdentity?
    @State private var localStatusUnavailable = false
    @State private var routesClearTarget: FootprintJournalIdentity?
    @State private var routesClearMessage: String?
    @State private var showingPhotoSources = false
    @State private var removingPrivatePlace: FootprintPrivatePlace?
    @State private var privatePlaceRemovalFailed = false
#if DEBUG && !targetEnvironment(macCatalyst)
    @State private var islandDemo = IslandDemoDriver.shared
#endif

    init(showsDone: Bool = false) {
        self.showsDone = showsDone
    }

    private struct StatusQuery: Equatable {
        let scope: String
        let owner: String?
        let lastSync: Date?
        let grantRevision: Int
        let refresh: Int
    }

    private struct LocalQuery: Equatable {
        let identity: FootprintJournalIdentity?
        let storageFailed: Bool
        let revision: Int
        let lastSync: Date?
        let syncing: Bool
    }

    private func t(_ key: String) -> String { FootprintText.text(key) }

    var body: some View {
        Form {
            Section(t("localHistory")) {
                if let identity = recorder.journalIdentity, identity == localStatusIdentity, let localStatus {
                    LabeledContent(t("cloudTrackPoints"), value: localStatus.trackPoints.formatted())
                    LabeledContent(t("cloudVisits"), value: localStatus.visits.formatted())
                    if recorder.hasAccount {
                        LabeledContent(t(recorder.cloudEnabled ? "pendingUpload" : "atlas.localOnly"),
                                       value: (localStatus.pending - localStatus.rejected).formatted())
                        if localStatus.rejected > 0 {
                            LabeledContent(t("uploadsNeedAttention"), value: localStatus.rejected.formatted())
                            Text(t("uploadsNeedAttentionDetail")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(t(localStatusUnavailable ? "localUnavailable" : "localLoading"))
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("footprints.localHistory")
            Section(t("recording")) {
                if !ProcessInfo.processInfo.isMac { AtlasAccess(recorder: recorder) }
                Label(recorder.recordingStatus, systemImage: recorder.recordingSymbol)
                if !ProcessInfo.processInfo.isMac {
                    Toggle(isOn: Binding(get: { recorder.backgroundContinuousEnabled },
                                        set: { recorder.setBackgroundContinuous($0) })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(t("backgroundContinuous"))
                            Text(t("backgroundContinuousDetail")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("footprints.backgroundContinuous")
                    if recorder.authorization == .authorizedAlways,
                       (recorder.isEnabled && recorder.backgroundContinuousEnabled) || recorder.walkSession != nil {
                        Toggle(isOn: Binding(get: { recorder.showsSystemLocationIndicator },
                                             set: { recorder.setSystemLocationIndicator($0) })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t("systemIndicator"))
                                Text(t("systemIndicatorDetail")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("footprints.systemIndicator")
                    }
                    if recorder.isEnabled, recorder.walkSession == nil {
                        Toggle(isOn: Binding(get: { recorder.activityAssist },
                                             set: { recorder.setActivityAssist($0) })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t("story.assist"))
                                Text(t("story.assistDetail")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("footprints.activityAssist")
                        if recorder.activityAssist, recorder.motionBlocked {
                            Button(t("story.motionBlocked"), action: openSystemSettings)
                        }
                    }
                }
                if recorder.isEnabled {
                    if recorder.authorization == .authorizedWhenInUse, recorder.backgroundContinuousEnabled {
                        Button(t("always")) { recorder.requestAlways() }
                    }
                    if recorder.authorization == .denied || recorder.authorization == .restricted || recorder.authorization == .authorizedWhenInUse {
                        Button(t("settings"), action: openSystemSettings)
                    }
                    Button(t("pause")) { recorder.pause() }
                        .accessibilityIdentifier("footprints.pause")
                } else {
                    Button(t("enable")) {
                        recorder.enable(favorites: recorder.favoritesEnabled)
                    }
                    .accessibilityIdentifier("footprints.resume")
                }
            }
#if DEBUG && !targetEnvironment(macCatalyst)
            Section(t("islandDemo")) {
                Text(t("islandDemoDetail")).font(.footnote).foregroundStyle(.secondary)
                if let stage = islandDemo.currentStage {
                    Text(t("islandDemoNow") + " " + FootprintActivity(stage).title)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if islandDemo.isRunning {
                    Button(t("islandDemoStop")) { islandDemo.stop() }
                        .accessibilityIdentifier("footprints.islandDemo.stop")
                } else {
                    Button(t("islandDemoStart")) { islandDemo.start(.outdoors) }
                        .disabled(!LiveActivityService.shared.isEnabled || recorder.walkSession != nil)
                        .accessibilityIdentifier("footprints.islandDemo")
                    Button(t("islandDemoTravel")) { islandDemo.start(.travel) }
                        .disabled(!LiveActivityService.shared.isEnabled || recorder.walkSession != nil)
                        .accessibilityIdentifier("footprints.islandDemo.travel")
                }
            }
#endif
            if let journal = recorder.journalIdentity, !recorder.savedPrivatePlaces.isEmpty {
                Section(t("recognition.privatePlaces")) {
                    ForEach(recorder.savedPrivatePlaces) { role in
                        Button(role.title, systemImage: role.symbol) { removingPrivatePlace = role }
                    }
                    if privatePlaceRemovalFailed { Text(t("storageError")).foregroundStyle(.secondary) }
                }
                .confirmationDialog(t("recognition.removePrivate"), isPresented: Binding(
                    get: { removingPrivatePlace != nil }, set: { if !$0 { removingPrivatePlace = nil } }
                ), presenting: removingPrivatePlace) { role in
                    Button(t("recognition.removePrivate"), role: .destructive) {
                        privatePlaceRemovalFailed = !recorder.removePrivatePlace(role, journal: journal)
                    }
                }
            }
            Section(t("syncSection")) {
                if Secrets.usesLocalOnlyRuntime {
                    Label(t("deviceOnly"), systemImage: "desktopcomputer")
                } else if recorder.hasAccount {
                    if let email = account.identity?.email {
                        LabeledContent(t("syncAccount"), value: email)
                    }
                    if let status = recorder.syncIndicator {
                        Label(t(status.labelKey), systemImage: status.symbol)
                        if status == .needsLogin {
                            NavigationLink(t("syncSignInAgain")) {
                                AccountSetupView(isSettings: true, reauthenticate: true)
                            }
                        }
                    }
                    Toggle(isOn: .init(get: { recorder.cloudEnabled }, set: { recorder.setCloud($0) })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(t("cloud"))
                            Text(t("cloudDetail")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("footprints.cloudSync")
                    FootprintCloudReadingToggle(recorder: recorder)
                    if !ProcessInfo.processInfo.isMac { FootprintReminderToggle(recorder: recorder) }
                    if recorder.cloudEnabled || recorder.automaticallyReadsCloud {
                        Button(t("syncNow")) {
                            recorder.syncNow(retryRejected: true)
                            statusRefresh += 1
                        }
                        .disabled(recorder.isSyncing || recorder.syncIndicator == .needsLogin)
                        .accessibilityIdentifier("footprints.syncNow")
                    }
                    NavigationLink {
                        FootprintConnectionView()
                    } label: {
                        Label(t("agent"), systemImage: "link")
                    }
                    .accessibilityIdentifier("footprints.agentLink")
                } else {
                    Label(t("deviceOnly"), systemImage: "iphone").foregroundStyle(.secondary)
                    NavigationLink {
                        AccountSetupView(isSettings: true)
                    } label: {
                        Text(t("signIn"))
                    }
                    .accessibilityIdentifier("footprints.signIn")
                }
            }
            if let owner = recorder.accountID, owner == statusOwner {
                Section(t("cloudHistory")) {
                    if let status {
                        LabeledContent(t("cloudTrackPoints"), value: status.trackPoints.formatted())
                        LabeledContent(t("cloudVisits"), value: status.visits.formatted())
                        LabeledContent(t("cloudPhotos"), value: status.favoritePhotos.formatted())
                        if let received = status.latestUpload {
                            LabeledContent(t("latestCloudUpload"), value: received.formatted(date: .abbreviated, time: .shortened))
                        }
                        if status.agentAccess { Text(t("grantActive")) }
                    } else if statusUnavailable {
                        Button(t("retryCloudStatus")) { statusRefresh += 1 }
                    }
                }
                .accessibilityIdentifier("footprints.cloudHistory")
            }
            Section(t("photosSection")) {
                if recorder.favoritesEnabled && CompanionPhotoLibrary.canRead(recorder.photosAuthorization) {
                    Button {
                        showingPhotoSources = true
                    } label: {
                        LabeledContent(t("photoSource")) {
                            Text(recorder.photoAlbumID == nil ? t("favoriteSource") : t("albumSource"))
                        }
                    }
                    .accessibilityIdentifier("footprints.photoSource")
                } else if recorder.isEnabled {
                    if recorder.photosAuthorization == .denied || recorder.photosAuthorization == .restricted {
                        Button(t("settings"), action: openSystemSettings)
                    } else {
                        Button(t("allowPhotos")) { Task { await recorder.requestPhotos() } }
                    }
                }
                if recorder.favoritesEnabled && recorder.photosAuthorization == .limited {
                    Button(t("settings"), action: openSystemSettings)
                }
                Text(t("photosDetail")).font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button(role: .destructive) {
                    routesClearTarget = recorder.journalIdentity
                } label: {
                    if recorder.isClearingRoutes {
                        ProgressView(t("clearingRoutes"))
                    } else {
                        Text(t("clearRoutes"))
                    }
                }
                .disabled(recorder.journalIdentity == nil || recorder.isClearingRoutes)
                .accessibilityIdentifier("footprints.clearRoutes")
                .alert(t("clearRoutes"),
                    isPresented: Binding(get: { routesClearTarget != nil }, set: { if !$0 { routesClearTarget = nil } }),
                    presenting: routesClearTarget) { journal in
                    Button(t("clearRoutes"), role: .destructive) { clearRoutes(for: journal) }
                    Button(NSLocalizedString("common.cancel", comment: "Cancel"), role: .cancel) {}
                } message: { _ in
                    Text(t(recorder.hasAccount && !Secrets.usesLocalOnlyRuntime ? "clearRoutesAccountConfirm" : "clearRoutesDeviceConfirm"))
                }
            } footer: {
                Text(t("clearRoutesDetail"))
            }
        }
        .sheet(isPresented: $showingPhotoSources) {
            FootprintPhotoSources(journal: recorder.journalIdentity, openSettings: openSystemSettings)
        }
        .alert(t("clearRoutes"), isPresented: Binding(get: { routesClearMessage != nil }, set: { if !$0 { routesClearMessage = nil } })) {
            Button(NSLocalizedString("common.ok", comment: "OK")) { routesClearMessage = nil }
        } message: {
            Text(routesClearMessage ?? "")
        }
        .onChange(of: recorder.journalIdentity) { _, _ in
            routesClearTarget = nil
            routesClearMessage = nil
            showingPhotoSources = false
        }
        .task(id: StatusQuery(scope: recorder.historyScope, owner: recorder.accountID, lastSync: recorder.lastSync,
                              grantRevision: recorder.grantRevision, refresh: statusRefresh)) {
            await refreshCloudStatus()
        }
        .task(id: LocalQuery(identity: recorder.journalIdentity, storageFailed: recorder.storageFailed,
                             revision: recorder.revision, lastSync: recorder.lastSync, syncing: recorder.isSyncing)) {
            await refreshLocalStatus()
        }
        .tint(FootprintStyle.accent)
        .navigationTitle(t("settingsTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("done")) { dismiss() }
                        .accessibilityIdentifier("footprints.settingsDone")
                }
            }
        }
    }

    private func clearRoutes(for journal: FootprintJournalIdentity) {
        Task {
            do {
                try await recorder.clearRoutes(for: journal)
                guard recorder.journalIdentity == journal else { return }
                routesClearMessage = t("routesCleared")
            } catch is CancellationError {
                return
            } catch {
                guard recorder.journalIdentity == journal else { return }
                routesClearMessage = t(recorder.hasAccount && !Secrets.usesLocalOnlyRuntime ? "clearRoutesAccountFailed" : "clearRoutesDeviceFailed")
            }
            statusRefresh += 1
        }
    }

    private func refreshLocalStatus() async {
        let identity = recorder.journalIdentity
        do {
            let result = try await recorder.localSummary()
            guard !Task.isCancelled, recorder.journalIdentity == identity else { return }
            localStatus = result
            localStatusIdentity = identity
            localStatusUnavailable = false
        } catch {
            guard !Task.isCancelled, recorder.journalIdentity == identity else { return }
            localStatus = nil
            localStatusIdentity = identity
            localStatusUnavailable = true
        }
    }

    private func refreshCloudStatus() async {
        guard !Secrets.usesLocalOnlyRuntime else { return }
        let owner = recorder.accountID
        if statusOwner != owner {
            status = nil
            statusUnavailable = false
            statusOwner = owner
        }
        guard let owner else { return }
        do {
            let value = try await recorder.cloudStatus()
            guard !Task.isCancelled, recorder.accountID == owner else { return }
            status = value
            statusUnavailable = false
        } catch {
            guard !Task.isCancelled, recorder.accountID == owner else { return }
            status = nil
            statusUnavailable = true
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}
