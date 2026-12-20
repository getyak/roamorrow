import SwiftUI
import MapKit

/// Identical public searches can reuse the result while the itinerary is open.
@MainActor @Observable
final class TripVenueLibrary {
    var results: [String: WebSearchService.SearchOutcome] = [:]
}

struct TripVenueInfo: View {
    let city: String
    let place: TripPlace?
    let kind: TripStopKind
    let library: TripVenueLibrary
    let cityOnly: Bool
    let questionDay: TripDay?
    let questionStop: TripStop?
    @Environment(\.tripLink) private var chat
    @State private var loading = false
    @State private var generation = 0
    @State private var filter: String?
    @State private var imageIndex: Int?
    @FocusState private var queryFocused: Bool
    @State private var searchTerm: String
    @State private var submitted = ""
    @State private var inspect: MKMapItem?
    @State private var scene: MKLookAroundScene?
    @State private var matching = false
    @State private var unavailable = false

    init(city: String, place: TripPlace?, kind: TripStopKind, library: TripVenueLibrary, venueName: String? = nil,
         questionDay: TripDay? = nil, questionStop: TripStop? = nil) {
        self.questionDay = questionDay
        self.questionStop = questionStop
        self.city = city
        self.place = place
        self.kind = kind
        self.library = library
        cityOnly = place == nil && venueName == nil
        let name = (place?.name ?? venueName).map { $0 + " " + city } ?? city
        _searchTerm = State(initialValue: name)
        _submitted = State(initialValue: name)
    }

    private var topics: [(String, [String])] {
        let stay = [(tripText("venue.room", "Rooms"), ["room", "客房", "房间", "部屋"]),
                    (tripText("venue.noise", "Noise"), ["quiet", "noisy", "noise", "soundproof", "隔音", "安静", "吵"]),
                    (tripText("venue.clean", "Cleanliness"), ["clean", "dirty", "卫生", "清洁", "干净"]),
                    (tripText("venue.breakfast", "Breakfast"), ["breakfast", "早餐", "朝食"])]
        let food = [(tripText("venue.queue", "Wait"), ["queue", "wait", "line up", "排队", "等位", "行列"]),
                    (tripText("venue.menu", "Food"), ["menu", "dish", "food", "meal", "taste", "菜品", "口味", "美味"]),
                    (tripText("venue.booking", "Booking"), ["reserv", "book", "预约", "预订", "予約"])]
        return (kind == .stay ? stay : (kind == .food ? food : [])) + [
            (tripText("venue.service", "Service"), ["staff", "service", "服务", "接客"]),
            (tripText("venue.value", "Price"), ["price", "expensive", "cheap", "value", "价格", "性价比"]),
            (tripText("venue.access", "Access"), ["location", "station", "access", "车站", "交通", "位置"])]
    }

