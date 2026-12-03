import Foundation

enum CalendarCoordinationLink {
    static func isRequestID(_ value: String) -> Bool {
        let prefix = "calcoord_"
        return value.hasPrefix(prefix) && value.utf8.count == prefix.count + 32 &&
            value.utf8.dropFirst(prefix.count).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func isAddress(_ value: String) -> Bool {
        let prefix = "ca1_"
        return value.hasPrefix(prefix) && (40...324).contains(value.utf8.count) &&
            value.utf8.dropFirst(prefix.count).allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
    }

    static func address(in text: String) -> String? {
        let parts = text.split { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")) }
        let addresses = parts.map(String.init).filter(isAddress)
        return addresses.count == 1 ? addresses[0] : nil
    }

    static func requestURL(in text: String) -> URL? {
        let links = text.split(whereSeparator: \.isWhitespace)
            .compactMap { URL(string: String($0)) }
            .filter { requestID($0) != nil }
        return links.count == 1 ? links[0] : nil
    }

    static func requestURL(_ id: String) -> URL? {
        guard isRequestID(id) else { return nil }
        return URL(string: "solocompass://calendar-coordination/\(id)")
    }

    static func requestID(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "solocompass", components.host == "calendar-coordination",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              components.percentEncodedPath.first == "/" else { return nil }
        let value = String(components.percentEncodedPath.dropFirst())
        return isRequestID(value) ? value : nil
    }
}

enum CalendarCoordinationIntent {
    static func canOpenDraft(for text: String) -> Bool {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 1_200 else { return false }
        let negated = #"^(?:不要|别|取消|怎么|如何|能不能解释|请解释|what\b|how\b|why\b|don't\b|cancel\b)"#
        let shared = #"共同.{0,8}(?:空闲|有空|时间)|两个人.{0,12}(?:空闲|忙闲|有空)|双方.{0,12}(?:空闲|忙闲|有空)|\b(?:common availability|mutual availability|both free|when we are both free)\b"#
        let request = #"找|查|选|看看|安排|约|协调|\b(?:find|check|look for|coordinate|schedule|book)\b"#
        return input.range(of: negated, options: [.regularExpression, .caseInsensitive]) == nil &&
            input.range(of: shared, options: [.regularExpression, .caseInsensitive]) != nil &&
            input.range(of: request, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

struct CalendarCoordinationRange: Codable, Equatable, Sendable {
    let start: String
    let end: String
    let timezone: String

    init(start: Date, end: Date, zone: TimeZone) {
        self.start = start.ISO8601Format()
        self.end = end.ISO8601Format()
        timezone = zone.identifier
    }

    var interval: DateInterval? {
        guard let zone = TimeZone(identifier: timezone), zone.identifier != "Local",
              let start = TravelIdentity.instant(start), let end = TravelIdentity.instant(end),
              end > start, end.timeIntervalSince(start) <= 14 * 86_400 else { return nil }
        return DateInterval(start: start, end: end)
    }

    static func followingWeek(from now: Date = Date(), zone: TimeZone = .current) -> DateInterval {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        let monday = calendar.dateInterval(of: .weekOfYear, for: now)?.end ?? now
        let start = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: monday) ?? monday
        let end = calendar.date(byAdding: .day, value: 7, to: monday) ?? monday.addingTimeInterval(7 * 86_400)
        return DateInterval(start: start, end: end)
    }
}

struct CalendarCoordinationStatus: Decodable, Equatable, Identifiable, Sendable {
    enum State: String, Decodable {
        case awaitingYourAvailability = "awaiting_your_availability"
        case awaitingPeer = "awaiting_peer"
        case slotFound = "slot_found"
        case noSlot = "no_slot"
        case refreshRequired = "refresh_required"
        case expired, revoked
    }

    enum Booking: String, Decodable {
        case pendingConfirmation = "pending_confirmation"
        case booked, failed, unverified
    }

    struct Slot: Decodable, Equatable, Sendable {
        let start: String
        let end: String

        var interval: DateInterval? {
            guard let start = TravelIdentity.instant(start), let end = TravelIdentity.instant(end),
                  end.timeIntervalSince(start) == 30 * 60 else { return nil }
            return DateInterval(start: start, end: end)
        }
    }

    let id: String
    let range: CalendarCoordinationRange
    let state: State
    let slot: Slot?
    let yourBooking: Booking
    let peerBooking: Booking
    let organizer: Bool
    let yourOperationId: String?

    var valid: Bool {
        guard CalendarCoordinationLink.isRequestID(id), let range = self.range.interval else { return false }
        if state == .slotFound {
            guard let interval = slot?.interval else { return false }
            return range.contains(interval.start) && interval.end <= range.end
        }
        return slot == nil
    }

    var bothBooked: Bool { yourBooking == .booked && peerBooking == .booked }
}
