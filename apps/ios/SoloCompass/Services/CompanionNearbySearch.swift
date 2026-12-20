import Foundation
import CoreFoundation
import Observation

/// Local to this installation and identity. Private account owners already
/// include the server origin. Never persist a fix or a transcript here.
@MainActor @Observable
final class CompanionLocationAccess {
    private static var accounts: [UUID?: CompanionLocationAccess] = [:]

    static func forOwner(_ owner: UUID?) -> CompanionLocationAccess {
        if let access = accounts[owner] { return access }
        let access = CompanionLocationAccess(owner: owner, defaults: .standard)
        accounts[owner] = access
        return access
    }

    private let defaults: UserDefaults?
    private let key: String
    private(set) var isEnabled: Bool
    private(set) var revision = UUID()

    init(owner: UUID? = nil, defaults: UserDefaults? = nil) {
        // v1 allowed on-device display only. Do not silently extend that grant to model input.
        let key = "companion.location.enabled.v2." + (owner?.uuidString.lowercased() ?? "guest")
        self.key = key
        self.defaults = defaults
        isEnabled = defaults?.bool(forKey: key) ?? false
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled { defaults?.set(true, forKey: key) }
        else { defaults?.removeObject(forKey: key) }
        revision = UUID()
        isEnabled = enabled
    }
}

/// A foreground-only search origin. Keep the location outside model messages
/// and the durable tool journal.
enum CompanionNearbySearch {
    struct Fix {
        let latitude: Double
        let longitude: Double
        let expiresAt: Date
        let isApproximate: Bool
        var horizontalAccuracy: Double?

        var minimumSearchRadius: Int {
            guard isApproximate, let horizontalAccuracy, horizontalAccuracy.isFinite, horizontalAccuracy > 0 else { return 500 }
            return Int(min(5_000, max(500, horizontalAccuracy.rounded(.up))))
        }

        func isFresh(at now: Date = Date()) -> Bool {
            latitude.isFinite && (-90...90).contains(latitude)
                && longitude.isFinite && (-180...180).contains(longitude)
                && expiresAt > now
        }
    }

    /// An in-memory map preview for the current approved turn.
    struct LocationPreview: Equatable, Sendable {
        let turnID: UUID
        let latitude: Double
        let longitude: Double
        let isApproximate: Bool

        init(turnID: UUID, fix: Fix) {
            self.turnID = turnID
            latitude = fix.latitude
            longitude = fix.longitude
            isApproximate = fix.isApproximate
        }
    }

    /// Keep the live pin local. The authorized label is separate from the
    /// localized fallback sentence used with older servers.
    struct PositionReply: Equatable, Sendable {
        let preview: LocationPreview
        let text: String
        let accessRevision: UUID
        let label: String?
        let approximate: Bool
        var showsFallback = true
    }

    static func areaLabel(region: String?, city: String?, district: String?,
                          street: String? = nil, landmark: String? = nil, approximate: Bool, locale: Locale) -> String? {
        let chinese = locale.language.languageCode?.identifier == "zh"
        var parts: [String] = []
        for element in [region, city, approximate ? nil : district, approximate ? nil : street, approximate ? nil : landmark] {
            guard let name = element?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !parts.contains(name) else { continue }
            parts.append(name)
        }
        guard !parts.isEmpty else { return nil }
        return chinese ? parts.joined(separator: " · ") : parts.reversed().joined(separator: ", ")
    }

    struct Request: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable {
            case consent, manual, denied, needsFix, needsAccuracy, completed, cancelled

            var isPending: Bool { self != .completed && self != .cancelled }
        }

