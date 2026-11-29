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

        func isFresh(at now: Date = Date()) -> Bool {
            latitude.isFinite && (-90...90).contains(latitude)
                && longitude.isFinite && (-180...180).contains(longitude)
                && expiresAt > now
        }
    }

    struct Constraints {
        let walkingMinutes: Int?
        let asksForOpenNow: Bool
        let asksForDietaryEvidence: Bool

        init(_ text: String) {
            let query = text.lowercased()
            walkingMinutes = Self.minutes(in: query)
            asksForOpenNow = ["现在开门", "现在营业", "还开着", "open now", "currently open"].contains(where: query.contains)
            asksForDietaryEvidence = ["素食", "纯素", "清真", "无麸质", "vegetarian", "vegan", "halal", "gluten-free"].contains(where: query.contains)
        }

        var needsUnavailableEvidence: Bool { asksForOpenNow || asksForDietaryEvidence }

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

    static func requestsCurrentLocation(_ text: String) -> Bool {
        var query = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !["地图", "选区"].contains(where: query.contains),
              query.range(of: #"\b(?:map|viewport)\b"#, options: .regularExpression) == nil else { return false }
        if query.range(of: #"\b(?:not\s+(?:near me|around here)|(?:nearby|around here)\s+(?:in|at|near|by))\b"#, options: .regularExpression) != nil {
            return false
        }
        let placeWords = ["有什么", "有啥", "有没有", "哪里", "哪家", "推荐", "找", "好吃", "地方",
                          "咖啡馆", "餐厅", "书店", "景点", "商店", "公园", "营业", "开门", "怎么走"]
        let placeQuery = placeWords.contains(where: query.contains)
            || query.range(of: #"\b(?:what|where|find|look for|recommend|search|food|eat|restaurant|cafe|coffee|shop|park|bookstore)s?\b"#,
                           options: .regularExpression) != nil
        guard placeQuery else { return false }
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

    static func boundedArguments(_ raw: String) -> String? {
        guard var arguments = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let query = arguments["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              arguments["latitude"] == nil, arguments["longitude"] == nil else { return nil }
        let requestedRadius = arguments["radius_meters"] ?? 2_000
        guard let numericRadius = requestedRadius as? NSNumber,
              CFGetTypeID(numericRadius) != CFBooleanGetTypeID(),
              numericRadius.doubleValue.isFinite,
              numericRadius.doubleValue.rounded() == numericRadius.doubleValue else { return nil }
        arguments["radius_meters"] = Int(min(5_000, max(500, numericRadius.doubleValue)))
        arguments["progressive"] = false
        guard let encoded = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) else { return nil }
        return String(decoding: encoded, as: UTF8.self)
    }
}
