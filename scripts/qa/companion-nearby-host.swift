import Foundation

@main struct CompanionNearbyHostChecks {
    static func main() throws {
        let current = ["周边有什么好吃的？", "请问我附近有咖啡馆吗", "找找我现在附近的餐厅", "What can I eat near me?", "Find food around here.",
                       "帮我深度对比一下我当前位置附近的餐馆", "我当前有什么好玩的吗", "我现在这里有什么好逛的？",
                       "帮我看看我这边有什么值得去的", "What is there to do where I am?", "What’s there to do here?"]
        let other = ["地图上那边有什么好吃的", "东京附近有什么好吃的", "这家店周边有什么", "Near Kyoto Station",
                     "Find food near me on the map", "最近怎么样", "附近真漂亮", "I was nearby yesterday", "比较一下东京站附近的餐厅",
                     "不要使用我的当前位置，对比一下附近餐馆", "我当前有什么好玩的游戏", "现在东京有什么好玩的？",
                     "我当前在东京有什么好玩的？", "我现在有什么好玩的想法", "What is there to do in Kyoto right now?",
                     "“我当前有什么好玩的吗”", "请看看「附近有什么好吃的」", "\"What is there to do near me?\""]
        for text in current { precondition(CompanionNearbySearch.requestsCurrentLocation(text), text) }
        for text in other { precondition(!CompanionNearbySearch.requestsCurrentLocation(text), text) }

        precondition(CompanionNearbySearch.FoodDiscovery("周边有什么好吃的？")?.minimumCandidates == 2)
        precondition(CompanionNearbySearch.FoodDiscovery("从我这里出发，找家咖啡馆")?.minimumCandidates == 1)
        precondition(CompanionNearbySearch.FoodDiscovery("附近比较几家素食餐厅")?.minimumCandidates == 2)
        precondition(CompanionNearbySearch.FoodDiscovery("附近现在开门的素食餐厅")?.minimumCandidates == 2)
        precondition(CompanionNearbySearch.requestsCurrentLocation("附近有靠谱的川菜吗"))
        precondition(CompanionNearbySearch.FoodDiscovery("推荐附近的书店") == nil)
        let foodArgs = #"{"query":"noodle restaurants","radius_meters":2000,"progressive":false,"categories":["food"]}"#
        let discovery = CompanionNearbySearch.FoodDiscovery("周边有什么好吃的？")!
        let next = discovery.nextArguments(after: foodArgs, searchCompleted: true, distinctCandidates: 1)!
        let nextFoodArgs = try JSONSerialization.jsonObject(with: Data(next.utf8)) as? [String: Any]
        precondition(nextFoodArgs?["query"] as? String == "noodle restaurants")
        precondition(nextFoodArgs?["radius_meters"] as? Int == 3_000)
        precondition(nextFoodArgs?["categories"] as? [String] == ["food"])
        precondition(nextFoodArgs?["progressive"] as? Bool == false)
        let finalSearch = discovery.nextArguments(after: next, searchCompleted: true, distinctCandidates: 1)!
        let finalRadius = try JSONSerialization.jsonObject(with: Data(finalSearch.utf8)) as? [String: Any]
        precondition(finalRadius?["radius_meters"] as? Int == 5_000)
        precondition(discovery.nextArguments(after: finalSearch, searchCompleted: true, distinctCandidates: 1) == nil)
        precondition(discovery.nextArguments(after: foodArgs, searchCompleted: false, distinctCandidates: 0) == nil)
        precondition(discovery.nextArguments(after: foodArgs, searchCompleted: true, distinctCandidates: 2) == nil)
        let hotPot = CompanionNearbySearch.FoodDiscovery("附近找家重庆火锅，我的测试号码是 555-0100。")!
        let hotPotArgs = try JSONSerialization.jsonObject(with: Data(hotPot.initialArguments().utf8)) as? [String: Any]
        precondition(hotPotArgs?["query"] as? String == "重庆火锅")

        precondition(CompanionNearbySearch.requestsDirections("从我这里出发，找家烘焙店再走过去"))
        precondition(CompanionNearbySearch.requestsDirections("Find a bakery near me, then walk there."))
        precondition(CompanionNearbySearch.FoodDiscovery("附近哪里能买吃药用的量杯") == nil)

        let raw = #"{"query":"restaurants","radius_meters":100000,"progressive":true,"categories":["food"]}"#
        let json = try JSONSerialization.jsonObject(with: Data(CompanionNearbySearch.boundedArguments(raw)!.utf8)) as? [String: Any]
        precondition(json?["radius_meters"] as? Int == 5_000)
        precondition(json?["progressive"] as? Bool == false)
        precondition(json?["latitude"] == nil && json?["longitude"] == nil)
        precondition(CompanionNearbySearch.boundedArguments(#"{"query":"food","latitude":20,"longitude":30}"#) == nil)
        precondition(CompanionNearbySearch.boundedArguments(#"{"query":" ","radius_meters":2000}"#) == nil)
        let walk = CompanionNearbySearch.Constraints("周边步行十五分钟内，现在营业的清真餐厅")
        precondition(walk.walkingMinutes == 15 && walk.asksForOpenNow && walk.dietaryRequirements == ["halal"])
        precondition(CompanionNearbySearch.Constraints("find a 20 minute walk").walkingMinutes == 20)
        precondition(CompanionNearbySearch.Constraints("找一家离我最近的咖啡馆").walkingMinutes == nil)
        precondition(CompanionNearbySearch.requestsPublicMapArea("地图上那片附近有什么好吃的"))
        precondition(CompanionNearbySearch.requestsCurrentLocation("昨天没去过且步行十五分钟内的咖啡馆"))
        precondition(!CompanionNearbySearch.requestsCurrentLocation("昨天没去过、从东京站步行十五分钟内的咖啡馆"))
        print("Companion nearby intent and coordinate-free search contracts passed")
    }
}