    private var query: String { (cityOnly ? "wiki:" : "venue:") + submitted }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if let place {
                if let address = place.address {
                    Label(address, systemImage: "mappin.and.ellipse").font(.subheadline).textSelection(.enabled)
                }
                HStack {
                    Button { navigate(place) } label: {
                        Label(tripText("venue.directions", "Directions"), systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                    }.buttonStyle(.borderedProminent).foregroundStyle(.white)
                    Button { matching = true } label: {
                        Label(tripText("venue.maps", "Place card"), systemImage: "map")
                    }.buttonStyle(.bordered).disabled(matching)
                }.tint(CompanionHomeStyle.accent)
                if matching { ProgressView() }
                if unavailable { Text(tripText("venue.match", "Couldn’t verify the exact branch in Maps.")).font(.caption) }
                if let scene {
                    LookAroundPreview(initialScene: scene).frame(height: 170).clipShape(.rect(cornerRadius: 16))
                }
            }
            Divider()
            Text(cityOnly ? tripText("venue.city", "City photos") : tripText("venue.title", "Photos & reviews"))
                .font(.title2.bold())
            HStack {
                TextField(tripText("venue.name", "Public name and city"), text: $searchTerm)
                    .focused($queryFocused).textFieldStyle(.roundedBorder).submitLabel(.search).onSubmit(research).accessibilityIdentifier("trip.venue.name")
                Button(action: research) {
                    Image(systemName: "magnifyingglass").frame(minWidth: 32, minHeight: 32)
                }.accessibilityLabel(tripText("venue.search", "Search photos and reviews"))
                    .buttonStyle(.borderedProminent).foregroundStyle(.white).tint(CompanionHomeStyle.accent)
                    .disabled(loading || searchTerm.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("trip.venue.search")
            }
            if let chat, let questionDay, cityOnly || library.results[query] != nil {
                Button {
                    let topic = [submitted, filter].compactMap { $0 }.joined(separator: " · ")
                    chat.ask(questionDay, questionStop.map { [$0] } ?? [], topic)
                } label: {
                    Label(cityOnly ? tripText("ask.city", "Explore this city with AI") : tripText("ask.topic", "Ask AI about this topic"), systemImage: "sparkles")
                }.buttonStyle(.bordered).accessibilityIdentifier("trip.ask.topic")
            }
            if loading { ProgressView() }
            else if let result = library.results[query] {
                findings(result)
            } else {
                if cityOnly, let gallery = TripCityGallery.bundled(city) {
                    findings(gallery)
                }
                Text(cityOnly ? tripText("venue.wiki", "Search Wikimedia Commons via Wikipedia by city name. Tap a photo for the original and credits.") : tripText("venue.hint", "Search the web with this name. Check the branch before relying on photos or reviews."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .modifier(TripMapDetails(item: $inspect))
        .task(id: generation) {
            guard generation > 0 else { return }
            let key = query
            loading = true
            let result: WebSearchService.SearchOutcome
            if cityOnly {
                result = await TripCityGallery.search(submitted)
            } else {
                result = await WebSearchService.shared.searchOutcome(query: submitted + " reviews ratings photos", images: true)
            }
            guard !Task.isCancelled, query == key else { return }
            if cityOnly, result.images.isEmpty, let bundled = TripCityGallery.bundled(submitted) {
                library.results[key] = bundled
            } else {
                library.results[key] = result
            }
            loading = false
        }
        .task(id: matching) {
            guard matching, let place else { return }
            let search = LocationSearchService()
            let found = try? await search.search(place.name + " " + city)
            let location = CLLocation(latitude: place.latitude, longitude: place.longitude)
            for item in found ?? [] where item.name == place.name {
                guard let point = try? await search.resolvedSearchCoordinate(for: item),
                      CLLocation(latitude: point.latitude, longitude: point.longitude).distance(from: location) < 75,
                      !Task.isCancelled else { continue }
                inspect = item
                unavailable = false
                scene = try? await MKLookAroundSceneRequest(mapItem: item).scene
                break
            }
            if inspect == nil && scene == nil { unavailable = true }
            matching = false
        }
    }

    private func navigate(_ place: TripPlace) {
        guard let coordinate = MapKitCoordinateSpace.shared.searchCoordinate(place.coordinate) else { unavailable = true; return }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = place.name
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
    }

    private func research() {
        let text = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        queryFocused = false
        submitted = text
        filter = nil
        generation += 1
    }

    @ViewBuilder private func findings(_ result: WebSearchService.SearchOutcome) -> some View {
        if !result.images.isEmpty {
            Group {
                if cityOnly {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 148))], spacing: 10) {
                        thumbnails(result)
                    }
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 10) { thumbnails(result) }
                    }.scrollIndicators(.hidden)
                }
            }
            .sheet(isPresented: Binding(get: { imageIndex != nil }, set: { if !$0 { imageIndex = nil } })) {
                NavigationStack {
                    TabView(selection: Binding(get: { imageIndex ?? 0 }, set: { imageIndex = $0 })) {
                        ForEach(result.images.indices, id: \.self) { i in
                            let item = result.images[i]
                            VStack(alignment: .leading, spacing: 15) {
                                TripRemotePhoto(source: item, large: true)
                                Text(item.description).lineLimit(5).font(.callout).padding(.horizontal)
                                if TripCityGallery.asset(for: item) != nil {
                                    Link("CC BY-SA 3.0", destination: URL(string: "https://creativecommons.org/licenses/by-sa/3.0/")!)
                                }
                                if let url = TripCityGallery.credit(item) ?? URL(string: item.url) {
                                    Link(url.host ?? "", destination: url).font(.footnote).padding(.horizontal)
                                }
                            }.tag(i)
                        }
                    }.tabViewStyle(.page)
                    .toolbar { Button(tripText("done", "Done")) { imageIndex = nil } }
                }
            }
        }
        if cityOnly && !result.images.isEmpty {
            if let first = result.images.first, TripCityGallery.asset(for: first) != nil {
                Text(tripText("venue.local", "On this device · 663highland & SElefant · CC BY-SA 3.0")).font(.caption)
                if generation > 0 {
                    Text(tripText("venue.noMore", "No additional online photos available.")).font(.footnote)
                }
            }
            Text(tripText("venue.credits", "Wikimedia Commons · Tap a photo for author and license.")).font(.footnote)
        } else if result.results.isEmpty {
            Text(tripText("venue.empty", "No sources available. Check the spelling or try again.")).font(.footnote)
        } else {
            Text(tripText("venue.caution", "Check the branch. Counts show sources mentioning a topic."))
                .font(.caption).foregroundStyle(.secondary)
            if !cityOnly {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(topics, id: \.0) { topic in
                            let count = matches(topic.1, result).count
                            if count > 0 {
                                Button(topic.0 + " · " + String(count)) { filter = filter == topic.0 ? nil : topic.0 }
                                    .font(.footnote.bold()).buttonStyle(.bordered)
                                    .tint(filter == topic.0 ? Color.orange : CompanionHomeStyle.accent)
                            }
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            let words = topics.first { $0.0 == filter }?.1 ?? []
            ForEach(matches(words, result)) { row in
                if let url = URL(string: row.url), url.scheme == "https", url.user == nil, url.password == nil {
                    Link(destination: url) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(row.host, systemImage: "arrow.up.right").font(.caption.bold()).foregroundStyle(CompanionHomeStyle.accent)
                            Text(row.title).font(.subheadline.bold()).lineLimit(2)
                            Text(excerpt(row.content, words)).font(.footnote).lineLimit(4).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }
    }

    private func thumbnails(_ result: WebSearchService.SearchOutcome) -> some View {
        ForEach(result.images.indices, id: \.self) { i in
            Button { imageIndex = i } label: {
                TripRemotePhoto(source: result.images[i], large: false, grid: cityOnly)
            }.buttonStyle(.plain).accessibilityIdentifier("trip.photo.\(i)")
        }
    }

    private func matches(_ words: [String], _ result: WebSearchService.SearchOutcome) -> [WebSearchResult] {
        var seen = Set<String>()
        return result.results.filter { row in
            guard let url = URL(string: row.url), url.scheme == "https", url.user == nil, url.password == nil,
                  words.isEmpty || words.contains(where: { row.content.localizedCaseInsensitiveContains($0) }) else { return false }
            let host = row.host.lowercased()
            let publisher = ["trip.com", "booking.com", "agoda.com", "hotels.com", "expedia.com", "tripadvisor.com"]
                .first { host == $0 || host.hasSuffix("." + $0) } ?? host
            let regional = ["hotelscombined", "tripadvisor", "expedia", "trivago"].first {
                host.hasPrefix($0 + ".") || host.contains("." + $0 + ".")
            }
            return seen.insert(regional ?? publisher).inserted
        }
    }

    private func excerpt(_ raw: String, _ words: [String]) -> String {
        let text = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if let match = words.compactMap({ text.range(of: $0, options: .caseInsensitive) })
            .min(by: { $0.lowerBound < $1.lowerBound }) {
            let start = text.index(match.lowerBound, offsetBy: -45, limitedBy: text.startIndex) ?? text.startIndex
            return (start == text.startIndex ? "" : "…") + String(text[start...].prefix(170))
        }
        return String(text.prefix(200))
    }
}

private struct TripRemotePhoto: View {
    let source: WebSearchService.SearchOutcome.ImageResult
    let large: Bool
    var grid = false
    @ViewBuilder private func fitted(_ image: Image) -> some View {
        if large { image.resizable().scaledToFit() }
        else { image.resizable().scaledToFill() }
    }
    var body: some View {
        let url = URL(string: source.url)
        GeometryReader { proxy in
            Group {
                if let asset = TripCityGallery.asset(for: source) {
                    fitted(Image(asset))
                } else {
                    AsyncImage(url: url) { state in
                        if let image = state.image {
                            fitted(image)
                        } else if state.error != nil {
                            Label(tripText("venue.photoMissing", "Photo unavailable"), systemImage: "photo").font(.caption)
                        } else { ProgressView() }
                    }
                }
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }
        .frame(width: (large || grid) ? nil : 223, height: large ? 300 : 154)
        .background(CompanionHomeStyle.incoming)
        .clipShape(.rect(cornerRadius: large ? 0 : 15))
        .overlay(alignment: .bottomLeading) {
            if !large && !grid {
                Text(url?.host ?? "").font(.caption2.bold()).foregroundStyle(.white).padding(6)
                    .background(.black.opacity(0.52), in: Capsule()).padding(9)
            }
        }
        .accessibilityLabel(source.description)
    }
}

private enum TripCityGallery {
    typealias Photo = WebSearchService.SearchOutcome.ImageResult
    static let street = Photo(url: "https://commons.wikimedia.org/wiki/File:150124_At_Yasakakamimachi_Kyoto_Japan02n.jpg",
                              description: "Yasakakamimachi, Kyoto · 663highland")
    static let temple = Photo(url: "https://commons.wikimedia.org/wiki/File:Kinkakuji_in_Kyoto_Japan.jpg",
                              description: "Kinkakuji, Kyoto · SElefant (Sean H. Yu)")
    static func asset(for photo: Photo) -> String? {
        if photo == street { return "TripKyotoStreet" }
        if photo == temple { return "TripKyotoTemple" }
        return nil
    }
    @MainActor static func bundled(_ city: String) -> WebSearchService.SearchOutcome? {
        guard TripDetailView.isKyoto(city) else { return nil }
        return .init(status: .results, results: [], errorCategory: nil, images: [street, temple])
    }

    struct Response: Decodable {
        struct Item: Decodable {
            struct Source: Decodable { let src: String }
            let title: String?
            let showInGallery: Bool?
            let srcset: [Source]?
        }
        let items: [Item]
    }

    static func credit(_ photo: Photo) -> URL? {
        guard let url = URL(string: photo.url), url.path.contains("/wikipedia/commons/thumb/"),
              ["thumb.wikimedia.org", "upload.wikimedia.org"].contains(url.host) else { return nil }
        let file = url.deletingLastPathComponent().lastPathComponent
        return URL(string: "https://commons.wikimedia.org/wiki/")?.appendingPathComponent("File:" + file)
    }

    static func search(_ name: String) async -> WebSearchService.SearchOutcome {
        let lang = name.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) } ? "zh" : "en"
        let url = URL(string: "https://\(lang).wikipedia.org/api/rest_v1/page/media-list/")!
            .appendingPathComponent(name.replacingOccurrences(of: " ", with: "_"))
        var request = URLRequest(url: url)
        request.setValue("Roamorrow/1.0 (iOS; https://roamorrow.com)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let rows = try JSONDecoder().decode(Response.self, from: data).items
            var seen = Set<String>()
            let images = rows.compactMap { item -> Photo? in
                guard item.showInGallery == true, let title = item.title, seen.insert(title).inserted,
                      ["jpg", "jpeg", "png", "webp"].contains((title as NSString).pathExtension.lowercased()),
                      let raw = item.srcset?.first?.src, let url = URL(string: raw.hasPrefix("//") ? "https:" + raw : raw),
                      url.scheme == "https", url.user == nil, url.password == nil, url.port == nil else { return nil }
                let label = title.replacingOccurrences(of: "File:", with: "").replacingOccurrences(of: "_", with: " ")
                let src = url.absoluteString.replacingOccurrences(of: "https://thumb.wikimedia.org/", with: "https://upload.wikimedia.org/")
                let photo = Photo(url: src, description: label)
                return credit(photo) == nil ? nil : photo
            }
            return .init(status: images.isEmpty ? .empty : .results, results: [], errorCategory: nil, images: images)
        } catch {
            return .init(status: .unavailable, results: [], errorCategory: .requestFailed)
        }
    }
}
