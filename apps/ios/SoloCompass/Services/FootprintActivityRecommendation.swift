import CoreLocation
import Foundation
import OSLog

struct FootprintActivityRecommendationDraft: Identifiable {
    struct Evidence: Identifiable {
        let id: String
        let kind: FootprintActivity
        let durationMinutes: Int
        let isConfirmed: Bool
    }

    fileprivate struct RecordedStop {
        let evidence: Evidence
        let coordinate: CLLocationCoordinate2D
    }

    let id = UUID()
    let snapshot: FootprintJournalSnapshot
    let date: Date
    let evidence: [Evidence]
    fileprivate let anchor: CLLocationCoordinate2D
    fileprivate let privacy: FootprintPostcardPrivacy
    fileprivate let recordedStops: [RecordedStop]

    @MainActor
    static func make(snapshot: FootprintJournalSnapshot, date: Date, day: FootprintMapDay,
                     replay: FootprintReplay) -> Self? {
        let recorder = FootprintRecorder.shared
        guard recorder.journalSnapshot == snapshot,
              let privacy = recorder.reloadPostcardPrivacy(for: snapshot.journal) else { return nil }
        let includedIDs = Set(day.entries.map(\.id))
        let safe = replay.events.compactMap { event -> (Evidence, CLLocationCoordinate2D)? in
            guard let kind = event.activity, [.walking, .cafe, .park, .transit].contains(kind),
                  event.entry.map({ includedIDs.contains($0.id) }) ?? true,
                  privacy.allowsActivityEvidence(id: event.entry?.id, coordinates: event.coordinates) else { return nil }
            let (duration, overflow) = event.end.subtractingReportingOverflow(event.start)
            let minutes = overflow ? 0 : max(0, min(180, Int(duration / 60_000)))
            let evidence = Evidence(id: event.id, kind: kind, durationMinutes: minutes, isConfirmed: event.corrected)
            return (evidence, event.coordinates[event.coordinates.count / 2])
        }
        let preferredAnchor = safe.last { $0.0.kind == .park } ?? safe.last { $0.0.kind != .transit }
        guard let anchor = preferredAnchor?.1 else { return nil }
        let recent = safe.suffix(12)
        let recordedStops = recent.compactMap { evidence, coordinate in
            evidence.isConfirmed && [.cafe, .park].contains(evidence.kind)
                ? RecordedStop(evidence: evidence, coordinate: coordinate) : nil
        }
        return Self(snapshot: snapshot, date: date, evidence: recent.map(\.0), anchor: anchor,
                    privacy: privacy, recordedStops: recordedStops)
    }

    @MainActor
    func isCurrent() -> Bool {
        let recorder = FootprintRecorder.shared
        return recorder.journalSnapshot == snapshot
            && recorder.postcardPrivacy(for: snapshot.journal) == privacy
    }
}

@MainActor
enum FootprintActivityRouteRecommendation {
    struct Result {
        let route: Route
        let stops: [Experience]
        let usedAgent: Bool
        let usesJournal: Bool
    }

    private struct Option {
        let stops: [Experience]
        let metres: Int
        let orderCost: Double
        let usesJournal: Bool
    }

    enum Failure: Error, Equatable {
        case insufficientPlaces
        case searchUnavailable
    }

    private enum PublicSearch: Sendable {
        case appleCategories, appleText, openStreetMap
    }

    @MainActor
    private final class PublicResults {
        let places: [OverpassService.POI]
        let completed: Bool

        init(places: [OverpassService.POI], completed: Bool) {
            self.places = places
            self.completed = completed
        }
    }

    private static let logger = Logger(subsystem: "com.solocompass", category: "FootprintActivityRecommendation")

    private static let selectionTool = AIService.AgentTool(
        name: "choose_footprint_walk",
        description: "Select one of the supplied route option numbers after considering the activity summary.",
        parametersJSON: #"{"type":"object","additionalProperties":false,"required":["option"],"properties":{"option":{"type":"integer","minimum":1}}}"#
    )

