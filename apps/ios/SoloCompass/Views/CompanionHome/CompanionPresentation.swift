import CoreLocation
import SwiftUI

/// One presenter owns both map tasks and conversation tasks.
enum CompanionHomePresentation: Identifiable {
    case people, journey, settings, addMedia, identity, signIn, savedChats
    case footprintJournal, footprintSetup
    case street(FriendStreet.Card)
    case reminder(UUID)
    case editInvite(CompanionHomeInvite)
    case research(TravelResearchReference)
    case media(CompanionMediaAttachment)
    case sources(CompanionHomeEntry)
    case place(Experience, distance: String?)
    case cities(MapViewModel, onSelect: () -> Void)
    case checkDraft(String, String?)
    case checkTask(String)
    case checks
    case checkCompose
    case dailyBrief(DailyBriefPresentation)
    case routeDetail(Route)
    case calendarCoordination(CalendarCoordinationPresentation)

    var id: String {
        switch self {
        case .checkDraft: return "checkDraft"
        case .checkTask: return "checkTask"
        case .checks: return "checks"
        case .checkCompose: return "checkCompose"
        case .addMedia: return "addMedia"
        case .media(let attachment): return "media-\(attachment.id)"
        case .people: return "people"
        case .editInvite(let invite): return "edit-invite-\(invite.id)"
        case .research(let ref): return "research-\(ref.taskID)"
        case .journey: return "journey"
        case .street(let card): return "street-\(card.street)-\(card.sequence)"
        case .footprintJournal: return "footprintJournal"
        case .footprintSetup: return "footprintSetup"
        case .reminder(let id): return "reminder-\(id)"
        case .settings: return "settings"
        case .identity: return "identity"
        case .signIn: return "signIn"
        case .savedChats: return "savedChats"
        case .sources(let entry): return "sources-\(entry.id)"
        case .place(let place, _): return "place-\(place.id)"
        case .cities: return "cities"
        case .dailyBrief(let presentation): return "dailyBrief-\(presentation.id)"
        case .routeDetail(let route): return "route-\(route.id.rawValue)"
        case .calendarCoordination(let presentation): return presentation.id
        }
    }

    /// These sheets can own an invitation or a nested editor. Defer
    /// notifications until the owning sheet has finished dismissing.
    static func acceptsIncomingLink(sheet: Self?, isPresented: Bool) -> Bool {
        guard let sheet else { return !isPresented }
        switch sheet {
        case .editInvite, .research, .journey, .street, .reminder, .place, .calendarCoordination: return false
        default: return true
        }
    }

    var isMapTask: Bool {
        switch self {
        case .place, .cities: return true
        default: return false
        }
    }
}

/// Only one notification can own the presenter at a time. Other requests
/// stay in NotificationService until the current destination has closed.
enum CompanionIncomingLink: Equatable {
    case calendar(String)
    case deepLink(NotificationService.DeepLink)
    case reminder(NotificationService.CompanionReminderTap)

    static func next(sheet: CompanionHomePresentation?, isPresented: Bool,
                     calendarID: String?, deepLink: NotificationService.DeepLink?,
                     reminder: NotificationService.CompanionReminderTap?) -> Self? {
        guard CompanionHomePresentation.acceptsIncomingLink(sheet: sheet, isPresented: isPresented) else { return nil }
        if let calendarID { return .calendar(calendarID) }
        if let deepLink { return .deepLink(deepLink) }
        if let reminder, sheet == nil, !isPresented { return .reminder(reminder) }
        return nil
    }
}
