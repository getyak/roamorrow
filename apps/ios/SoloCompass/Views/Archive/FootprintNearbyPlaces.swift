import CoreLocation
import MapKit
import SwiftUI

@MainActor
struct FootprintStopTools: View {
    let entry: FootprintEntry
    let edit: () -> Void
    @State private var recorder = FootprintRecorder.shared
    @State private var choosingIcon = false
    var placeVisitIDs: [UUID] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                FootprintMapMarker(icon: .displayed(for: entry), prominence: .selected)
                Text(FootprintText.title(entry))
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $choosingIcon) {
            if let journal = recorder.journalIdentity {
                FootprintIconPicker(entry: entry, visitIDs: placeVisitIDs, journal: journal)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        Button(action: edit) {
            Label(FootprintText.text("place.editName"), systemImage: "pencil")
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("footprints.recognition.editName")

        Button { choosingIcon = true } label: {
            Label(FootprintText.text("place.chooseIcon"), systemImage: "square.grid.2x2")
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("footprints.place.chooseIcon")
    }
}

@MainActor
private struct FootprintIconPicker: View {
    let entry: FootprintEntry
    let visitIDs: [UUID]
    let journal: FootprintJournalIdentity
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var recorder = FootprintRecorder.shared
    @State private var selection: FootprintStopIcon?
    @State private var saveFailed = false

    init(entry: FootprintEntry, visitIDs: [UUID], journal: FootprintJournalIdentity) {
        self.entry = entry
        self.visitIDs = visitIDs
        self.journal = journal
        _selection = State(initialValue: entry.stopIcon)
    }

    private var preview: FootprintStopIcon { selection ?? entry.suggestedStopIcon ?? .pin }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    HStack(spacing: 12) {
                        FootprintMapMarker(icon: preview, prominence: .selected)
                        Text(FootprintText.title(entry))
                            .font(.headline)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(FootprintStyle.accent.opacity(0.08), in: .rect(cornerRadius: 16))
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(FootprintText.title(entry))
                    .accessibilityValue(preview.title)
                    .accessibilityIdentifier("footprints.place.icon.preview")

                    Button { choose(nil) } label: {
                        HStack(spacing: 12) {
                            FootprintMapMarker(icon: entry.suggestedStopIcon ?? .pin, prominence: .saved)
                            Text(FootprintText.text("place.icon.automatic")).font(.subheadline.weight(.semibold))
                            Spacer()
                            if selection == nil { checkmark }
                        }
                        .padding(.horizontal, 7)
                        .frame(minHeight: 50)
                        .background(FootprintStyle.accent.opacity(0.055), in: .rect(cornerRadius: 14))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == nil ? .isSelected : [])
                    .accessibilityIdentifier("footprints.place.icon.automatic")

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 134 : 96),
                                                spacing: 10)], spacing: 10) {
                        ForEach(FootprintStopIcon.allCases) { icon in
                            tile(icon)
                        }
                    }
                    if saveFailed {
                        Text(FootprintText.text("storageError"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .contentMargins(16)
            .navigationTitle(FootprintText.text("place.chooseIcon"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FootprintText.text("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(FootprintText.text("done")) {
                        if selection == entry.stopIcon ||
                            recorder.setStopIcon(selection, for: entry, placeVisitIDs: visitIDs, journal: journal) {
                            dismiss()
                        } else {
                            saveFailed = true
                        }
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("footprints.place.icon.done")
                }
            }
        }
        .presentationDetents([.large])
        .onChange(of: recorder.journalIdentity) { _, current in
            if current != journal { dismiss() }
        }
    }

    private func choose(_ icon: FootprintStopIcon?) {
        selection = icon
        saveFailed = false
    }

    private func tile(_ icon: FootprintStopIcon) -> some View {
        let selected = selection == icon
        return Button { choose(icon) } label: {
            VStack(spacing: 0) {
                FootprintMapMarker(icon: icon, prominence: .saved)
                Text(icon.title)
                    .font(.footnote.weight(selected ? .semibold : .regular))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 9)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(FootprintStyle.accent.opacity(selected ? 0.13 : 0.035), in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(FootprintStyle.accent.opacity(selected ? 0.9 : 0.13), lineWidth: selected ? 1.5 : 1)
            }
            .overlay(alignment: .topTrailing) {
                if selected { checkmark.padding(6) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("footprints.place.icon." + icon.rawValue)
    }

    private var checkmark: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(FootprintStyle.accent)
            .accessibilityHidden(true)
    }
}

@MainActor
struct FootprintNearbyPlaces: View {
    let entry: FootprintEntry
    let edit: () -> Void
    @Environment(ExperienceService.self) private var catalog
    @Environment(UserPreferences.self) private var preferences
    @State private var recorder = FootprintRecorder.shared
    @State private var places: [Experience] = []
    @State private var selected: Experience?
    @State private var placeSheet: Experience?
    @State private var favoriteFailed = false
    @State private var showsOpenStreetMapCredit = false
    @State private var expanded = false
    @State private var expandAfterDetails = false
    @State private var loading = false
    @State private var failed = false
    @State private var requested = false
    @State private var retry = 0

    private let radius = 600

    private struct Search: Equatable {
        let visitID: UUID
        let journal: FootprintJournalIdentity
        let protected: Bool
        let retry: Int
    }

    private var search: Search? {
        guard let journal = recorder.journalIdentity, entry.coordinate != nil else { return nil }
        let protected = recorder.isProtectedStop(entry)
        guard !protected || requested else { return nil }
        return .init(visitID: entry.id, journal: journal, protected: protected, retry: retry)
    }

    var body: some View {
        if let coordinate = entry.coordinate {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    FootprintNearbyMap(entry: entry, places: places, selected: $selected, edit: edit) {
                        favoriteFailed = false
                        placeSheet = $0
                    }
                    .frame(height: 230)
                    .clipShape(.rect(cornerRadius: 16))

                    Button { expanded = true } label: {
                        Label(FootprintText.text("place.expandMap"), systemImage: "arrow.up.left.and.arrow.down.right")
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("footprints.place.expandMap")

                    if visibleBusinesses.isEmpty {
                        status
                    } else {
                        ForEach(visibleBusinesses) { place in
                            Divider()
                            Button {
                                selected = place
                                favoriteFailed = false
                                placeSheet = place
                            } label: {
                                HStack(spacing: 12) {
                                    let icon = footprintBusinessIcon(place)
                                    FootprintGlyph(icon: icon)
                                        .foregroundStyle(FootprintStyle.accent)
                                        .frame(width: 30)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(place.shortName).font(.subheadline.weight(.semibold))
                                        Text(distance(place, center: coordinate)).font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if selected?.id == place.id {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(FootprintStyle.accent)
                                    } else {
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("footprints.place.nearby.row")
                        }
                    }
                    if showsOpenStreetMapCredit, let url = URL(string: "https://www.openstreetmap.org/copyright") {
                        Link("© OpenStreetMap contributors", destination: url)
                            .font(.caption2)
                            .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 5)
            } header: {
                Text(FootprintText.text("place.nearbyFood"))
            }
            .task(id: search) {
                places = []
                selected = nil
                failed = false
                showsOpenStreetMapCredit = false
                guard let search else { loading = false; return }
                await load(search, center: coordinate)
            }
            .sheet(item: $placeSheet, onDismiss: showMapIfRequested) { place in
                NavigationStack {
                    ScrollView {
                        placeCard(place, center: coordinate).padding(20)
                    }
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(FootprintText.text("place.showOnMap")) {
                                expandAfterDetails = true
                                placeSheet = nil
                            }
                            .accessibilityIdentifier("footprints.place.nearby.showOnMap")
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(FootprintText.text("done")) { placeSheet = nil }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $expanded) {
                NavigationStack {
                    FootprintNearbyMap(entry: entry, places: places, selected: $selected, edit: { expanded = false })
                    .safeAreaInset(edge: .bottom) {
                        if let selected {
                            placeCard(selected, center: coordinate)
                                .padding(16)
                                .background(.regularMaterial, in: .rect(cornerRadius: 20))
                                .padding(12)
                        }
                    }
                    .navigationTitle(FootprintText.text("place.nearbyFood"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(FootprintText.text("done")) { expanded = false }
                        }
                    }
                }
            }
            .onChange(of: recorder.journalIdentity) { _, _ in
                requested = false
                expanded = false
                expandAfterDetails = false
                placeSheet = nil
            }
        }
    }

    private var visibleBusinesses: [Experience] {
        guard let selected, let destination = selected.coordinate, let center = entry.coordinate,
              Self.meters(destination, from: center) <= Double(radius),
              !places.contains(where: { $0.id == selected.id }) else { return places }
        return [selected] + places
    }

    private func showMapIfRequested() {
        if expandAfterDetails {
            expandAfterDetails = false
            expanded = true
        }
    }

    @ViewBuilder private var status: some View {
        if search == nil {
            Button { requested = true } label: {
                Label(FootprintText.text("place.searchFood"), systemImage: "magnifyingglass")
            }
            .accessibilityIdentifier("footprints.place.searchFood")
        } else if loading {
            ProgressView().accessibilityLabel(FootprintText.text("recognition.looking"))
        } else if failed {
            Button { retry += 1 } label: {
                Label(FootprintText.text("place.retryFood"), systemImage: "arrow.clockwise")
            }
        } else {
            Text(FootprintText.text("place.noNearbyFood")).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func placeCard(_ place: Experience, center: CLLocationCoordinate2D) -> some View {
        let saved = preferences.favoritedExperiences.contains(place.id)
        return VStack(alignment: .leading, spacing: 8) {
            Text(place.shortName).font(.headline)
            let category = place.category == .hidden ? FootprintText.text("place.shop") : place.category.localizedTitle
            let details = [category, distance(place, center: center), place.location.addressHint]
                .compactMap { $0 }.filter { !$0.isEmpty }
            Text(details.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { placeActions(place, saved: saved) }
                VStack(alignment: .leading, spacing: 6) { placeActions(place, saved: saved) }
            }
            if favoriteFailed { Text(FootprintText.text("storageError")).font(.footnote).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("footprints.place.nearby.selection")
    }

    @ViewBuilder private func placeActions(_ place: Experience, saved: Bool) -> some View {
        Button {
            guard let coordinate = place.coordinate else { return }
            Task { await NavigationLauncher.openWalkingDirections(to: coordinate, name: place.shortName) }
        } label: {
            Label(FootprintText.text("place.walk"), systemImage: "figure.walk")
                .frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("footprints.place.nearby.walk")

        Button {
            if !saved && catalog.getExperience(id: place.id) == nil { catalog.mergeDiscovered([place]) }
            guard saved || catalog.getExperience(id: place.id) != nil else {
                favoriteFailed = true
                return
            }
            preferences.toggleFavorite(place.id)
            favoriteFailed = preferences.favoritedExperiences.contains(place.id) == saved
        } label: {
            Label(FootprintText.text(saved ? "place.saved" : "place.save"), systemImage: saved ? "heart.fill" : "heart")
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("footprints.place.nearby.favorite")
    }

    private func distance(_ place: Experience, center: CLLocationCoordinate2D) -> String {
        guard let coordinate = place.coordinate else { return "" }
        let meters = Self.meters(coordinate, from: center)
        return Measurement(value: meters.rounded(), unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .asProvided))
    }

    private func load(_ query: Search, center: CLLocationCoordinate2D) async {
        loading = true
        defer { if search == query { loading = false } }
        let approximate = CLLocationCoordinate2D(
            latitude: (center.latitude * 500).rounded() / 500,
            longitude: (center.longitude * 500).rounded() / 500
        )
        let origin = query.protected ? approximate : center
        let known = catalog.getExperiences(near: center, radiusKm: Double(radius) / 1_000)
            .filter { ($0.category == .food || $0.category == .coffee) && $0.status != .retired }
        places = Self.ranked(known, from: center, within: radius)

        let results = try? await MapKitPOIService().fetchNearbyBusinesses(
            near: origin, radiusMeters: query.protected ? radius + 160 : radius)
        guard !Task.isCancelled, search == query else { return }
        let nearestCity = MapViewModel.knownCityCenters.min { left, right in
            Self.meters(left.value, from: center) < Self.meters(right.value, from: center)
        }
        let nearbyCity: String? = nearestCity.flatMap { pair in
            Self.meters(pair.value, from: center) < 45_000 ? pair.key : nil
        }
        let cityCode = known.first?.location.cityCode ?? nearbyCity ?? "unknown"
        let provider = Self.businesses(results ?? [], cityCode: cityCode)
        places = Self.ranked(known + provider, from: center, within: radius)
        guard (results?.count ?? 0) < 3 else { return }

        async let fallback = try? OverpassService().fetchPOIs(
            near: approximate, radiusMeters: radius + 160, category: .food)
        let textResults = try? await MapKitPOIService().search(
            query: FootprintText.text("place.foodQuery"), near: origin, radiusMeters: radius + 160)
        guard !Task.isCancelled, search == query else { return }
        let textMatches = Self.businesses(textResults ?? [], cityCode: cityCode)
        places = Self.ranked(known + provider + textMatches, from: center, within: radius)
        let fallbackResults = await fallback
        guard !Task.isCancelled, search == query else { return }
        let openStreetMap = Self.businesses(fallbackResults ?? [], cityCode: cityCode)
        places = Self.ranked(known + provider + textMatches + openStreetMap, from: center, within: radius)
        let openStreetMapIDs = Set(openStreetMap.map(\.id))
        showsOpenStreetMapCredit = places.contains { openStreetMapIDs.contains($0.id) }
        failed = places.isEmpty && results == nil && textResults == nil && fallbackResults == nil
    }

    private static func businesses(_ results: [OverpassService.POI], cityCode: String) -> [Experience] {
        results.compactMap { poi in
            let category = OverpassService.category(for: poi.tags)
            guard category == .food || category == .coffee || poi.tags["shop"] != nil else { return nil }
            return AIService.skeletonExperience(from: poi, cityCode: cityCode)
        }
    }

    private static func ranked(_ places: [Experience], from center: CLLocationCoordinate2D, within radius: Int)
        -> [Experience] {
        var unique: [(Experience, CLLocationCoordinate2D, Double)] = []
        for place in places {
            guard let coordinate = place.coordinate else { continue }
            let distance = meters(coordinate, from: center)
            guard distance <= Double(radius), !unique.contains(where: { existing in
                existing.0.id == place.id || (
                    existing.0.shortName.localizedCaseInsensitiveCompare(place.shortName) == .orderedSame
                    && meters(coordinate, from: existing.1) <= 20)
            }) else { continue }
            unique.append((place, coordinate, distance))
        }
        return unique.sorted { ($0.2, $0.0.id) < ($1.2, $1.0.id) }.prefix(8).map { $0.0 }
    }

    private static func meters(_ coordinate: CLLocationCoordinate2D, from center: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: center.latitude, longitude: center.longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
    }
}

@MainActor
private struct FootprintNearbyMap: View {
    let entry: FootprintEntry
    let places: [Experience]
    @Binding var selected: Experience?
    let edit: () -> Void
    var openPlace: ((Experience) -> Void)? = nil
    @State private var space = MapKitCoordinateSpace.shared
    @State private var presentation = MapCoordinatePresentation(allowUnalignedFraming: true)
    @State private var feature: MapFeature?

    private var displayedPlaces: [Experience] {
        guard let selected, !places.contains(where: { $0.id == selected.id }) else { return places }
        return places + [selected]
    }

    private var targets: [MapCalibrationTarget] {
        MapCalibrationTarget.targets(for: [entry.coordinate].compactMap { $0 } + displayedPlaces.compactMap(\.coordinate))
    }

    var body: some View {
        Map(position: Binding(get: { presentation.position }, set: { presentation.updateDisplayedPosition($0) }),
            selection: $feature) {
            let projection = space.renderProjection()
            if let center = entry.coordinate.flatMap(projection.coordinate(for:)) {
                Annotation("", coordinate: center, anchor: .top) {
                    Button(action: edit) {
                        FootprintMapMarker(icon: .displayed(for: entry),
                                           prominence: selected == nil ? .selected : .saved)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(FootprintText.title(entry))
                    .accessibilityValue(FootprintStopIcon.displayed(for: entry).title)
                    .accessibilityIdentifier("footprints.place.stopPin")
                }
            }
            ForEach(displayedPlaces) { place in
                if let coordinate = place.coordinate.flatMap(projection.coordinate(for:)) {
                    Annotation(selected?.id == place.id ? place.shortName : "", coordinate: coordinate, anchor: .bottom) {
                        Button {
                            selected = place
                            openPlace?(place)
                        } label: {
                            FootprintMapMarker(icon: footprintBusinessIcon(place),
                                               prominence: selected?.id == place.id ? .selected : .nearby)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(place.shortName)
                        .accessibilityValue(footprintBusinessIcon(place).title)
                        .accessibilityAddTraits(selected?.id == place.id ? .isSelected : [])
                        .accessibilityIdentifier("footprints.place.nearby.pin")
                    }
                }
            }
        }
        .mapFeatureSelectionDisabled { $0.kind != .pointOfInterest }
        .accessibilityIdentifier("footprints.place.nearby.map")
        .task(id: feature) {
            guard let feature else { return }
            await resolve(feature)
        }
        .task(id: targets) {
            await MapCalibrationTarget.refresh(targets, using: space)
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            _ = presentation.finish(context.region, space: space)
        }
        .onChange(of: entry.id, initial: true) { _, _ in frame() }
        .onChange(of: selected?.id) { _, _ in frame() }
        .onChange(of: space.revision) { _, _ in
            guard let requestedFrame else { return }
            _ = presentation.recover(.region(requestedFrame), fallback: requestedFrame.center, space: space)
        }
    }

    private func resolve(_ tapped: MapFeature) async {
        let result: OverpassService.POI?
        if let rendered = fallbackPOI(for: tapped) {
            result = rendered
        } else {
            let item = try? await MKMapItemRequest(feature: tapped).mapItem
            result = item.flatMap(MapKitPOIService.poi(from:))
        }
        guard !Task.isCancelled, feature == tapped, let poi = result else { return }

        let coordinate = poi.coordinate
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let matching = places.first { place in
            guard let existing = place.coordinate,
                  place.shortName.localizedCaseInsensitiveCompare(poi.name) == .orderedSame else { return false }
            return location.distance(from: CLLocation(latitude: existing.latitude, longitude: existing.longitude)) <= 25
        }
        let place = matching ?? AIService.skeletonExperience(
            from: poi, cityCode: places.first?.location.cityCode ?? "unknown")
        feature = nil
        selected = place
        openPlace?(place)
    }

    private func fallbackPOI(for feature: MapFeature) -> OverpassService.POI? {
        guard let name = feature.title, !name.isEmpty,
              let coordinate = space.canonicalMapCoordinate(feature.coordinate) else { return nil }
        let item = MKMapItem(placemark: .init(coordinate: coordinate))
        let id = MapKitPOIService.stableInt64Id(forMapItem: item, name: name, coordinate: coordinate)
        var tags = ["source": "mapkit"]
        if let kind = feature.pointOfInterestCategory, let tag = MapKitPOIService.osmTag(for: kind) {
            tags[tag.key] = tag.value
        }
        return .init(osmId: id, name: name, nameEn: nil, lat: coordinate.latitude, lon: coordinate.longitude, tags: tags)
    }

    private var requestedFrame: MKCoordinateRegion? {
        guard let coordinate = selected?.coordinate ?? entry.coordinate else { return nil }
        let extent: Double = selected == nil ? 1_280 : 450
        return .init(center: coordinate, latitudinalMeters: extent, longitudinalMeters: extent)
    }

    private func frame() {
        guard let requestedFrame else { return }
        presentation.request(.region(requestedFrame), fallback: requestedFrame.center, space: space)
    }

}

private func footprintBusinessIcon(_ place: Experience) -> FootprintStopIcon {
    FootprintStopIcon.forCategory(place.category) ?? (place.category == .hidden ? .shopping : .pin)
}