    static func optionIndex(from calls: [VoiceAgentSession.ToolCall], count: Int) -> Int? {
        struct Selection: Decodable { let option: Int }
        guard calls.count == 1, let call = calls.first, call.name == selectionTool.name else { return nil }
        let data = Data(call.argumentsJSON.utf8)
        guard let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(fields.keys) == ["option"],
              let value = try? JSONDecoder().decode(Selection.self, from: data),
              value.option > 0, value.option <= count else { return nil }
        return value.option - 1
    }

    static func make(draft: FootprintActivityRecommendationDraft, experiences: ExperienceService,
                     aiService: AIService) async throws -> Result {
        guard draft.isCurrent() else { throw CancellationError() }
        let anchor = CLLocation(latitude: draft.anchor.latitude, longitude: draft.anchor.longitude)
        let cityCode = MapViewModel.cityCode(for: draft.anchor)
        let kinds = routeCategories(for: draft.evidence)
        let nearby = experiences.getExperiences(near: draft.anchor, radiusKm: 2.4)
            .filter { experience in
                experience.status != .retired && experience.status != .stale &&
                    experience.sources.contains { $0.url != nil || $0.type == .amap || $0.attribution == "Apple Maps" }
            }
        let available = try await routeOptions(initial: nearby, kinds: kinds, anchor: anchor,
                                               cityCode: cityCode, draft: draft)
        guard let first = available.first else { throw Failure.insufficientPlaces }

        let activity = draft.evidence.map { item in
            let coarseMinutes = (item.durationMinutes + 2) / 5 * 5
            return "- \(item.kind.rawValue), about \(coarseMinutes) min, \(item.isConfirmed ? "user-confirmed" : "estimated")"
        }.joined(separator: "\n")
        let candidates = available.enumerated().map { index, option in
            let categories = option.stops.map { $0.category.rawValue }.joined(separator: " then ")
            let provenance = option.usesJournal ? "confirmed journal stops" : "public map stops"
            return "\(index + 1). \(categories), around \((option.metres + 50) / 100 * 100) m between \(provenance)"
        }.joined(separator: "\n")
        let response = try? await aiService.sendAgentMessage(
            messages: [
                .init(role: .system, content: "You are a walking route planner. Use the privacy-filtered activity summary to choose an existing route option. Earlier transport is context only. Prefer a similar rhythm and a short leg, especially if the historic walk was short. Call choose_footprint_walk exactly once. Never add a stop or invent opening hours, transit, or a routed travel time."),
                .init(role: .user, content: "Activity summary:\n\(activity)\n\nAvailable two-stop walking options:\n\(candidates)")
            ],
            tools: [selectionTool],
            isCurrent: { draft.isCurrent() }
        )
        try Task.checkCancellation()
        guard draft.isCurrent() else { throw CancellationError() }
        let index = response.flatMap { optionIndex(from: $0.toolCalls, count: available.count) }
        let picked = index.map { available[$0] } ?? first
        let actualCity = picked.stops.first?.location.cityCode ?? cityCode
        let title = picked.stops.map(\.title).joined(separator: " → ")
        let summary = picked.usesJournal ? FootprintText.text("route.journalSummary") : FootprintText.text("route.summary")
        let route = RouteBuilder.makeRoute(
            id: RouteId(rawValue: "footprint-walk-\(UUID().uuidString)"),
            title: title, summary: summary, orderedExperiences: picked.stops,
            cityCode: actualCity, tags: picked.stops.map { $0.category.rawValue },
            source: index == nil ? .userCreated : .aiGenerated,
            bestStartHour: Double(Calendar.current.component(.hour, from: Date()))
        )
        return Result(route: route, stops: picked.stops, usedAgent: index != nil, usesJournal: picked.usesJournal)
    }

    private static func routeCategories(for evidence: [FootprintActivityRecommendationDraft.Evidence]) -> [ExperienceCategory] {
        let cafeIndex = evidence.firstIndex { $0.kind == .cafe }
        let parkIndex = evidence.firstIndex { $0.kind == .park }
        if let cafeIndex, let parkIndex, cafeIndex < parkIndex { return [.coffee, .nature] }
        if let cafeIndex, parkIndex == nil, evidence[..<cafeIndex].contains(where: { $0.kind == .walking }) {
            return [.nature, .coffee]
        }
        if cafeIndex != nil, parkIndex == nil { return [.coffee, .nature] }
        return [.nature, .coffee]
    }

