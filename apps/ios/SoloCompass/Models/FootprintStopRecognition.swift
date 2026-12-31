import CoreLocation
import Foundation

enum FootprintPrivatePlace: String, Codable, CaseIterable, Sendable, Identifiable {
    case home, work

    var id: Self { self }
    var symbol: String { self == .home ? "house" : "briefcase" }
    var title: String { FootprintText.text("recognition." + rawValue) }
}

enum FootprintStopIcon: String, Codable, CaseIterable, Identifiable, Sendable {
    case home, work, lodging, coffee, food, bakery, bar, outdoors, landmark, shopping, transit, pin

    var id: Self { self }
    var title: String { FootprintText.text("place.icon." + rawValue) }
    var asset: String {
        switch self {
        case .home: "home"
        case .work: "commercial"
        case .lodging: "lodging"
        case .coffee: "cafe"
        case .food: "restaurant"
        case .bakery: "bakery"
        case .bar: "bar"
        case .outdoors: "park"
        case .landmark: "museum"
        case .shopping: "shop"
        case .transit: "rail"
        case .pin: "marker"
        }
    }

    static func forCategory(_ category: ExperienceCategory) -> Self? {
        switch category {
        case .coffee: .coffee
        case .food: .food
        case .culture: .landmark
        case .nature: .outdoors
        case .work: .work
        case .nightlife: .bar
        case .wellness, .hidden: nil
        }
    }

    static func forPOI(_ tags: [String: String]) -> Self? {
        switch tags["tourism"] {
        case "hotel", "hostel", "motel", "guest_house", "resort": return .lodging
        case "museum", "gallery", "attraction": return .landmark
        default: break
        }
        switch tags["amenity"] {
        case "cafe": return .coffee
        case "restaurant", "fast_food", "food_court": return .food
        case "bar", "pub": return .bar
        case "bus_station", "ferry_terminal": return .transit
        default: break
        }
        if tags["shop"] == "bakery" { return .bakery }
        if tags["shop"] != nil { return .shopping }
        if tags["railway"] == "station" || tags["public_transport"] == "station" { return .transit }
        if tags["leisure"] == "park" { return .outdoors }
        return nil
    }
}

struct FootprintStopAnchor: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let sourceVisit: UUID
    let latitude: Double
    let longitude: Double
    let name: String?
    let privatePlace: FootprintPrivatePlace?
    let isCafe: Bool?
    let suggestedIcon: FootprintStopIcon?

    init?(entry: FootprintEntry, name: String? = nil, privatePlace: FootprintPrivatePlace? = nil,
          isCafe: Bool = false, suggestedIcon: FootprintStopIcon? = nil) {
        guard let coordinate = entry.coordinate, let accuracy = entry.accuracy, (1...60).contains(accuracy) else {
            return nil
        }
        id = UUID()
        sourceVisit = entry.id
        latitude = coordinate.latitude
        longitude = coordinate.longitude
        self.name = name
        self.privatePlace = privatePlace
        self.isCafe = isCafe
        self.suggestedIcon = suggestedIcon
    }

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    func distance(to entry: FootprintEntry) -> Double {
        guard let coordinate = entry.coordinate else { return .infinity }
        return CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
    }
}

struct FootprintStopMemory: Codable, Equatable, Sendable {
    var anchors: [FootprintStopAnchor] = []
    var skipped: [UUID] = []
    var icons: [UUID: FootprintStopIcon]?

    private func rememberedStopID(for entry: FootprintEntry) -> UUID? {
        if let privatePlace = matchingPrivatePlace(for: entry) { return privatePlace.sourceVisit }
        if let known = matchingPublicPlace(for: entry),
           entry.label == nil || entry.label?.localizedCaseInsensitiveCompare(known.name ?? "") == .orderedSame {
            return known.sourceVisit
        }
        return nil
    }

    func placeID(for entry: FootprintEntry) -> UUID? {
        if let exact = anchors.first(where: { $0.sourceVisit == entry.id }) { return exact.id }
        guard let source = rememberedStopID(for: entry) else { return nil }
        return anchors.first(where: { $0.sourceVisit == source })?.id
    }

    func icon(for entry: FootprintEntry) -> FootprintStopIcon? {
        icons?[entry.id] ?? rememberedStopID(for: entry).flatMap { icons?[$0] }
    }

    func automaticIcon(for entry: FootprintEntry) -> FootprintStopIcon? {
        if let role = matchingPrivatePlace(for: entry)?.privatePlace {
            return role == .home ? .home : .work
        }
        guard !protects(entry) else { return nil }
        let exact = anchors.first { $0.privatePlace == nil && $0.sourceVisit == entry.id }
        let match = exact ?? matchingPublicPlace(for: entry)
        guard let match, entry.label == nil || entry.label?.localizedCaseInsensitiveCompare(match.name ?? "") == .orderedSame
        else { return nil }
        return match.suggestedIcon ?? (match.isCafe == true ? .coffee : nil)
    }