        var state: State
        var amendments: [String] = []
        var manualArea: String?
        var notice: String?
        var attemptID = UUID()

    }

    enum ConditionStatus: String {
        case yes, no, unknown
    }

    struct VenueEvidence {
        struct OpeningAssessment {
            var status: ConditionStatus
            var conflictingSource: String?
            var noticeTakesPriority = false
        }

        let source: String
        let openNow: ConditionStatus
        let dietary: [String: ConditionStatus]
        let priceCNY: Int?
        let priceSource: String?
        let hours: String?
        let soloFriendly: ConditionStatus
        let workFriendly: ConditionStatus
        let merchantSource: String?
        private let merchantOpenNow: ConditionStatus
        private let merchantVerifiedAt: Date?
        private let listingVerifiedAt: Date?

        init?(tags: [String: String]) {
            guard let source = Self.fact(tags["condition_source"]) else { return nil }
            self.source = source
            self.openNow = Self.status(tags["open_now"])
            self.dietary = ["vegan", "vegetarian", "halal", "gluten_free"].reduce(into: [:]) { evidence, requirement in
                evidence[requirement] = tags["diet:\(requirement)"].flatMap(ConditionStatus.init(rawValue:))
            }
            let verifiedPrice = (tags["price_per_person_cny_max"] ?? tags["price_per_person_cny"]).flatMap(Int.init)
            self.priceCNY = verifiedPrice.flatMap { (0...100_000).contains($0) ? $0 : nil }
            self.priceSource = Self.fact(tags["price_source"]) ?? source
            self.hours = Self.fact(tags["opening_hours"])
            self.soloFriendly = Self.status(tags["solo_friendly"])
            self.workFriendly = Self.status(tags["work_friendly"])
            self.merchantSource = Self.fact(tags["merchant_opening_source"])
            self.merchantOpenNow = Self.status(tags["merchant_open_now"])
            self.merchantVerifiedAt = tags["merchant_opening_verified_at"].flatMap(Self.timestamp)
            self.listingVerifiedAt = tags["opening_verified_at"].flatMap(Self.timestamp)
        }

        func opening(at now: Date = Date()) -> OpeningAssessment {
            let listing = listingVerifiedAt.map { (0...86_400).contains(now.timeIntervalSince($0)) } == false
                ? .unknown : openNow
            guard let merchantSource, merchantOpenNow != .unknown, let merchantVerifiedAt,
                  (0...86_400).contains(now.timeIntervalSince(merchantVerifiedAt)) else {
                return .init(status: listing)
            }
            let disagrees = openNow != .unknown && openNow != merchantOpenNow
            if disagrees, let listingVerifiedAt, listingVerifiedAt > merchantVerifiedAt {
                return .init(status: .unknown, conflictingSource: merchantSource)
            }
            return .init(status: merchantOpenNow, conflictingSource: disagrees ? merchantSource : nil,
                         noticeTakesPriority: disagrees)
        }

        private static func status(_ value: String?) -> ConditionStatus {
            value.flatMap(ConditionStatus.init(rawValue:)) ?? .unknown
        }

        private static func timestamp(_ value: String) -> Date? {
            ISO8601DateFormatter().date(from: value)
        }

        private static func fact(_ value: String?) -> String? {
            guard let value else { return nil }
            let text = value.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || text.count > 200 ? nil : text
        }
    }

    static func declinesLocation(_ text: String) -> Bool {
        let query = text.lowercased()
        let chinese = #"(?:不要|不用|无须|無須|无需|無需|别|別|不使用|不想|不能|禁止|拒绝|拒絕|不允[许許]|[请請]勿|为什[么麼](?:要|会|需要)?|為什麼(?:要|會|需要)?)\s*(?:使用|用|读取|讀取|获取|獲取|分享)?\s*(?:我(?:的)?)?(?:[当當]前位置|[实實][时時]位置|[现現]在的位置|位置|定位|gps)|(?:不要|别|別|不(?:是)?)\s*[从從](?:我(?:这里|這裡|这儿|这边|这|的位置|的当前位置|的當前位置)|这里|這裡|当前位置|當前位置)"#
        let english = #"\b(?:(?:do not|don't|never|without|no)\s+(?:(?:use|using|read|reading|share|sharing|access|accessing)\s+)?(?:(?:my|the)\s+)?(?:(?:current|precise|exact|device)\s+)?(?:location|gps)|not\s+from (?:here|where i am|my (?:current )?location))\b"#
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: .regularExpression) != nil
    }

    static func boundedArguments(_ raw: String, minimumRadius: Int = 500) -> String? {
        guard var arguments = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let query = arguments["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              arguments["latitude"] == nil, arguments["longitude"] == nil else { return nil }
        let requestedRadius = arguments["radius_meters"] ?? 2_000
        guard let numericRadius = requestedRadius as? NSNumber,
              CFGetTypeID(numericRadius) != CFBooleanGetTypeID(),
              numericRadius.doubleValue.isFinite,
              numericRadius.doubleValue.rounded() == numericRadius.doubleValue else { return nil }
        arguments["radius_meters"] = Int(min(5_000, max(Double(minimumRadius), numericRadius.doubleValue)))
        arguments["progressive"] = false
        guard let encoded = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) else { return nil }
        return String(decoding: encoded, as: UTF8.self)
    }
}