    private static func routeOptions(initial: [Experience], kinds: [ExperienceCategory], anchor: CLLocation,
                                     cityCode: String, draft: FootprintActivityRecommendationDraft) async throws -> [Option] {
        var places = initial
        var available = options(from: places, kinds: kinds, anchor: anchor, privacy: draft.privacy)
        guard available.isEmpty else { return available }
        // A neighborhood-sized grid cell is sufficient for public map search.
        // The exact historical coordinate never leaves this device.
        let grid = 0.02
        let coarse = CLLocationCoordinate2D(
            latitude: (draft.anchor.latitude / grid).rounded() * grid,
            longitude: (draft.anchor.longitude / grid).rounded() * grid
        )
        var hasCoffeeResults = false
        var hasParkResults = false
        let recorded = recordedWalk(kinds: kinds, cityCode: cityCode, draft: draft)
        let providers: [PublicSearch] = recorded == nil
            ? [.appleCategories, .appleText, .openStreetMap] : [.appleCategories, .appleText]
        for provider in providers {
            try Task.checkCancellation()
            guard draft.isCurrent() else { throw CancellationError() }
            async let coffee = fetch(provider, near: coarse, category: .coffee)
            async let park = fetch(provider, near: coarse, category: .nature)
            let (coffeeResults, parkResults) = await (coffee, park)
            try Task.checkCancellation()
            guard draft.isCurrent() else { throw CancellationError() }
            hasCoffeeResults = hasCoffeeResults || coffeeResults.completed
            hasParkResults = hasParkResults || parkResults.completed
            places += (coffeeResults.places + parkResults.places).map { AIService.skeletonExperience(from: $0, cityCode: cityCode) }
            available = options(from: places, kinds: kinds, anchor: anchor, privacy: draft.privacy)
            logger.debug("Public search \(String(describing: provider), privacy: .public): cafes=\(coffeeResults.places.count), parks=\(parkResults.places.count), pairs=\(available.count)")
            if !available.isEmpty { return available }
        }
        if let recorded { return [recorded] }
        throw hasCoffeeResults && hasParkResults ? Failure.insufficientPlaces : Failure.searchUnavailable
    }

    private static func recordedWalk(kinds: [ExperienceCategory], cityCode: String,
                                     draft: FootprintActivityRecommendationDraft) -> Option? {
        guard let cafe = draft.recordedStops.last(where: { $0.evidence.kind == .cafe }),
              let park = draft.recordedStops.last(where: { $0.evidence.kind == .park }) else { return nil }
        let selected = kinds[0] == .coffee ? [cafe, park] : [park, cafe]
        guard let rounded = approximateJournalAnchors(selected.map(\.coordinate), privacy: draft.privacy) else { return nil }
        let stops = zip(selected, rounded).map { stop, coordinate in
            recordedExperience(stop, coordinate: coordinate, cityCode: cityCode, date: draft.date)
        }
        let metres = RouteBuilder.totalDistanceMeters(stops)
        guard (20...2_400).contains(metres) else { return nil }
        return Option(stops: stops, metres: metres, orderCost: 0, usesJournal: true)
    }

    static func approximateJournalAnchors(_ coordinates: [CLLocationCoordinate2D],
                                          privacy: FootprintPostcardPrivacy) -> [CLLocationCoordinate2D]? {
        guard privacy.allowsActivityEvidence(id: nil, coordinates: coordinates) else { return nil }
        let rounded = coordinates.map { point in
            CLLocationCoordinate2D(latitude: (point.latitude * 1_000).rounded() / 1_000,
                                   longitude: (point.longitude * 1_000).rounded() / 1_000)
        }
        return privacy.allowsActivityEvidence(id: nil, coordinates: rounded) ? rounded : nil
    }

