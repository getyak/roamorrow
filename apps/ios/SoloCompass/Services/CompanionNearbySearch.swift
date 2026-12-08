import Foundation
import CoreFoundation

/// A foreground-only search origin. Keep the location outside model messages
/// and the durable tool journal.
enum CompanionNearbySearch {
    static let locationGrantHours: Int64 = 2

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

        static func isCancellation(_ text: String) -> Bool {
            let value = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return ["取消", "取消查询", "不找了", "停止查询", "cancel", "cancel search", "stop searching"].contains(value)
        }

        static func isRevision(_ text: String) -> Bool {
            let value = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let prefixes = ["改成", "改为", "换成", "换找", "改找", "预算改", "预算不变", "再加",
                            "instead", "actually", "change to", "switch to", "same budget", "budget to"]
            return prefixes.contains(where: value.hasPrefix)
        }

        static func namedArea(in text: String) -> String? {
            let patterns = [
                #"^(?:就)?(?:在|到|以)\s*(.{1,100}?)\s*(?:附近|周边)(?:找|查|搜索|看看|为中心)?[。！!]?\s*$"#,
                #"^(?:(?:search|look|try)\s+)?(?:near|around)\s+(.{1,100}?)[.!]?\s*$"#,
            ]
            for pattern in patterns {
                if let area = CompanionNearbySearch.capture(pattern, in: text),
                   !["我", "这里", "当前位置", "me", "here", "my current location"].contains(area.lowercased()) {
                    return area
                }
            }
            return nil
        }
    }

    enum VenueKind: String {
        case restaurant, cafe

        var query: String { self == .restaurant ? "restaurants" : "cafes" }
        var category: String { self == .restaurant ? "food" : "coffee" }

        init?(_ text: String) {
            let value = text.lowercased()
            let cafes = ["咖啡馆", "咖啡店", "cafe", "café", "coffee shop"]
            let food = ["美食", "好吃", "吃饭", "吃晚饭", "餐厅", "饭店", "restaurant", "dinner", "lunch", "food"]
            if cafes.contains(where: value.contains) { self = .cafe }
            else if food.contains(where: value.contains) { self = .restaurant }
            else { return nil }
        }
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return text[range].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum VenueMatch: Int {
        case verified, unverifiedSuitability, excluded
    }

    struct Constraints {
        var walkingMinutes: Int?
        var asksForOpenNow = false
        var dietaryRequirements: [String] = []
        var excludesYesterdayVisits = false
        var budgetCNY: Int?
        var allowsStandingBudget = true
        var soloDining = false
        var workFriendly = false
        private(set) var requiresVerifiedSuitability = false
        var venue: VenueKind?

        var hasVenueConditions: Bool { asksForOpenNow || !dietaryRequirements.isEmpty }
        var usesEvidenceSelection: Bool { budgetCNY != nil || soloDining || workFriendly }
        var needsAssessment: Bool {
            walkingMinutes != nil || hasVenueConditions || excludesYesterdayVisits || usesEvidenceSelection
        }

        init(_ text: String, amendments: [String] = []) {
            for input in [text] + amendments {
                let query = input.lowercased()
                walkingMinutes = Self.minutes(in: query) ?? walkingMinutes
                if ["不限步行", "不用步行", "no walking limit", "any walking distance"].contains(where: query.contains) {
                    walkingMinutes = nil
                }
                if let revisedVenue = VenueKind(query), revisedVenue != venue {
                    venue = revisedVenue
                    soloDining = false
                    workFriendly = false
                    requiresVerifiedSuitability = false
                }
                let diningWords = ["一个人", "独自", "独食", "单人", "一位", "solo", "for one", "by myself"]
                let workWords = ["办公", "工作", "写代码", "for work", "to work", "work-friendly", "laptop"]
                if diningWords.contains(where: query.contains) {
                    soloDining = venue == .restaurant
                }
                if workWords.contains(where: query.contains) {
                    workFriendly = venue == .cafe
                }
                if soloDining || workFriendly {
                    let words = soloDining ? diningWords : workWords
                    requiresVerifiedSuitability = requiresVerifiedSuitability || Self.requestsVerifiedSuitability(query, words: words)
                }
                budgetCNY = Self.budget(in: query) ?? budgetCNY
                if ["不限预算", "预算不限", "no budget limit", "any budget"].contains(where: query.contains) {
                    budgetCNY = nil
                    allowsStandingBudget = false
                }
                if ["现在开门", "现在营业", "还开着", "open now", "currently open"].contains(where: query.contains) {
                    asksForOpenNow = true
                }
                if ["营业不限", "不限营业", "any opening hours", "any hours"].contains(where: query.contains) {
                    asksForOpenNow = false
                }
                var diets: [String] = []
                if ["纯素", "vegan"].contains(where: query.contains) { diets.append("vegan") }
                let vegetarianText = query.replacingOccurrences(of: "纯素食", with: "")
                if ["素食", "vegetarian"].contains(where: vegetarianText.contains) { diets.append("vegetarian") }
                if ["清真", "halal"].contains(where: query.contains) { diets.append("halal") }
                if ["无麸质", "gluten-free", "gluten free"].contains(where: query.contains) { diets.append("gluten_free") }
                dietaryRequirements = Array(Set(dietaryRequirements + diets)).sorted()
                if ["不限饮食", "any diet", "any dietary options"].contains(where: query.contains) { dietaryRequirements = [] }
                excludesYesterdayVisits = excludesYesterdayVisits || Self.excludesYesterdayVisits(in: query)
            }
        }

        func venueMatch(_ evidence: VenueEvidence?, opening: VenueEvidence.OpeningAssessment?) -> VenueMatch {
            let openNow = opening?.status ?? .unknown
            if asksForOpenNow || opening?.conflictingSource != nil {
                guard openNow == .yes else { return .excluded }
            }
            if let budgetCNY {
                guard let price = evidence?.priceCNY, price <= budgetCNY else { return .excluded }
            }
            guard dietaryRequirements.allSatisfy({ evidence?.dietary[$0] == .yes }) else { return .excluded }
            let suitability: ConditionStatus
            if soloDining { suitability = evidence?.soloFriendly ?? .unknown }
            else if workFriendly { suitability = evidence?.workFriendly ?? .unknown }
            else { suitability = .yes }
            switch suitability {
            case .yes: return .verified
            case .no: return .excluded
            case .unknown: return requiresVerifiedSuitability ? .excluded : .unverifiedSuitability
            }
        }

        private static func requestsVerifiedSuitability(_ query: String, words: [String]) -> Bool {
            let preference = words.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
            let chinese = #"(?:已(?:经)?(?:核实|确认)|能(?:核实|确认)|必须(?:要)?|明确|(?:只|仅)(?:找|要|推荐|选|有|限))\s*(?:有资料证明|(?:适合|支持|方便|可|能|的)\s*)*(?:\#(preference))|(?:\#(preference))(?:条件|要求)?\s*(?:必须|需要)(?:能)?(?:核实|确认)"#
            let english = #"\b(?:verified|confirmed|documented|must be|only)\s+(?:(?:as|for|to|be|suitable|allowing|allow|a|local|nearby|places|cafés?|cafes?|restaurants?|find|show|list|recommend|me|that|are|have)\s+){0,6}(?:\#(preference))\b"#
            return [chinese, english].contains { query.range(of: $0, options: .regularExpression) != nil }
        }

        private static func budget(in query: String) -> Int? {
            let patterns = [
                #"(?:人均|每人|预算(?:改为?|是)?|不超过|最多|低于)\s*(?:人民币|[¥￥])?\s*([0-9]{1,5})\s*(?:元|块|cny|rmb)(?!\s*(?:起|以上))"#,
                #"(?:人民币|[¥￥])?\s*([0-9]{1,5})\s*(?:元|块|cny|rmb)\s*(?:以内|以下|封顶)"#,
                #"(?:under|up to|at most|max(?:imum)?(?: of)?|within|budget(?: of| is| to)?)\s*(?:cny|rmb|[¥￥])?\s*([0-9]{1,5})\s*(?:cny|rmb|yuan)"#,
                #"(?:under|up to|at most|within|budget(?: of| is| to)?)\s*(?:cny|rmb|￥)\s*([0-9]{1,5})"#,
            ]
            return patterns.lazy.compactMap { CompanionNearbySearch.capture($0, in: query).flatMap(Int.init) }.first
        }

        static func excludesYesterdayVisits(in query: String) -> Bool {
            let chinese = #"昨天(?:我)?(?:没(?:有)?|未)(?:去过|到访过)(?!的不是)"#
            let english = #"\b(?:didn['’]t visit|did not visit|haven['’]t visited|have not visited|not visited|didn['’]t go to) yesterday\b"#
            return query.range(of: chinese, options: .regularExpression) != nil
                || query.range(of: english, options: .regularExpression) != nil
        }

        private static func minutes(in query: String) -> Int? {
            let patterns = [
                #"(?:步行|走路)\s*([0-9]{1,2}|[一二三四五六七八九十]{1,3})\s*分钟"#,
                #"\b([0-9]{1,2})[\s-]*minutes?\s+(?:walk(?:ing)?|on foot)\b"#,
                #"\bwalk(?:ing)?\s+(?:within\s+|for\s+)?([0-9]{1,2})[\s-]*minutes?\b"#,
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
                      let range = Range(match.range(at: 1), in: query),
                      let minutes = Int(query[range]) ?? chineseMinutes(query[range]), minutes > 0 else { continue }
                return minutes
            }
            return nil
        }

        private static func chineseMinutes(_ input: Substring) -> Int? {
            let numerals: [Character: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
            if input.count == 1, let first = input.first, first != "十" { return numerals[first] }
            let parts = input.split(separator: "十", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ $0.count <= 1 }) else { return nil }
            let tens = parts[0].first.flatMap { numerals[$0] } ?? 1
            let units = parts[1].first.flatMap { numerals[$0] } ?? 0
            return tens * 10 + units
        }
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

    static func requestsPublicMapArea(_ text: String) -> Bool {
        let query = text.lowercased()
        let chinese = ["地图上那", "地图上的那", "地图这片", "地图上这", "地图选区", "地图上选的", "选中的区域"]
        let english = #"\b(?:on (?:the|this) map|(?:map|selected) (?:area|viewport|region)|map selection)\b"#
        return chinese.contains(where: query.contains) || query.range(of: english, options: .regularExpression) != nil
    }

    static func namesWalkingOrigin(_ query: String) -> Bool {
        let chinese = #"(?:从|由)\s*(?!(?:我(?:这里|的位置)|这里)(?:出发|步行|走路))[^，。！？；,.!?;]{1,50}?(?:步行|走路)"#
        let english = #"\b(?:walk(?:ing)?\s+(?:of|from|starting (?:at|from))|walk\s+of)\s+(?!(?:me|here|my (?:current )?location)\b)(?=\p{L})"#
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func declinesLocation(_ text: String) -> Bool {
        let query = text.lowercased()
        let chinese = #"(?:不要|不用|无须|無須|无需|無需|别|別|不使用|不想|不能|禁止|拒绝|拒絕|不允[许許]|[请請]勿|为什[么麼](?:要|会|需要)?|為什麼(?:要|會|需要)?)\s*(?:使用|用|读取|讀取|获取|獲取|分享)?\s*(?:我(?:的)?)?(?:[当當]前位置|[实實][时時]位置|[现現]在的位置|定位|gps)|(?:不要|别|別|不(?:是)?)\s*[从從](?:我(?:这里|這裡|这儿|这边|这|的位置|的当前位置|的當前位置)|这里|這裡|当前位置|當前位置)"#
        let english = #"\b(?:(?:do not|don't|never|without|no)\s+(?:(?:use|using|read|reading|share|sharing|access|accessing)\s+)?(?:(?:my|the)\s+)?(?:(?:current|precise|exact|device)\s+)?(?:location|gps)|not\s+from (?:here|where i am|my (?:current )?location))\b"#
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: .regularExpression) != nil
    }

    static func requestsTurnLocation(_ text: String) -> Bool {
        let query = text.lowercased()
        let chinese = #"[从從](?:我(?:[现現]在)?(?:这里|這裡|这儿|这边|这|的位置|的[当當]前位置)|这里|這裡|[当當]前位置)(?:\s*(?:出[发發]|[开開]始|步行|走路|坐[车車]|去|到)|[，,]|$)|(?:用|使用|以|根据|根據|基于|基於)\s*(?:我(?:的)?)?(?:[当當]前位置|[实實][时時]位置|[现現]在的位置)"#
        let english = #"\b(?:from (?:here|where i am|my (?:current )?location)|(?:use|using|based on) my (?:current )?location)\b"#
        guard !declinesLocation(query) else { return false }
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: .regularExpression) != nil
    }

    static func requestsDirections(_ text: String) -> Bool {
        let chinese = ["路线", "路線", "怎么走", "怎麼走", "怎么去", "怎麼去", "怎么到", "怎麼到",
                       "步行去", "走路去", "开车去", "開車去", "坐车去", "坐車去", "导航", "導航", "行程"]
        let english = #"\b(?:directions|routes?|itinerary|how (?:to|do i|can i) get|walk to|drive to)\b"#
        return chinese.contains(where: text.contains) || text.range(of: english, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func hasDirectionsOrigin(_ query: String) -> Bool {
        let origin = #"\b(?:from|starting|departing|leaving)\b|\b(?:start|depart)\s+(?:at|in|near|by)\b|[由从從]|起[点點]|出[发發]"#
        return query.range(of: origin, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Direct directions questions can need a starting point even without saying "near me".
    /// The model may request a card only for a plain, single-line user question.
    static func allowsLocationRequestTool(_ text: String) -> Bool {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count <= 160, query.rangeOfCharacter(from: .newlines) == nil,
              !declinesLocation(query), !requestsPublicMapArea(query), !hasDirectionsOrigin(query),
              query.range(of: #"(?i)(?:\b(?:without|avoid|except|not|never|don't|hide|skip|private|yesterday|previously)\b|[：:\"“”「」；;，,、]|昨天|之前|上次|上回|以前|[过過]去|不用|不要|[别別]|无需|無需|禁止|[请請]勿)"#,
                          options: .regularExpression) == nil else { return false }
        let chinese = #"^(?:(?:请问|請問|帮我|幫我)\s*)?(?:怎[么麼](?:去|到)[^到至。！？?!]+|(?:[^到至，,。！？?!]{1,50})怎[么麼](?:去|走|到))[。！？?!]?$"#
        let english = #"^(?:(?:please|hey)\s+)?how (?:do i|can i) get to [^.!?]+[.!?]?$"#
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func requestsCurrentLocation(_ text: String) -> Bool {
        var query = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !declinesLocation(query), !["地图", "选区"].contains(where: query.contains),
              query.range(of: #"\b(?:map|viewport)\b"#, options: .regularExpression) == nil else { return false }
        if query.range(of: #"\b(?:not\s+(?:near me|around here)|(?:nearby|around here)\s+(?:in|at|near|by))\b"#, options: .regularExpression) != nil {
            return false
        }
        let placeWords = ["有什么", "有啥", "有没有", "哪里", "哪家", "推荐", "找", "好吃", "地方", "吃饭", "美食", "咖啡",
                          "咖啡馆", "餐厅", "书店", "景点", "商店", "公园", "营业", "开门", "怎么走"]
        let placeQuery = placeWords.contains(where: query.contains)
            || query.range(of: #"\b(?:what|where|find|look for|recommend|search|food|eat|restaurant|cafe|coffee|shop|park|bookstore)s?\b"#,
                           options: .regularExpression) != nil
        guard placeQuery, !namesWalkingOrigin(query) else { return false }
        // Explicit origins are handled separately, including a direct request to start here.
        if requestsDirections(query), hasDirectionsOrigin(query) { return false }
        let constraints = Constraints(query)
        if constraints.excludesYesterdayVisits, constraints.walkingMinutes != nil,
           query.range(of: #"^(?:(?:我)?昨天|(?:find |recommend )?(?:nearby )?(?:cafés?|cafes?|restaurants?) (?:i|that i)\b)"#,
                       options: .regularExpression) != nil {
            return true
        }
        let politePrefixes = ["请问", "请", "帮我", "我想知道", "给我推荐", "推荐", "找找", "找", "看看", "查一下"]
        while let prefix = politePrefixes.first(where: query.hasPrefix) {
            query.removeFirst(prefix.count)
            query = query.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        }
        // Match explicit current-position phrasing or an unqualified leading
        // "nearby". A named landmark before "附近" remains a destination.
        if ["附近", "周边", "我附近", "我周边", "我现在附近", "我现在周边", "我所在位置附近", "离我最近"].contains(where: query.hasPrefix) {
            return true
        }
        return query.range(of: #"\b(?:near me|around me|around here|nearby)\b"#, options: .regularExpression) != nil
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
