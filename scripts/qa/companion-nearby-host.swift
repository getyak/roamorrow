import Foundation

@main struct CompanionNearbyHostChecks {
    static func main() throws {
        let current = ["周边有什么好吃的？", "请问我附近有咖啡馆吗", "找找我现在附近的餐厅", "What can I eat near me?", "Find food around here."]
        let other = ["地图上那边有什么好吃的", "东京附近有什么好吃的", "这家店周边有什么", "Near Kyoto Station",
                     "Find food near me on the map", "最近怎么样", "附近真漂亮", "I was nearby yesterday"]
        for text in current { precondition(CompanionNearbySearch.requestsCurrentLocation(text), text) }
        for text in other { precondition(!CompanionNearbySearch.requestsCurrentLocation(text), text) }

        let directionsWithNearbyDestination = "How do I get to a nearby park starting downtown?"
        precondition(!CompanionNearbySearch.requestsCurrentLocation(directionsWithNearbyDestination), directionsWithNearbyDestination)
        let namedOrigins = [
            "How do I get to Tokyo Station starting downtown?",
            "How can I get to Tokyo Station leaving Ueno?",
        ]
        for text in namedOrigins { precondition(!CompanionNearbySearch.allowsLocationRequestTool(text), text) }
        precondition(CompanionNearbySearch.allowsLocationRequestTool("How do I get to Tokyo Station?"))
        precondition(CompanionNearbySearch.requestsTurnLocation("How do I get to a nearby park from here?"))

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
        let original = "附近有什么适合一个人吃饭的地方？人均 80 元以内，最好走路 15 分钟能到。"
        precondition(CompanionNearbySearch.requestsCurrentLocation(original))
        let dinner = CompanionNearbySearch.Constraints(original)
        precondition(dinner.budgetCNY == 80 && dinner.soloDining && dinner.walkingMinutes == 15 && dinner.venue == .restaurant)
        let revision = "改成找适合办公的咖啡馆，预算不变"
        precondition(CompanionNearbySearch.Request.isRevision(revision))
        let work = CompanionNearbySearch.Constraints(original, amendments: [revision])
        precondition(work.workFriendly && work.budgetCNY == 80 && work.walkingMinutes == 15 && work.venue == .cafe && !work.soloDining)
        let mapTags = ["source": "mapkit", "amenity": "restaurant"]
        let mapListing = CompanionNearbySearch.VenueEvidence(tags: mapTags)
        precondition(mapListing == nil)
        let solo = CompanionNearbySearch.Constraints("附近有什么适合一个人吃饭的地方？")
        let cafe = CompanionNearbySearch.Constraints("附近找适合办公的咖啡馆")
        precondition(solo.venueMatch(mapListing, opening: nil) == .unverifiedSuitability)
        precondition(cafe.venueMatch(mapListing, opening: nil) == .unverifiedSuitability)
        precondition(dinner.venueMatch(mapListing, opening: nil) == .excluded)
        let confirmedWork = CompanionNearbySearch.Constraints("附近找已核实适合办公的咖啡馆")
        precondition(confirmedWork.venueMatch(mapListing, opening: nil) == .excluded)
        let confirmedSolo = CompanionNearbySearch.Constraints("Only show nearby restaurants confirmed suitable for solo dining")
        precondition(confirmedSolo.venueMatch(mapListing, opening: nil) == .excluded)
        let openCafe = CompanionNearbySearch.Constraints("附近找适合办公的咖啡馆，必须现在营业")
        precondition(!openCafe.requiresVerifiedSuitability)
        precondition(openCafe.venueMatch(mapListing, opening: nil) == .excluded)
        let knownUnsuitable = CompanionNearbySearch.VenueEvidence(tags: ["condition_source": "Map listing", "solo_friendly": "no"])
        precondition(solo.venueMatch(knownUnsuitable, opening: nil) == .excluded)
        let confirmedWorkRevised = CompanionNearbySearch.Constraints("附近找已核实适合一个人吃饭的餐厅", amendments: [revision])
        precondition(confirmedWorkRevised.venueMatch(mapListing, opening: nil) == .unverifiedSuitability)
        precondition(CompanionNearbySearch.Request.namedArea(in: "就在静安寺附近找") == "静安寺")
        precondition(CompanionNearbySearch.Request.namedArea(in: "near me") == nil)
        precondition(CompanionNearbySearch.Request.isCancellation("取消！"))
        let stored = CompanionNearbySearch.Request(state: .manual, amendments: [revision], manualArea: "静安寺")
        let data = try JSONEncoder().encode(stored)
        let restored = try JSONDecoder().decode(CompanionNearbySearch.Request.self, from: data)
        precondition(restored == stored)

        let conditions = CompanionNearbySearch.Constraints("附近找人均 60 元以内、现在营业、有素食选项的餐厅")
        let now = Date()
        let verified = CompanionNearbySearch.VenueEvidence(tags: [
            "condition_source": "Map listing", "open_now": "yes", "diet:vegetarian": "yes", "price_per_person_cny": "60",
        ])
        precondition(conditions.venueMatch(verified, opening: verified?.opening(at: now)) == .verified)
        let expensive = CompanionNearbySearch.VenueEvidence(tags: [
            "condition_source": "Map listing", "open_now": "yes", "diet:vegetarian": "yes", "price_per_person_cny_max": "61",
        ])
        precondition(conditions.venueMatch(expensive, opening: expensive?.opening(at: now)) == .excluded)
        let closed = CompanionNearbySearch.VenueEvidence(tags: [
            "condition_source": "Map listing", "open_now": "yes", "diet:vegetarian": "yes", "price_per_person_cny": "40",
            "merchant_opening_source": "Restaurant announcement", "merchant_open_now": "no",
            "opening_verified_at": now.addingTimeInterval(-600).ISO8601Format(),
            "merchant_opening_verified_at": now.addingTimeInterval(-300).ISO8601Format(),
        ])
        let opening = closed?.opening(at: now)
        precondition(opening?.status == .no && opening?.noticeTakesPriority == true)
        precondition(conditions.venueMatch(closed, opening: opening) == .excluded)
        print("Companion nearby intent, continuation, and venue evidence contracts passed")
    }
}