    private static func recordedExperience(_ stop: FootprintActivityRecommendationDraft.RecordedStop,
                                           coordinate: CLLocationCoordinate2D, cityCode: String, date: Date) -> Experience {
        let cafe = stop.evidence.kind == .cafe
        let title = FootprintText.text(cafe ? "route.recordedCafe" : "route.recordedPark")
        let source = FootprintText.text("route.journalSource")
        let duration = stop.evidence.durationMinutes
        return Experience(
            id: "footprint-approx-\(UUID().uuidString)", title: title, oneLiner: source, whyItMatters: source,
            category: cafe ? .coffee : .nature,
            location: .init(coordinates: [coordinate.longitude, coordinate.latitude], cityCode: cityCode),
            bestTimes: [], durationMinutes: .init(min: duration, max: duration), howTo: [], realInconveniences: [],
            soloScore: .init(overall: 0, breakdown: .init(seatingFriendly: 0, soloPatronRatio: 0, staffPressure: 0,
                soloPortioning: 0, ambianceFit: 0, safety: 0), hint: source, basedOnCount: 0),
            sources: [.init(type: .fieldVisit, attribution: source, verifiedAt: date)],
            confidence: .init(level: 1, lastVerifiedAt: date, reason: source,
                signals: .init(aiScrapeAgeDays: 0, passiveGpsHits30d: 0, activeReports30d: 0, trustedVerifications: 0)),
            nearbyExperienceIds: [], stats: .init(completionCount: 0, averageRating: 0),
            status: .candidate, createdAt: date, updatedAt: date
        )
    }

    private static func fetch(_ provider: PublicSearch, near center: CLLocationCoordinate2D,
                              category: ExperienceCategory) async -> PublicResults {
        do {
            let places: [OverpassService.POI]
            switch provider {
            case .appleCategories:
                places = try await MapKitPOIService().fetchPOIs(near: center, radiusMeters: 4_000, category: category)
            case .appleText:
                let query = category == .coffee ? "coffee shop" : "public park"
                places = try await MapKitPOIService().search(query: query, near: center, radiusMeters: 4_000)
            case .openStreetMap:
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForResource = 7
                let session = URLSession(configuration: config)
                defer { session.finishTasksAndInvalidate() }
                places = try await OverpassService(session: session, maxResults: 32)
                    .fetchPOIs(near: center, radiusMeters: 3_500, category: category)
            }
            return .init(places: places.filter { isVerifiedStop($0, category: category) }, completed: true)
        } catch {
            return .init(places: [], completed: false)
        }
    }

    static func isVerifiedStop(_ place: OverpassService.POI, category: ExperienceCategory) -> Bool {
        switch category {
        case .coffee: place.tags["amenity"] == "cafe"
        case .nature: ["park", "garden", "nature_reserve"].contains(place.tags["leisure"] ?? "")
        default: false
        }
    }

    private static func options(from places: [Experience], kinds: [ExperienceCategory], anchor: CLLocation,
                                privacy: FootprintPostcardPrivacy) -> [Option] {
        var seen = Set<String>()
        let nearby = places.compactMap { place -> (Experience, CLLocationCoordinate2D, Double)? in
            guard let coordinate = place.coordinate, kinds.contains(place.category),
                  seen.insert(place.id).inserted,
                  privacy.allowsActivityEvidence(id: nil, coordinates: [coordinate]) else { return nil }
            let distance = anchor.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            return distance <= 2_400 ? (place, coordinate, distance) : nil
        }.sorted { $0.2 < $1.2 }
        let starts = nearby.filter { $0.0.category == kinds[0] }.prefix(5)
        let ends = nearby.filter { $0.0.category == kinds[1] }.prefix(7)
        return Array(starts.flatMap { start in
            ends.compactMap { end -> Option? in
                let sequential = [start.0, end.0]
                let meters = RouteBuilder.totalDistanceMeters(sequential)
                guard (100...2_400).contains(meters),
                      privacy.allowsActivityEvidence(id: nil, coordinates: [start.1, end.1]) else { return nil }
                return .init(stops: sequential, metres: meters, orderCost: start.2 + Double(meters), usesJournal: false)
            }
        }.sorted { $0.orderCost < $1.orderCost }.prefix(6))
    }
}