    mutating func setIcon(_ icon: FootprintStopIcon?, for entry: FootprintEntry) {
        if icons == nil { icons = [:] }
        let owner = rememberedStopID(for: entry) ?? entry.id
        if owner != entry.id { icons?[entry.id] = nil }
        icons?[owner] = icon
    }

    func matchingPrivatePlace(for entry: FootprintEntry) -> FootprintStopAnchor? {
        let privateAnchors = anchors.filter { $0.privatePlace != nil }
        if let exact = privateAnchors.first(where: { $0.sourceVisit == entry.id }) { return exact }
        guard let accuracy = entry.accuracy, (1...45).contains(accuracy) else { return nil }
        let matches = privateAnchors.filter { $0.distance(to: entry) + accuracy <= 70 }
        return matches.count == 1 ? matches.first : nil
    }

    func protects(_ entry: FootprintEntry) -> Bool {
        anchors.contains { $0.privatePlace != nil &&
            ($0.sourceVisit == entry.id || $0.distance(to: entry) <= 85) }
    }

    func matchingPublicPlace(for entry: FootprintEntry) -> FootprintStopAnchor? {
        guard let accuracy = entry.accuracy, (1...25).contains(accuracy), !protects(entry),
              !skipped.contains(entry.id) else { return nil }
        let nearby = anchors.filter {
            $0.privatePlace == nil && $0.name != nil && $0.distance(to: entry) <= 45 + accuracy
        }
        guard nearby.count == 1, let anchor = nearby.first, anchor.distance(to: entry) + accuracy <= 35
        else { return nil }
        return anchor
    }

    mutating func remember(_ anchor: FootprintStopAnchor) {
        if let role = anchor.privatePlace {
            anchors.removeAll { $0.privatePlace == role }
        } else {
            anchors.removeAll { $0.privatePlace == nil && $0.sourceVisit == anchor.sourceVisit }
        }
        anchors.append(anchor)
        skipped.removeAll { $0 == anchor.sourceVisit }
    }

    mutating func skip(_ id: UUID) {
        if !skipped.contains(id) { skipped = Array((skipped + [id]).suffix(256)) }
    }

    func suggestedPrivatePlace(for entry: FootprintEntry, history: [FootprintEntry],
                               calendar: Calendar) -> FootprintPrivatePlace? {
        // Repeated nights on a trip must not turn a known lodging into "home".
        guard (icon(for: entry) ?? automaticIcon(for: entry)) != .lodging,
              let anchor = FootprintStopAnchor(entry: entry), let role = Self.privatePattern(entry, calendar: calendar),
              !anchors.contains(where: { $0.privatePlace == role }) else { return nil }
        let matchingDays = Set(history.compactMap { past -> Date? in
            let elapsed = entry.date.timeIntervalSince(past.date)
            guard elapsed > 0, elapsed <= 28 * 86_400, let accuracy = past.accuracy, (1...55).contains(accuracy),
                  anchor.distance(to: past) + accuracy <= 85, Self.privatePattern(past, calendar: calendar) == role
            else { return nil }
            return calendar.startOfDay(for: past.date)
        })
        return matchingDays.count >= 2 ? role : nil
    }

    private static func privatePattern(_ entry: FootprintEntry, calendar: Calendar) -> FootprintPrivatePlace? {
        guard let minutes = entry.displayedMinutes, let end = entry.end else { return nil }
        let departure = Date(timeIntervalSince1970: Double(end) / 1_000)
        let arrivalHour = calendar.component(.hour, from: entry.date)
        let departureHour = calendar.component(.hour, from: departure)
        if minutes >= 240, (arrivalHour >= 18 || arrivalHour <= 4), (4...11).contains(departureHour) {
            return .home
        }
        if minutes >= 180, (6...12).contains(arrivalHour), (13...21).contains(departureHour),
           !calendar.isDateInWeekend(entry.date), calendar.isDate(entry.date, inSameDayAs: departure) {
            return .work
        }
        return nil
    }
}

/// Local evidence only. A completed visit may support a night stop, never
/// a claim of sleep or check-in. Never stitch separate visits across a gap.
enum FootprintNightStay: Equatable, Sendable {
    case night, lodging

