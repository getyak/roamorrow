import SwiftUI
import MapKit

extension TripStopKind {
    var label: String {
        switch self {
        case .visit: tripText("kind.visit", "Explore")
        case .food: tripText("kind.food", "Dining")
        case .stay: tripText("kind.stay", "Stay")
        case .travel: tripText("kind.travel", "Transit")
        case .free: tripText("kind.free", "Free time")
        }
    }
}

struct TripStopEditor: View {
    let record: TripRecord
    let existing: TripStop?
    let save: (TripProposal) -> Void
    @State private var stop: TripStop
    @State private var date: String
    @FocusState private var queryFocused: Bool
    @State private var query: String
    @State private var search = LocationSearchService()
    @State private var results: [MKMapItem] = []
    @State private var request: UUID?
    @State private var openMap = false
    @State private var osm: [TripOSMLookup.Match] = []
    @State private var failed = false
    @State private var searching = false
    @State private var missing = false
    @State private var resolving = false
    @State private var inspect: MKMapItem?
    @Environment(\.dismiss) private var dismiss

    init(record: TripRecord, day: TripDay, existing: TripStop?, save: @escaping (TripProposal) -> Void) {
        self.record = record
        self.existing = existing
        self.save = save
        _stop = State(initialValue: existing ?? .init(id: UUID().uuidString, time: day.availableTime(duration: 60) ?? "09:00",
            title: "", durationMinutes: 60, activity: .other, locked: false))
        _date = State(initialValue: day.date)
        _query = State(initialValue: existing?.place?.name ?? existing?.title ?? "")
    }

