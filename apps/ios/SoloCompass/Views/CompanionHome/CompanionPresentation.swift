import CoreLocation
import SwiftUI

/// One presenter owns both map tasks and conversation tasks.
enum CompanionHomePresentation: Identifiable {
    case people, journey, settings, addMedia, identity, signIn, savedChats
    case media(CompanionMediaAttachment)
    case sources(CompanionHomeEntry)
    case place(Experience, distanceOrigin: CLLocationCoordinate2D?, usesGPS: Bool)
    case cities(MapViewModel, onSelect: () -> Void)
    case dailyBrief(DailyBriefPresentation)
    case routeDetail(Route)
    case calendarCoordination(CalendarCoordinationPresentation)
    #if targetEnvironment(macCatalyst)
    case localAgents
    #endif

    var id: String {
        switch self {
        case .addMedia: return "addMedia"
        case .media(let attachment): return "media-\(attachment.id)"
        case .people: return "people"
        case .journey: return "journey"
        case .settings: return "settings"
        case .identity: return "identity"
        case .signIn: return "signIn"
        case .savedChats: return "savedChats"
        case .sources(let entry): return "sources-\(entry.id)"
        case .place(let place, _, _): return "place-\(place.id)"
        case .cities: return "cities"
        case .dailyBrief(let presentation): return "dailyBrief-\(presentation.id)"
        case .routeDetail(let route): return "route-\(route.id.rawValue)"
        case .calendarCoordination(let presentation): return presentation.id
        #if targetEnvironment(macCatalyst)
        case .localAgents: return "localAgents"
        #endif
        }
    }

    var isMapTask: Bool {
        switch self {
        case .place, .cities: return true
        default: return false
        }
    }
}