    /// Clip to the authorized range before measuring elapsed time. Use civil
    /// midnight and 06:00 so clock changes don't create extra hours of evidence.
    static func window(for visit: FootprintEntry, within scope: DateInterval? = nil,
                       calendar: Calendar = .current, now: Date = .now) -> DateInterval? {
        guard visit.kind == .visit, visit.deleted != true, visit.coordinate != nil,
              let accuracy = visit.accuracy, (1...45).contains(accuracy),
              let end = visit.end, end > visit.at, end <= FootprintEntry.timestamp(now) else { return nil }
        let start = max(visit.date, scope?.start ?? visit.date)
        let departure = Date(timeIntervalSince1970: Double(end) / 1000)
        let finish = min(departure, scope?.end ?? departure)
        let minimum: TimeInterval = 4 * 3600
        guard finish.timeIntervalSince(start) >= minimum else { return nil }
        // The first partial morning or the next morning covers every case.
        let midnight = calendar.startOfDay(for: start)
        for offset in 0...1 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: midnight), day < finish,
                  let morning = calendar.date(bySettingHour: 6, minute: 0, second: 0, of: day) else { continue }
            let lower = max(start, day), upper = min(finish, morning)
            if upper.timeIntervalSince(lower) >= minimum { return DateInterval(start: lower, end: upper) }
        }
        return nil
    }

    static func evaluate(_ visit: FootprintEntry, during window: DateInterval,
                         memory: FootprintStopMemory?, privacy: FootprintPostcardPrivacy?,
                         entries: [FootprintEntry], corrections: [String: FootprintActivity]) -> Self? {
        guard let memory, !memory.protects(visit), !memory.skipped.contains(visit.id),
              privacy?.shareableEntries([visit]).isEmpty == false,
              corrections[visit.id.uuidString] == nil else { return nil }
        let icon = memory.icon(for: visit) ?? memory.automaticIcon(for: visit)
        guard icon == nil || icon == .lodging else { return nil }
        let start = FootprintEntry.timestamp(window.start), end = FootprintEntry.timestamp(window.end)
        for other in entries where other.id != visit.id && other.at < end {
            if other.kind == .point && other.at >= start {
                // A deleted fix is a redaction, not evidence of staying still.
                if other.deleted == true { return nil }
                if let accuracy = other.accuracy, (1...35).contains(accuracy),
                   let distance = visit.distance(to: other), distance > 100 { return nil }
            } else if other.kind == .visit && other.deleted != true && (other.end ?? other.at) > start,
                      let distance = visit.distance(to: other), distance > 100 { return nil }
        }
        return icon == .lodging ? .lodging : .night
    }
}

/// Only an explicit selection is persisted. Suggestions never become visit facts.
enum VisitPurpose: String, Codable, CaseIterable, Sendable {
    case coffee, meal, walk, culture, shopping, transit, work, meeting, rest, other

    var title: String { FootprintText.text("recognition.purpose." + rawValue) }

    static func suggestion(for icon: FootprintStopIcon?) -> Self? {
        switch icon {
        case .coffee: .coffee
        case .food, .bakery: .meal
        case .outdoors: .walk
        case .landmark: .culture
        case .shopping: .shopping
        case .transit: .transit
        default: nil
        }
    }
}

struct VisitAdvice: Equatable, Sendable {
    var nearby: [FootprintPlaceCandidate] = []
    var choice: String?
    var purpose: VisitPurpose?

    // The model may abstain or select existing evidence. It cannot supply
    // venue names, distances, arbitrary copy or a private activity.
    mutating func consider(_ reply: String, places: [FootprintPlaceCandidate]) {
        struct Pick: Decodable { let index: Int; let purpose: VisitPurpose? }
        guard let pick = try? JSONDecoder().decode(Pick.self, from: Data(reply.utf8)),
              places.indices.contains(pick.index) else { return }
        let place = places[pick.index]
        guard pick.purpose == nil || pick.purpose == VisitPurpose.suggestion(for: place.icon) else { return }
        choice = place.id
        purpose = pick.purpose
    }
}

struct FootprintStopSuggestion: Equatable, Sendable {
    var nightStay: FootprintNightStay?
    func possibleLodging(accuracy: Double?) -> FootprintPlaceCandidate? {
        guard nightStay != nil, let place = leadingPlace, place.icon == .lodging,
              let accuracy, (1...25).contains(accuracy), place.distance + accuracy <= 35 else { return nil }
        return place
    }
    var places: [FootprintPlaceCandidate] = []
    var privatePlace: FootprintPrivatePlace?
    var leadingPlace: FootprintPlaceCandidate? { places.count == 1 ? places.first : nil }

    static func ranked(_ candidates: [FootprintPlaceCandidate], accuracy: Double) -> [FootprintPlaceCandidate] {
        var ranked: [FootprintPlaceCandidate] = []
        let ordered = candidates.sorted { $0.distance == $1.distance ? $0.id < $1.id : $0.distance < $1.distance }
        for candidate in ordered where candidate.distance <= max(30, accuracy + 25) {
            let repeated = ranked.contains { previous in
                guard previous.name.localizedCaseInsensitiveCompare(candidate.name) == .orderedSame,
                      let left = previous.coordinate, let right = candidate.coordinate else { return false }
                return CLLocation(latitude: left.latitude, longitude: left.longitude)
                    .distance(from: CLLocation(latitude: right.latitude, longitude: right.longitude)) <= 12
            }
            if !repeated { ranked.append(candidate) }
            if ranked.count == 3 { break }
        }
        return ranked
    }
}