    private var day: TripDay { record.plan.days.first { $0.date == date } ?? record.plan.days[0] }
    private var conflict: TripStop? {
        day.stops.first { $0.id != stop.id && $0.minutes.overlaps(stop.minutes) }
    }
    private var proposal: TripProposal? {
        var plan = record.plan
        for i in plan.days.indices { plan.days[i].stops.removeAll { $0.id == stop.id } }
        guard let index = plan.days.firstIndex(where: { $0.id == date }) else { return nil }
        plan.days[index].stops.append(stop)
        plan.days[index].stops.sort { $0.time < $1.time }
        guard plan != record.plan, (try? plan.validate(preserving: record.plan)) != nil else { return nil }
        let summary = [stop.title, date, stop.time + " – " + stop.endLabel].joined(separator: " · ")
        return .init(tripId: record.id, baseVersion: record.version, summary: summary, plan: plan)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(tripText("edit.title", "What are you doing?"), text: $stop.title)
                        .accessibilityIdentifier("trip.edit.title")
                    Picker(tripText("edit.kind", "Type"), selection: Binding(get: { stop.dayKind }, set: { kind in
                        setKind(kind)
                    })) {
                        ForEach(TripStopKind.allCases, id: \.self) { kind in Label(kind.label, systemImage: kind.symbol).tag(kind) }
                    }
                    .accessibilityIdentifier("trip.edit.kind")
                }
                locationSection
                timing
                Section {
                    Toggle(tripText("edit.lock", "Lock this stop"), isOn: $stop.locked)
                    TextField(tripText("edit.notes", "Notes, reservation or meeting point"),
                        text: Binding(get: { stop.note ?? "" }, set: { stop.note = $0 }), axis: .vertical)
                        .lineLimit(2...6)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(existing == nil ? tripText("edit.add", "Add stop") : tripText("edit.stop", "Edit stop"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tripText("edit.cancel", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tripText("edit.save", "Save")) { if let proposal { save(proposal) } }
                        .disabled(proposal == nil || resolving).accessibilityIdentifier("trip.edit.save")
                }
            }
            .task(id: request) {
                guard let request else { return }
                searching = true
                do {
                    if openMap {
                        let matches = try await TripOSMLookup.lookup(query, city: day.city.name)
                        guard !Task.isCancelled, self.request == request else { return }
                        osm = matches
                        missing = matches.isEmpty
                    } else {
                        let matches = try await search.search(day.city.name + " " + query)
                        guard !Task.isCancelled, self.request == request else { return }
                        results = matches.filter { item in
                            guard let zone = item.timeZone ?? item.placemark.timeZone else {
                                return [item.placemark.locality, item.placemark.administrativeArea]
                                    .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(day.city.name) }
                            }
                            return zone.identifier == day.city.timezone
                        }
                        missing = results.isEmpty
                    }
                } catch {
                    guard !Task.isCancelled, self.request == request else { return }
                    failed = true
                }
                searching = false
            }
            .onDisappear { search.cancelAll() }
            .modifier(TripMapDetails(item: $inspect))
        }
    }

    private var timing: some View {
        Section {
            if record.plan.days.count > 1 {
                Picker(tripText("edit.day", "Day"), selection: $date) {
                    ForEach(record.plan.days) { day in Text(day.date + " · " + day.city.name).tag(day.date) }
                }
                .onChange(of: date) { _, _ in clearSearch() }
            }
            DatePicker(tripText("edit.start", "Start"), selection: Binding(get: {
                Date(timeIntervalSince1970: Double(stop.startMinute * 60))
            }, set: { time in
                let minute = Int(time.timeIntervalSince1970 / 60)
                stop.time = TripStop.clock((minute % 1440 + 1440) % 1440)
            }), displayedComponents: .hourAndMinute).environment(\.timeZone, .gmt)
            Stepper(value: $stop.durationMinutes, in: 5...720, step: 5) {
                Text(String(format: tripText("minutes", "%d min"), stop.durationMinutes) + " · → " + stop.endLabel)
                    .monospacedDigit()
            }
            if let conflict {
                Label(conflict.time + " · " + conflict.title, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                if let next = day.ordered.filter({ $0.id != stop.id }).first(where: { $0.id == conflict.id }),
                   next.minutes.upperBound + stop.durationMinutes <= 1440 {
                    Button(tripText("edit.after", "Start after this stop") + " · " + next.endLabel) { stop.time = next.endLabel }
                }
            } else if stop.minutes.upperBound > 1440 {
                Text(tripText("edit.midnight", "Finish by midnight or split this stop across days.")).foregroundStyle(.orange)
            }
        } header: { Text(day.city.name + " · " + day.city.timezone) }
    }

    private var locationSection: some View {
        Section {
            if let place = stop.place {
                HStack {
                    VStack(alignment: .leading) {
                        Text(place.name).font(.headline)
                        if let address = place.address { Text(address).font(.footnote) }
                    }
                    Spacer()
                    Button { stop.place = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel(tripText("edit.detach", "Remove location")).buttonStyle(.borderless)
                }
            }
            HStack {
                TextField(tripText("edit.search", "Venue or address"), text: $query)
                    .focused($queryFocused).accessibilityIdentifier("trip.edit.query")
                    .submitLabel(.search).onSubmit(find)
                    .onChange(of: query) { _, _ in clearSearch() }
                Button(action: find) { Image(systemName: "magnifyingglass").frame(width: 42, height: 40) }
                    .buttonStyle(.borderless).accessibilityIdentifier("trip.edit.find")
                    .accessibilityLabel(tripText("edit.find", "Search Maps"))
            }
            Button { beginSearch(osm: true) } label: {
                Label(tripText("edit.osm", "Search this city on OpenStreetMap"), systemImage: "globe")
                    .font(.subheadline)
            }.buttonStyle(.borderless).disabled(searching || resolving || query.isEmpty)
                .accessibilityIdentifier("trip.edit.osm")
            if openMap {
                Link("Photon · © OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    .font(.caption).buttonStyle(.borderless)
            }
            if failed { Text(tripText("edit.offline", "Search unavailable. Try again or switch maps.")).font(.footnote) }
            ForEach(osm.indices, id: \.self) { index in
                let match = osm[index]
                Button {
                    if stop.title.isEmpty || stop.title == stop.place?.name { stop.title = match.place.name }
                    stop.place = match.place
                    if let kind = match.kind { setKind(kind) }
                    clearSearch()
                    query = match.place.name
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(match.place.name).font(.headline)
                        Text([match.category, match.place.address ?? ""].joined(separator: " · ")).font(.caption)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.multilineTextAlignment(.leading).buttonStyle(.borderless).accessibilityIdentifier("trip.osm.\(index)")
            }
            if searching || resolving { ProgressView() }
            if missing { Text(tripText("edit.missing", "No verified match. Try a street or local name.")).font(.footnote) }
            ForEach(results.indices, id: \.self) { index in
                let item = results[index]
                HStack {
                    Button { choose(item) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name ?? query).font(.headline)
                            Text(item.placemark.title ?? "").font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.borderless).disabled(resolving).accessibilityIdentifier("trip.match.\(index)")
                    Button { inspect = item } label: { Image(systemName: "info.circle").frame(width: 40, height: 40) }
                        .buttonStyle(.borderless).accessibilityLabel(tripText("edit.inspect", "View in Maps"))
                }
            }
        } header: { Text(tripText("edit.location", "Location") + " · " + day.city.name) }
          footer: { Text(tripText("edit.hint", "Search Apple Maps, then select the right branch.")) }
    }

    private func find() { beginSearch(osm: false) }

    private func beginSearch(osm: Bool) {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        clearSearch()
        queryFocused = false
        openMap = osm
        request = UUID()
    }

    private func clearSearch() {
        request = nil
        openMap = false
        failed = false
        osm = []
        search.cancelAll()
        missing = false
        searching = false
        results = []
    }

    private func setKind(_ kind: TripStopKind) {
        stop.kind = kind
        if kind == .travel { stop.activity = .transit }
        else if stop.activity == .transit { stop.activity = .other }
    }

    private func choose(_ item: MKMapItem) {
        resolving = true
        let token = request
        Task { @MainActor in
            defer { resolving = false }
            guard let coordinate = try? await search.resolvedSearchCoordinate(for: item), token == request else {
                missing = true
                return
            }
            let name = item.name ?? query
            if stop.title.isEmpty || stop.title == stop.place?.name { stop.title = name }
            stop.place = TripPlace(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude,
                                   address: item.placemark.title)
            switch item.pointOfInterestCategory {
            case .restaurant, .cafe, .bakery, .brewery: setKind(.food)
            case .hotel: setKind(.stay)
            case .publicTransport: setKind(.travel)
            default: break
            }
            clearSearch()
            query = name
        }
    }
}

struct TripMapDetails: ViewModifier {
    @Binding var item: MKMapItem?
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, macCatalyst 18.0, *) {
            content.mapItemDetailSheet(item: $item)
        } else {
            content.onChange(of: item) { _, value in
                if let value { value.openInMaps(); item = nil }
            }
        }
    }
}

