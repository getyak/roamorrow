import Foundation

@main struct CompanionNearbyHostChecks {
    static func main() throws {
        // Intent and suitability decisions live in the Agent. The device owns
        // explicit refusals, location precision, and the evidence supplied to it.
        for text in ["不用我的定位", "请勿读取我的位置", "Don't use my current location", "not from here"] {
            precondition(CompanionNearbySearch.declinesLocation(text), text)
        }
        precondition(!CompanionNearbySearch.declinesLocation("Find food near me"))
        let now = Date()
        let fix = CompanionNearbySearch.Fix(latitude: 31, longitude: 121, expiresAt: now.addingTimeInterval(60),
                                            isApproximate: true, horizontalAccuracy: 1250.5)
        precondition(fix.isFresh(at: now) && !fix.isFresh(at: fix.expiresAt))
        precondition(fix.minimumSearchRadius == 1251)
        let label = CompanionNearbySearch.areaLabel(region: "上海", city: "上海", district: "静安区",
            street: "南京西路", landmark: "静安寺", approximate: true, locale: Locale(identifier: "zh"))
        precondition(label == "上海")

        let raw = #"{"query":"restaurants","radius_meters":100000,"progressive":true,"categories":["food"]}"#
        let json = try JSONSerialization.jsonObject(with: Data(CompanionNearbySearch.boundedArguments(raw)!.utf8)) as? [String: Any]
        precondition(json?["radius_meters"] as? Int == 5_000)
        precondition(json?["progressive"] as? Bool == false)
        precondition(json?["latitude"] == nil && json?["longitude"] == nil)
        precondition(CompanionNearbySearch.boundedArguments(#"{"query":"food","latitude":20,"longitude":30}"#) == nil)
        precondition(CompanionNearbySearch.boundedArguments(#"{"query":" ","radius_meters":2000}"#) == nil)
        for invalid in ["true", "1.5", "null"] {
            precondition(CompanionNearbySearch.boundedArguments(#"{"query":"food","radius_meters":\#(invalid)}"#) == nil)
        }
        let bounded = CompanionNearbySearch.boundedArguments(#"{"query":"food","radius_meters":50}"#,
                                                            minimumRadius: fix.minimumSearchRadius)!
        let approximate = try JSONSerialization.jsonObject(with: Data(bounded.utf8)) as? [String: Any]
        precondition(approximate?["radius_meters"] as? Int == 1251)
        let mapTags = ["source": "mapkit", "amenity": "restaurant"]
        let mapListing = CompanionNearbySearch.VenueEvidence(tags: mapTags)
        precondition(mapListing == nil)
        let knownUnsuitable = CompanionNearbySearch.VenueEvidence(tags: ["condition_source": "Map listing", "solo_friendly": "no"])
        precondition(knownUnsuitable?.soloFriendly == .no && knownUnsuitable?.workFriendly == .unknown)
        let revision = "改成找适合办公的咖啡馆，预算不变"
        let stored = CompanionNearbySearch.Request(state: .manual, amendments: [revision], manualArea: "静安寺")
        let data = try JSONEncoder().encode(stored)
        let restored = try JSONDecoder().decode(CompanionNearbySearch.Request.self, from: data)
        precondition(restored == stored)

        precondition(restored.state.isPending && !CompanionNearbySearch.Request.State.cancelled.isPending)
        precondition(!CompanionNearbySearch.Request.State.completed.isPending)
        let verified = CompanionNearbySearch.VenueEvidence(tags: [
            "condition_source": "Map listing", "open_now": "yes", "diet:vegetarian": "yes", "price_per_person_cny": "60",
        ])
        precondition(verified?.priceCNY == 60 && verified?.dietary["vegetarian"] == .yes && verified?.opening(at: now).status == .yes)
        let expensive = CompanionNearbySearch.VenueEvidence(tags: [
            "condition_source": "Map listing", "open_now": "yes", "diet:vegetarian": "yes", "price_per_person_cny_max": "61",
        ])
        precondition(expensive?.priceCNY == 61 && expensive?.priceSource == "Map listing")
        let closed = CompanionNearbySearch.VenueEvidence(tags: [
            "condition_source": "Map listing", "open_now": "yes", "diet:vegetarian": "yes", "price_per_person_cny": "40",
            "merchant_opening_source": "Restaurant announcement", "merchant_open_now": "no",
            "opening_verified_at": now.addingTimeInterval(-600).ISO8601Format(),
            "merchant_opening_verified_at": now.addingTimeInterval(-300).ISO8601Format(),
        ])
        let opening = closed?.opening(at: now)
        precondition(opening?.status == .no && opening?.noticeTakesPriority == true)
        precondition(opening?.conflictingSource == "Restaurant announcement")
        print("Companion nearby privacy, continuation, and venue evidence contracts passed")
    }
}
