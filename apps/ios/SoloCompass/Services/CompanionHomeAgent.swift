import Foundation
import CoreFoundation
import UIKit
import MapKit

@MainActor
protocol CompanionHomeResponding {
    func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult
}

struct CompanionHomeAgentResult: Sendable {
    var text: String
    var sourceTitles: [String] = []
    var containsPrivateFootprints: Bool? = nil
    var privateFootprintAccessIsCurrent: (@MainActor @Sendable () -> Bool)? = nil
    var footprintReplay: CompanionFootprintDay.Query? = nil
    var researchReference: TravelResearchReference? = nil
    var placeID: String?
    var placeIDs: [String] = []
    var requestsSearchArea = false
    var locationProblem: CompanionLocationProblem? = nil
    var nearbyRequestState: CompanionNearbySearch.Request.State? = nil
}

/// A turn the device is ready to hand to the backend loop.
struct CompanionTurnRequest: Sendable {
    let messageID: UUID
    let text: String
    let context: CompanionRunContext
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
        case thinking, authorizingLocation, locating, tool(String), nearbyActivity(CompanionAGUIActivitySnapshot)
        case locationPreview(CompanionNearbySearch.LocationPreview)
    }
    enum NearbyRouteActionError: Error { case locationUnavailable, permissionRequired }

    @MainActor
    private final class NearbyCardPublisher {
        var card: CompanionNearbyCardState
        var presentedCallID: String?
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
    typealias ToolExecutor = @MainActor (VoiceAgentSession.ToolCall) async -> (raw: String, effect: VoiceAgentToolRouter.ToolEffect?)
    private let toolExecutor: ToolExecutor?
    private let turnTimeout: Duration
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
    private var nearbySearch: NearbySearch?
    private var mapSearch: MapSearch?
    private var nearbyGeneration = UUID()
    private var nearbyLocationGrant: NearbyLocationGrant?

    private struct NearbyLocationGrant {
        let expiresAt: ContinuousClock.Instant
        let session: AgentSessionDescriptor
        let accuracy: CLAccuracyAuthorization?
    }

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
    var nearbyGrantNow: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    var nearbyFixWait: Duration = .seconds(8)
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
    var nearbyWalkingTime: @MainActor (CompanionNearbySearch.Fix, Experience) async throws -> TimeInterval? = {
        try await CompanionHomeAgent.estimateWalkingTime(from: $0, to: $1)
    }
    var nearbyFootprintEvidenceScope: @MainActor () -> CompanionVisitEvidenceScope? = {
        FootprintRecorder.shared.companionVisitEvidenceScope
    }
    var nearbyYesterdayVisits: @MainActor (DateInterval) async throws -> [FootprintEntry]? = { day in
        try await FootprintRecorder.shared.companionVisitHistory(on: day)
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

    init(aiService: AIService, experienceService: ExperienceService, turnTimeout: Duration? = nil, toolExecutor: ToolExecutor? = nil) {
        self.aiService = aiService
        self.experienceService = experienceService
        self.turnTimeout = turnTimeout ?? (aiService.usesHostedModelRelay ? .seconds(55) : .seconds(30))
        self.toolExecutor = toolExecutor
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
        let routeCard = entry.nearbyRouteCard?.replacesRouteText == true ? entry.nearbyRouteCard : nil
        var sections = [routeCard?.modelContext ?? entry.text]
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

    private static func explicitlyUsesLocation(_ entry: CompanionHomeEntry) -> Bool {
        let text = locationIntentText(entry)
        return entry.usesCurrentLocation == true ? !CompanionNearbySearch.declinesLocation(text)
            : CompanionNearbySearch.requestsTurnLocation(text)
    }

    private struct TurnContextProvider: AgentContextProviding {
        let agent: CompanionHomeAgent
        let selectedAreaFact: String
        let candidates: [Experience]
        let totalCandidates: Int
        let memoryEpoch: UUID?

        func snapshot(for session: AgentSessionDescriptor) async -> AgentTurnContext {
            agent.captureContext(for: session, provider: self)
        }
    }

    func snapshot(for session: AgentSessionDescriptor) async -> AgentTurnContext {
        await contextProvider(for: nil).snapshot(for: session)
    }

    private func contextProvider(for entry: CompanionHomeEntry?, nearby: NearbySearch? = nil,
                                 map: MapSearch? = nil) -> TurnContextProvider {
        if let nearby {
            let precision = nearby.fix.isApproximate ? "approximate" : "reliable"
            let fact: String
            if let area = nearby.manualArea {
                fact = "The user chose a public search area: " + area + ". The host binds search_places to it. Omit latitude and longitude. The area does not describe the user's physical location."
            } else {
                fact = "The user requested a search around their authorized foreground location. Its device-only location is \(precision). The host binds search_places to it. Omit latitude and longitude, and use search_places before recommending a venue."
            }
            return TurnContextProvider(agent: self, selectedAreaFact: fact, candidates: [], totalCandidates: 0, memoryEpoch: entry?.memoryEpoch)
        }
        if map != nil {
            let fact = "The user explicitly requested the selected public map area. The host binds search_places to the selected viewport. Omit latitude and longitude. This area is not their current location."
            return TurnContextProvider(agent: self, selectedAreaFact: fact, candidates: [], totalCandidates: 0, memoryEpoch: entry?.memoryEpoch)
        }
        let placeScope = entry?.searchArea == nil ? entry?.placeScope.flatMap { $0.isValid ? $0 : nil } : nil
        let areaScope = entry?.placeScope == nil ? entry?.searchArea.flatMap { $0.isValid ? $0 : nil } : nil
        let area = areaScope?.area ?? searchArea?()
        let allCandidates: [Experience]
        if let placeScope {
            allCandidates = experienceService.allExperiences.filter { $0.id == placeScope.experienceID }
        } else if let areaScope {
            let byID = Dictionary(uniqueKeysWithValues: experienceService.allExperiences.map { ($0.id, $0) })
            allCandidates = areaScope.experienceIDs.compactMap { byID[$0] }
        } else {
            allCandidates = experienceService.filteredExperiences
        }
        return TurnContextProvider(agent: self, selectedAreaFact: Self.searchAreaContext(area),
                                   candidates: Array(allCandidates.prefix(5)), totalCandidates: allCandidates.count,
                                   memoryEpoch: entry?.memoryEpoch)
    }

    private func captureContext(for session: AgentSessionDescriptor, provider: TurnContextProvider) -> AgentTurnContext {
        guard scopeIsCurrent() else {
            return .init(capturedAt: Date(), scope: session.scope, facts: "The original Companion account is unavailable.")
        }
        let evidence = provider.candidates.map { experience in
            let sources = experience.sources.prefix(3).map {
                "source: \($0.attribution ?? $0.type.rawValue); verified: \($0.verifiedAt.ISO8601Format()); url: \($0.url?.absoluteString ?? "unavailable")"
            }.joined(separator: "\n")
            return String(AgentExperienceContext.renderExperienceContext(experience).prefix(500)) + "\n" + String(sources.prefix(220))
        }.joined(separator: "\n")
        let omittedExperiences = max(0, provider.totalCandidates - provider.candidates.count)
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
        let standingPreferences = memory.permitsRead(for: session, admittedAt: provider.memoryEpoch)
            ? memory.context(for: session).renderStandingPreferences() : "Standing preferences are unavailable for this turn."
        return AgentTurnContext(capturedAt: Date(), scope: session.scope,
                                facts: provider.selectedAreaFact + "\n<local_experience_records>" + evidence
                                    + "\nAdditional local experience records omitted: \(omittedExperiences).</local_experience_records>"
                                    + "\n<active_local_follow_ups>" + summaryJSON + "</active_local_follow_ups>"
                                    + "\n<standing_preferences>" + standingPreferences + "</standing_preferences>",
                                selectedAreaFact: provider.selectedAreaFact, memoryEpoch: provider.memoryEpoch)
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
            let run = try await executeBackendTurn(request, conversationID: conversation)
            return try reply(for: run)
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
        if !acceptsLocationRequest, let input, input.quotedMessage == nil, input.attachments?.isEmpty != false,
           let change = AgentMemoryCommand.parse(input.text, hasDiningBudget: memoryContext.diningBudgetCNY != nil) {
            try Task.checkCancellation()
            let result = memory.apply(change, turn: .init(session: session, turnID: input.id),
                                      admittedAt: input.createdAt, epoch: input.memoryEpoch)
            return .local(.init(text: AgentMemoryCommand.message(for: change, result: result)))
        }
        let cutoff = memoryContext.historyCutoff ?? .distantPast
        if let input, input.createdAt <= cutoff || !memory.permitsTurn(for: session, admittedAt: input.memoryEpoch) {
            return .local(.init(text: NSLocalizedString("companion.memory.contextChanged",
                value: "本机记忆已更新。请重新发送这条问题，使用现在的上下文。",
                comment: "User asks to replay a turn admitted before memory deletion")))
        }
        let footprintIntent = input.flatMap(Self.footprintDayIntent)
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
        let explicitLocation = input.map(Self.explicitlyUsesLocation) == true
        let implicitLocation = input.map {
            Self.frozenSearchCenter(for: $0) == nil && $0.quotedMessage == nil
                && CompanionNearbySearch.requestsCurrentLocation(Self.locationIntentText($0))
        } == true
        let needsLocation = explicitLocation || implicitLocation || input?.nearbyRequest?.state.isPending == true
        let mayRequestLocation = footprintIntent == nil && input.map(Self.allowsLocationRequestTool) == true
        // A question that already owns its area never reads the live map again.
        let queuedArea = input?.searchArea.flatMap { $0.isValid ? $0.area : nil }
        if !Secrets.usesLocalOnlyRuntime, !needsLocation, !mayRequestLocation, footprintIntent == nil,
           input.flatMap(Self.privateRecallAuthorization) == nil,
           let researchResponder, let reference = try await researchResponder(entries, queuedArea ?? searchArea?()) {
            try checkScopeAuthority()
            return .local(.init(text: NSLocalizedString("travel.chat.retained", value: "资料与研究进展已保留，可以在卡片中查看和修改行程草稿。", comment: "Scoped research summary"), researchReference: reference))
        }
        try checkScopeAuthority()
        let invocation = UUID()
        invocationID = invocation
        let timeout = needsLocation || mayRequestLocation ? turnTimeout + .seconds(35) : turnTimeout
        let reportProgress = onProgress
        return try await withThrowingTaskGroup(of: CompanionTurnPreparation.self) { group in
            group.addTask {
                try await self.respondWithinDeadline(to: entries, invocation: invocation, footprintIntent: footprintIntent,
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
                                       footprintIntent: CompanionFootprintDay.Intent?, acceptsLocationRequest: Bool,
                                       usesToolRequestedLocation: Bool = false,
                                       reportProgress: (@MainActor @Sendable (Progress) -> Void)?) async throws -> CompanionTurnPreparation {
        try checkScopeAuthority()
        // No coordinates, transcripts outside this conversation, contacts, or selected people
        // are implicitly sent. A supplied router retains the existing permission boundary.
        let currentUser = entries.last(where: { $0.role == .user })
        guard let currentUser else { throw Failure.checkpointUnavailable }
        let frozenSearchCenter = Self.frozenSearchCenter(for: currentUser)
        let placeScope = currentUser.searchArea == nil ? currentUser.placeScope.flatMap { $0.isValid ? $0 : nil } : nil
        let areaScope = currentUser.placeScope == nil ? currentUser.searchArea.flatMap { $0.isValid ? $0 : nil } : nil
        let intentText = Self.locationIntentText(currentUser)
        let explicitLocation = Self.explicitlyUsesLocation(currentUser)
        let privateRecall = explicitLocation || currentUser.nearbyRequest != nil
            ? nil : Self.privateRecallAuthorization(currentUser)
        let requestsMap = privateRecall == nil && !explicitLocation && currentUser.quotedMessage == nil
            && CompanionNearbySearch.requestsPublicMapArea(intentText)
        let session = journalStore?.agentSession ?? AgentSessionDescriptor(id: "companion-home", scope: "global")
        let turn = AgentTurnIdentity(session: session, turnID: currentUser.id)
        let currentMemoryEpoch = memory.context(for: session).epoch
        let isMemoryCurrent: @MainActor @Sendable () -> Bool = {
            self.scopeIsCurrent()
                && self.memory.permitsTurn(for: session, admittedAt: currentMemoryEpoch)
        }
        let journal = journalStore?.toolBatches(for: turn) ?? []
        if let footprintIntent {
            return .local(try await respondToFootprintDay(footprintIntent, input: currentUser, turn: turn, journal: journal,
                invocation: invocation, isMemoryCurrent: isMemoryCurrent, reportProgress: reportProgress))
        }
        let localOnly = Secrets.usesLocalOnlyRuntime
        if localOnly && (requestsMap || explicitLocation || currentUser.nearbyRequest != nil
            || (privateRecall == nil && CompanionNearbySearch.requestsCurrentLocation(intentText))) {
            return .local(.init(text: NSLocalizedString("companion.local.onlineSearchUnavailable",
                comment: "Online place search is unavailable in the local-only Mac runtime")))
        }
        let locationRequest = currentUser.nearbyRequest.flatMap { $0.state.isPending ? $0 : nil }
        let manualArea = locationRequest?.manualArea
        let constraints = CompanionNearbySearch.Constraints(intentText, amendments: locationRequest?.amendments ?? [])
        let addressStartsWalking = privateRecall == nil && !explicitLocation
            && CompanionNearbySearch.Constraints.excludesYesterdayVisits(in: intentText.lowercased())
            && CompanionNearbySearch.namesWalkingOrigin(intentText)
        if addressStartsWalking && frozenSearchCenter == nil { return .local(Self.mapLocationUnavailable) }
        let requestsImplicitMap = requestsMap && frozenSearchCenter == nil
        let map = requestsImplicitMap ? captureMapSearch(for: turn, mayAcquire: journal.isEmpty) : nil
        if requestsImplicitMap && map == nil { return .local(Self.mapLocationUnavailable) }
        let isNearby = usesToolRequestedLocation || locationRequest != nil || explicitLocation || (privateRecall == nil && frozenSearchCenter == nil && currentUser.quotedMessage == nil
            && CompanionNearbySearch.requestsCurrentLocation(intentText))
        let wantsDirections = CompanionNearbySearch.requestsDirections(locationRequest?.amendments.last ?? intentText)
        let asksForSuitability = constraints.soloDining || constraints.workFriendly
        let explicitRouteContext = explicitLocation && (!asksForSuitability || CompanionNearbySearch.requestsDirections(intentText))
        let routeEnabled = manualArea == nil && (explicitRouteContext || (isNearby && wantsDirections))
        let nearbyCard = isNearby && routeEnabled ? NearbyCardPublisher(id: currentUser.id, report: reportProgress) : nil
        defer { nearbyCard?.finish() }
        if isNearby, manualArea == nil {
            if locationRequest?.state == .manual || (locationRequest?.state == .denied && !acceptsLocationRequest) {
                return .local(.init(text: "", nearbyRequestState: locationRequest?.state))
            }
            let systemAuthorized = nearbyLocationAuthorized()
            if !systemAuthorized { nearbyLocationGrant = nil }
            let hasTaskAccess = systemAuthorized && (explicitLocation || hasNearbyLocationGrant(for: session))
            if !hasTaskAccess {
                guard acceptsLocationRequest else { return .local(.init(text: "", nearbyRequestState: .consent)) }
                if !systemAuthorized {
                    reportProgress?(.authorizingLocation)
                    let generation = nearbyGeneration
                    let status = try await requestNearbyPermission()
                    try checkScopeAuthority()
                    guard invocationID == invocation, nearbyGeneration == generation else { throw CancellationError() }
                    if status == .denied || status == .restricted { return .local(.init(text: "", nearbyRequestState: .denied)) }
                }
                guard grantNearbyLocationForCurrentSession() else { return .local(.init(text: "", nearbyRequestState: .consent)) }
            }
        }
        if isNearby { reportProgress?(manualArea == nil ? .locating : .tool("search_places")) }
        let nearby = isNearby ? try await captureNearbySearch(for: turn, constraints: constraints,
            manualArea: manualArea, routeEnabled: routeEnabled, requiresGrant: !explicitLocation && manualArea == nil,
            mayAcquire: journal.isEmpty || locationRequest != nil, invocation: invocation) : nil
        try checkScopeAuthority()
        if isNearby && nearby == nil {
            if manualArea != nil {
                return .local(.init(text: NSLocalizedString("companion.nearby.manualUnresolved",
                    value: "地图没能确认这个地点。可以加上城市名，或输入更具体的地标。", comment: "Public area resolution failed"),
                    nearbyRequestState: .manual))
            }
            if locationRequest != nil { return .local(.init(text: "", nearbyRequestState: .needsFix)) }
            return .local(Self.nearbyLocationUnavailable)
        }
        if acceptsLocationRequest, locationRequest != nil, let nearby, manualArea == nil {
            guard invocationID == invocation, isNearbyCurrent(nearby) else { throw CancellationError() }
            reportProgress?(.locationPreview(.init(turnID: turn.turnID, fix: nearby.fix)))
        }
        if let nearby, nearby.fix.isApproximate && nearby.constraints.walkingMinutes != nil && !routeEnabled && manualArea == nil {
            return .local(.init(text: "", nearbyRequestState: .needsAccuracy))
        }
        // Venue-constrained nearby turns used to be answered by a local
        // recommendation path. The backend loop owns that answer now, so the
        // device only freezes the authorized position and renders the result.
        nearbyCard?.card.phase = .searching
        nearbyCard?.publish()
        try checkScopeAuthority()
        guard invocationID == invocation else { throw CancellationError() }
        let localTime = ISO8601DateFormatter()
        let deviceZone = TimeZone.current
        localTime.timeZone = deviceZone
        // The backend owns the model turns now. The device freezes this turn's
        // context, hands it over and renders what comes back.
        let history = entries.dropLast().suffix(19).map { entry in
            CompanionRunContext.HistoryMessage(role: entry.role == .user ? "user" : "assistant",
                text: String(entry.text.unicodeScalars.prefix(600)))
        }
        // A public turn can run while memory is unreadable. Its active
        // commitments are private and must stay behind the read gate.
        let canReadMemory = memory.permitsRead(for: session, admittedAt: currentUser.memoryEpoch)
        var deviceTools = ["plan_route", "present_place", "save_place"]
        if privateRecall != nil, canReadMemory {
            deviceTools = [AgentPrivateRecall.tool.name]
        }
        let followUps: [CompanionRunContext.FollowUp]
        if let journalStore, privateRecall == nil, canReadMemory {
            deviceTools.append(Self.followUpTool.name)
            followUps = journalStore.activeCommitments.prefix(50).map {
                .init(id: $0.id.uuidString.lowercased(), title: String($0.title.unicodeScalars.prefix(160)))
            }
        } else {
            followUps = []
        }
        // A manually selected neighborhood is a public search center,
        // even when this turn originally asked for the device position.
        let deviceSearch = nearby?.manualArea == nil ? nearby : nil
        let selectedArea: CompanionRunContext.Area?
        if let nearby, let name = nearby.manualArea {
            selectedArea = .init(name: name, latitude: nearby.fix.latitude, longitude: nearby.fix.longitude)
        } else {
            selectedArea = Self.turnSearchArea(map: map, frozen: areaScope?.area, live: searchArea?())
        }
        let turnContext = CompanionRunContext(
            locale: LanguageService.shared.effectiveLocale.identifier,
            usesCurrentLocation: deviceSearch != nil,
            location: deviceSearch.map { search in
                CompanionRunContext.Fix(latitude: search.fix.latitude, longitude: search.fix.longitude,
                                        accuracy: search.fix.horizontalAccuracy, approximate: search.fix.isApproximate)
            },
            searchArea: selectedArea,
            placeScope: placeScope.flatMap { scope in
                guard scope.isValid, let latitude = scope.latitude, let longitude = scope.longitude else { return nil }
                return CompanionRunContext.Place(name: scope.name, latitude: latitude, longitude: longitude)
            },
            attachments: Self.attachmentTexts(currentUser),
            deviceTools: deviceTools,
            localTime: localTime.string(from: Date()),
            timeZone: deviceZone.identifier,
            history: history,
            followUps: followUps)
        return .ready(.init(messageID: currentUser.id, text: Self.turnText(currentUser), context: turnContext))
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

    /// Creates the run, polls it and answers the device tools the backend asks
    /// for until the run reaches a terminal state.
    func executeBackendTurn(_ request: CompanionTurnRequest, conversationID: UUID) async throws -> CompanionRun {
        if let backendTurn { return try await backendTurn(request, conversationID) }
        let expectedSession = journalStore?.agentSession ?? AgentSessionDescriptor(id: "companion-home", scope: "global")
        let memoryEpoch = memory.context(for: expectedSession).epoch
        let session = CompanionRunSession(client: CompanionRunClient(), toolExecutor: { [weak self] pending in
            guard let self else { return ["status": .string("error"), "error": .string("tool_unavailable")] }
            guard self.scopeIsCurrent(), !Task.isCancelled,
                  request.context.deviceTools.contains(pending.name),
                  self.memory.permitsTurn(for: expectedSession, admittedAt: memoryEpoch) else {
                return ["status": .string("error"), "error": .string("tool_unavailable")]
            }
            if pending.name == AgentPrivateRecall.tool.name {
                return self.recallDeviceRecords(pending, for: request)
            }
            if pending.name == Self.followUpTool.name {
                return await self.executeDeviceFollowUp(pending, for: request)
            }
            return await self.executeDeviceTool(pending, for: request)
        })
        let run = try await session.execute(conversationID: conversationID, messageID: request.messageID,
                                            text: request.text, context: request.context)
        try checkScopeAuthority()
        guard memory.permitsTurn(for: expectedSession, admittedAt: memoryEpoch) else { throw CancellationError() }
        return run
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
                                     for request: CompanionTurnRequest) -> [String: CompanionJSONValue] {
        guard request.context.deviceTools.contains(AgentPrivateRecall.tool.name),
              let journalStore,
              let entry = journalStore.entries.first(where: { $0.id == request.messageID && $0.role == .user }),
              let authorized = Self.privateRecallAuthorization(entry),
              memory.permitsRead(for: journalStore.agentSession, admittedAt: entry.memoryEpoch),
              let arguments = pending.arguments?.objectValue,
              let encoded = try? JSONEncoder().encode(arguments) else {
            return ["status": .string("error"), "error": .string("tool_unavailable")]
        }
        let response = AgentPrivateRecall.read(String(decoding: encoded, as: UTF8.self), authorized: authorized,
                                              memory: memory.context(for: journalStore.agentSession)) {
            try TravelerNoteStore().authoredNotesForRecall(limit: 1_001)
        }
        return (try? JSONDecoder().decode([String: CompanionJSONValue].self, from: Data(response.modelJSON.utf8)))
            ?? ["status": .string("error"), "error": .string("tool_unavailable")]
    }

    /// Runs one device tool the backend asked for. The backend never invents a
    /// device result, so a refusal is reported as a refusal.
    func executeDeviceTool(_ pending: CompanionRun.PendingTool,
                           for request: CompanionTurnRequest) async -> [String: CompanionJSONValue] {
        guard request.context.deviceTools.contains(pending.name), scopeIsCurrent(), !Task.isCancelled else {
            return ["status": .string("denied")]
        }
        return await toolBridge.execute(pending) { [weak self] in self?.authorizedRouteFix(for: request) }
    }

    /// A route may reuse only this turn's still-authorized snapshot. A new
    /// foreground sample must never silently replace a queued route origin.
    func authorizedRouteFix(for request: CompanionTurnRequest) -> CompanionNearbySearch.Fix? {
        guard request.context.usesCurrentLocation, let sent = request.context.location,
              let nearby = nearbySearch, nearby.turn.turnID == request.messageID,
              nearby.turn.session == (journalStore?.agentSession ?? .init(id: "companion-home", scope: "global")),
              nearby.routeEnabled, nearby.manualArea == nil, !Task.isCancelled,
              nearby.fix.latitude == sent.latitude, nearby.fix.longitude == sent.longitude,
              isLocationRequestForeground(), isNearbyCurrent(nearby) else { return nil }
        return nearby.fix
    }

    /// The backend already replied in the language of the user's message. The
    /// device renders that reply as it is and never replaces it with a local
    /// fallback text. Sources and the tool trace become the visible evidence.
    ///
    /// A run the device cannot render is a failure, not an empty reply: the
    /// reason the backend reported travels with it.
    func reply(for run: CompanionRun) throws -> CompanionHomeAgentResult {
        guard let output = run.result else {
            throw ReplyFailure.noReply(status: run.status, reason: run.error)
        }
        var sourceTitles: [String] = []
        for source in output.sources ?? [] {
            sourceTitles.append(Self.sourceLabel(kind: Self.replyText("companion.source.thisTurnSearch", "本轮检索"),
                                                 title: source, url: nil))
        }
        for call in output.toolCalls ?? [] {
            sourceTitles.append(Self.sourceLabel(kind: Self.replyText("companion.source.tool", "工具"),
                                                 title: call.name + " · " + call.status, url: nil))
        }
        var result = CompanionHomeAgentResult(text: output.reply, sourceTitles: sourceTitles)
        if output.toolCalls?.contains(where: {
            $0.status == "ok" && ["get_footprint_day", "get_footprint_timeline"].contains($0.name)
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
        let constraints: CompanionNearbySearch.Constraints
        let yesterday: DateInterval?
        let yesterdayVisits: [FootprintEntry]?
        let footprintScope: CompanionVisitEvidenceScope?
        let generation: UUID
        let routeEnabled: Bool
        let accuracyAuthorization: CLAccuracyAuthorization?
        let manualArea: String?
        let requiresGrant: Bool
    }

    private struct MapSearch {
        let turn: AgentTurnIdentity
        let origin: AgentToolOriginSnapshot
        let generation: UUID
    }

    func invalidateForegroundNearbySearch(preservingGrant: Bool = false) {
        nearbyGeneration = UUID()
        nearbySearch = nil
        mapSearch = nil
        if !preservingGrant { nearbyLocationGrant = nil }
    }

    @discardableResult
    func grantNearbyLocationForCurrentSession() -> Bool {
        guard scopeIsCurrent(), nearbyLocationAuthorized() else { return false }
        let duration = Duration.seconds(CompanionNearbySearch.locationGrantHours * 60 * 60)
        nearbyLocationGrant = .init(expiresAt: nearbyGrantNow().advanced(by: duration),
            session: journalStore?.agentSession ?? .init(id: "companion-home", scope: "global"),
            accuracy: nearbyAccuracyAuthorization())
        return true
    }

    private func hasNearbyLocationGrant(for session: AgentSessionDescriptor) -> Bool {
        guard let grant = nearbyLocationGrant else { return false }
        guard grant.session == session, grant.expiresAt > nearbyGrantNow(), grant.accuracy == nearbyAccuracyAuthorization() else {
            nearbyLocationGrant = nil
            return false
        }
        return true
    }

    func replanNearbyRoute(turnID: UUID, placeID: String, mode: String, onRouting: () -> Void) async throws
        -> CompanionCurrentLocationRoute.Receipt {
        try checkScopeAuthority()
        let generation = nearbyGeneration
        let session = journalStore?.agentSession
        if !nearbyLocationAuthorized() {
            let status = try await requestNearbyPermission()
            try checkScopeAuthority()
            if status == .denied || status == .restricted { throw NearbyRouteActionError.permissionRequired }
            guard nearbyLocationAuthorized() else { throw NearbyRouteActionError.locationUnavailable }
        }
        let accuracy = nearbyAccuracyAuthorization()
        func isCurrent() -> Bool {
            scopeIsCurrent() && !Task.isCancelled && nearbyGeneration == generation && nearbyLocationAuthorized()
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

    static func isLocalNearbySearch(_ entry: CompanionHomeEntry) -> Bool {
        if entry.nearbyRequest?.state.isPending == true || explicitlyUsesLocation(entry) { return true }
        return entry.quotedMessage == nil && frozenSearchCenter(for: entry) == nil
            && CompanionNearbySearch.requestsCurrentLocation(locationIntentText(entry))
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
        .init(latitude: fix.latitude, longitude: fix.longitude, expiresAt: Date().addingTimeInterval(55),
              isApproximate: fix.isApproximate, horizontalAccuracy: fix.horizontalAccuracy)
    }

    private func captureMapSearch(for turn: AgentTurnIdentity, mayAcquire: Bool) -> MapSearch? {
        if let mapSearch, mapSearch.turn == turn { return isSearchCurrent(nil, map: mapSearch) ? mapSearch : nil }
        guard mayAcquire, let origin = toolRouter?.companionPublicMapOrigin else { return nil }
        let search = MapSearch(turn: turn, origin: origin, generation: nearbyGeneration)
        mapSearch = search
        return search
    }

    private func captureNearbySearch(for turn: AgentTurnIdentity, constraints initialConstraints: CompanionNearbySearch.Constraints, manualArea: String?,
                                     routeEnabled: Bool, requiresGrant: Bool, mayAcquire: Bool, invocation: UUID) async throws -> NearbySearch? {
        try checkScopeAuthority()
        if let nearbySearch, nearbySearch.turn == turn, nearbySearch.manualArea == manualArea,
           nearbySearch.routeEnabled == routeEnabled, nearbySearch.requiresGrant == requiresGrant {
            return isNearbyCurrent(nearbySearch) ? nearbySearch : nil
        }
        let generation = nearbyGeneration
        guard mayAcquire else { return nil }
        let candidate: CompanionNearbySearch.Fix?
        if let area = manualArea {
            do { candidate = try await resolveNearbyArea(area) }
            catch is CancellationError { throw CancellationError() }
            catch { candidate = nil }
        } else {
            guard nearbyLocationAuthorized() else { return nil }
            candidate = try await acquireNearbyFix {
                scopeIsCurrent() && nearbyGeneration == generation && invocationID == invocation && nearbyLocationAuthorized()
                    && (!requiresGrant || hasNearbyLocationGrant(for: turn.session))
            }
        }
        try checkScopeAuthority()
        guard invocationID == invocation else { throw CancellationError() }
        guard nearbyGeneration == generation, var fix = candidate, fix.isFresh() else { return nil }
        let manual = manualArea != nil
        let accuracy = manual ? nil : nearbyAccuracyAuthorization()
        if routeEnabled { fix = Self.routeFix(from: fix) }
        let origin: AgentToolOriginSnapshot
        if let toolRouter, !manual {
            guard let captured = toolRouter.companionForegroundOrigin(fix) else { return nil }
            origin = captured
        } else {
            origin = .init(source: manual ? "explicit_coordinates" : "authorized_location",
                           latitude: fix.latitude, longitude: fix.longitude,
                           foregroundExpiresAt: manual ? nil : fix.expiresAt)
        }
        var constraints = initialConstraints
        if constraints.venue == .restaurant, constraints.budgetCNY == nil, constraints.allowsStandingBudget,
           CoordinateConverter.isInsideChinaMainland(.init(latitude: fix.latitude, longitude: fix.longitude)) {
            constraints.budgetCNY = memory.context(for: turn.session).diningBudgetCNY
        }
        let calendar = Calendar.current
        let footprintScope = constraints.excludesYesterdayVisits ? nearbyFootprintEvidenceScope() : nil
        let yesterday = constraints.excludesYesterdayVisits
            ? calendar.date(byAdding: .day, value: -1, to: Date()).flatMap { calendar.dateInterval(of: .day, for: $0) }
            : nil
        let yesterdayVisits: [FootprintEntry]?
        if let yesterday, footprintScope != nil { yesterdayVisits = try? await nearbyYesterdayVisits(yesterday) }
        else { yesterdayVisits = nil }
        try Task.checkCancellation()
        guard invocationID == invocation else { throw CancellationError() }
        let search = NearbySearch(turn: turn, fix: fix, origin: origin, constraints: constraints, yesterday: yesterday,
                                  yesterdayVisits: yesterdayVisits, footprintScope: footprintScope, generation: generation,
                                  routeEnabled: routeEnabled, accuracyAuthorization: accuracy,
                                  manualArea: manualArea, requiresGrant: requiresGrant)
        guard isNearbyCurrent(search) else { return nil }
        nearbySearch = search
        return search
    }

    private func isNearbyCurrent(_ nearby: NearbySearch?) -> Bool {
        guard scopeIsCurrent() else { return false }
        guard let nearby else { return true }
        guard nearby.generation == nearbyGeneration, nearby.fix.isFresh() else { return false }
        if let footprintScope = nearby.footprintScope, nearbyFootprintEvidenceScope() != footprintScope { return false }
        if nearby.manualArea != nil { return true }
        guard nearbyLocationAuthorized(),
              nearby.accuracyAuthorization == nearbyAccuracyAuthorization(),
              !nearby.requiresGrant || hasNearbyLocationGrant(for: nearby.turn.session) else { return false }
        if !nearby.routeEnabled {
            guard let latest = currentNearbyFix(), latest.isFresh(), latest.isApproximate == nearby.fix.isApproximate else { return false }
        }
        return toolRouter?.isCompanionForegroundOriginCurrent(nearby.origin) ?? true
    }

    private func isSearchCurrent(_ nearby: NearbySearch?, map: MapSearch?) -> Bool {
        guard scopeIsCurrent() else { return false }
        if let map {
            return map.generation == nearbyGeneration && toolRouter?.isCompanionPublicMapOriginCurrent(map.origin) == true
        }
        return isNearbyCurrent(nearby)
    }

    private static var mapLocationUnavailable: CompanionHomeAgentResult {
        .init(text: NSLocalizedString("companion.nearby.mapUnavailable",
            value: "请先在地图上选个范围，我就能查询那片区域。",
            comment: "Map-only nearby search needs a selected public area"), requestsSearchArea: true)
    }

    private static var nearbyLocationUnavailable: CompanionHomeAgentResult {
        .init(text: NSLocalizedString("companion.nearby.locationUnavailable",
            value: "暂时读不到你当前的位置。可以重新定位，或在地图上选个范围。",
            comment: "Companion nearby search needs a location or selected map area"),
            requestsSearchArea: true, locationProblem: .unavailable)
    }

    private static var nearbyPermissionRequired: CompanionHomeAgentResult {
        .init(text: NSLocalizedString("companion.location.permissionRequired",
            value: "请在系统设置里允许 Roamorrow 在使用 App 期间访问位置，然后重新定位。",
            comment: "Chat location permission is denied"), requestsSearchArea: true, locationProblem: .permission)
    }

    private static func routeFailureReply(_ route: CompanionCurrentLocationRoute.Receipt) -> CompanionHomeAgentResult? {
        switch route.status {
        case .ok where route.legs?.isEmpty == false:
            return nil
        case .locationTooCoarse:
            return .init(text: NSLocalizedString("companion.location.routeAccuracy",
                value: "当前位置的精度不足以估算路线。可以在系统设置开启精确位置，再重新定位。",
                comment: "The location is too approximate for directions"), locationProblem: .accuracy)
        case .destinationAmbiguous:
            let question = NSLocalizedString("companion.location.routeAmbiguous",
                value: "地图找到了几个可能的终点。你指的是哪一个？", comment: "Clarify which route destination to use")
            let choices = route.choices ?? []
            return .init(text: ([question] + choices.map { "• " + $0 }).joined(separator: "\n"))
        case .destinationUnavailable:
            return .init(text: NSLocalizedString("companion.location.routeDestinationUnavailable",
                value: "地图暂时找不到这个终点。可以试试完整地名或地址。", comment: "Route destination was not resolved"))
        case .ok, .invalidRequest, .routeUnavailable:
            return .init(text: NSLocalizedString("companion.location.routeUnavailable",
                value: "地图暂时算不出这条路线。可以重发请求，或换一种出行方式。", comment: "Directions provider could not calculate the route"))
        }
    }

    private static func nearbyWithoutResults(messages: [VoiceAgentSession.Message], search: NearbySearch?) -> CompanionHomeAgentResult {
        let searched = messages.contains { message in
            guard message.role == .tool, message.name == "search_places", let content = message.content,
                  let outcome = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] else { return false }
            return outcome["nearby_provider_completed"] as? Bool == true
        }
        var result: CompanionHomeAgentResult
        if searched {
            if search?.constraints.hasVenueConditions == true {
                result = .init(text: NSLocalizedString("companion.nearby.conditionsUnverified",
                    value: "这次没能核实有地点满足你要求的条件。可以换个范围，或向店家确认营业与饮食信息。",
                    comment: "No nearby places with verified venue conditions"), requestsSearchArea: true)
            } else if search?.constraints.walkingMinutes != nil {
                result = .init(text: NSLocalizedString("companion.nearby.walkUnverified",
                    value: "这次没能核实符合步行时限的地点。可以放宽时间或在地图上换一个搜索范围。",
                    comment: "No verified nearby walking itinerary"), requestsSearchArea: true)
            } else {
                result = .init(text: NSLocalizedString("companion.nearby.noMatches",
                    value: "这次在你附近没有查到符合条件的地点。可以换个关键词或在地图上选另一片区域。",
                    comment: "Companion nearby search returned no matching results"), requestsSearchArea: true)
            }
        } else {
            result = .init(text: NSLocalizedString("companion.nearby.searchUnavailable",
                value: "这次附近查询没能完成。你可以稍后再试，也可以在地图上直接搜索。",
                comment: "Companion nearby search was unavailable"), requestsSearchArea: true)
        }
        if let search, let caution = footprintCaution(search) { result.text += "\n\n" + caution }
        return result
    }

    private static func nearbyConstraintSummary(_ search: NearbySearch?) -> String? {
        guard let search else { return nil }
        var notes: [String] = []
        if search.constraints.hasVenueConditions {
            notes.append(NSLocalizedString("companion.nearby.conditionsVerified",
                value: "地点资料显示这些地点符合你要求的条件。",
                comment: "Nearby venues meet requested conditions according to venue evidence"))
        }
        if let minutes = search.constraints.walkingMinutes {
            let format = NSLocalizedString("companion.nearby.walkingWithin",
                value: "这些地点的地图路线估计在步行 %d 分钟内。点开卡片可以在地图上查看。",
                comment: "Nearby results with verified walking estimates")
            notes.append(String(format: format, minutes))
        }
        if let note = footprintCaution(search) { notes.append(note) }
        return notes.isEmpty ? nil : notes.joined(separator: "\n\n")
    }

    private static func footprintCaution(_ search: NearbySearch) -> String? {
        guard search.constraints.excludesYesterdayVisits else { return nil }
        if search.yesterdayVisits == nil {
            return NSLocalizedString("companion.nearby.footprintUnavailable",
                value: "暂时读不到昨天的足迹，无法核对你是否去过这些地点。",
                comment: "Yesterday's footprint history could not be read")
        }
        return NSLocalizedString("companion.nearby.footprintPartial",
            value: "已排除昨天足迹里确认到访的地点。足迹可能有缺口，其他地点也可能去过。",
            comment: "Yesterday's recorded visits were excluded, but footprint coverage is partial")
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

    private static func estimateWalkingTime(from fix: CompanionNearbySearch.Fix, to experience: Experience) async throws -> TimeInterval? {
        guard let destination = experience.coordinate else { return nil }
        let origin = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
        let space = MapKitCoordinateSpace.shared
        try await space.prepare(near: origin)
        try await space.prepare(near: destination)
        guard let from = space.searchCoordinate(origin), let to = space.searchCoordinate(destination) else { return nil }
        try Task.checkCancellation()
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        request.transportType = .walking
        return try await MKDirections(request: request).calculateETA().expectedTravelTime
    }

    private func groundedNearbyExecution(_ execution: VoiceAgentToolRouter.CompanionPlaceSearchResult,
                                         search: NearbySearch) async throws -> VoiceAgentToolRouter.CompanionPlaceSearchResult {
        try Task.checkCancellation()
        guard isNearbyCurrent(search) else { throw CancellationError() }
        guard var payload = try? JSONSerialization.jsonObject(with: Data(execution.raw.utf8)) as? [String: Any],
              payload["ok"] as? Bool == true,
              payload["origin_source"] as? String == search.origin.source else { return .init(raw: execution.raw) }
        let constraints = search.constraints
        guard constraints.needsAssessment || search.manualArea != nil
                || execution.evidence.values.contains(where: { $0.opening().conflictingSource != nil }) else { return execution }
        let candidates: [Experience]
        if case .experiences(let returned) = execution.effect { candidates = returned }
        else { candidates = [] }
        if constraints.excludesYesterdayVisits {
            payload["footprint_coverage"] = search.yesterdayVisits == nil ? "unavailable" : "partial"
        }
        var verified: [Experience] = []
        var unverified: [Experience] = []
        var estimates: [String: Double] = [:]
        var assessments: [[String: Any]] = []
        var walkingLookupsRemaining = constraints.usesEvidenceSelection || search.manualArea != nil ? 8 : 3
        let ranked = candidates.map { candidate in
            let evidence = execution.evidence[candidate.id]
            let opening = evidence?.opening()
            return (candidate: candidate, evidence: evidence, opening: opening, match: constraints.venueMatch(evidence, opening: opening))
        }.sorted { $0.match.rawValue < $1.match.rawValue }
        for (candidate, evidence, opening, match) in ranked {
            if Self.confirmedVisit(to: candidate, in: search.yesterdayVisits ?? [], day: search.yesterday) { continue }
            let openNow = opening?.status ?? .unknown
            let dietary = Dictionary(uniqueKeysWithValues: constraints.dietaryRequirements.map {
                ($0, evidence?.dietary[$0] ?? .unknown)
            })
            // The recommendation renderer labels unknown suitability on each option.
            var passesRequiredConditions = match == .verified || (match == .unverifiedSuitability && !search.routeEnabled)
            var record: [String: Any] = ["experience_id": candidate.id, "name": candidate.shortName]
            if constraints.asksForOpenNow || constraints.usesEvidenceSelection || opening?.conflictingSource != nil {
                record["open_now"] = openNow.rawValue
                record["opening_hours"] = evidence?.hours
            }
            if let conflictingSource = opening?.conflictingSource {
                record["opening_conflict_source"] = conflictingSource
                record["opening_notice_priority"] = opening?.noticeTakesPriority
                record["listing_open_now"] = evidence?.openNow.rawValue
            }
            if !dietary.isEmpty { record["dietary"] = dietary.mapValues(\.rawValue) }
            record["source"] = evidence?.source
            record["price_per_person_cny"] = evidence?.priceCNY
            record["price_source"] = evidence?.priceSource
            if constraints.soloDining { record["solo_friendly"] = evidence?.soloFriendly.rawValue ?? "unknown" }
            if constraints.workFriendly { record["work_friendly"] = evidence?.workFriendly.rawValue ?? "unknown" }
            if let limit = constraints.walkingMinutes, passesRequiredConditions {
                passesRequiredConditions = false
                if !search.fix.isApproximate, walkingLookupsRemaining > 0 {
                    walkingLookupsRemaining -= 1
                    try Task.checkCancellation()
                    guard isNearbyCurrent(search) else { throw CancellationError() }
                    let estimate = try? await nearbyWalkingTime(search.fix, candidate)
                    try Task.checkCancellation()
                    guard isNearbyCurrent(search) else { throw CancellationError() }
                    if let estimate, estimate.isFinite, estimate >= 0 {
                        estimates[candidate.id] = estimate
                        record["walking_seconds"] = estimate
                        passesRequiredConditions = estimate <= Double(limit * 60)
                    }
                }
            }
            record["matches"] = passesRequiredConditions && match == .verified
            assessments.append(record)
            if passesRequiredConditions {
                if match == .verified { verified.append(candidate) }
                else { unverified.append(candidate) }
            }
        }
        var eligible = verified.isEmpty ? unverified : verified
        if constraints.walkingMinutes != nil { payload["walking_eta_seconds_from_apple_maps"] = estimates }
        if constraints.usesEvidenceSelection, !estimates.isEmpty {
            eligible.sort { (estimates[$0.id] ?? .infinity) < (estimates[$1.id] ?? .infinity) }
        }
        payload["constraint_assessment"] = assessments
        payload["eligible_count"] = eligible.count
        payload["results"] = eligible.map { ["experience_id": $0.id, "title": $0.title] }
        let receipt = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return .init(raw: String(decoding: receipt, as: UTF8.self), effect: eligible.isEmpty ? nil : .experiences(eligible))
    }

    private func recommendNearby(_ search: NearbySearch, request: CompanionNearbySearch.Request?, invocation: UUID,
                                 reportProgress: (@MainActor @Sendable (Progress) -> Void)?,
                                 isMemoryCurrent: @MainActor @Sendable @escaping () -> Bool) async throws
        -> CompanionHomeAgentResult {
        guard let venue = search.constraints.venue, let journalStore else { throw Failure.checkpointUnavailable }
        let query = try JSONSerialization.data(withJSONObject: ["query": venue.query, "categories": [venue.category],
            "radius_meters": max(search.fix.minimumSearchRadius, 2_000), "progressive": false], options: [.sortedKeys])
        let batchID = request?.attemptID ?? invocation
        let call = VoiceAgentSession.ToolCall(id: "nearby-\(batchID.uuidString)", name: "search_places",
            argumentsJSON: String(decoding: query, as: UTF8.self))
        let batch = journalStore.toolBatches(for: search.turn).first { $0.id == batchID }
            ?? .init(id: batchID, calls: [checkpoint(for: call, frozenSearchCenter: nil, nearby: search, map: nil)])
        var messages: [VoiceAgentSession.Message] = []
        let (sources, placeIDs) = try await finishBatch(batch, turn: search.turn, invocation: invocation,
            messages: &messages, reportProgress: reportProgress, frozenSearchCenter: nil, nearby: search,
            map: nil, allowedNames: ["search_places"], nearbyCard: nil, isMemoryCurrent: isMemoryCurrent)
        let choices = Array(placeIDs.prefix(3))
        var paragraphs: [String] = []
        if let area = search.manualArea {
            let format = NSLocalizedString("companion.nearby.manualResults", value: "以你指定的 %@ 为中心查询。", comment: "Result origin is a public landmark")
            paragraphs.append(String(format: format, area))
        }
        if choices.isEmpty {
            if search.manualArea != nil, search.fix.isApproximate, search.constraints.walkingMinutes != nil {
                paragraphs.append(NSLocalizedString("companion.nearby.manualAccuracy",
                    value: "这个范围太大，无法核实步行时间。能给我一个具体地标或地址吗？", comment: "Manual area needs a specific walking starting point"))
                return .init(text: paragraphs.joined(separator: "\n\n"), nearbyRequestState: .manual)
            }
            let failed = Self.nearbyWithoutResults(messages: messages, search: search)
            if Self.nearbyPayload(messages)?["nearby_provider_completed"] as? Bool == true {
                paragraphs.append(NSLocalizedString("companion.nearby.noVerifiedMatches",
                    value: "这次查到的地点里，没有能核实满足全部条件的。你愿意放宽哪一项？", comment: "No verified choices meet all requested constraints"))
            } else { paragraphs.append(failed.text) }
        } else {
            let rows = Self.nearbyPayload(messages)?["constraint_assessment"] as? [[String: Any]] ?? []
            let selected = choices.compactMap { id in rows.first { $0["experience_id"] as? String == id } }
            let allVerified = selected.count == choices.count && selected.allSatisfy { $0["matches"] as? Bool == true }
            let count = allVerified
                ? NSLocalizedString("companion.nearby.verifiedCount", value: "查到 %d 个能核实满足条件的地点。", comment: "Number of verified nearby results")
                : NSLocalizedString("companion.nearby.resultsCount", value: "地图上查到 %d 个地点。", comment: "Number of grounded map results")
            paragraphs.append(String(format: count, choices.count))
            if !selected.isEmpty {
                paragraphs.append(selected.map(Self.recommendationDetails).joined(separator: "\n"))
            }
        }
        if let conflict = Self.openingConflict(messages) { paragraphs.append(conflict) }
        return .init(text: paragraphs.joined(separator: "\n\n"), sourceTitles: Array(Set(sources)).sorted(),
                     placeID: choices.first, placeIDs: choices)
    }

    private static func nearbyPayload(_ messages: [VoiceAgentSession.Message]) -> [String: Any]? {
        guard let receipt = messages.last(where: { $0.role == .tool && $0.name == "search_places" })?.content else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(receipt.utf8)) as? [String: Any]
    }

    private static func recommendationDetails(_ record: [String: Any]) -> String {
        let name = String((record["name"] as? String ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").prefix(120))
        var details: [String] = []
        if let price = record["price_per_person_cny"] as? Int, let source = record["price_source"] as? String {
            let format = NSLocalizedString("companion.nearby.priceEvidence", value: "人均 ¥%d（%@）", comment: "Reported price per person and its source")
            details.append(String(format: format, price, source))
        }
        if let seconds = record["walking_seconds"] as? Double, (0...6_000).contains(seconds) {
            let format = NSLocalizedString("companion.nearby.walkingEvidence", value: "Apple 地图估算步行约 %d 分钟", comment: "Verified walking estimate in minutes")
            details.append(String(format: format, max(1, Int(ceil(seconds / 60)))))
        }
        if let hours = record["opening_hours"] as? String { details.append(hours) }
        switch record["open_now"] as? String {
        case "yes": details.append(NSLocalizedString("companion.nearby.openEvidence", value: "资料显示正在营业", comment: "Venue evidence reports open now"))
        case "no": details.append(NSLocalizedString("companion.nearby.closedEvidence", value: "资料显示当前未营业", comment: "Venue evidence reports currently closed"))
        case .some: details.append(NSLocalizedString("companion.nearby.unknownOpening", value: "当前营业状态待核实", comment: "Current hours unverified"))
        default: break
        }
        if record["solo_friendly"] as? String == "yes" {
            details.append(NSLocalizedString("companion.nearby.soloEvidence", value: "资料注明适合单人用餐", comment: "Source supports solo dining"))
        } else if record["solo_friendly"] as? String == "unknown" {
            details.append(NSLocalizedString("companion.nearby.soloUnverified", value: "是否适合单人用餐待核实", comment: "Solo-dining suitability is unverified"))
        }
        if record["work_friendly"] as? String == "yes" {
            details.append(NSLocalizedString("companion.nearby.workEvidence", value: "资料注明适合办公", comment: "Source supports working at a venue"))
        } else if record["work_friendly"] as? String == "unknown" {
            details.append(NSLocalizedString("companion.nearby.workUnverified", value: "是否适合办公待核实", comment: "Suitability for working is unverified"))
        }
        return "• " + ([name] + details).joined(separator: " · ")
    }

    private static func openingConflict(_ messages: [VoiceAgentSession.Message]) -> String? {
        let rows = nearbyPayload(messages)?["constraint_assessment"] as? [[String: Any]] ?? []
        guard let row = rows.first(where: { $0["opening_conflict_source"] != nil }),
              let name = row["name"] as? String, let listing = row["source"] as? String,
              let notice = row["opening_conflict_source"] as? String else { return nil }
        let conflict = NSLocalizedString("companion.nearby.openingConflict",
            value: "%@ 的营业信息有冲突（%@、%@）。", comment: "Venue and two sources with inconsistent opening information")
        let outcome: String
        switch (row["opening_notice_priority"] as? Bool, row["open_now"] as? String) {
        case (true?, "no"?):
            outcome = NSLocalizedString("companion.nearby.noticeClosed", value: "采纳店家较新的休息公告，已排除这家店。", comment: "A timely merchant closure notice overrides the listing")
        case (true?, "yes"?):
            outcome = NSLocalizedString("companion.nearby.noticeOpen", value: "按较新的店家公告判断目前营业。", comment: "A timely merchant opening notice overrides the listing")
        default:
            outcome = NSLocalizedString("companion.nearby.conflictUnknown", value: "目前无法确认营业，已排除这家店。", comment: "Conflicting evidence cannot verify current opening")
        }
        return String(format: conflict, name, listing, notice) + " " + outcome
    }

    private static func confirmedVisit(to candidate: Experience, in entries: [FootprintEntry], day: DateInterval?) -> Bool {
        guard let coordinate = candidate.coordinate, let day else { return false }
        let startsAt = FootprintEntry.timestamp(day.start)
        let endsAt = FootprintEntry.timestamp(day.end)
        let destination = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let candidateNames = [candidate.title, candidate.shortName].map(normalizedVisitName)
        return entries.contains { entry in
            guard entry.kind == .visit, entry.deleted != true, let end = entry.end,
                  entry.at < endsAt, end > startsAt, min(end, endsAt) - max(entry.at, startsAt) >= 600_000,
                  let accuracy = entry.accuracy, (0...35).contains(accuracy),
                  let name = entry.label.map(normalizedVisitName), !name.isEmpty, candidateNames.contains(name),
                  let coordinate = entry.coordinate else { return false }
            return destination.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)) <= 40
        }
    }

    private static func normalizedVisitName(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func legacySearchNeedsConfirmation(_ call: AgentToolCheckpoint, frozenSearchCenter: FrozenSearchCenter?) -> Bool {
        guard call.name == "search_places", call.state == .planned, call.resolvedArgumentsJSON == nil,
              frozenSearchCenter == nil else { return false }
        guard let args = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) as? [String: Any],
              let latitude = args["latitude"] as? NSNumber, let longitude = args["longitude"] as? NSNumber,
              CFGetTypeID(latitude) != CFBooleanGetTypeID(), CFGetTypeID(longitude) != CFBooleanGetTypeID(),
              latitude.doubleValue.isFinite, longitude.doubleValue.isFinite,
              (-90...90).contains(latitude.doubleValue), (-180...180).contains(longitude.doubleValue) else { return true }
        return false
    }

    private func checkpoint(for original: VoiceAgentSession.ToolCall, frozenSearchCenter: FrozenSearchCenter?,
                            nearby: NearbySearch?, map: MapSearch?) -> AgentToolCheckpoint {
        if (nearby != nil || map != nil) && original.name == "search_places" {
            let bounded = CompanionNearbySearch.boundedArguments(original.argumentsJSON,
                minimumRadius: nearby?.fix.minimumSearchRadius ?? 500)
            return .init(id: original.id, name: original.name, argumentsJSON: original.argumentsJSON,
                         resolvedArgumentsJSON: bounded ?? original.argumentsJSON)
        }
        switch Self.prepareSearchExecution(original, center: frozenSearchCenter) {
        case .blocked:
            return .init(id: original.id, name: original.name, argumentsJSON: original.argumentsJSON,
                         resolvedArgumentsJSON: original.argumentsJSON)
        case .request(let scoped):
            // Capture provenance before resolving an implicit origin into coordinates.
            // An explicit persisted entry scope remains an explicit coordinate request.
            let origin = toolRouter?.originForExecution(scoped)
            if origin?.source == "authorized_location" {
                return .init(id: original.id, name: original.name, argumentsJSON: original.argumentsJSON,
                             resolvedArgumentsJSON: scoped.argumentsJSON)
            }
            let resolved = toolRouter?.prepareForExecution(scoped).argumentsJSON ?? scoped.argumentsJSON
            return .init(id: original.id, name: original.name, argumentsJSON: original.argumentsJSON,
                         resolvedArgumentsJSON: resolved, resolvedOrigin: origin)
        }
    }

    private func resolvedExecutionArguments(_ call: VoiceAgentSession.ToolCall, frozenSearchCenter: FrozenSearchCenter?) -> String {
        switch Self.prepareSearchExecution(call, center: frozenSearchCenter) {
        case .blocked: return call.argumentsJSON
        case .request(let scoped):
            guard toolRouter?.originForExecution(scoped)?.source != "authorized_location" else { return scoped.argumentsJSON }
            return toolRouter?.prepareForExecution(scoped).argumentsJSON ?? scoped.argumentsJSON
        }
    }

    private func finishBatch(_ batch: CompanionHomeToolBatch, turn: AgentTurnIdentity, invocation: UUID,
                             messages: inout [VoiceAgentSession.Message], reportProgress: (@MainActor @Sendable (Progress) -> Void)?,
                             frozenSearchCenter: FrozenSearchCenter?, nearby: NearbySearch?, map: MapSearch?,
                             allowedNames: Set<String>, nearbyCard: NearbyCardPublisher?,
                             recallCoverage: AgentPrivateRecall.ExhaustiveCoverage? = nil,
                             isMemoryCurrent: @MainActor @escaping () -> Bool) async throws -> ([String], [String]) {
        guard let journalStore else { throw Failure.checkpointUnavailable }
        try checkScopeAuthority()
        guard invocationID == invocation, journalStore.agentSession == turn.session, isMemoryCurrent() else {
            throw CancellationError()
        }
        // Pre-runtime pending plans have no resolved arguments. Capture and persist
        // the authorized execution input before the shared executor claims the call.
        let persistedCalls = journalStore.toolBatches(for: turn).first(where: { $0.id == batch.id })?.calls ?? []
        if let epoch = batch.context?.memoryEpoch, !memory.permitsTurn(for: turn.session, admittedAt: epoch),
           persistedCalls.contains(where: { $0.state == .planned }) {
            throw Failure.checkpointUnavailable
        }
        guard isMemoryCurrent() else { throw CancellationError() }
        for call in persistedCalls where call.state == .planned && call.resolvedArgumentsJSON == nil
            && call.implementationVersion == AgentToolCheckpoint.currentImplementationVersion {
            if Self.legacySearchNeedsConfirmation(call, frozenSearchCenter: frozenSearchCenter) {
                var uncertain = call
                uncertain.state = .uncertain
                uncertain.resultJSON = Self.searchScopeProblem("legacy_search_scope_unavailable", outcome: "needs_confirmation",
                    message: "The old search plan did not preserve its original area. Ask the user to start a new question with an explicit area; do not resolve this old plan from the live map.")
                guard journalStore.saveResult(uncertain, for: turn) else { throw Failure.checkpointUnavailable }
                continue
            }
            let requested = VoiceAgentSession.ToolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON)
            guard journalStore.resolvePendingToolArguments(callID: call.id,
                argumentsJSON: resolvedExecutionArguments(requested, frozenSearchCenter: frozenSearchCenter), for: turn) else {
                throw Failure.checkpointUnavailable
            }
        }
        let results = try await executor.execute(batch, for: turn, journal: journalStore, allowedTools: allowedNames,
            isCurrent: { self.invocationID == invocation && journalStore.agentSession == turn.session && !Task.isCancelled
                && self.isSearchCurrent(nearby, map: map) && isMemoryCurrent() }) { planned in
            reportProgress?(.tool(planned.name))
            if planned.name == AgentPrivateRecall.tool.name {
                // Journal the read intent without persisting a copy of private
                // evidence. Reauthorize and resolve from local state below.
                var completed = planned
                completed.resultJSON = "{}"
                completed.state = .completed
                return completed
            }
            if planned.name == "manage_follow_up" {
                guard let completed = journalStore.executeFollowUpCheckpoint(entryID: turn.turnID, callID: planned.id) else {
                    throw Failure.checkpointUnavailable
                }
                return completed
            }
            if planned.name == CompanionCurrentLocationRoute.tool.name {
                guard let nearby, nearby.routeEnabled else { throw Failure.toolLimit }
                let outcome: CompanionCurrentLocationRoute.Receipt
                var presentedPlaceID: String?
                if var request = CompanionCurrentLocationRoute.Input(planned.argumentsJSON) {
                    let searchedIDs = Set(journalStore.toolBatches(for: turn).flatMap(\.calls)
                        .filter { $0.name == "search_places" && $0.state == .completed }.flatMap(\.placeIDs))
                    for stop in request.stops where searchedIDs.contains(stop) {
                        guard let experience = self.experienceService.getExperience(id: stop),
                              let coordinate = experience.coordinate else { continue }
                        request.nearbyStops[stop] = .init(name: experience.shortName, coordinate: coordinate)
                    }
                    if request.stops.count == 1, let stop = request.stops.first, let nearbyCard {
                        let matches = nearbyCard.card.candidates.filter { $0.id == stop || $0.name == stop }
                        if matches.count == 1, let selected = matches.first,
                           let experience = self.experienceService.getExperience(id: selected.id),
                           let coordinate = experience.coordinate {
                            request.nearbyStops[stop] = .init(name: experience.shortName, coordinate: coordinate)
                            presentedPlaceID = selected.id
                        }
                        if let presentedPlaceID {
                            nearbyCard.card.beginRoute(to: presentedPlaceID, mode: request.mode.rawValue)
                            nearbyCard.publish()
                        }
                    }
                    outcome = try await self.routeFromCurrentLocation(nearby.fix, request) {
                        self.scopeIsCurrent() && self.invocationID == invocation && journalStore.agentSession == turn.session && !Task.isCancelled
                            && self.isNearbyCurrent(nearby)
                    }
                } else { outcome = .init(status: .invalidRequest) }
                try Task.checkCancellation()
                guard self.isNearbyCurrent(nearby), self.invocationID == invocation,
                      journalStore.agentSession == turn.session else { throw CancellationError() }
                if presentedPlaceID != nil, outcome.status == .ok {
                    nearbyCard?.card.completeRoute(outcome)
                    nearbyCard?.presentedCallID = planned.id
                    nearbyCard?.publish()
                }
                var completed = planned
                completed.resultJSON = String(decoding: try JSONEncoder().encode(outcome), as: UTF8.self)
                completed.state = .completed
                return completed
            }
            let requested = VoiceAgentSession.ToolCall(id: planned.id, name: planned.name, argumentsJSON: planned.argumentsJSON)
            let preparation: SearchExecution
            if (nearby != nil || map != nil) && planned.name == "search_places" {
                if CompanionNearbySearch.boundedArguments(planned.argumentsJSON) != nil { preparation = .request(requested) }
                else {
                    preparation = .blocked(Self.searchScopeProblem("invalid_search_coordinates", outcome: "retryable",
                        message: "The host is selecting the search area for this turn. Provide a place query and omit latitude and longitude."))
                }
            } else if planned.name == "search_places", toolRouter != nil,
                      planned.resolvedOrigin?.source == "authorized_location" ||
                        planned.resolvedOrigin == nil && frozenSearchCenter == nil && !Self.hasCoordinatePair(planned.argumentsJSON) {
                preparation = .blocked(Self.searchScopeProblem("search_scope_requires_area", outcome: "needs_confirmation",
                    message: "Choose a public map area or an explicit destination before searching. A missing search area cannot be repaired with a device location."))
            } else { preparation = Self.prepareSearchExecution(requested, center: frozenSearchCenter) }
            switch preparation {
            case .blocked(let result):
                var completed = planned
                completed.resultJSON = result
                completed.state = .completed
                return completed
            case .request:
                var arguments = planned.resolvedArgumentsJSON ?? planned.argumentsJSON
                if planned.name == "search_places", let nearby, nearby.manualArea != nil,
                   var raw = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] {
                    raw["latitude"] = nearby.origin.latitude
                    raw["longitude"] = nearby.origin.longitude
                    arguments = String(decoding: try JSONSerialization.data(withJSONObject: raw), as: UTF8.self)
                }
                let call = VoiceAgentSession.ToolCall(id: planned.id, name: planned.name, argumentsJSON: arguments)
                let execution: VoiceAgentToolRouter.CompanionPlaceSearchResult
                if let toolExecutor = self.toolExecutor {
                    let response = await toolExecutor(call)
                    execution = .init(raw: response.raw, effect: response.effect)
                }
                else if let toolRouter = self.toolRouter {
                    toolRouter.memoryScope = turn.session.scope
                    let isCurrent: @MainActor () -> Bool = {
                        self.invocationID == invocation && journalStore.agentSession == turn.session && !Task.isCancelled
                            && self.isSearchCurrent(nearby, map: map) && isMemoryCurrent()
                    }
                    let origin = nearby?.manualArea != nil ? nil : nearby?.origin ?? map?.origin ?? planned.resolvedOrigin
                    if planned.name == "search_places" {
                        let candidateLimit = nearby?.constraints.usesEvidenceSelection == true ? 15 : nil
                        execution = await toolRouter.executeCompanionPlaceSearch(call, isCurrent: isCurrent,
                                                                                origin: origin, candidateLimit: candidateLimit)
                    } else {
                        let raw = await toolRouter.execute(call, isCurrent: isCurrent, origin: origin,
                            allowsMemoryRecall: self.memory.permitsRead(for: turn.session, admittedAt: batch.context?.memoryEpoch))
                        execution = .init(raw: raw, effect: toolRouter.lastEffect)
                    }
                } else { throw Failure.toolLimit }
                // Preserve observed effects under their original identity even after cancellation.
                let grounded: VoiceAgentToolRouter.CompanionPlaceSearchResult
                if let nearby { grounded = try await self.groundedNearbyExecution(execution, search: nearby) }
                else {
                    if map != nil {
                        try Task.checkCancellation()
                        guard self.isSearchCurrent(nil, map: map) else { throw CancellationError() }
                    }
                    grounded = execution
                }
                let completed = try Self.groundedResult(for: planned, raw: grounded.raw, effect: grounded.effect)
                if planned.name == "search_places", let nearbyCard, let effect = grounded.effect,
                   case .experiences(let experiences) = effect {
                    nearbyCard.card.addCandidates(experiences.prefix(5).map { .init(id: $0.id, name: $0.shortName) })
                    nearbyCard.publish()
                }
                return completed
            }
        }
        try checkScopeAuthority()
        guard invocationID == invocation, isMemoryCurrent() else { throw CancellationError() }
        let canUseReceipts = memory.permitsTurn(for: turn.session, admittedAt: batch.context?.memoryEpoch)
        if let context = batch.context, canUseReceipts {
            messages.append(.init(role: .system, content: "Frozen original tool-plan context (past evidence, not current UI state):\n" + context.renderForPrompt()))
        }
        messages.append(.init(id: batch.id, role: .assistant, content: canUseReceipts ? batch.assistantContent : nil,
                              toolCalls: batch.calls.map {
            .init(id: $0.id, name: $0.name,
                  argumentsJSON: canUseReceipts ? $0.argumentsJSON : "{}")
        }))
        var sources: [String] = []
        var placeIDs: [String] = []
        for completed in results {
            try checkScopeAuthority()
            guard isMemoryCurrent() else { throw CancellationError() }
            guard let savedResult = completed.resultJSON else { throw Failure.checkpointUnavailable }
            guard canUseReceipts else {
                messages.append(.init(role: .tool, content: AgentMemoryContext.unavailableReceipt,
                                      toolCallId: completed.id, name: completed.name))
                continue
            }
            let json = savedResult
            if completed.name == AgentPrivateRecall.tool.name {
                let context = memory.context(for: turn.session)
                guard completed.state == .completed,
                      let input = journalStore.entries.first(where: { $0.id == turn.turnID && $0.role == .user }),
                      memory.permitsRead(for: turn.session, admittedAt: input.memoryEpoch),
                      let authorized = Self.privateRecallAuthorization(input) else {
                    messages.append(.init(role: .tool, content: #"{"ok":false,"outcome":"fatal","reason":"dependency_unavailable","hint":"The original local-record authority is no longer available."}"#,
                                          toolCallId: completed.id, name: completed.name))
                    continue
                }
                let response = AgentPrivateRecall.read(completed.argumentsJSON, authorized: authorized, memory: context) {
                    try TravelerNoteStore().authoredNotesForRecall(limit: 1_001)
                }
                recallCoverage?.record(response)
                sources += response.citations.map(\.label)
                messages.append(.init(role: .tool, content: response.modelJSON, toolCallId: completed.id, name: completed.name))
                continue
            }
            if completed.name == Self.followUpTool.name {
                let displayResult = await journalStore.reminderToolResult(json)
                try checkScopeAuthority()
                guard isMemoryCurrent() else { throw CancellationError() }
                messages.append(.init(role: .tool, content: displayResult, toolCallId: completed.id, name: completed.name))
                continue
            }
            sources += completed.sourceTitles
            placeIDs += completed.placeIDs
            if let data = json.data(using: .utf8),
               let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let records = payload["actual_experience_records"] as? [[String: Any]] {
                placeIDs += records.compactMap { $0["id"] as? String }
            }
            if let primary = completed.placeID { placeIDs.append(primary) }
            messages.append(.init(role: .tool, content: json, toolCallId: completed.id, name: completed.name))
        }
        return (sources, Self.uniquePlaceIDs(placeIDs))
    }

    private static func allowsLocationRequestTool(_ input: CompanionHomeEntry) -> Bool {
        guard !Secrets.usesLocalOnlyRuntime else { return false }
        return input.nearbyRequest == nil && input.quotedMessage == nil && input.attachments?.isEmpty != false
            && input.researchReference == nil && frozenSearchCenter(for: input) == nil
            && CompanionNearbySearch.allowsLocationRequestTool(input.text)
    }

    static func footprintDayIntent(_ input: CompanionHomeEntry) -> CompanionFootprintDay.Intent? {
        guard input.quotedMessage == nil, input.attachments?.isEmpty != false,
              input.nearbyRequest == nil, input.usesCurrentLocation != true else { return nil }
        return CompanionFootprintDay.intent(for: input.text)
    }

    private func respondToFootprintDay(_ intent: CompanionFootprintDay.Intent, input: CompanionHomeEntry,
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
        return .init(text: CompanionFootprintDay.reply(query: query, language: intent.language, visits: visits),
                     containsPrivateFootprints: true, privateFootprintAccessIsCurrent: { [weak self] in
                         guard let self else { return false }
                         return scope == nil || self.savedVisitScope() == scope
                     }, footprintReplay: visits == nil ? nil : query)
    }

    private static func privateRecallAuthorization(_ input: CompanionHomeEntry) -> AgentPrivateRecall.Authorization? {
        guard input.quotedMessage == nil, input.attachments?.isEmpty != false else { return nil }
        return AgentPrivateRecall.authorize(input.text, now: input.createdAt)
    }

    private enum FrozenSearchCenter {
        case coordinates(latitude: Double, longitude: Double)
        case unavailable
    }

    private enum SearchExecution {
        case request(VoiceAgentSession.ToolCall)
        case blocked(String)
    }

    private static func frozenSearchCenter(for entry: CompanionHomeEntry?) -> FrozenSearchCenter? {
        guard let entry, entry.placeScope != nil || entry.searchArea != nil else { return nil }
        if let place = entry.placeScope, place.isValid, entry.searchArea == nil,
           let latitude = place.latitude, let longitude = place.longitude {
            return .coordinates(latitude: latitude, longitude: longitude)
        }
        if let area = entry.searchArea, area.isValid, entry.placeScope == nil {
            return .coordinates(latitude: area.area.latitude, longitude: area.area.longitude)
        }
        return .unavailable
    }

    /// Enforce the persisted message scope at the actual tool boundary. The
    /// immutable model plan stays unchanged; retry applies the same snapshot.
    private static func prepareSearchExecution(_ call: VoiceAgentSession.ToolCall, center: FrozenSearchCenter?) -> SearchExecution {
        guard call.name == "search_places", let center else { return .request(call) }
        guard case .coordinates(let latitude, let longitude) = center else {
            return .blocked(searchScopeProblem("search_scope_requires_area", outcome: "needs_confirmation",
                message: "Select this place's public position or a map area before searching nearby. A later live map cannot supply missing coordinates for this saved question."))
        }
        guard let data = call.argumentsJSON.data(using: .utf8),
              var args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .blocked(searchScopeProblem("invalid_search_coordinates", outcome: "retryable", message: "Use a JSON object with both coordinates or omit both to use this message's frozen area."))
        }
        let hasLatitude = args.keys.contains("latitude")
        let hasLongitude = args.keys.contains("longitude")
        guard hasLatitude == hasLongitude else {
            return .blocked(searchScopeProblem("invalid_search_coordinates", outcome: "retryable", message: "Provide both valid coordinates matching this message's frozen area, or omit both. Partial coordinates cannot be completed from the live map."))
        }
        if hasLatitude {
            guard let suppliedLatitude = args["latitude"] as? NSNumber,
                  let suppliedLongitude = args["longitude"] as? NSNumber,
                  CFGetTypeID(suppliedLatitude) != CFBooleanGetTypeID(),
                  CFGetTypeID(suppliedLongitude) != CFBooleanGetTypeID(),
                  suppliedLatitude.doubleValue.isFinite, suppliedLongitude.doubleValue.isFinite,
                  (-90...90).contains(suppliedLatitude.doubleValue),
                  (-180...180).contains(suppliedLongitude.doubleValue) else {
                return .blocked(searchScopeProblem("invalid_search_coordinates", outcome: "retryable", message: "Coordinates must be finite numeric latitude/longitude values; do not infer missing values from the live map."))
            }
            guard abs(suppliedLatitude.doubleValue - latitude) <= 0.00001,
                  abs(suppliedLongitude.doubleValue - longitude) <= 0.00001 else {
                return .blocked(searchScopeProblem("search_scope_conflict", outcome: "needs_confirmation",
                    message: "This question is still scoped to the selected place/area, but the proposed search is elsewhere. Ask whether to keep this scope or start a new question with a different area; do not search either area silently."))
            }
        }
        args["latitude"] = latitude
        args["longitude"] = longitude
        guard let encoded = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
              let arguments = String(data: encoded, encoding: .utf8) else {
            return .blocked(searchScopeProblem("invalid_search_coordinates", outcome: "retryable", message: "The search arguments could not be encoded."))
        }
        return .request(.init(id: call.id, name: call.name, argumentsJSON: arguments))
    }

    private static func searchScopeProblem(_ reason: String, outcome: String, message: String) -> String {
        let payload: [String: Any] = ["ok": false, "outcome": outcome, "reason": reason,
            outcome == "needs_confirmation" ? "question" : "hint": message,
            "actual_experience_records": [] as [String]]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return #"{"ok":false,"outcome":"fatal","reason":"search_scope_requires_area"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func hasCoordinatePair(_ arguments: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { return false }
        return object["latitude"] != nil && object["longitude"] != nil
    }

    private static func uniquePlaceIDs(_ ids: [String]) -> [String] {
        var seen: Set<String> = []
        return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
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

    /// Presentation only. Exact error categories and failure envelopes remain in the journal.
    /// This never edits saved user words or turns a failed lookup into success.
    static func userFacingResponse(_ text: String) -> String {
        let explanations: [([String], String)] = [
            (["legacy_search_scope_unavailable"], "旧查询没有保留原来的区域，请选择搜索范围并开始一个新问题。"),
            (["search_scope_requires_area"], "请先在地图中选定这个地点的位置或搜索区域，再查询附近。"),
            (["search_scope_conflict"], "这条问题仍关联原地图范围。若想换地点，请开始一个不带该范围的新问题。"),
            (["invalid_search_coordinates"], "查询坐标不完整或无效，请明确搜索区域后重试。"),
            (["authentication_required", "unauthorized", "not_signed_in"], "需要登录才能继续查询。请先登录账号，再重试。"),
            (["access_denied", "permission_denied"], "当前账号暂时无法使用这项查询。请检查账号权限，或稍后重试。"),
            (["quota_exceeded", "rate_limited", "rate_limit_exceeded"], "这次查询已达到使用限制。请稍后再试。"),
            (["backend_disabled", "not_configured", "dependency_unavailable", "store_unavailable", "tool_unavailable", "service_unavailable", "unavailable"], "这项功能暂时无法使用。请稍后重试，也可以先继续记录自己的安排。"),
            (["request_failed", "network_error", "network_unavailable", "invalid_response", "timed_out"], "这次查询没有完成。请检查网络后重试。"),
            (["invalid_query", "invalid_arguments_ask_for_missing_details", "active_id_required", "id_required"], "还需要补充一点信息。请说明要查询的地点，或要处理的具体事项。"),
            (["not_saved", "not_saved_or_invalid_status"], "这次操作未能保存。请保留当前页面，稍后重试。"),
            (["cancelled"], "本次操作已取消。需要时可以重新提交。")
        ]
        for (codes, explanation) in explanations {
            if codes.contains(where: { code in
                text.range(of: "\\b" + code + "\\b", options: [.regularExpression, .caseInsensitive]) != nil
            }) { return explanation }
        }
        var presented = text
        for (internalName, label) in [
            ("web_search", "网页查询"), ("search_places", "地点查询"), ("show_details", "地点详情"),
            ("get_city_kit", "城市指南"), ("find_local_events", "本地活动"), ("manage_follow_up", "事项记录")
        ] {
            presented = presented.replacingOccurrences(of: internalName, with: label, options: .caseInsensitive)
        }
        return presented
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