struct TripDayOrder: View {
    let record: TripRecord
    let day: TripDay
    let save: (TripProposal) -> Void
    @State private var order: [String]
    @Environment(\.dismiss) private var dismiss

    init(record: TripRecord, day: TripDay, save: @escaping (TripProposal) -> Void) {
        self.record = record
        self.day = day
        self.save = save
        _order = State(initialValue: day.ordered.filter { !$0.locked }.map(\.id))
    }
    private var rows: [TripStop] { (try? day.assigning(order)) ?? day.ordered }
    private var proposal: TripProposal? {
        var plan = record.plan
        guard let i = plan.days.firstIndex(of: day) else { return nil }
        plan.days[i].stops = rows
        guard (try? plan.validate(preserving: record.plan)) != nil else { return nil }
        return TripProposal(tripId: record.id, baseVersion: record.version,
                            summary: day.date + " · " + tripText("order.title", "Reorder stops"), plan: plan)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows) { stop in
                        HStack {
                            Text(stop.time).monospacedDigit().foregroundStyle(.secondary)
                            Text(stop.title)
                            Spacer()
                            if stop.locked { Image(systemName: "lock.fill").foregroundStyle(.secondary) }
                        }.moveDisabled(stop.locked)
                    }.onMove { indices, destination in
                        let snapshot = rows
                        let moving = indices.filter { !snapshot[$0].locked }.map { snapshot[$0].id }
                        let positions = IndexSet(order.indices.filter { moving.contains(order[$0]) })
                        let gap = snapshot.prefix(destination).filter { !$0.locked }.count
                        order.move(fromOffsets: positions, toOffset: gap)
                    }
                } header: { Text(day.date) } footer: {
                    if proposal == nil {
                        Text(tripText("order.conflict", "Stops overlap. Change the order or shorten a visit first.")).foregroundStyle(.red)
                    } else {
                        Text(tripText("order.hint", "Drag activities between time slots. Locked stops stay in place."))
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(tripText("order.title", "Reorder stops"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tripText("edit.cancel", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tripText("edit.save", "Save")) { if let proposal { save(proposal) } }
                        .disabled(proposal == nil || rows == day.ordered)
                }
            }
        }
    }
}

/// User-initiated public-name lookups only. No device position or saved coordinates are sent.
private enum TripOSMLookup {
    struct Match {
        let place: TripPlace
        let category: String
        var kind: TripStopKind? {
            switch category {
            case "restaurant", "bakery", "cafe", "fast_food", "bar": .food
            case "hotel", "hostel", "guest_house", "motel": .stay
            case "station", "bus_stop", "tram_stop", "airport": .travel
            default: nil
            }
        }
    }
    private struct Response: Decodable {
        struct Feature: Decodable {
            struct Geometry: Decodable { let coordinates: [Double] }
            struct Properties: Decodable {
                let name, city, street, housenumber, country, osm_value, district, state: String?
                let extent: [Double]?
            }
            let properties: Properties
            let geometry: Geometry
        }
        let features: [Feature]
    }
    private static func query(_ text: String, scope: URLQueryItem) async throws -> [Response.Feature] {
        var url = URLComponents(string: "https://photon.komoot.io/api/")!
        url.queryItems = [URLQueryItem(name: "q", value: text), scope]
        guard let endpoint = url.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: endpoint)
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Response.self, from: data).features
    }
    static func lookup(_ text: String, city: String) async throws -> [Match] {
        let cities = try await query(city, scope: URLQueryItem(name: "layer", value: "city"))
        guard let extent = cities.first?.properties.extent, extent.count == 4 else { return [] }
        let bounds = [extent[0], extent[3], extent[2], extent[1]].map { String($0) }.joined(separator: ",")
        let rows = try await query(text, scope: URLQueryItem(name: "bbox", value: bounds))
        return rows.compactMap { item in
            let p = item.properties
            let coords = item.geometry.coordinates
            guard let name = p.name, let category = p.osm_value, coords.count == 2,
                  !["city", "province", "state", "country", "county"].contains(category) else { return nil }
            let address = [p.housenumber, p.street, p.district, p.city, p.state, p.country]
                .compactMap { $0 }.joined(separator: " · ")
            let place = TripPlace(name: name, latitude: coords[1], longitude: coords[0], address: address)
            return place.isValid ? Match(place: place, category: category) : nil
        }
    }
}
