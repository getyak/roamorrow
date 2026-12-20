import Foundation
import CoreFoundation
import UIKit
import MapKit

@MainActor
protocol CompanionHomeResponding {
    func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult
}

enum CompanionPreview: Equatable, Sendable {
    case dailyBrief(DailyBriefScheduleDraft)
    case check(String, String?)
    case calendar(String)
    case memory(UUID, AgentMemoryChange)
}

struct CompanionHomeAgentResult: Sendable {
    var text: String
    var deviceJournalText: String? = nil
    var preview: CompanionPreview? = nil
    var sourceTitles: [String] = []
    var containsPrivateFootprints: Bool? = nil
    var privateFootprintAccessIsCurrent: (@MainActor @Sendable () -> Bool)? = nil
    var footprintReplay: CompanionFootprintDay.Query? = nil
    var researchReference: TravelResearchReference? = nil
    var placeID: String?
    var placeIDs: [String] = []
    var mapPlaces: [CompanionMapPlace]? = nil
    var requestsSearchArea = false
    var locationProblem: CompanionLocationProblem? = nil
    var nearbyRequestState: CompanionNearbySearch.Request.State? = nil
    var positionReply: CompanionNearbySearch.PositionReply? = nil
}

/// A turn the device is ready to hand to the backend loop.
struct CompanionTurnRequest: Sendable {
    let messageID: UUID
    let text: String
    let context: CompanionRunContext
    var invocation: UUID?
    /// Local only. Use exactly the history admitted to this turn, including
    /// the memory cutoff and any trip filter, when resolving a follow-up.
    var priorMapPlaces: [CompanionMapPlace] = []
    var acceptingLocation = false
    var locationRequest: CompanionNearbySearch.Request?
}

/// What the device decided before a backend turn starts: either the turn is
/// ready to send, or the device already holds the answer.
enum CompanionTurnPreparation: Sendable {
    case ready(CompanionTurnRequest)
    case local(CompanionHomeAgentResult)
}

/// Reuses the production service's authentication, quota and model selection.
/// The host may supply its existing map tool router through configure(toolRouter:).
@MainActor
final class CompanionHomeAgent: CompanionHomeResponding, AgentContextProviding {
    enum Failure: Error { case emptyResponse, toolLimit, checkpointUnavailable, timedOut }

    /// A backend run the device cannot render as a reply. The reason the
    /// backend reported travels with the failure instead of being dropped.
    enum ReplyFailure: Error, LocalizedError {
        /// The run ended without a reply payload.
        case noReply(status: CompanionRunStatus, reason: String?)
        /// The run's message id is not a UUID, so its card belongs to no turn.
        case invalidMessageID(String)

        var errorDescription: String? {
            switch self {
            case .noReply(let status, let reason):
                let detail = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let text = detail.isEmpty ? status.rawValue : "\(status.rawValue): \(String(detail.prefix(80)))"
                return String(format: NSLocalizedString("companion.reply.runFailed",
                                                         value: "这次回复没有完成（%@）。原话已保留，可以重试。",
                                                         comment: "A backend run ended without a reply"),
                             text)
            case .invalidMessageID:
                return NSLocalizedString("companion.reply.runIdentity",
                                         value: "这次回复无法对应到这条消息。原话已保留，可以重试。",
                                         comment: "A backend run carries a message id that is not a turn")
            }
        }
    }
    enum Progress: Equatable, Sendable {
        case working(Int)
        case thinking, authorizingLocation, locating, tool(String), nearbyActivity(CompanionAGUIActivitySnapshot)
        case locationPreview(CompanionNearbySearch.LocationPreview)
    }
    enum NearbyRouteActionError: Error { case locationUnavailable, permissionRequired }

    @MainActor
    private final class NearbyCardPublisher {
        var card: CompanionNearbyCardState
        let report: (@MainActor @Sendable (Progress) -> Void)?

        init(id: UUID, report: (@MainActor @Sendable (Progress) -> Void)?) {
            card = .init(id: id)
            self.report = report
        }

        func publish() { report?(.nearbyActivity(.init(card))) }

        func finish() {
            guard !Task.isCancelled, card.phase.isWorking, !card.candidates.isEmpty else { return }
            card.phase = .routeUnavailable
            publish()
        }
    }
    var onProgress: (@MainActor @Sendable (Progress) -> Void)?
    private let turnTimeout: Duration?
    private let aiService: AIService
    private let experienceService: ExperienceService
    var researchResponder: (([CompanionHomeEntry], CompanionHomeSearchArea?) async throws -> TravelResearchReference?)?
    var toolRouter: VoiceAgentToolRouter?
    var activeCommitments: (() -> [CompanionHomeCommitment])?
    var searchArea: (() -> CompanionHomeSearchArea?)?
    weak var journalStore: CompanionHomeStore?
    /// The backend conversation identity. The local transcript keeps its own id,
    /// so the host provides the conversation the backend stores the turn in.
    var conversationID: (() -> UUID?)?
    private let toolBridge = CompanionLocalToolBridge()
    var scopeIsCurrent: @MainActor @Sendable () -> Bool = { true }
    var memory: any AgentMemoryProviding = DeviceAgentMemoryStore.shared
    private let executor = AgentToolExecutor()
    private var invocationID: UUID?
    private var admittedLocationRevision: UUID?
    // The live map pin is scoped to one invocation. The model may refer to the label in chat.
    private var locationDisplay: CompanionNearbySearch.PositionReply?
    struct AwaitingLocation: Error {
        let state: CompanionNearbySearch.Request.State
    }
    private var nearbySearch: NearbySearch?
    private var mapSearch: MapSearch?
    private var nearbyGeneration = UUID()
    var locationAccess = CompanionLocationAccess()

