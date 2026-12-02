import Foundation

@main struct CompanionNearbyHostChecks {
    static func main() throws {
        let current = ["周边有什么好吃的？", "请问我附近有咖啡馆吗", "找找我现在附近的餐厅", "What can I eat near me?", "Find food around here."]
        let other = ["地图上那边有什么好吃的", "东京附近有什么好吃的", "这家店周边有什么", "Near Kyoto Station",
                     "Find food near me on the map", "最近怎么样", "附近真漂亮", "I was nearby yesterday"]
        for text in current { precondition(CompanionNearbySearch.requestsCurrentLocation(text), text) }
        for text in other { precondition(!CompanionNearbySearch.requestsCurrentLocation(text), text) }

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
