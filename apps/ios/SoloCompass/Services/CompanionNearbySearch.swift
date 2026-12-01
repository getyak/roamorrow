import Foundation
import CoreFoundation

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

    struct Constraints {
        let walkingMinutes: Int?
        let asksForOpenNow: Bool
        let dietaryRequirements: [String]
        let excludesYesterdayVisits: Bool

        var hasVenueConditions: Bool { asksForOpenNow || !dietaryRequirements.isEmpty }
        var needsAssessment: Bool { walkingMinutes != nil || hasVenueConditions || excludesYesterdayVisits }

        init(_ text: String) {
            let query = text.lowercased()
            walkingMinutes = Self.minutes(in: query)
            asksForOpenNow = ["现在开门", "现在营业", "还开着", "open now", "currently open"].contains(where: query.contains)
            var diets: [String] = []
            if ["纯素", "vegan"].contains(where: query.contains) { diets.append("vegan") }
            let vegetarianText = query.replacingOccurrences(of: "纯素食", with: "")
            if ["素食", "vegetarian"].contains(where: vegetarianText.contains) { diets.append("vegetarian") }
            if ["清真", "halal"].contains(where: query.contains) { diets.append("halal") }
            if ["无麸质", "gluten-free", "gluten free"].contains(where: query.contains) { diets.append("gluten_free") }
            dietaryRequirements = diets
            excludesYesterdayVisits = Self.excludesYesterdayVisits(in: query)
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

    struct FoodDiscovery {
        let fallbackQuery: String
        let minimumCandidates: Int
        private static let expansionRadii = [3_000, 5_000]
        static let maximumRounds = 2 + expansionRadii.count

        init?(_ text: String) {
            let query = text.lowercased()
            let cafes = ["咖啡", "茶馆", "奶茶"].contains(where: query.contains)
                || query.range(of: #"\b(?:caf[eé]s?|coffee|tea shops?)\b"#, options: .regularExpression) != nil
            let bakeries = ["面包店", "烘焙", "甜品店"].contains(where: query.contains)
                || query.range(of: #"\b(?:baker(?:y|ies)|desserts?)\b"#, options: .regularExpression) != nil
            let dining = ["好吃", "吃饭", "吃什么", "哪吃", "去哪儿吃", "哪儿吃", "吃的", "美食", "餐厅", "餐馆", "饭店",
                          "饭馆", "小吃", "面馆", "火锅", "早餐", "午餐", "晚餐"].contains(where: query.contains)
                || query.range(of: #"\b(?:food|eat|restaurants?|din(?:e|ing|ner)|breakfast|lunch|noodles?|takeout)\b"#, options: .regularExpression) != nil
            // A backup query can use an explicit cuisine or venue category
            // without passing the chat message or transcript to the provider.
            let specificFood = ["重庆火锅", "麻辣火锅", "火锅", "川菜", "粤菜", "湘菜", "日料", "韩餐", "泰国菜",
                                "拉面", "面馆", "寿司", "烧烤", "小吃", "早餐", "甜品", "奶茶", "茶馆",
                                "chongqing hot pot", "hot pot", "ramen", "noodles", "sushi", "dim sum", "pizza", "tacos"]
            let specificQuery = specificFood.first(where: query.contains)
            guard dining || cafes || bakeries || specificQuery != nil else { return nil }
            fallbackQuery = specificQuery ?? (dining ? "restaurants" : cafes ? "cafes" : "bakeries")

            let compare = ["对比", "比较", "哪家更", "多几家", "几家"].contains(where: query.contains)
                || query.range(of: #"\b(?:compare|versus|options|which is better)\b"#, options: .regularExpression) != nil
            let single = ["找家", "一家", "一间", "一个"].contains(where: query.contains)
                || query.range(of: #"\b(?:one|a single)\b"#, options: .regularExpression) != nil
            minimumCandidates = compare || !single ? 2 : 1
        }

        func initialArguments() throws -> String {
            let data = try JSONSerialization.data(withJSONObject: ["query": fallbackQuery])
            return String(decoding: data, as: UTF8.self)
        }

        /// Repeat the original provider query and filters only. The prior result
        /// can trigger another lookup, but its content must never supply a query.
        func nextArguments(after arguments: String?, searchCompleted: Bool, distinctCandidates: Int) -> String? {
            guard searchCompleted, distinctCandidates < minimumCandidates, let arguments,
                  var fields = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any],
                  let radius = fields["radius_meters"] as? Int,
                  let next = Self.expansionRadii.first(where: { $0 > radius }) else { return nil }
            fields["radius_meters"] = next
            guard let encoded = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return nil }
            return String(decoding: encoded, as: UTF8.self)
        }
    }

    enum ConditionStatus: String {
        case yes, no, unknown
    }

    struct VenueEvidence {
        let source: String
        let openNow: ConditionStatus
        let dietary: [String: ConditionStatus]

        init?(tags: [String: String]) {
            guard let source = tags["condition_source"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !source.isEmpty, source.count <= 200 else { return nil }
            self.source = source
            self.openNow = tags["open_now"].flatMap(ConditionStatus.init(rawValue:)) ?? .unknown
            self.dietary = ["vegan", "vegetarian", "halal", "gluten_free"].reduce(into: [:]) { evidence, requirement in
                evidence[requirement] = tags["diet:\(requirement)"].flatMap(ConditionStatus.init(rawValue:))
            }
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
        let chinese = #"(?:不要|不用|别|不使用|不想|不能|为什么(?:要|会|需要)?)\s*(?:使用|用|读取|获取)?\s*(?:我(?:的)?)?(?:当前位置|实时位置|现在的位置|定位|gps)|(?:不要|别|不(?:是)?)\s*从(?:我(?:这里|这儿|这边|这|的位置|的当前位置)|这里|当前位置)"#
        let english = #"\b(?:(?:do not|don't|never|without)\s+(?:(?:use|using|read|share)\s+)?(?:my (?:current )?location|gps)|not\s+from (?:here|where i am|my (?:current )?location))\b"#
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: .regularExpression) != nil
    }

    static func requestsTurnLocation(_ text: String) -> Bool {
        let query = text.lowercased()
        let chinese = #"从(?:我(?:现在)?(?:这里|这儿|这边|这|的位置|的当前位置)|这里|当前位置)(?:\s*(?:出发|开始|步行|走路|坐车|去|到)|[，,]|$)|(?:用|使用|以|根据|基于)\s*(?:我(?:的)?)?(?:当前位置|实时位置|现在的位置)"#
        let english = #"\b(?:from (?:here|where i am|my (?:current )?location)|(?:use|using|based on) my (?:current )?location)\b"#
        guard !declinesLocation(query) else { return false }
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: .regularExpression) != nil
    }

    static func requestsDirections(_ text: String) -> Bool {
        let chinese = ["路线", "怎么走", "怎么去", "步行去", "走路去", "走过去", "步行过去", "开车去", "坐车去", "导航", "行程"]
        let english = #"\b(?:directions|routes?|itinerary|how to get|walk to|drive to|walk there|drive there)\b"#
        return chinese.contains(where: text.contains) || text.range(of: english, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func requestsCurrentLocation(_ text: String) -> Bool {
        let query = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !declinesLocation(query), !["地图", "选区"].contains(where: query.contains),
              query.range(of: #"\b(?:map|viewport)\b"#, options: .regularExpression) == nil else { return false }
        let lead = strippingLocationLeadIns(query)
        guard !["“", "‘", "「", "『", "\"", "'", "`"].contains(where: lead.hasPrefix) else { return false }
        if query.range(of: #"\b(?:not\s+(?:near me|around here)|(?:nearby|around here)\s+(?:in|at|near|by))\b"#, options: .regularExpression) != nil {
            return false
        }
        if requestsNearbyActivities(query) { return true }
        let placeWords = ["有什么", "有啥", "有没有", "哪里", "哪家", "推荐", "找", "好吃", "地方",
                          "咖啡馆", "餐厅", "餐馆", "比较", "对比", "书店", "景点", "商店", "公园", "营业", "开门", "怎么走"]
        let placeQuery = placeWords.contains(where: query.contains)
            || FoodDiscovery(query) != nil
            || query.range(of: #"\b(?:what|where|find|look for|recommend|search|food|eat|restaurant|cafe|coffee|shop|park|bookstore)s?\b"#,
                           options: .regularExpression) != nil
        guard placeQuery, !namesWalkingOrigin(query) else { return false }
        let constraints = Constraints(query)
        if constraints.excludesYesterdayVisits, constraints.walkingMinutes != nil,
           query.range(of: #"^(?:(?:我)?昨天|(?:find |recommend )?(?:nearby )?(?:cafés?|cafes?|restaurants?) (?:i|that i)\b)"#,
                       options: .regularExpression) != nil {
            return true
        }
        // Match explicit current-position phrasing or an unqualified leading
        // "nearby". A named landmark before "附近" remains a destination.
        if ["附近", "周边", "我附近", "我周边", "我现在附近", "我现在周边", "我所在位置附近", "我当前位置附近", "我的当前位置附近", "这里附近", "离我最近"].contains(where: lead.hasPrefix) {
            return true
        }
        return query.range(of: #"\b(?:near me|around me|around here|nearby)\b"#, options: .regularExpression) != nil
    }

    /// An unqualified outing question can imply the device area without naming a city.
    static func requestsNearbyActivities(_ text: String) -> Bool {
        let query = strippingLocationLeadIns(text.lowercased())
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！？!?"))
        let chinese = #"^(?:我)?(?:(?:当前|现在|此刻)(?:这里|这边|这儿|位置)?|这里|这边|这儿|附近|周边)(?:附近|周边)?\s*(?:有什么|有啥|有没有)\s*(?:好玩(?:儿)?|好逛|值得(?:一去|去|逛|看看))(?:的(?:地方|去处)?)?[吗嘛呢啊呀么]?$"#
        let english = #"^(?:what (?:can|should) i do|what(?: is|['’]s) (?:there to do|fun|worth visiting)) (?:here|near me|around (?:me|here)|nearby|where i am)(?: (?:now|right now))?$"#
        return query.range(of: chinese, options: .regularExpression) != nil
            || query.range(of: english, options: .regularExpression) != nil
    }

    private static func strippingLocationLeadIns(_ text: String) -> String {
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,：:"))
        var query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["请问", "请", "帮我", "深度对比一下", "深度对比", "对比一下", "对比", "比较一下", "比较", "我想知道", "给我推荐", "推荐", "找找", "找", "看看", "查一下"]
        while let prefix = prefixes.first(where: query.hasPrefix) {
            query.removeFirst(prefix.count)
            query = query.trimmingCharacters(in: delimiters)
        }
        return query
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