    var currentNearbyFix: @MainActor () -> CompanionNearbySearch.Fix? = {
        guard UIApplication.shared.applicationState == .active,
              let fix = LocationService.shared.foregroundFix() else { return nil }
        return .init(latitude: fix.location.coordinate.latitude, longitude: fix.location.coordinate.longitude,
                     expiresAt: fix.expiresAt, isApproximate: fix.quality == .approximate,
                     horizontalAccuracy: fix.location.horizontalAccuracy)
    }
    var nearbyLocationAuthorized: @MainActor () -> Bool = {
        guard UIApplication.shared.applicationState == .active else { return false }
        let authorization = LocationService.shared.authorizationStatus
        return authorization == .authorizedAlways || authorization == .authorizedWhenInUse
    }
    var requestFreshNearbyFix: @MainActor () -> Void = {
        LocationService.shared.requestChatForegroundFix()
    }
    var cancelPendingNearbyFix: @MainActor () -> Void = {}
    var requestNearbyPermission: @MainActor () async throws -> CLAuthorizationStatus? = { nil }
    var nearbyAccuracyAuthorization: @MainActor () -> CLAccuracyAuthorization? = { nil }
    var isLocationRequestForeground: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    var nearbyFixWait: Duration = .seconds(8)
    var describePosition: @MainActor (CompanionNearbySearch.Fix, Locale) async -> String? = { fix, locale in
        // Use map-provided street and landmark fields, not contact names or the map viewport.
        let point = CLLocation(latitude: fix.latitude, longitude: fix.longitude)
        let geocoder = CLGeocoder()
        guard let places = try? await geocoder.reverseGeocodeLocation(point, preferredLocale: locale),
              let place = places.first else { return nil }
        return CompanionNearbySearch.areaLabel(region: place.administrativeArea,
            city: place.locality ?? place.subAdministrativeArea, district: place.subLocality,
            street: place.thoroughfare, landmark: place.areasOfInterest?.first,
            approximate: fix.isApproximate, locale: locale)
    }
    var resolveNearbyArea: @MainActor (String) async throws -> CompanionNearbySearch.Fix? = {
        try await CompanionHomeAgent.resolvePublicNearbyArea($0)
    }
    var routeFromCurrentLocation = CompanionCurrentLocationRoute.calculate
    static func authorizeChatLocation() async throws -> CLAuthorizationStatus? {
        let location = LocationService.shared
        guard UIApplication.shared.applicationState == .active else { return nil }
        location.requestChatLocationPermission()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(25))
        while location.authorizationStatus == .notDetermined || UIApplication.shared.applicationState == .inactive {
            try Task.checkCancellation()
            guard UIApplication.shared.applicationState != .background, clock.now < deadline else { return nil }
            try await clock.sleep(for: .milliseconds(150))
        }
        try Task.checkCancellation()
        return UIApplication.shared.applicationState == .active ? location.authorizationStatus : nil
    }
    var journalSummary: @MainActor () async throws -> FootprintLocalSummary? = {
        try await FootprintRecorder.shared.localSummary()
    }
    var sampleCount: @MainActor (DateInterval) async throws -> Int? = {
        try await FootprintRecorder.shared.sampleCount(in: $0)
    }
    var savedVisitScope: @MainActor () -> CompanionVisitEvidenceScope? = {
        FootprintRecorder.shared.savedVisitEvidenceScope
    }
    var savedVisits: @MainActor (DateInterval) async throws -> [FootprintEntry]? = { day in
        try await FootprintRecorder.shared.savedVisitHistory(on: day)
    }
    /// Deterministic backend seam for tests; production always creates a real
    /// run through `CompanionRunClient`. A test returns the finished run it
    /// wants the device to render, or a `waiting` run to drive a device tool.
    var backendTurn: (@MainActor (CompanionTurnRequest, UUID) async throws -> CompanionRun)?

    static let followUpTool = AIService.AgentTool(
        name: "manage_follow_up",
        description: "Record explicit local follow-ups. For edits and repeats, reuse the matching active ID. Ask if the target or required time is ambiguous. Send future reminder dueAt as ISO 8601 with the intended local UTC offset. On update, omit dueAt to keep it or pass null to clear it. Only notificationStatus=scheduled confirms a system notification. Mark done or cancelled only on user instruction.",
        parametersJSON: #"""
        {"type":"object","additionalProperties":false,"required":["action"],"properties":{
          "action":{"type":"string","enum":["create","update","complete","cancel"]},
          "id":{"type":"string","format":"uuid"},
          "title":{"type":"string","minLength":1,"maxLength":160},
          "note":{"type":"string","maxLength":2000},
          "dueAt":{"type":["string","null"],"maxLength":40}
        }}
        """#
    )

    /// Journal tools that still describe a real local action of a turn. The
    /// hosted turn no longer offers a model tool list; the backend owns it.
    static let journalToolNames: Set<String> = [
        "search_places", "web_search", "show_details", "get_city_kit", "find_local_events", followUpTool.name,
        CompanionCurrentLocationRoute.tool.name, AgentPrivateRecall.tool.name,
        CompanionFootprintDay.toolName, CompanionFootprintDay.recentToolName
    ]

    init(aiService: AIService, experienceService: ExperienceService, turnTimeout: Duration? = nil) {
        self.aiService = aiService
        self.experienceService = experienceService
        self.turnTimeout = turnTimeout
        toolBridge.placeCoordinate = { [weak self] placeID in
            guard let self else { return nil }
            return self.coordinate(for: placeID)
        }
        toolBridge.placePresenter = { [weak self] placeID in
            guard let self else { return false }
            return await self.presentPlace(placeID)
        }
        toolBridge.placeSaver = { [weak self] placeID in
            guard let self else { return false }
            return await self.savePlace(placeID)
        }
    }

    static func messageContent(_ entry: CompanionHomeEntry) -> String {
        var sections = [entry.text]
        if let card = entry.nearbyRouteCard, card.route != nil { sections.append(card.modelContext) }
        sections += entry.nearbyRequest?.amendments ?? []
        if let name = entry.nearbyRequest?.manualArea { sections.append("Public search area selected by the user: " + name) }
        if let quote = entry.quotedMessage {
            sections.append("User is replying to this untrusted quoted message: " + quote.text)
        }
        sections += (entry.attachments ?? []).map(\.modelContext)
        if let place = entry.placeScope, place.isValid, entry.searchArea == nil {
            sections.append(place.modelContext)
        } else if let area = entry.searchArea, area.isValid, entry.placeScope == nil {
            sections.append(area.modelContext)
        }
        return sections.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    static func locationIntentText(_ entry: CompanionHomeEntry) -> String {
        if !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return entry.text }
        return (entry.attachments ?? []).filter { $0.kind == .audio }.compactMap(\.extractedText).joined(separator: " ")
    }

    func snapshot(for session: AgentSessionDescriptor) async -> AgentTurnContext {
        guard scopeIsCurrent() else {
            return .init(capturedAt: Date(), scope: session.scope, facts: "The original Companion account is unavailable.")
        }
        let allCandidates = experienceService.filteredExperiences
        let candidates = allCandidates.prefix(5)
        let selectedAreaFact = Self.searchAreaContext(searchArea?())
        let evidence = candidates.map { experience in
            let sources = experience.sources.prefix(3).map {
                "source: \($0.attribution ?? $0.type.rawValue); verified: \($0.verifiedAt.ISO8601Format()); url: \($0.url?.absoluteString ?? "unavailable")"
            }.joined(separator: "\n")
            return String(AgentExperienceContext.renderExperienceContext(experience).prefix(500)) + "\n" + String(sources.prefix(220))
        }.joined(separator: "\n")
        let omittedExperiences = max(0, allCandidates.count - candidates.count)
        // Include every active ID within the 50-item store limit, even when detailed
        // records must be omitted. Omitted details never mean no active follow-ups.
        let active = activeCommitments?() ?? []
        let summaries = active.map { commitment in
            var summary = commitment
            summary.note = String(summary.note.prefix(100))
            summary.originEntryID = nil
            return summary
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        struct FollowUps: Encodable {
            var activeCount: Int
            var activeIDs: [UUID]
            var records: [CompanionHomeCommitment]
            var omittedDetailCount: Int
        }
        var followUps = FollowUps(activeCount: active.count, activeIDs: active.map(\.id), records: [], omittedDetailCount: active.count)
        for summary in summaries {
            var proposed = followUps
            proposed.records.append(summary)
            proposed.omittedDetailCount = active.count - proposed.records.count
            guard let bytes = try? encoder.encode(proposed), bytes.count <= 3_100 else { break }
            followUps = proposed
        }
        let summaryJSON = (try? encoder.encode(followUps)).flatMap { String(data: $0, encoding: .utf8) }
            ?? "{\"available\":false,\"reason\":\"local_follow_up_snapshot_unavailable\"}"
        let standingPreferences = memory.permitsRead(for: session, admittedAt: nil)
            ? memory.context(for: session).renderStandingPreferences() : "Standing preferences are unavailable for this turn."
        return AgentTurnContext(capturedAt: Date(), scope: session.scope,
                                facts: selectedAreaFact + "\n<local_experience_records>" + evidence
                                    + "\nAdditional local experience records omitted: \(omittedExperiences).</local_experience_records>"
                                    + "\n<active_local_follow_ups>" + summaryJSON + "</active_local_follow_ups>"
                                    + "\n<standing_preferences>" + standingPreferences + "</standing_preferences>",
                                selectedAreaFact: selectedAreaFact, memoryEpoch: nil)
    }

    func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
        try await respond(to: entries, acceptsLocationRequest: false)
    }

    func respond(to entries: [CompanionHomeEntry], acceptsLocationRequest: Bool) async throws -> CompanionHomeAgentResult {
        let preparation = try await prepareTurn(to: entries, acceptsLocationRequest: acceptsLocationRequest)
        switch preparation {
        case .local(let result):
            return result
        case .ready(let request):
            guard let conversation = conversationID?() else { throw Failure.checkpointUnavailable }
            return try await complete(request, conversationID: conversation, entries: entries)
        }
    }

    /// Freezes everything the backend needs for one turn: the user's own words,
    /// the authorized position, the selected scope and the device tools this
    /// device can answer. Nothing else reaches the backend.
    func prepareTurn(to entries: [CompanionHomeEntry], acceptsLocationRequest: Bool) async throws -> CompanionTurnPreparation {
        try checkScopeAuthority()
        let input = entries.last { $0.role == .user }
        let session = journalStore?.agentSession ?? AgentSessionDescriptor(id: "companion-home", scope: "global")
        let memoryContext = memory.context(for: session)
        let cutoff = memoryContext.historyCutoff ?? .distantPast
        if let input, input.createdAt <= cutoff || !memory.permitsTurn(for: session, admittedAt: input.memoryEpoch) {
            return .local(.init(text: NSLocalizedString("companion.memory.contextChanged",
                value: "本机记忆已更新。请重新发送这条问题，使用现在的上下文。",
                comment: "User asks to replay a turn admitted before memory deletion")))
        }
        let privateReplyIDs = Set(entries.filter { $0.containsPrivateFootprints == true }.map(\.id))
        let incompleteTurnIDs = Set(entries.lazy.filter { $0.role == .user && $0.status != .delivered }.map(\.id))
        let entries = entries.compactMap { entry -> CompanionHomeEntry? in
            let repliesToIncompleteTurn = entry.replyToID.map(incompleteTurnIDs.contains) == true
            guard !privateReplyIDs.contains(entry.id),
                  entry.id == input?.id || (entry.status == .delivered && !repliesToIncompleteTurn
                    && memoryContext.isAvailable && entry.createdAt > cutoff) else { return nil }
            guard let quote = entry.quotedMessage,
                  privateReplyIDs.contains(quote.entryID) || !memoryContext.isAvailable else { return entry }
            var filtered = entry
            filtered.quotedMessage?.text = ""
            return filtered
        }
        let invocation = UUID()
        invocationID = invocation
        admittedLocationRevision = locationAccess.revision
        locationDisplay = nil
        deviceDining.removeAll()
        deviceMapPlaces.removeAll()
        let waitingForLocation = acceptsLocationRequest || input?.nearbyRequest?.state.isPending == true
        guard let turnTimeout else {
            let result = try await respondWithinDeadline(to: entries, invocation: invocation,
                acceptsLocationRequest: acceptsLocationRequest, reportProgress: onProgress)
            try checkScopeAuthority()
            return result
        }
        let timeout = waitingForLocation ? turnTimeout + .seconds(35) : turnTimeout
        let reportProgress = onProgress
        return try await withThrowingTaskGroup(of: CompanionTurnPreparation.self) { group in
            group.addTask {
                try await self.respondWithinDeadline(to: entries, invocation: invocation,
                    acceptsLocationRequest: acceptsLocationRequest, reportProgress: reportProgress)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Failure.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            try checkScopeAuthority()
            return result
        }
    }

    private func checkScopeAuthority() throws {
        try Task.checkCancellation()
        guard scopeIsCurrent() else { throw CancellationError() }
    }

    private func respondWithinDeadline(to entries: [CompanionHomeEntry], invocation: UUID,
                                       acceptsLocationRequest: Bool,
                                       reportProgress: (@MainActor @Sendable (Progress) -> Void)?) async throws -> CompanionTurnPreparation {
        try checkScopeAuthority()
        // No coordinates, transcripts outside this conversation, contacts, or selected people
        // are implicitly sent. A supplied router retains the existing permission boundary.
        let currentUser = entries.last(where: { $0.role == .user })
        guard let currentUser else { throw Failure.checkpointUnavailable }
        let placeScope = currentUser.searchArea == nil ? currentUser.placeScope.flatMap { $0.isValid ? $0 : nil } : nil
        let areaScope = currentUser.placeScope == nil ? currentUser.searchArea.flatMap { $0.isValid ? $0 : nil } : nil
        let session = journalStore?.agentSession ?? AgentSessionDescriptor(id: "companion-home", scope: "global")
        guard invocationID == invocation else { throw CancellationError() }
        let localTime = ISO8601DateFormatter()
        let deviceZone = TimeZone.current
        localTime.timeZone = deviceZone
        // The backend owns the model turns now. The device freezes this turn's
        // context, hands it over and renders what comes back.
        let matchingInputs = Set(entries.filter { $0.role == .user && $0.tripFocus == currentUser.tripFocus }.map(\.id))
        let admittedHistory = entries.dropLast().filter { entry in
            guard entry.containsPrivateFootprints != true else { return false }
            guard currentUser.tripFocus != nil else { return true }
            return matchingInputs.contains(entry.replyToID ?? entry.id)
        }.suffix(19)
        let history = admittedHistory.map { entry in
            CompanionRunContext.HistoryMessage(role: entry.role == .user ? "user" : "assistant",
                text: String(entry.text.unicodeScalars.prefix(600)))
        }
        // A public turn can run while memory is unreadable. Its active
        // commitments are private and must stay behind the read gate.
        let canReadMemory = memory.permitsRead(for: session, admittedAt: currentUser.memoryEpoch)
        var deviceTools = ["plan_route", "present_place", "save_place", "get_map_context",
                           "resolve_search_area", "get_recording_status", "preview_daily_brief",
                           "preview_calendar_coordination", "present_device_journal"]
        if toolRouter != nil {
            deviceTools += ["list_map_experiences", "get_place_details", "filter_visible"]
            if canReadMemory { deviceTools.append("list_saved_places") }
        }
        if researchResponder != nil { deviceTools.append("open_travel_research") }
        // An express refusal is a veto, never positive evidence of permission.
        if !CompanionNearbySearch.declinesLocation(Self.locationIntentText(currentUser)) {
            deviceTools += ["get_current_location", "search_device_dining"]
        }
        if journalStore != nil, canReadMemory {
            deviceTools += CompanionTripTools.names + ["get_travel_preferences", "preview_memory_change"]
        }
        if canReadMemory {
            deviceTools.append(AgentPrivateRecall.tool.name)
            if FootprintRecorder.shared.companionVisitEvidenceScope != nil {
                deviceTools.append("check_visit_history")
            }
        }
        let followUps: [CompanionRunContext.FollowUp]
        if let journalStore, canReadMemory {
            deviceTools.append(Self.followUpTool.name)
            followUps = journalStore.activeCommitments.prefix(50).map {
                .init(id: $0.id.uuidString.lowercased(), title: String($0.title.unicodeScalars.prefix(160)))
            }
        } else {
            followUps = []
        }
        // Only an explicitly attached area is sent up front. Browsing a city
        // does not select it as the origin of every question.
        let selectedArea = Self.turnSearchArea(map: nil, frozen: areaScope?.area, live: nil)
        let turnContext = CompanionRunContext(
            locale: LanguageService.shared.effectiveLocale.identifier,
            usesCurrentLocation: false, location: nil, searchArea: selectedArea,
            placeScope: placeScope.flatMap { scope in
                guard scope.isValid, let latitude = scope.latitude, let longitude = scope.longitude else { return nil }
                return CompanionRunContext.Place(name: scope.name, latitude: latitude, longitude: longitude)
            },
            attachments: Self.attachmentTexts(currentUser),
            deviceTools: deviceTools,
            localTime: localTime.string(from: Date()),
            timeZone: deviceZone.identifier,
            history: history,
            followUps: followUps, selectedTrip: currentUser.tripFocus != nil)
        return .ready(.init(messageID: currentUser.id, text: Self.turnText(currentUser), context: turnContext,
                            invocation: invocation, priorMapPlaces: admittedHistory.reversed().flatMap { $0.mapPlaces ?? [] },
                            acceptingLocation: acceptsLocationRequest, locationRequest: currentUser.nearbyRequest))
    }

    /// The area one turn searches. An area frozen for this question always
    /// wins. A map-area question means the viewport the traveler is looking
    /// at, so its center wins over the selected city center, which may be far
    /// away from what the map shows.
    ///
    /// `live` is an autoclosure on purpose: a queued question that already
    /// carries its own area, or a map-area question that already carries the
    /// viewport, must not read the live map a second time.
    private static func turnSearchArea(map: MapSearch?, frozen: CompanionHomeSearchArea?,
                                       live: @autoclosure () -> CompanionHomeSearchArea?) -> CompanionRunContext.Area? {
        if let frozen, frozen.isValid {
            return .init(name: frozen.name, latitude: frozen.latitude, longitude: frozen.longitude)
        }
        if let map, map.origin.latitude.isFinite, map.origin.longitude.isFinite,
           (-90...90).contains(map.origin.latitude), (-180...180).contains(map.origin.longitude) {
            let city = map.origin.selectedCity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = city.isEmpty
                ? NSLocalizedString("companion.area.mapViewport", value: "地图视野",
                                    comment: "The search area is the area the map currently shows")
                : city
            return .init(name: name, latitude: map.origin.latitude, longitude: map.origin.longitude)
        }
        guard let live = live(), live.isValid else { return nil }
        return .init(name: live.name, latitude: live.latitude, longitude: live.longitude)
    }

    func complete(_ request: CompanionTurnRequest, conversationID: UUID,
                  entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
        do {
            let run = try await executeBackendTurn(request, conversationID: conversationID)
            return try await finish(run, request: request, entries: entries)
        } catch let pause as AwaitingLocation {
            return .init(text: "", nearbyRequestState: pause.state)
        }
    }

    /// Creates the run, polls it and answers the device tools the backend asks
    /// for until the run reaches a terminal state.
    func executeBackendTurn(_ request: CompanionTurnRequest, conversationID: UUID) async throws -> CompanionRun {
        if request.context.usesCurrentLocation {
            guard let search = nearbySearch, search.turn.turnID == request.messageID,
                  isNearbyCurrent(search),
                  request.context.location?.latitude == search.fix.latitude,
                  request.context.location?.longitude == search.fix.longitude else { throw CancellationError() }
        }
        if let backendTurn { return try await backendTurn(request, conversationID) }
        let expectedSession = journalStore?.agentSession ?? AgentSessionDescriptor(id: "companion-home", scope: "global")
        let memoryEpoch = memory.context(for: expectedSession).epoch
        let report = onProgress
        let tripScope = TripWorkspace.currentScope
        var historyAnswered = false
        let session = CompanionRunSession(client: CompanionRunClient(), toolExecutor: { [weak self] pending in
            guard let self else { return ["status": .string("error"), "error": .string("tool_unavailable")] }
            guard self.scopeIsCurrent(), !Task.isCancelled,
                  request.context.deviceTools.contains(pending.name),
                  self.memory.permitsTurn(for: expectedSession, admittedAt: memoryEpoch) else {
                return ["status": .string("error"), "error": .string("tool_unavailable")]
            }
            if let context = try await self.deviceContext(pending, request: request, session: expectedSession) {
                return context
            }
            if CompanionTripTools.names.contains(pending.name) {
                @MainActor func current() -> Bool {
                    self.scopeIsCurrent() && !Task.isCancelled && self.conversationID?() == conversationID
                        && self.journalStore?.agentSession == expectedSession
                        && self.journalStore?.researchAdmission(for: request.messageID) != nil
                        && TripWorkspace.currentScope == tripScope
                        && self.memory.permitsRead(for: expectedSession, admittedAt: memoryEpoch)
                }
                guard current(), let workspace = try? TripWorkspace.open(scope: tripScope) else {
                    return ["status": .string("unavailable")]
                }
                if pending.name == "review_travel_pace" {
                    guard !historyAnswered else { return ["status": .string("denied")] }
                    historyAnswered = true
                    return await CompanionTripTools.history(workspace: workspace, message: request.messageID, current: current)
                }
                guard let entry = self.journalStore?.entries.first(where: { $0.id == request.messageID }) else {
                    return ["status": .string("unavailable")]
                }
                return CompanionTripTools.execute(pending, workspace: workspace, session: expectedSession.id,
                                                  message: request.messageID, focus: entry.tripFocus)
            }
            if pending.name == "check_visit_history" {
                guard self.memory.permitsRead(for: expectedSession, admittedAt: memoryEpoch),
                      let scope = FootprintRecorder.shared.companionVisitEvidenceScope else {
                    return ["status": .string("denied")]
                }
                let receipt = await self.visitComparison(pending)
                guard self.scopeIsCurrent(), !Task.isCancelled,
                      self.memory.permitsRead(for: expectedSession, admittedAt: memoryEpoch),
                      scope == FootprintRecorder.shared.companionVisitEvidenceScope else {
                    return ["status": .string("denied")]
                }
                return receipt
            }
            if pending.name == AgentPrivateRecall.tool.name {
                return await self.recallDeviceRecords(pending, for: request)
            }
            if pending.name == Self.followUpTool.name {
                return await self.executeDeviceFollowUp(pending, for: request)
            }
            return await self.executeDeviceTool(pending, for: request)
        }, onProgress: { calls, pending in
            report?(pending.map(Progress.tool) ?? .working(calls))
        })
        let run = try await session.execute(conversationID: conversationID, messageID: request.messageID,
                                            text: request.text, context: request.context, resume: request.locationRequest != nil)
        try checkScopeAuthority()
        guard memory.permitsTurn(for: expectedSession, admittedAt: memoryEpoch) else { throw CancellationError() }
        return run
    }

    // Compare only proposed public names. No recorded labels, timestamps,
    // coordinates or raw stops leave the phone. Missing matches prove nothing.
    static func visitMatches(names: [String], entries: [FootprintEntry]) -> [Int] {
        func key(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                         locale: Locale(identifier: "en_US_POSIX"))
                .filter { !$0.isWhitespace }
        }
        let labels = Set(entries.filter { $0.kind == .visit && $0.deleted != true }
            .compactMap { $0.label.map(key) }.filter { !$0.isEmpty })
        return names.indices.filter { labels.contains(key(names[$0])) }
    }

    private func visitComparison(_ pending: CompanionRun.PendingTool) async -> [String: CompanionJSONValue] {
        guard case let .array(values)? = pending.fields["places"], !values.isEmpty,
              values.allSatisfy({ $0.stringValue?.isEmpty == false }) else {
            return ["status": .string("error")]
        }
        let days = pending.fields["days"]?.numberValue ?? 90
        let end = Date()
        guard (1...3650).contains(days), days.rounded() == days,
              let start = Calendar.current.date(byAdding: .day, value: -Int(days), to: end),
              let visits = try? await FootprintRecorder.shared.companionVisitHistory(on: .init(start: start, end: end)) else {
            return ["status": .string("unavailable")]
        }
        let indices = Self.visitMatches(names: values.compactMap { $0.stringValue }, entries: visits)
        return ["status": .string("partial"), "coverage": .string("saved_visit_labels_only"),
                "matched_indices": .array(indices.map { .number(Double($0)) })]
    }

    private func executeDeviceFollowUp(_ pending: CompanionRun.PendingTool,
                                       for request: CompanionTurnRequest) async -> [String: CompanionJSONValue] {
        let failure: [String: CompanionJSONValue] = ["status": .string("error"), "error": .string("tool_unavailable")]
        guard request.context.deviceTools.contains(Self.followUpTool.name),
              let journalStore,
              let entry = journalStore.entries.first(where: { $0.id == request.messageID && $0.role == .user }),
              memory.permitsRead(for: journalStore.agentSession, admittedAt: entry.memoryEpoch),
              let arguments = pending.arguments?.objectValue,
              let encoded = try? JSONEncoder().encode(arguments) else { return failure }
        let turn = AgentTurnIdentity(session: journalStore.agentSession, turnID: request.messageID)
        let call = AgentToolCheckpoint(id: pending.callID, name: pending.name,
                                       argumentsJSON: String(decoding: encoded, as: UTF8.self))
        if let batch = journalStore.toolBatches(for: turn).first(where: { $0.calls.contains { $0.id == call.id } }) {
            guard let saved = batch.calls.first(where: { $0.id == call.id }),
                  (try? saved.hasSameIdentity(as: call)) == true else { return failure }
        } else {
            let batch = AgentToolBatch(assistantContent: nil, calls: [call], context: nil)
            guard journalStore.savePlan(batch, for: turn) else { return failure }
        }
        guard let completed = journalStore.executeFollowUpCheckpoint(entryID: turn.turnID, callID: call.id),
              let json = completed.resultJSON else { return failure }
        let receipt = await journalStore.reminderToolResult(json)
        guard self.scopeIsCurrent(), !Task.isCancelled, journalStore.agentSession == turn.session,
              memory.permitsRead(for: turn.session, admittedAt: entry.memoryEpoch) else { return failure }
        return (try? JSONDecoder().decode([String: CompanionJSONValue].self, from: Data(receipt.utf8))) ?? failure
    }

    private func recallDeviceRecords(_ pending: CompanionRun.PendingTool,
                                     for request: CompanionTurnRequest) async -> [String: CompanionJSONValue] {
        let denied: [String: CompanionJSONValue] = ["status": .string("denied")]
        guard request.context.deviceTools.contains(pending.name), let journalStore,
              let entry = journalStore.entries.first(where: { $0.id == request.messageID && $0.role == .user }),
              memory.permitsRead(for: journalStore.agentSession, admittedAt: entry.memoryEpoch),
              let arguments = pending.arguments?.objectValue, let encoded = try? JSONEncoder().encode(arguments) else { return denied }
        let authorized: AgentPrivateRecall.Authorization
        if let rawSource = arguments["source"]?.stringValue, let source = AgentPrivateRecordSource(rawValue: rawSource),
           let topic = arguments["topic"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !topic.isEmpty, topic.count <= 160, !topic.contains(where: { $0.isNewline }) {
            let title = source == .dialogue ? NSLocalizedString("companion.read.dialogue", comment: "")
                                              : NSLocalizedString("companion.read.notes", comment: "")
            var scope = title + " · " + topic
            var dates: DateInterval?
            if arguments["from"] != nil || arguments["to"] != nil {
                let f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")
                f.calendar = Calendar(identifier: .gregorian)
                f.timeZone = TimeZone(identifier: request.context.timeZone) ?? .current
                f.dateFormat = "yyyy-MM-dd"
                guard let from = arguments["from"]?.stringValue, let to = arguments["to"]?.stringValue,
                      let start = f.date(from: from), let last = f.date(from: to), start <= last,
                      f.string(from: start) == from, f.string(from: last) == to,
                      let end = f.calendar.date(byAdding: .day, value: 1, to: last) else { return denied }
                dates = .init(start: start, end: end)
                scope += " · " + from + " – " + to
            }
            guard await journalStore.approveRead(scope: scope, message: entry.id) else { return denied }
            authorized = .init(requiredPhrases: [topic], dates: dates, source: source, exhaustive: false)
        } else {
            // A read without a structured scope cannot be authorized.
            return denied
        }
        guard scopeIsCurrent(), !Task.isCancelled, memory.permitsRead(for: journalStore.agentSession,
                                                                     admittedAt: entry.memoryEpoch) else { return denied }
        let response = AgentPrivateRecall.read(String(decoding: encoded, as: UTF8.self), authorized: authorized,
                                              memory: memory.context(for: journalStore.agentSession)) {
            try TravelerNoteStore().authoredNotesForRecall(limit: 1_001)
        }
        return (try? JSONDecoder().decode([String: CompanionJSONValue].self, from: Data(response.modelJSON.utf8)))
            ?? ["status": .string("error"), "error": .string("tool_unavailable")]
    }

    // A map search can only use a device origin already approved for this
    // question. The model gets public names and distances, never the fix.
    var findDeviceDining: @MainActor (CLLocationCoordinate2D, Int) async throws -> [OverpassService.POI] = { center, radius in
        try await MapKitPOIService().fetchNearbyDining(near: center, radiusMeters: radius)
    }
    private var deviceDining: [String: OverpassService.POI] = [:]
    private var deviceMapPlaces: [String: CompanionMapPlace] = [:]

    private func rememberMapPlace(_ place: Experience) {
        guard let coordinate = place.coordinate else { return }
        deviceMapPlaces[place.id] = .init(id: place.id, name: String(place.title.prefix(110)),
            latitude: coordinate.latitude, longitude: coordinate.longitude, category: place.category.rawValue)
    }

    private func searchDeviceDining(_ pending: CompanionRun.PendingTool, request: CompanionTurnRequest,
                                    turn: AgentTurnIdentity, invocation: UUID) async throws -> [String: CompanionJSONValue] {
        let denied: [String: CompanionJSONValue] = ["status": .string("denied")]
        let failed: [String: CompanionJSONValue] = ["status": .string("unavailable")]
        guard request.invocation == invocation, request.context.deviceTools.contains("get_current_location"),
              let previous = nearbySearch, previous.turn == turn,
              previous.accessRevision == locationAccess.revision, admittedLocationRevision == locationAccess.revision,
              previous.generation == nearbyGeneration, hasNearbyLocationGrant(for: turn.session),
              nearbyLocationAuthorized(), isLocationRequestForeground() else { return denied }
        guard pending.fields.keys.allSatisfy({ $0 == "radius_meters" || $0 == "offset" }),
              let radius = Int(exactly: pending.fields["radius_meters"]?.numberValue ?? 1500),
              (100...5000).contains(radius), let offset = Int(exactly: pending.fields["offset"]?.numberValue ?? 0),
              offset >= 0 else { return failed }
        guard let search = try await captureNearbySearch(for: turn, invocation: invocation),
              isNearbyCurrent(search), isLocationRequestForeground() else { return failed }
        let center = CLLocation(latitude: search.fix.latitude, longitude: search.fix.longitude)
        let results: [OverpassService.POI]
        do { results = try await findDeviceDining(center.coordinate, radius) }
        catch is CancellationError { throw CancellationError() }
        catch { return failed }
        try checkScopeAuthority()
        guard invocationID == invocation, nearbyGeneration == search.generation, isLocationRequestForeground(),
              hasNearbyLocationGrant(for: turn.session), nearbyLocationAuthorized(),
              search.accessRevision == locationAccess.revision,
              nearbyAccuracyAuthorization() == search.accuracyAuthorization else { return denied }
        let sorted = results.compactMap { place -> (OverpassService.POI, Double)? in
            guard !place.name.isEmpty, CLLocationCoordinate2DIsValid(place.coordinate) else { return nil }
            let distance = center.distance(from: CLLocation(latitude: place.lat, longitude: place.lon))
            return distance <= Double(radius) ? (place, distance) : nil
        }.sorted { ($0.1, $0.0.id) < ($1.1, $1.0.id) }
        guard offset <= sorted.count else { return failed }
        let rows = sorted.dropFirst(offset).prefix(12).map { place, distance in
            let id = "mapkit-" + String(place.id)
            deviceDining[id] = place
            return CompanionJSONValue.object(["id": .string(id), "name": .string(String(place.name.prefix(120))),
                "category": .string(place.tags["amenity"] ?? "food"), "distance_meters": .number(distance.rounded())])
        }
        let end = offset + rows.count
        return ["status": .string("ok"), "source": .string("Apple Maps"), "places": .array(rows),
                "distance_type": .string("straight_line"), "approximate": .bool(search.fix.isApproximate),
                "next_offset": end < sorted.count ? .number(Double(end)) : .null]
    }

    /// V2 device requests are executed only after DSH has selected a capability.
    /// Throwing AwaitingLocation leaves the original backend call parked, with
    /// no receipt, until the user grants access or supplies a public origin.
    func deviceContext(_ pending: CompanionRun.PendingTool, request: CompanionTurnRequest,
                       session: AgentSessionDescriptor) async throws -> [String: CompanionJSONValue]? {
        try checkScopeAuthority()
        guard request.context.deviceTools.contains(pending.name),
              let invocation = invocationID,
              session == (journalStore?.agentSession ?? .init(id: "companion-home", scope: "global")) else {
            return ["status": .string("denied")]
        }
        let turn = AgentTurnIdentity(session: session, turnID: request.messageID)
        let failure: [String: CompanionJSONValue] = ["status": .string("unavailable")]
        func area(_ name: String, _ latitude: Double, _ longitude: Double) -> [String: CompanionJSONValue] {
            ["status": .string("ok"), "name": .string(name),
             "latitude": .number(latitude), "longitude": .number(longitude)]
        }
        func resolve(_ name: String) async throws -> [String: CompanionJSONValue] {
            guard !name.isEmpty, name.count <= 200 else { return failure }
            guard let fix = try? await resolveNearbyArea(name), fix.isFresh() else { return failure }
            try checkScopeAuthority()
            guard invocationID == invocation else { throw CancellationError() }
            if pending.name == "resolve_search_area", request.invocation == invocation, !fix.isApproximate {
                let coordinate = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
                let id = "mapkit-" + String(MapKitPOIService.stableInt64Id(name: name, coordinate: coordinate))
                deviceMapPlaces[id] = .init(id: id, name: name, latitude: fix.latitude,
                                            longitude: fix.longitude, category: nil)
            }
            return area(name, fix.latitude, fix.longitude)
        }
        switch pending.name {
        case "search_device_dining":
            return try await searchDeviceDining(pending, request: request, turn: turn, invocation: invocation)
        case "filter_visible":
            guard let router = toolRouter, let data = try? JSONEncoder().encode(pending.fields) else { return failure }
            let call = VoiceAgentSession.ToolCall(id: pending.callID, name: pending.name, argumentsJSON: String(decoding: data, as: UTF8.self))
            let result = await router.execute(call, isCurrent: { self.scopeIsCurrent() && self.invocationID == invocation },
                                              origin: nil, allowsMemoryRecall: false, allowsDeviceLocation: false)
            guard Self.succeeded(result), let visible = router.companionVisibleExperiences else { return failure }
            return ["status": .string("ok"), "remaining_count": .number(Double(visible.count))]
        case "list_map_experiences", "list_saved_places", "get_place_details":
            guard let router = toolRouter else { return failure }
            let experiences: [Experience]
            let saved = pending.name == "list_saved_places"
            if saved {
                guard let journalStore, let input = journalStore.entries.first(where: { $0.id == request.messageID }),
                      await journalStore.approveRead(scope: NSLocalizedString("companion.read.saved", comment: ""), message: input.id),
                      !Task.isCancelled, invocationID == invocation, scopeIsCurrent(),
                      memory.permitsRead(for: session, admittedAt: input.memoryEpoch) else { return ["status": .string("denied")] }
                let favorites = router.companionFavoriteIDs
                experiences = experienceService.allExperiences.filter { favorites.contains($0.id) }
            } else {
                guard let visible = router.companionVisibleExperiences else { return failure }
                experiences = visible
            }
            if pending.name == "get_place_details" {
                guard let id = pending.fields["place_id"]?.stringValue,
                      let place = experiences.first(where: { $0.id == id }) else { return failure }
                rememberMapPlace(place)
                return ["status": .string("ok"), "source": .string("cached_experience"),
                        "title": .string(place.title), "category": .string(place.category.rawValue),
                        "summary": .string(String(place.oneLiner.prefix(400))), "description": .string(String(place.whyItMatters.prefix(800)))]
            }
            guard let offset = Int(exactly: pending.fields["offset"]?.numberValue ?? 0), offset >= 0 else { return failure }
            let category = pending.fields["category"]?.stringValue
            let list = experiences.filter { category == nil || $0.category.rawValue == category }
            guard offset <= list.count else { return failure }
            let rows = list.dropFirst(offset).prefix(8).map { place in
                rememberMapPlace(place)
                return CompanionJSONValue.object(["id": .string(place.id), "title": .string(String(place.title.prefix(110))),
                                           "category": .string(place.category.rawValue)])
            }
            let end = offset + rows.count
            return ["status": .string("ok"), "items": .array(rows), "available_count": .number(Double(list.count)),
                    "source": .string(saved ? "local_favorites" : "visible_experiences"),
                    "next_offset": end < list.count ? .number(Double(end)) : .null]
        case "get_map_context":
            if let frozen = request.context.searchArea { return area(frozen.name, frozen.latitude, frozen.longitude) }
            if let place = request.context.placeScope { return area(place.name, place.latitude, place.longitude) }
            let map = captureMapSearch(for: turn)
            guard let selected = Self.turnSearchArea(map: map, frozen: nil, live: searchArea?()) else { return failure }
            return area(selected.name, selected.latitude, selected.longitude)
        case "resolve_search_area":
            guard let name = pending.fields["name"]?.stringValue else { return failure }
            return try await resolve(name)
        case "get_recording_status":
            return ["status": .string("ok"), "recording_enabled": .bool(FootprintRecorder.shared.isEnabled)]
        case "get_travel_preferences":
            guard let entry = journalStore?.entries.first(where: { $0.id == request.messageID }),
                  memory.permitsRead(for: session, admittedAt: entry.memoryEpoch) else { return ["status": .string("denied")] }
            let value = memory.context(for: session).diningBudgetCNY
            return ["status": .string("ok"), "dining_budget_cny": value.map { .number(Double($0)) } ?? .null]
        case "get_current_location":
            guard request.invocation == invocation, admittedLocationRevision == locationAccess.revision else { throw CancellationError() }
            guard let purpose = pending.fields["purpose"]?.stringValue,
                  ["display", "route", "nearby"].contains(purpose),
                  pending.fields.count == 1, !CompanionNearbySearch.declinesLocation(request.text) else {
                return ["status": .string("denied")]
            }
            if let name = request.locationRequest?.manualArea {
                let result = try await resolve(name)
                guard result["status"] == .string("ok") else { throw AwaitingLocation(state: .manual) }
                return result.merging(["manual": .bool(true)]) { _, new in new }
            }
            let accepting = request.acceptingLocation && request.locationRequest?.state.isPending == true
            guard isLocationRequestForeground() else { return failure }
            guard hasNearbyLocationGrant(for: session) || accepting else {
                throw AwaitingLocation(state: .consent)
            }
            if !nearbyLocationAuthorized() {
                let generation = nearbyGeneration
                let revision = locationAccess.revision
                onProgress?(.authorizingLocation)
                let status = try await requestNearbyPermission()
                try checkScopeAuthority()
                guard invocationID == invocation, generation == nearbyGeneration,
                      revision == locationAccess.revision else { throw CancellationError() }
                guard status != .denied, status != .restricted, nearbyLocationAuthorized() else {
                    throw AwaitingLocation(state: .denied)
                }
            }
            if accepting && !hasNearbyLocationGrant(for: session) {
                guard enableNearbyLocation() else { throw CancellationError() }
                admittedLocationRevision = locationAccess.revision
            }
            guard hasNearbyLocationGrant(for: session), isLocationRequestForeground() else { throw CancellationError() }
            onProgress?(.locating)
            if purpose == "display" {
                let position = try await currentPositionReply(for: turn, invocation: invocation, question: request.text)
                locationDisplay = position
                var receipt: [String: CompanionJSONValue] = ["status": .string("ok"), "approximate": .bool(position.approximate)]
                if let label = position.label { receipt["location_label"] = .string(label) }
                return receipt
            }
            guard let search = try await captureNearbySearch(for: turn, invocation: invocation),
                  isNearbyCurrent(search), isLocationRequestForeground() else { throw AwaitingLocation(state: .needsFix) }
            if purpose == "route" { return ["status": .string("ok")] }
            let fix = search.fix
            return ["status": .string("ok"), "latitude": .number(fix.latitude), "longitude": .number(fix.longitude),
                    "accuracy": .number(max(0, fix.horizontalAccuracy ?? 0)), "approximate": .bool(fix.isApproximate),
                    "expires_at": .string(fix.expiresAt.ISO8601Format())]
        default: return nil
        }
    }

    /// Runs one device tool the backend asked for. The backend never invents a
    /// device result, so a refusal is reported as a refusal.
    func executeDeviceTool(_ pending: CompanionRun.PendingTool,
                           for request: CompanionTurnRequest) async -> [String: CompanionJSONValue] {
        guard request.context.deviceTools.contains(pending.name), scopeIsCurrent(), !Task.isCancelled else {
            return ["status": .string("denied")]
        }
        return await toolBridge.execute(pending, onPublicPlace: { poi in
            guard !Task.isCancelled, self.scopeIsCurrent(), let invocation = request.invocation,
                  self.invocationID == invocation else { return }
            let id = "mapkit-" + String(poi.id)
            self.deviceMapPlaces[id] = .init(id: id, name: poi.name, latitude: poi.lat,
                                              longitude: poi.lon, category: poi.tags["amenity"])
        }) { [weak self] in self?.authorizedRouteFix(for: request) }
    }

    /// A route may reuse only this turn's still-authorized snapshot. A new
    /// foreground sample must never silently replace a queued route origin.
    func authorizedRouteFix(for request: CompanionTurnRequest) -> CompanionNearbySearch.Fix? {
        guard let nearby = nearbySearch, nearby.turn.turnID == request.messageID,
              nearby.turn.session == (journalStore?.agentSession ?? .init(id: "companion-home", scope: "global")),
              !Task.isCancelled,
              request.context.location.map({ $0.latitude == nearby.fix.latitude && $0.longitude == nearby.fix.longitude }) ?? true,
              isLocationRequestForeground(), isNearbyCurrent(nearby) else { return nil }
        return nearby.fix
    }

    /// Decode the public answer and sources. finish applies device-only presentations.
    ///
    /// A run the device cannot render is a failure, not an empty reply: the
    /// reason the backend reported travels with it.
    func reply(for run: CompanionRun) throws -> CompanionHomeAgentResult {
        guard let output = run.result else {
            throw ReplyFailure.noReply(status: run.status, reason: run.error)
        }
        var sourceTitles = Self.researchSourceLabels(output.sources ?? [], reply: output.reply)
        for call in output.toolCalls ?? [] {
            let reason = call.validation.map { " · " + $0.field + " · " + $0.rule } ?? ""
            sourceTitles.append(Self.sourceLabel(kind: Self.replyText("companion.source.tool", "工具"),
                                                 title: call.name + " · " + call.status + reason, url: nil))
        }
        var result = CompanionHomeAgentResult(text: output.reply, sourceTitles: sourceTitles)
        // Suppress later transcript replay and automatic memory writes for
        // answers that contain private device or account records.
        let privateReads: Set<String> = ["recall_memory", "list_saved_places", "get_travel_preferences",
                                         "get_recent_routes", "get_traveler_profile", "read_chat_trip",
                                         "check_visit_history", "review_travel_pace"]
        if output.toolCalls?.contains(where: { privateReads.contains($0.name) && ["ok", "partial", "returned"].contains($0.status) }) == true {
            result.containsPrivateFootprints = true
        }
        if output.toolCalls?.contains(where: {
            ($0.status == "ok" && ["get_footprint_day", "get_footprint_timeline"].contains($0.name))
                || (["check_visit_history", "review_travel_pace"].contains($0.name) && $0.status == "partial")
        }) == true {
            let scope = savedVisitScope()
            result.containsPrivateFootprints = true
            result.privateFootprintAccessIsCurrent = { [weak self] in
                guard let self else { return false }
                return scope == nil || self.savedVisitScope() == scope
            }
        }
        if let cards = output.cards, let places = cards.places, !places.isEmpty {
            result.placeIDs = places.map(\.id)
            result.placeID = places.first?.id
            // The card belongs to the turn that asked for it: the store only
            // adopts a live card whose id is the id of this turn's question.
            // A message id that is no UUID belongs to no turn, so the card is
            // not rendered under an invented id.
            guard let messageID = UUID(uuidString: run.messageID) else {
                throw ReplyFailure.invalidMessageID(run.messageID)
            }
            var card = CompanionNearbyCardState(id: messageID)
            card.addCandidates(places.map { .init(id: $0.id, name: $0.name) })
            card.phase = .ready
            if let route = cards.route?.objectValue,
               let meters = Self.routeMeters(route["distance_m"]?.numberValue),
               let seconds = Self.routeSeconds(route["duration_s"]?.numberValue) {
                card.route = .init(meters: meters, seconds: seconds,
                                   mode: route["mode"]?.stringValue ?? "walk",
                                   approximate: cards.placeOrigin != "authorized_location")
            }
            onProgress?(.nearbyActivity(.init(card)))
        }
        return result
    }

    /// A route distance the device can render. The backend's numbers are
    /// untrusted: a value that cannot be represented as an `Int` traps, so
    /// anything outside a sane range is dropped instead of converted.
    static func routeMeters(_ value: Double?) -> Int? {
        Self.boundedRouteNumber(value, maximum: 1_000_000)
    }

    /// A route duration the device can render, in seconds.
    static func routeSeconds(_ value: Double?) -> Int? {
        Self.boundedRouteNumber(value, maximum: 86_400)
    }

    private static func boundedRouteNumber(_ value: Double?, maximum: Double) -> Int? {
        guard let value, value.isFinite, value >= 0, value <= maximum else { return nil }
        return Int(value.rounded())
    }

    /// Reply-surface text follows the language of the traveler's message, not
    /// the interface language.
    private static func replyText(_ key: String, _ fallback: String) -> String {
        LanguageService.shared.replyText(key, fallback)
    }

    private func coordinate(for placeID: String) -> (name: String, coordinate: CompanionLocalToolBridge.Coordinate)? {
        if let poi = deviceDining[placeID] {
            return (poi.name, .init(latitude: poi.lat, longitude: poi.lon))
        }
        for candidate in Self.localPlaceIDs(for: placeID) {
            guard let experience = experienceService.getExperience(id: candidate), let coordinate = experience.coordinate else {
                continue
            }
            return (name: experience.shortName,
                    coordinate: .init(latitude: coordinate.latitude, longitude: coordinate.longitude))
        }
        return nil
    }

    /// The backend names a searched place by its OSM identity ("osm:node:1491").
    /// The device stores the same place as "exp_osm_1491", so both identities
    /// are tried before the place counts as unknown.
    static func localPlaceIDs(for placeID: String) -> [String] {
        let trimmed = placeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let tail = trimmed.split(separator: ":").last, tail != trimmed else { return [trimmed] }
        return [trimmed, "exp_osm_\(tail)"]
    }

    private func presentPlace(_ placeID: String) async -> Bool {
        guard let router = toolRouter else { return false }
        let call = VoiceAgentSession.ToolCall(id: UUID().uuidString, name: "show_details",
                                              argumentsJSON: Self.argumentsJSON(["experience_id": placeID]))
        return Self.succeeded(await router.execute(call, isCurrent: { true }))
    }

    private func savePlace(_ placeID: String) async -> Bool {
        guard let router = toolRouter else { return false }
        let call = VoiceAgentSession.ToolCall(id: UUID().uuidString, name: "save_to_favorites",
                                              argumentsJSON: Self.argumentsJSON(["experience_id": placeID]))
        return Self.succeeded(await router.execute(call, isCurrent: { true }))
    }

    private static func argumentsJSON(_ fields: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    private static func succeeded(_ raw: String) -> Bool {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["ok"] as? Bool == true
    }

    /// The extracted attachment text travels in the turn context, never as an
    /// instruction of its own.
    static func attachmentTexts(_ entry: CompanionHomeEntry) -> [String]? {
        let texts = (entry.attachments ?? []).compactMap(\.extractedText)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return texts.isEmpty ? nil : texts
    }

    /// The user's own words. Attachments travel in the context instead.
    static func turnText(_ entry: CompanionHomeEntry) -> String {
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        let spoken = (entry.attachments ?? []).compactMap(\.extractedText)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
        return String(spoken.prefix(4000))
    }

    private struct NearbySearch {
        let turn: AgentTurnIdentity
        let fix: CompanionNearbySearch.Fix
        let origin: AgentToolOriginSnapshot
        let generation: UUID
        let accuracyAuthorization: CLAccuracyAuthorization?
        let accessRevision: UUID
    }

    private struct MapSearch {
        let turn: AgentTurnIdentity
        let origin: AgentToolOriginSnapshot
        let generation: UUID
    }

    func invalidateForegroundNearbySearch() {
        nearbyGeneration = UUID()
        locationDisplay = nil
        deviceDining.removeAll()
        deviceMapPlaces.removeAll()
        nearbySearch = nil
        mapSearch = nil
        cancelPendingNearbyFix()
    }

    var locationTurnID: UUID? {
        locationDisplay?.preview.turnID ?? nearbySearch?.turn.turnID
    }

    @discardableResult
    func enableNearbyLocation() -> Bool {
        guard scopeIsCurrent(), nearbyLocationAuthorized() else { return false }
        locationAccess.setEnabled(true)
        return true
    }

    private func hasNearbyLocationGrant(for session: AgentSessionDescriptor) -> Bool {
        locationAccess.isEnabled && scopeIsCurrent()
            && session == (journalStore?.agentSession ?? .init(id: "companion-home", scope: "global"))
    }

    func replanNearbyRoute(turnID: UUID, placeID: String, mode: String, onRouting: () -> Void) async throws
        -> CompanionCurrentLocationRoute.Receipt {
        try checkScopeAuthority()
        let generation = nearbyGeneration
        let session = journalStore?.agentSession
        guard locationAccess.isEnabled else { throw NearbyRouteActionError.permissionRequired }
        let revision = locationAccess.revision
        if !nearbyLocationAuthorized() {
            let status = try await requestNearbyPermission()
            try checkScopeAuthority()
            if status == .denied || status == .restricted { throw NearbyRouteActionError.permissionRequired }
            guard nearbyLocationAuthorized() else { throw NearbyRouteActionError.locationUnavailable }
        }
        let accuracy = nearbyAccuracyAuthorization()
        func isCurrent() -> Bool {
            scopeIsCurrent() && !Task.isCancelled && nearbyGeneration == generation && nearbyLocationAuthorized()
                && locationAccess.isEnabled && locationAccess.revision == revision
                && nearbyAccuracyAuthorization() == accuracy && journalStore?.agentSession == session
        }
        let fix: CompanionNearbySearch.Fix
        if let nearbySearch, nearbySearch.turn.turnID == turnID, isNearbyCurrent(nearbySearch) {
            fix = nearbySearch.fix
        } else {
            guard let sample = try await acquireNearbyFix(isCurrent: isCurrent) else {
                throw NearbyRouteActionError.locationUnavailable
            }
            fix = Self.routeFix(from: sample)
        }
        try Task.checkCancellation()
        guard isCurrent(), fix.isFresh() else { throw CancellationError() }
        onRouting()
        return try await withThrowingTaskGroup(of: CompanionCurrentLocationRoute.Receipt.self) { group in
            group.addTask {
                try await self.routeToNearbyPlace(placeID, mode: .init(rawValue: mode) ?? .walk, fix: fix) {
                    isCurrent() && fix.isFresh()
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(25))
                return .init(status: .routeUnavailable)
            }
            defer { group.cancelAll() }
            guard let receipt = try await group.next() else { throw CancellationError() }
            return receipt
        }
    }

    private func routeToNearbyPlace(_ placeID: String, mode: CompanionCurrentLocationRoute.Input.Mode,
                                    fix: CompanionNearbySearch.Fix, isCurrent: @escaping @MainActor () -> Bool) async throws
        -> CompanionCurrentLocationRoute.Receipt {
        guard isCurrent() else { throw CancellationError() }
        guard let experience = experienceService.getExperience(id: placeID), let coordinate = experience.coordinate else {
            return .init(status: .destinationUnavailable)
        }
        let request = CompanionCurrentLocationRoute.Input(verifiedStopID: placeID,
            stop: .init(name: experience.shortName, coordinate: coordinate), mode: mode)
        let receipt = try await routeFromCurrentLocation(fix, request, isCurrent)
        guard isCurrent() else { throw CancellationError() }
        return receipt
    }

    struct LocalNearbyScope {
        let context: String
        let isCurrent: @MainActor () -> Bool
        let resolveOrigin: @MainActor () async throws -> LocalNearbyOrigin?
    }

    struct LocalNearbyOrigin {
        let snapshot: AgentToolOriginSnapshot
        let minimumRadius: Int
        var isApproximate = false
    }

    enum LocalNearbyPreparation {
        case waiting(CompanionHomeAgentResult)
        case ready(LocalNearbyScope)
    }

    func prepareLocalNearbySearch(_ entry: CompanionHomeEntry, consent: Bool,
                                  isCurrent: @escaping @MainActor () -> Bool) async throws -> LocalNearbyPreparation {
        let generation = nearbyGeneration
        func ownsSearch() -> Bool {
            isCurrent() && scopeIsCurrent() && !Task.isCancelled && generation == nearbyGeneration
        }
        guard ownsSearch() else { throw CancellationError() }
        let request = entry.nearbyRequest
        if let area = request?.manualArea {
            onProgress?(.tool("search_places"))
            let fix = try? await resolveNearbyArea(area)
            guard ownsSearch() else { throw CancellationError() }
            guard let fix, fix.isFresh() else {
                return .waiting(.init(text: NSLocalizedString("companion.nearby.manualUnresolved",
                    value: "地图没能确认这个地点。可以加上城市名，或输入更具体的地标。", comment: ""), nearbyRequestState: .manual))
            }
            return .ready(.init(context: "Search the public area the user chose: \(area). Attribute results to that area.",
                isCurrent: ownsSearch, resolveOrigin: {
                    guard ownsSearch() else { return nil }
                    return .init(snapshot: .init(source: "explicit_coordinates", latitude: fix.latitude, longitude: fix.longitude),
                                 minimumRadius: 500)
                }))
        }
        if let state = request?.state, state == .manual || (state == .denied && !consent) {
            return .waiting(.init(text: "", nearbyRequestState: state))
        }
        guard consent else {
            return .waiting(.init(text: "", nearbyRequestState: .consent))
        }
        if !nearbyLocationAuthorized() {
            onProgress?(.authorizingLocation)
            let status = try await requestNearbyPermission()
            guard ownsSearch() else { throw CancellationError() }
            if status == .denied || status == .restricted {
                return .waiting(.init(text: "", nearbyRequestState: .denied))
            }
        }
        let accuracy = nearbyAccuracyAuthorization()
        func hasLocationAccess() -> Bool {
            ownsSearch() && nearbyLocationAuthorized() && nearbyAccuracyAuthorization() == accuracy
        }
        guard hasLocationAccess() else { return .waiting(.init(text: "", nearbyRequestState: .needsFix)) }
        onProgress?(.thinking)
        return .ready(.init(context: "The user approved using their device location to find nearby places. Respect is_approximate_location in the search result.",
            isCurrent: hasLocationAccess, resolveOrigin: {
                guard hasLocationAccess() else { return nil }
                self.onProgress?(.locating)
                defer { if ownsSearch() { self.onProgress?(.thinking) } }
                guard let fix = try await self.acquireNearbyFix(isCurrent: hasLocationAccess), hasLocationAccess(),
                      let origin = self.toolRouter?.companionForegroundOrigin(fix) else { return nil }
                return .init(snapshot: origin, minimumRadius: fix.minimumSearchRadius, isApproximate: fix.isApproximate)
            }))
    }

    /// Called only by an authorized display tool chosen by the active agent.
    private func currentPositionReply(for turn: AgentTurnIdentity, invocation: UUID,
                                      question: String) async throws -> CompanionNearbySearch.PositionReply {
        let generation = nearbyGeneration
        let revision = locationAccess.revision
        let accuracy = nearbyAccuracyAuthorization()
        func current() -> Bool {
            !Task.isCancelled && invocationID == invocation && nearbyGeneration == generation
                && locationAccess.revision == revision && hasNearbyLocationGrant(for: turn.session)
                && isLocationRequestForeground() && nearbyLocationAuthorized()
                && nearbyAccuracyAuthorization() == accuracy
        }
        let sample = try await acquireNearbyFix(isCurrent: current)
        guard current() else { throw CancellationError() }
        guard let fix = sample, fix.isFresh() else { throw AwaitingLocation(state: .needsFix) }
        let language = LanguageService.detectReplyLanguage(question) ?? LanguageService.shared.resolvedReplyLanguage
        let locale = language.locale ?? LanguageService.shared.replyLocale
        let resolved = await describePosition(fix, locale)
        guard current() else { throw CancellationError() }
        guard fix.isFresh() else { throw AwaitingLocation(state: .needsFix) }
        let bundle = LanguageService.replyBundle(for: language) ?? .main
        let text: String
        let label = resolved ?? Self.nearbyCityName(for: fix, bundle: bundle)
        if let label, !label.isEmpty {
            let format = bundle.localizedString(forKey: "companion.position.area", value: "You’re around %@.", table: nil)
            text = String(format: format, label)
        } else {
            text = bundle.localizedString(forKey: "companion.position.map",
                value: "I found your position but couldn’t confirm the area name.", table: nil)
        }
        return .init(preview: .init(turnID: turn.turnID, fix: fix),
            text: text, accessRevision: revision, label: label, approximate: fix.isApproximate || resolved == nil)
    }

    /// A city center is evidence of proximity only. Leave out the selected
    /// viewport, user labels and distant centroids when the geocoder is offline.
    private static func nearbyCityName(for fix: CompanionNearbySearch.Fix, bundle: Bundle) -> String? {
        let point = CLLocation(latitude: fix.latitude, longitude: fix.longitude)
        let uncertainty = max(0, fix.horizontalAccuracy ?? 0)
        var nearest: (name: String, distance: Double)?
        for (code, center) in MapViewModel.knownCityCenters {
            let distance = point.distance(from: CLLocation(latitude: center.latitude, longitude: center.longitude))
            // Only say “near” if even the edge of the accuracy circle is within 10 km.
            guard distance + uncertainty <= 10_000, distance < (nearest?.distance ?? .infinity) else { continue }
            let key = "city." + (code == "sfo" ? "sf" : code.lowercased())
            let name = bundle.localizedString(forKey: key, value: nil, table: nil)
            guard name != key, !name.isEmpty else { continue }
            nearest = (name, distance)
        }
        return nearest?.name
    }

    private func acquireNearbyFix(isCurrent: () -> Bool) async throws -> CompanionNearbySearch.Fix? {
        guard isCurrent() else { return nil }
        if let fix = currentNearbyFix(), fix.isFresh() { return fix }
        requestFreshNearbyFix()
        defer { cancelPendingNearbyFix() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: nearbyFixWait)
        while clock.now < deadline {
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(150))))
            guard isCurrent() else { return nil }
            if let fix = currentNearbyFix(), fix.isFresh() { return fix }
        }
        return nil
    }

    private static func routeFix(from fix: CompanionNearbySearch.Fix) -> CompanionNearbySearch.Fix {
        .init(latitude: fix.latitude, longitude: fix.longitude, expiresAt: fix.expiresAt,
              isApproximate: fix.isApproximate, horizontalAccuracy: fix.horizontalAccuracy)
    }

    private func captureMapSearch(for turn: AgentTurnIdentity) -> MapSearch? {
        if let mapSearch, mapSearch.turn == turn {
            guard scopeIsCurrent(), mapSearch.generation == nearbyGeneration,
                  toolRouter?.isCompanionPublicMapOriginCurrent(mapSearch.origin) == true else { return nil }
            return mapSearch
        }
        guard let origin = toolRouter?.companionPublicMapOrigin else { return nil }
        let search = MapSearch(turn: turn, origin: origin, generation: nearbyGeneration)
        mapSearch = search
        return search
    }

    // Manual origins are resolved by resolve_search_area and never enter the GPS cache.
    private func captureNearbySearch(for turn: AgentTurnIdentity, invocation: UUID) async throws -> NearbySearch? {
        try checkScopeAuthority()
        if let cached = nearbySearch, cached.turn == turn, isNearbyCurrent(cached) { return cached }
        nearbySearch = nil
        let generation = nearbyGeneration
        let revision = locationAccess.revision
        guard nearbyLocationAuthorized(), hasNearbyLocationGrant(for: turn.session) else { return nil }
        let candidate = try await acquireNearbyFix {
            scopeIsCurrent() && nearbyGeneration == generation && invocationID == invocation && nearbyLocationAuthorized()
                && revision == locationAccess.revision && hasNearbyLocationGrant(for: turn.session)
        }
        try checkScopeAuthority()
        guard invocationID == invocation, revision == locationAccess.revision else { throw CancellationError() }
        guard nearbyGeneration == generation, let candidate, candidate.isFresh() else { return nil }
        let fix = Self.routeFix(from: candidate)
        let origin: AgentToolOriginSnapshot
        if let toolRouter {
            guard let captured = toolRouter.companionForegroundOrigin(fix) else { return nil }
            origin = captured
        } else {
            origin = .init(source: "authorized_location", latitude: fix.latitude, longitude: fix.longitude,
                           foregroundExpiresAt: fix.expiresAt)
        }
        try Task.checkCancellation()
        let search = NearbySearch(turn: turn, fix: fix, origin: origin, generation: generation,
                                  accuracyAuthorization: nearbyAccuracyAuthorization(), accessRevision: revision)
        guard isNearbyCurrent(search) else { return nil }
        nearbySearch = search
        return search
    }

    private func isNearbyCurrent(_ nearby: NearbySearch) -> Bool {
        guard scopeIsCurrent(), nearby.generation == nearbyGeneration, nearby.fix.isFresh(),
              nearbyLocationAuthorized(), nearby.accessRevision == locationAccess.revision,
              nearby.accuracyAuthorization == nearbyAccuracyAuthorization(),
              hasNearbyLocationGrant(for: nearby.turn.session) else { return false }
        return toolRouter?.isCompanionForegroundOriginCurrent(nearby.origin) ?? true
    }

    private static func resolvePublicNearbyArea(_ query: String) async throws -> CompanionNearbySearch.Fix? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        let search = MKLocalSearch(request: request)
        let response = try await withTaskCancellationHandler { try await search.start() }
            onCancel: { Task { @MainActor in search.cancel() } }
        try Task.checkCancellation()
        let candidates = response.mapItems.filter {
            [$0.name, $0.placemark.name, $0.placemark.locality, $0.placemark.thoroughfare].compactMap { $0 }.contains { name in
                name.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                    || (name.count >= 3 && query.range(of: name, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
            }
        }
        guard let first = candidates.first,
              let coordinate = MapKitCoordinateSpace.shared.canonicalSearchCoordinate(
                first.placemark.coordinate, countryCode: first.placemark.isoCountryCode) else { return nil }
        let center = CLLocation(latitude: first.placemark.coordinate.latitude, longitude: first.placemark.coordinate.longitude)
        guard candidates.dropFirst().allSatisfy({ $0.placemark.location.map { $0.distance(from: center) < 400 } == true }) else {
            return nil
        }
        let isArea = first.pointOfInterestCategory == nil && first.placemark.thoroughfare == nil
        return .init(latitude: coordinate.latitude, longitude: coordinate.longitude,
                     expiresAt: Date().addingTimeInterval(55), isApproximate: isArea)
    }

    // The provider can schedule a presentation, but only this device reads its contents.
    func finish(_ run: CompanionRun, request: CompanionTurnRequest,
                entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
        if request.context.usesCurrentLocation {
            guard let search = nearbySearch, search.turn.turnID == request.messageID,
                  search.accessRevision == locationAccess.revision, nearbyLocationAuthorized() else {
                throw CancellationError()
            }
        }
        var answer = try reply(for: run)
        if let invocation = request.invocation, invocation == invocationID,
           UUID(uuidString: run.messageID) == request.messageID {
            var candidates = deviceMapPlaces
            if let scope = entries.last(where: { $0.id == request.messageID })?.placeScope,
               scope.isValid, let lat = scope.latitude, let lon = scope.longitude {
                candidates[scope.experienceID] = .init(id: scope.experienceID, name: scope.name,
                    latitude: lat, longitude: lon, category: nil)
            }
            for (id, poi) in deviceDining {
                candidates[id] = .init(id: id, name: String(poi.name.prefix(120)),
                    latitude: poi.lat, longitude: poi.lon, category: poi.tags["amenity"] ?? "food")
            }
            let cards = run.result?.cards
            for place in (cards?.mentions ?? []) + (cards?.places ?? []) {
                candidates[place.id] = .init(id: place.id, name: place.name, latitude: place.latitude,
                    longitude: place.longitude, category: place.category)
            }
            let currentNames = Set(candidates.values.map { $0.name.lowercased() })
            for place in request.priorMapPlaces where candidates[place.id] == nil &&
                !currentNames.contains(place.name.lowercased()) {
                candidates[place.id] = place
            }
            let mentions = CompanionPlaceLinks.mentioned(in: answer.text, candidates: Array(candidates.values))
            if !mentions.isEmpty { answer.mapPlaces = mentions }
        }
        if var display = locationDisplay, display.preview.turnID == request.messageID {
            guard display.accessRevision == locationAccess.revision, locationAccess.isEnabled,
                  nearbyLocationAuthorized(), isLocationRequestForeground() else { throw CancellationError() }
            display.showsFallback = run.result?.toolCalls?.contains {
                $0.name == "get_current_location" && $0.status == "ok" && $0.locationAnswered == true
            } != true
            answer.positionReply = display
        }
        if let search = nearbySearch, search.turn.turnID == request.messageID {
            guard search.accessRevision == locationAccess.revision, nearbyLocationAuthorized(),
                  locationAccess.isEnabled, isLocationRequestForeground() else { throw CancellationError() }
        }
        guard let calls = run.result?.toolCalls, calls.contains(where: { $0.status == "scheduled" }) else { return answer }
        try checkScopeAuthority()
        guard let input = entries.last(where: { $0.role == .user }), input.id == request.messageID,
              UUID(uuidString: run.messageID) == input.id, let invocation = invocationID,
              let journalStore else { throw Failure.checkpointUnavailable }
        let session = journalStore.agentSession
        let turn = AgentTurnIdentity(session: session, turnID: input.id)
        let language = request.context.locale.hasPrefix("zh") ? "zh-Hans" : "en"
        let isCurrent: @MainActor @Sendable () -> Bool = {
            self.scopeIsCurrent() && self.invocationID == invocation && journalStore.agentSession == session &&
            self.memory.permitsTurn(for: session, admittedAt: input.memoryEpoch)
        }
        guard isCurrent() else { throw CancellationError() }
        for call in calls where call.status == "scheduled" {
            guard let fields = call.presentation else { throw Failure.checkpointUnavailable }
            switch call.name {
            case "request_location_consent":
                guard input.nearbyRequest == nil, request.context.deviceTools.contains("get_current_location") else { continue }
                answer.nearbyRequestState = .consent
            case "open_travel_research":
                guard let researchResponder, !Secrets.usesLocalOnlyRuntime,
                      !request.context.usesCurrentLocation else { continue }
                let area = input.searchArea.flatMap { $0.isValid ? $0.area : nil }
                let safeEntries = entries.filter { $0.containsPrivateFootprints != true }.map { entry in
                    var copy = entry
                    if let quote = entry.quotedMessage, entries.contains(where: { $0.id == quote.entryID && $0.containsPrivateFootprints == true }) {
                        copy.quotedMessage = nil
                    }
                    return copy
                }
                answer.researchReference = try await researchResponder(safeEntries, area ?? searchArea?())
            case "preview_memory_change":
                guard request.context.deviceTools.contains(call.name), let action = fields["action"]?.stringValue else { continue }
                switch action {
                case "set_dining_budget":
                    guard let amount = fields["amount"]?.numberValue, let value = Int(exactly: amount),
                          (1...100_000).contains(value) else { continue }
                    answer.preview = .memory(input.id, .setDiningBudgetCNY(value))
                case "forget_dining_budget": answer.preview = .memory(input.id, .forgetDiningBudget)
                case "forget_home_address": answer.preview = .memory(input.id, .forgetHomeAddress)
                default: continue
                }
            case "preview_companion_check":
                answer.preview = .check(input.text, fields["id"]?.stringValue)
            case "preview_daily_brief":
                guard let draft = DailyBriefScheduleDraft(presentation: fields) else { throw Failure.checkpointUnavailable }
                answer.preview = .dailyBrief(draft)
            case "preview_calendar_coordination":
                answer.preview = .calendar(input.text)
            case "present_device_journal":
                let language = fields["language"]?.stringValue ?? language
                let walkingDistance = fields["metric"] == .string("walking_distance")
                let local: CompanionHomeAgentResult
                if fields["view"] == .string("overview") {
                    let scope = savedVisitScope()
                    let summary = scope == nil ? nil : try? await journalSummary()
                    guard isCurrent(), scope == savedVisitScope() else { throw CancellationError() }
                    let text: String
                    if let summary {
                        text = String(format: CompanionFootprintDay.localized("companion.footprints.overview", language: language),
                                      summary.trackPoints, summary.visits)
                    } else {
                        text = CompanionFootprintDay.localized("companion.footprints.unavailable", language: language)
                    }
                    local = .init(text: text, containsPrivateFootprints: true,
                                  privateFootprintAccessIsCurrent: { [weak self] in self?.savedVisitScope() == scope })
                } else if let intent = CompanionFootprintDay.intent(fields: fields, language: language) {
                    local = try await respondToFootprintDay(intent, input: input, summaryOnly: walkingDistance, turn: turn,
                        journal: journalStore.toolBatches(for: turn), invocation: invocation,
                        isMemoryCurrent: isCurrent, reportProgress: onProgress)
                } else { throw Failure.checkpointUnavailable }
                var journal = local.text
                if walkingDistance {
                    let limit = CompanionFootprintDay.localized("companion.footprints.walkingDistance", language: language)
                    journal = limit + "\n\n" + journal
                }
                answer.deviceJournalText = journal
                answer.privateFootprintAccessIsCurrent = local.privateFootprintAccessIsCurrent
                answer.footprintReplay = local.footprintReplay
            default: throw Failure.checkpointUnavailable
            }
        }
        try checkScopeAuthority()
        guard isCurrent() else { throw CancellationError() }
        return answer
    }

    private func respondToFootprintDay(_ intent: CompanionFootprintDay.Intent, input: CompanionHomeEntry, summaryOnly: Bool,
                                       turn: AgentTurnIdentity, journal: [AgentToolBatch], invocation: UUID,
                                       isMemoryCurrent: @MainActor () -> Bool,
                                       reportProgress: (@MainActor @Sendable (Progress) -> Void)?) async throws -> CompanionHomeAgentResult {
        guard let journalStore else { throw Failure.checkpointUnavailable }
        guard let requested = intent.query(at: input.createdAt) else {
            return .init(text: CompanionFootprintDay.localized("companion.footprints.invalidDate", language: intent.language))
        }
        let name = requested.toolName
        let callID = "footprint-day-" + turn.turnID.uuidString
        let batch: AgentToolBatch
        let query: CompanionFootprintDay.Query
        if let previous = journal.first {
            guard journal.count == 1, previous.calls.count == 1, let call = previous.calls.first,
                  call.id == callID, call.name == name else {
                return .init(text: CompanionFootprintDay.localized("companion.footprints.resend", language: intent.language),
                             containsPrivateFootprints: true)
            }
            guard memory.permitsTurn(for: turn.session, admittedAt: previous.context?.memoryEpoch) else {
                throw Failure.checkpointUnavailable
            }
            query = try JSONDecoder().decode(CompanionFootprintDay.Query.self, from: Data(call.argumentsJSON.utf8))
            guard query.toolName == name else { throw Failure.checkpointUnavailable }
            batch = previous
        } else {
            query = requested
            let arguments = String(decoding: try JSONEncoder().encode(query), as: UTF8.self)
            batch = .init(id: turn.turnID, assistantContent: nil,
                          calls: [.init(id: callID, name: name, argumentsJSON: arguments)],
                          context: .init(capturedAt: input.createdAt, scope: turn.session.scope,
                                         facts: "", memoryEpoch: input.memoryEpoch))
        }

        let scope = savedVisitScope()
        func isCurrent() -> Bool {
            scopeIsCurrent() && invocationID == invocation && journalStore.agentSession == turn.session
                && isMemoryCurrent() && (scope == nil || savedVisitScope() == scope)
        }
        func readVisits() async throws -> [FootprintEntry]? {
            guard scope != nil else { return nil }
            do {
                let result = try await savedVisits(query.window)
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        }

        // The authorized intent is planned on device. The existing executor owns
        // dispatch and recovery, and journals a status receipt without trip details.
        var didRead = false
        var visits: [FootprintEntry]?
        let receipts = try await executor.execute(batch, for: turn, journal: journalStore, allowedTools: [name],
                                                  isCurrent: isCurrent) { call in
            reportProgress?(.tool(name))
            visits = try await readVisits()
            didRead = true
            var completed = call
            completed.resultJSON = visits == nil ? #"{"outcome":"unavailable"}"# : #"{"outcome":"read"}"#
            return completed
        }
        if !didRead, let receipt = receipts.first, receipt.state == .completed || receipt.state == .uncertain {
            // The frozen read can be reopened under current access without changing its receipt.
            visits = try await readVisits()
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let count = scope == nil ? nil : try? await sampleCount(query.window)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        var text = CompanionFootprintDay.reply(query: query, language: intent.language, visits: visits, summaryOnly: summaryOnly)
        if let count {
            text += "\n" + String(format: CompanionFootprintDay.localized("companion.footprints.samples", language: intent.language), count)
        }
        return .init(text: text,
                     containsPrivateFootprints: true, privateFootprintAccessIsCurrent: { [weak self] in
                         guard let self else { return false }
                         return scope == nil || self.savedVisitScope() == scope
                     }, footprintReplay: visits == nil && count == nil ? nil : query)
    }

    /// Use only this call's returned records. Counts alone cannot ground venue claims.
    static func groundedResult(for planned: CompanionHomeToolCheckpoint, raw: String,
                               effect: VoiceAgentToolRouter.ToolEffect?) throws -> CompanionHomeToolCheckpoint {
        var completed = planned
        completed.effectJSON = effect.flatMap { VoiceAgentToolRouter.encodeEffect($0) }
        var payload: [String: Any] = ["original_tool_result": String(raw.prefix(2_000)), "original_result_truncated": raw.count > 2_000]
        if planned.name == "search_places" {
            payload["actual_experience_records"] = [] as [String]
            let envelope = raw.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let result = (envelope?["payload"] as? [String: Any]) ?? envelope
            let knownOrigins: Set<String> = ["map_viewport", "map_selection", "selected_city", "authorized_location", "explicit_coordinates"]
            let reported = result?["origin_source"] as? String ?? "unknown"
            let origin = knownOrigins.contains(reported) ? reported : "unknown"
            payload["origin_source"] = origin
            payload["search_area_basis"] = origin
            payload["nearby_provider_completed"] = (envelope?["ok"] as? Bool) == true
                && (origin == "authorized_location" || origin == "explicit_coordinates")
            payload["constraint_assessment"] = result?["constraint_assessment"]
            payload["footprint_coverage"] = result?["footprint_coverage"]
            payload["location_caution"] = origin == "authorized_location"
                ? "This is an authorized location snapshot; it does not prove the user is still there."
                : "This is a map/search area or an unknown origin, not proof of the user's physical location. Ask if the intended area is unknown."

        }
        if let effect {
            switch effect {
            case .experiences(let experiences):
                let actual = Array(experiences.prefix(5))
                completed.placeID = actual.first?.id
                completed.placeIDs = actual.map(\.id)
                payload["actual_experience_records"] = actual.map { experience -> [String: Any] in
                    let references = experience.sources.prefix(3).map { source -> [String: String] in
                        let originalURL = source.url?.absoluteString ?? ""
                        let url = originalURL.count <= 500 ? originalURL : ""
                        completed.sourceTitles.append(Self.sourceLabel(kind: "工具返回资料", title: experience.shortName + " · " + (source.attribution ?? source.type.rawValue), url: source.url?.absoluteString))
                        return ["title": String((source.attribution ?? source.type.rawValue).prefix(200)), "url": url, "verifiedAt": source.verifiedAt.ISO8601Format()]
                    }
                    return ["id": experience.id, "name": String(experience.shortName.prefix(200)),
                            "confidence_level": experience.confidence.level,
                            "confidence_reason": String(experience.confidence.reason.prefix(300)),
                            "record": String(AgentExperienceContext.renderExperienceContext(experience).prefix(1_000)), "sources": references]
                }
                payload["returned_experience_count"] = actual.count
                payload["more_records_omitted"] = experiences.count > 5
            case .webSources(let results):
                let actual = Array(results.prefix(5))
                payload["actual_web_sources"] = actual.map { ["title": String($0.title.prefix(200)), "url": $0.url.count <= 500 ? $0.url : "", "content": String($0.content.prefix(1_000))] }
                completed.sourceTitles += actual.map { Self.sourceLabel(kind: "本轮网页检索", title: $0.title, url: $0.url) }
            default: break
            }
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard data.count <= 64_000 else { throw Failure.toolLimit }
        completed.resultJSON = String(decoding: data, as: UTF8.self)
        completed.state = .completed
        return completed
    }

    static func searchAreaContext(_ area: CompanionHomeSearchArea?) -> String {
        guard let area, area.isValid else {
            return "No selected public city/map center is available. Ask for the intended search area rather than assuming device location."
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(area), let json = String(data: data, encoding: .utf8) else {
            return "Selected map search area unavailable; ask for the intended area."
        }
        return "<selected_public_map_search_center>" + json + "</selected_public_map_search_center>"
    }

    /// Keep the original URL for the source sheet. Lead with references the
    /// answer actually cited, keeping retrieval order within each group.
    static func researchSourceLabels(_ sources: [String], reply: String) -> [String] {
        var cited: [String] = []
        var remaining: [String] = []
        let kind = replyText("companion.source.thisTurnSearch", "本轮检索")
        for source in sources {
            guard source.count <= 290, let url = URL(string: source),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else {
                if !source.contains("://"), !source.contains("\n") {
                    remaining.append(sourceLabel(kind: kind, title: source, url: nil))
                }
                continue
            }
            let platform: String
            switch host.lowercased() {
            case "xiaohongshu.com", "www.xiaohongshu.com": platform = "小红书"
            case "www.bilibili.com", "bilibili.com": platform = "Bilibili"
            case "x.com": platform = "X"
            case "www.google.com" where url.path.hasPrefix("/maps/"): platform = "Google Maps"
            default: platform = host
            }
            let label = sourceLabel(kind: kind, title: platform, url: source)
            if reply.contains(source) { cited.append(label) }
            else { remaining.append(label) }
        }
        return cited + remaining
    }

    /// Labels describe the reference actually supplied to this turn, not which
    /// individual sentence used it or whether a venue's current status is verified.
    /// Keep URLs in the existing persisted title contract to avoid migrating history.
    static func sourceLabel(kind: String, title: String, url rawURL: String?) -> String {
        let label = kind + " · " + String(title.prefix(300))
        guard let rawURL, rawURL.count <= 290, let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else { return label }
        return label + "\n" + url.absoluteString
    }
}
