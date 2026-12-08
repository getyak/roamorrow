import SwiftUI
import UIKit
import CoreLocation
import OSLog

/// One persistent conversation and one map, with four independently reachable surfaces.
@MainActor
struct CompanionHomeView: View {
    @Environment(AIService.self) private var aiService
    @Environment(ExperienceService.self) private var experiences
    @Environment(UserPreferences.self) private var preferences
    @Environment(LiveActivityService.self) private var liveActivities
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: CompanionHomeStore
    @State private var conversationScrolling: CompanionScrollState
    @State private var workspace: CompanionWorkspace
    @Binding private var surface: CompanionPrimaryTab
    @State private var visitedTabs: Set<CompanionPrimaryTab> = [.now]
    @State private var sheet: CompanionHomePresentation?
    @State private var didConfigure = false
    @State private var toolRouter: VoiceAgentToolRouter?
    @State private var mapModel: MapViewModel?
    @State private var mapRevealToken = 0
    @State private var footprintsRevealToken = 0
    @State private var composerID = UUID()
    @State private var focusComposer = false
    @State private var keyboardVisible = false
    @State private var composerFocused = false
    @State private var mediaAudio = CompanionAudioSession()
    @State private var messageTranscriber = CompanionAudioTranscriber()
    @State private var recordAfterDismiss = false
    @State private var routeSession = CompanionRouteSession()
    @State private var returnNotice: String?
    @State private var proactiveSuggestion: CompanionHomeAgent.ProactiveSuggestion?
    @State private var walkRecorder = FootprintRecorder.shared
    @State private var showingFeaturedWalk = false
    @State private var waitingForWalkPermission = false
    @State private var featuredWalkIssue: FeaturedWalkIssue?
    @State private var featuredWalkReturn: UUID?
    @State private var showingJourneyJournal = false
    @State private var zoomToFeaturedWalk = false
    @Namespace private var featuredWalkTransition

    private enum FeaturedWalkIssue: String, Identifiable {
        case location, unavailable, otherWalk, activityUnavailable
        var id: Self { self }
    }

    init(surface: Binding<CompanionPrimaryTab>) {
        _surface = surface
        let account = EmailAccountService.shared
        _workspace = State(initialValue: CompanionWorkspace.current())
        let generation = account.identityGeneration
        let scope = AgentTranscriptScope(owner: account.identity.flatMap { UUID(uuidString: $0.userID) })
        let legacyOwnerReference = account.identity.map { TravelIdentity.hash($0.userID) }
        let store = CompanionHomeStore(transcriptScope: scope, legacyOwnerReference: legacyOwnerReference,
            isCurrentAccount: { account.identityGeneration == generation })
        _store = State(initialValue: store)
        _conversationScrolling = State(initialValue: CompanionScrollState(reading: store.readingState))
    }

    private var desktop: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-devDesktopWorkspace") { return true }
        #endif
        return ProcessInfo.processInfo.isMac
    }

    private var isEditingConversation: Bool {
        surface == .now && (keyboardVisible || composerFocused)
    }

    private var activeFeaturedWalk: FootprintWalkSession? {
        guard let walk = walkRecorder.walkSession, walk.featuredRouteID == FeaturedNeighborhoodWalk.id else { return nil }
        return walk
    }

    private var offersFeaturedWalk: Bool {
        guard !desktop else { return false }
        let city = mapModel?.selectedCity?.lowercased()
        return activeFeaturedWalk != nil || city == "cmi" || city == "chiang-mai" || city == "chiangmai"
    }

    private struct ProactiveEntry: Equatable {
        let session: AgentSessionDescriptor
        let journal: FootprintJournalSnapshot
        let evidence: CompanionVisitEvidenceScope?
        let privacy: FootprintPostcardPrivacy?
    }

    private var proactiveEntry: ProactiveEntry? {
        guard surface == .now, scenePhase == .active, store.isTranscriptAccountCurrent else { return nil }
        let recorder = FootprintRecorder.shared
        guard let journal = recorder.journalSnapshot else { return nil }
        return ProactiveEntry(session: store.agentSession, journal: journal,
                              evidence: recorder.companionVisitEvidenceScope,
                              privacy: recorder.postcardPrivacy(for: journal.journal))
    }

    var body: some View {
        if store.isTranscriptAccountCurrent { companion }
        else { CompanionHomeStyle.paper.ignoresSafeArea() }
    }

    private var companion: some View {
        VStack(spacing: 0) {
            if desktop {
                desktopNavigation
                    .disabled(sheet != nil)
            }
            workspaceViewport
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !desktop && !keyboardVisible && !isEditingConversation {
                CompanionNavigationBar(selection: surface, onSelect: selectTab)
            }
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea(edges: .bottom))
        .tint(CompanionHomeStyle.accent)
        .environment(mediaAudio)
        .fullScreenCover(isPresented: $showingFeaturedWalk, onDismiss: clearFeaturedWalkPresentation) {
            featuredWalkCover
        }
        .sheet(isPresented: $showingJourneyJournal) { FootprintJournalView() }
        .onChange(of: sheet != nil) { _, presented in
            if presented { store.cancelVoiceTranscription(); messageTranscriber.cancel() }
        }
        .sheet(item: $sheet, onDismiss: {
            let shouldRecord = recordAfterDismiss
            recordAfterDismiss = false
            if shouldRecord && store.canStartRecording { Task { await mediaAudio.startRecording() } }
        }) { destination in
            switch destination {
            case .identity: CompanionIdentitySheet()
            #if targetEnvironment(macCatalyst)
            case .localAgents: LocalACPView()
            #endif
            case .addMedia:
                CompanionAttachmentPicker(store: store, showsCurrentLocation: !desktop, onRecord: { recordAfterDismiss = true })
            case .media(let attachment): CompanionMediaPreview(attachment: attachment)
            case .people: CompanionPeopleSheet(store: store)
            case .journey: CompanionJourneySheet(store: store)
            case .calendarCoordination(let presentation):
                CalendarCoordinationSheet(presentation) {
                    guard case .draft(let sourceText, _) = presentation, store.composerDraft == sourceText else { return }
                    store.composerDraft = ""
                }
            case .settings:
                SettingsView(onClose: { sheet = nil },
                    onClearAdditionalData: {
                        let cleared = store.clearLocalData()
                        if cleared {
                            mediaAudio.stopPlayback(); mediaAudio.cancelPendingPermission()
                            recordAfterDismiss = false; composerID = UUID()
                            mapModel?.searchThisArea()
                        }
                        return cleared
                    },
                    additionalExportFiles: {
                        let data = try store.exportedSnapshotData()
                        return [.init(filename: "roamorrow-companion.json", contents: String(decoding: data, as: UTF8.self))]
                    })
            case .sources(let entry): CompanionSourcesSheet(entry: entry, store: store)
            case .place(let experience, let origin, let usesGPS):
                CompanionPlaceSheet(experience: experience, store: store,
                    onInviteSaved: { selectTab(.now) }, distanceOrigin: origin, distanceUsesGPS: usesGPS)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .cities(let model, let onSelect):
                CompanionCitySheet(model: model, onSelectCity: onSelect)
            case .dailyBrief(let presentation):
                DailyBriefPanel(presentation: presentation, destination: dailyBriefDestination) { sourceDraft in
                    if store.composerDraft == sourceDraft { store.composerDraft = "" }
                }
            }
        }
        .task {
            guard store.isTranscriptAccountCurrent else { return }
            TravelResearchService.shared.setForeground(true)
            let shouldConfigure = !didConfigure
            if shouldConfigure { configureStore() }
            await routeSession.refresh(experiences: experiences.allExperiences)
            if shouldConfigure { await refreshResearchIdentity() }
        }
        .task(id: proactiveEntry) {
            await refreshProactiveSuggestion()
        }
        .task(id: workspaceRefreshMode) {
            guard workspaceRefreshMode != .off else { return }
            while !Task.isCancelled {
                await refreshWorkspace()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TravelResearchService.continueInChat)) { notification in
            guard let reference = notification.object as? TravelResearchReference,
                  TravelResearchService.shared.visibleTask(reference) != nil else { return }
            if store.setNextTurnResearch(reference) { selectTab(.now); focusComposer = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: RouteStore.didChange)) { _ in
            Task { await routeSession.refresh(experiences: experiences.allExperiences) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { notification in
            if !keyboardVisible { beginConversationKeyboardResize() }
            keyboardVisible = true
            traceKeyboardFrame("keyboard-will-show", notification: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { notification in
            if keyboardVisible { beginConversationKeyboardResize() }
            keyboardVisible = false
            traceKeyboardFrame("keyboard-will-hide", notification: notification)
        }
        .onChange(of: mediaAudio.completedRecording?.id) { _, id in
            if id != nil, let recording = mediaAudio.takeCompletedRecording() { _ = store.stageAttachment(recording) }
        }
        .onDisappear {
            store.invalidateForegroundNearbySearch()
            store.cancelVoiceTranscription(); messageTranscriber.cancel()
            if store.isTranscriptAccountCurrent {
                _ = store.savePresentation()
                TravelResearchService.shared.setForeground(false)
            } else {
                store.retireScopeIfNeeded {
                    EmailAccountService.shared.identity.flatMap { UUID(uuidString: $0.userID) }
                }
            }
            recordAfterDismiss = false
            mediaAudio.cancelPendingPermission()
            mediaAudio.stopPlayback()
            if mediaAudio.isRecording, let recording = mediaAudio.finishRecording(), store.isTranscriptAccountCurrent { _ = store.stageAttachment(recording) }
        }
        .onChange(of: EmailAccountService.shared.generation) { _, _ in
            guard store.isTranscriptAccountCurrent else { return }
            TravelResearchService.shared.invalidate()
            store.invalidateForegroundNearbySearch()
            _ = store.setNextTurnResearch(nil)
            Task { await refreshResearchIdentity() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard store.isTranscriptAccountCurrent else { return }
            TravelResearchService.shared.setForeground(phase == .active)
            // A Speech authorization alert temporarily makes the scene inactive.
            // Revoke only on actual backgrounding, so consent can finish.
            if phase == .background {
                store.invalidateForegroundNearbySearch()
                store.cancelVoiceTranscription()
                messageTranscriber.cancel()
            }
            if phase == .background { _ = store.savePresentation(); mediaAudio.stopPlayback() }
            if phase == .active {
                Task {
                    if waitingForWalkPermission { startFeaturedWalkAfterPermissionChange() }
                    await routeSession.refresh(experiences: experiences.allExperiences)
                }
            }
        }
        .onChange(of: walkRecorder.authorization) { _, _ in startFeaturedWalkAfterPermissionChange() }
        .onChange(of: walkRecorder.walkSession?.id) { _, _ in resumeFeaturedWalkFromLink() }
        .onChange(of: liveActivities.currentActivityID) { _, _ in
            Task { await routeSession.refresh(experiences: experiences.allExperiences) }
        }
        .onChange(of: NotificationService.shared.pendingCalendarCoordinationID, initial: true) { _, id in
            guard let id else { return }
            selectTab(.now)
            sheet = .calendarCoordination(.request(id))
            // Retain an incoming invitation through the first sign-in.
            if EmailAccountService.shared.identity != nil {
                NotificationService.shared.pendingCalendarCoordinationID = nil
            }
        }
        .onChange(of: NotificationService.shared.pendingDailyBriefReportID, initial: true) { _, pending in
            guard pending != nil, let id = NotificationService.shared.takeDailyBriefReportID() else { return }
            selectTab(.now)
            sheet = .dailyBrief(.report(id))
        }
        .onOpenURL { url in
            guard url.host == "companion" else { return }
            if url.scheme == LiveActivityService.featuredWalkURLScheme, url.path == "/walk",
               let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
               let value = values.first(where: { $0.name == "session" })?.value,
               let id = UUID(uuidString: value) {
                featuredWalkReturn = id
                resumeFeaturedWalkFromLink()
                return
            }
            guard url.scheme == "solocompass", url.path == "/route" else { return }
            selectTab(.nearby)
            sheet = nil
            routeSession.reveal()
        }
    }

    private var desktopNavigation: some View {
        #if targetEnvironment(macCatalyst)
        CompanionDesktopNavigation(selection: surface, onSelect: selectTab,
            onOpenLocalAgents: { sheet = .localAgents })
        #else
        CompanionDesktopNavigation(selection: surface, onSelect: selectTab)
        #endif
    }

    private var workspaceViewport: some View {
        // Hidden tabs keep their state, but must not determine the host's
        // ideal height through a long lazy conversation during tab changes.
        GeometryReader { viewport in
            let layout = CompanionHomeLayout(width: viewport.size.width, desktop: desktop,
                largeText: typeSize.isAccessibilitySize, tab: surface)
            ZStack {
                CompanionHomeStyle.paper.ignoresSafeArea()
                // Both panes retain their identity during window and tab changes.
                CompanionNearbyView(sheet: $sheet, store: store, routeSession: routeSession,
                    placement: layout.mapPlacement, desktop: desktop,
                    onModelReady: configureTools, onConversation: { selectTab(.now) }, onReturnToSource: returnToSource,
                    onAskPlace: askAboutPlace, onAskArea: askAboutArea, messageRevealToken: mapRevealToken,
                    footprintsRevealToken: footprintsRevealToken)
                    .frame(width: layout.mapWidth, height: viewport.size.height)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(layout.showsMap ? 1 : 0)
                    .allowsHitTesting(layout.showsMap)
                    .accessibilityHidden(!layout.showsMap)
                conversationSurface(showsInlineMap: layout.isSplit)
                    .frame(width: layout.conversationWidth, height: viewport.size.height)
                    .overlay(alignment: .trailing) {
                        if layout.isSplit {
                            Rectangle().fill(CompanionHomeStyle.line)
                                .frame(width: 1)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(surface == .now ? 1 : 0)
                    .allowsHitTesting(surface == .now)
                    .accessibilityHidden(surface != .now)
                if surface == .itinerary || visitedTabs.contains(.itinerary) {
                    itinerarySurface
                        .opacity(surface == .itinerary ? 1 : 0)
                        .allowsHitTesting(surface == .itinerary)
                        .accessibilityHidden(surface != .itinerary)
                }
                if surface == .me || visitedTabs.contains(.me) {
                    meSurface
                        .opacity(surface == .me ? 1 : 0)
                        .allowsHitTesting(surface == .me)
                        .accessibilityHidden(surface != .me)
                }
            }
            .frame(width: viewport.size.width, height: viewport.size.height)
        }
    }

    private var itinerarySurface: some View {
        ItineraryListView(sourceCityCode: mapModel?.selectedCity)
            .toolbar {
                if desktop {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(companionText("companion.journey.open", "行程与约定")) { sheet = .journey }
                    }
                }
            }
    }

    private var meSurface: some View {
        let onTravelControl: (@MainActor (MeSheet.TravelControl) -> Void)?
        if desktop {
            onTravelControl = nil
        } else {
            onTravelControl = { control in
                self.openTravelControl(control)
            }
        }
        return MeSheet(
            embedded: true, desktop: desktop, onOpenSettings: { sheet = .settings },
            onExplore: { selectTab(.nearby) }, onConversation: { selectTab(.now) },
            onFootprintsMap: { selectTab(.nearby); footprintsRevealToken &+= 1 },
            latestConversationAt: surface == .me ? store.entries.last(where: { $0.status == .delivered })?.createdAt : nil,
            workspace: workspace, refreshWorkspace: refreshWorkspace,
            onOpenTravelControl: onTravelControl)
    }

    private func conversationSurface(showsInlineMap: Bool) -> some View {
        @Bindable var store = store
        return VStack(spacing: 0) {
            if desktop { desktopHeader }
            else {
                header
                    .contentShape(Rectangle())
                    .simultaneousGesture(dismissKeyboardOnConversationTap)
            }
            if let returnNotice {
                HStack {
                    Text(returnNotice).font(.footnote)
                    Spacer()
                    CompanionIconButton(symbol: "xmark", label: companionText("companion.dismiss_notice", "关闭提示")) { self.returnNotice = nil }
                }.padding(.leading, 16).background(CompanionHomeStyle.incoming)
            }
            conversationRecommendation
            // Keep long-history layout inside the space left by the header and composer.
            GeometryReader { viewport in
                CompanionConversation(store: store, scrolling: conversationScrolling, desktop: desktop,
                    isActive: surface == .now && sheet == nil && scenePhase != .background,
                    onTranscriptTap: dismissKeyboardOnTranscriptTap,
                    onSources: { sheet = .sources($0) },
                    onPlace: { showMessageOnMap($0, $1, inline: showsInlineMap) },
                    onCommitments: { sheet = .journey }, onMedia: openMedia,
                    onQuote: { quote in
                        store.setDraftQuote(quote)
                        focusComposer = true
                    })
                    .frame(width: viewport.size.width, height: viewport.size.height)
            }
            .frame(maxHeight: .infinity)
            if store.nextTurnResearchReference != nil {
                HStack {
                    Label(travelText("travel.composerScope", "下一条消息用于这份旅行研究"), systemImage: "text.book.closed").font(.footnote)
                    Spacer()
                    Button { _ = store.setNextTurnResearch(nil) } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                        .accessibilityLabel(travelText("travel.clearScope", "取消研究上下文"))
                }.padding(.leading, 16)
            }
            CompanionComposer(text: $store.composerDraft, isWorking: store.isWorking, isActive: surface == .now && sheet == nil,
                desktop: desktop, onSend: { Task {
                    guard surface == .now, sheet == nil, scenePhase == .active else { return }
                    if openCalendarCoordinationForDraft() || openDailyBriefPreviewForDraft() { return }
                    await store.send()
                } }, onCancel: { store.cancel() }, store: store, companionName: preferences.agentIdentity.displayName,
                onAddMedia: { sheet = .addMedia }, onOpenMedia: openMedia,
                focusOnAppear: focusComposer, onFocusChange: { focused in
                    if focused != composerFocused, !keyboardVisible { beginConversationKeyboardResize() }
                    composerFocused = focused
                    if focused { focusComposer = false }
                })
                .id(composerID)
                .padding(.bottom, desktop ? 16 : 0)
        }
        .frame(maxWidth: desktop ? 700 : .infinity)
        .frame(maxWidth: .infinity)
        .background {
            CompanionPaperSurface().ignoresSafeArea(edges: .top)
        }
    }

    @ViewBuilder private var conversationRecommendation: some View {
        if sheet == nil, !isEditingConversation, (!store.isWorking || store.retryingEntryID != nil),
           store.entries.last(where: { $0.role == .user })?.nearbyRequest?.state.isPending != true {
            if offersFeaturedWalk {
                featuredWalkEntry
                    .padding(.horizontal, CompanionHomeStyle.inset)
                    .padding(.top, 12)
                    .padding(.bottom, 8)
            } else if let suggestion = proactiveSuggestion, proactiveEntry != nil {
                CompanionProactiveCard(suggestion: suggestion, onOpenPlace: {
                    guard let id = suggestion.placeID else { return }
                    showPlace(id)
                }, onFollowUp: { followUp(suggestion) }, onDismiss: { proactiveSuggestion = nil })
                .padding(.horizontal, CompanionHomeStyle.inset)
                .padding(.top, store.timelineProjection.events.isEmpty ? 36 : 10)
                .padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private var featuredWalkEntry: some View {
        if #available(iOS 18.0, *), !reduceMotion {
            featuredWalkButton.matchedTransitionSource(id: FeaturedNeighborhoodWalk.id, in: featuredWalkTransition)
        } else {
            featuredWalkButton
        }
    }

    private var featuredWalkButton: some View {
        Button {
            presentFeaturedWalk(zoom: true)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                GeometryReader { canvas in
                    Image("FeaturedChiangMaiWalk")
                        .resizable()
                        .scaledToFill()
                        .frame(width: canvas.size.width, height: canvas.size.height)
                        .clipped()
                }
                .frame(height: typeSize.isAccessibilitySize ? 106 : 164)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(FeaturedNeighborhoodWalk.regionName)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(CompanionHomeStyle.accent)
                    Text(FeaturedNeighborhoodWalk.title)
                        .font(.system(.title2, design: .serif, weight: .semibold))
                        .foregroundStyle(CompanionHomeStyle.ink)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(featuredWalkEntryDetail)
                            .font(.subheadline)
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        Spacer(minLength: 9)
                        Image(systemName: "arrow.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(CompanionHomeStyle.accent)
                            .accessibilityHidden(true)
                    }
                }
                .padding(14)
            }
            .background(CompanionHomeStyle.desktopComposerSurface)
            .clipShape(.rect(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20).strokeBorder(CompanionHomeStyle.line)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(companionText("companion.featuredWalk.open", "查看散步地图"))
        .accessibilityIdentifier("companion.featuredWalk.recommendation")
    }

    private var featuredWalkEntryDetail: String {
        if activeFeaturedWalk != nil { return companionText("companion.featuredWalk.resume", "继续散步") }
        let time = Duration.seconds(FeaturedNeighborhoodWalk.durationMinutes * 60)
            .formatted(.units(allowed: [.minutes], width: .wide))
        return String.localizedStringWithFormat(companionText("companion.featuredWalk.estimate", "步行约 %@"), time)
    }

    @ViewBuilder private var featuredWalkCover: some View {
        if #available(iOS 18.0, *), zoomToFeaturedWalk, !reduceMotion {
            featuredWalkMap.navigationTransition(.zoom(sourceID: FeaturedNeighborhoodWalk.id, in: featuredWalkTransition))
        } else {
            featuredWalkMap
        }
    }

    private var featuredWalkMap: some View {
        FeaturedNeighborhoodWalkView(
            progress: activeFeaturedWalk,
            onStart: startFeaturedWalk,
            onEnd: { if activeFeaturedWalk != nil { walkRecorder.endWalk() } },
            onClose: { showingFeaturedWalk = false }
        )
        .alert(item: $featuredWalkIssue) { issue in
            featuredWalkAlert(issue)
        }
    }

    private func presentFeaturedWalk(zoom: Bool) {
        guard store.isTranscriptAccountCurrent, !showingFeaturedWalk else { return }
        sheet = nil
        zoomToFeaturedWalk = zoom
        showingFeaturedWalk = true
    }

    private func clearFeaturedWalkPresentation() {
        waitingForWalkPermission = false
        featuredWalkIssue = nil
        zoomToFeaturedWalk = false
    }

    private func resumeFeaturedWalkFromLink() {
        guard let id = featuredWalkReturn, walkRecorder.walkSession?.id == id else { return }
        featuredWalkReturn = nil
        if activeFeaturedWalk?.id == id {
            presentFeaturedWalk(zoom: false)
        } else {
            selectTab(.nearby)
            showingJourneyJournal = true
        }
    }

    private func startFeaturedWalk() {
        guard showingFeaturedWalk, store.isTranscriptAccountCurrent, scenePhase == .active else { return }
        if walkRecorder.walkSession != nil {
            if activeFeaturedWalk == nil { featuredWalkIssue = .otherWalk }
            return
        }
        switch walkRecorder.authorization {
        case .notDetermined:
            guard !waitingForWalkPermission else { return }
            waitingForWalkPermission = true
            walkRecorder.requestWalkLocationPermission()
        case .authorizedAlways, .authorizedWhenInUse:
            waitingForWalkPermission = false
            guard walkRecorder.startWalk(featuredRouteID: FeaturedNeighborhoodWalk.id,
                                         neighborhoodName: FeaturedNeighborhoodWalk.regionName) else {
                featuredWalkIssue = .unavailable
                return
            }
            if let walk = activeFeaturedWalk, !liveActivities.hasFootprintWalk(id: walk.id) {
                featuredWalkIssue = .activityUnavailable
            }
        default:
            waitingForWalkPermission = false
            featuredWalkIssue = .location
        }
    }

    private func startFeaturedWalkAfterPermissionChange() {
        guard waitingForWalkPermission, walkRecorder.authorization != .notDetermined else { return }
        startFeaturedWalk()
    }

    private func featuredWalkAlert(_ issue: FeaturedWalkIssue) -> Alert {
        let title = Text(companionText("companion.featuredWalk.issue." + issue.rawValue, "散步暂不可用"))
        if issue == .location {
            return Alert(title: title, primaryButton: .default(Text(companionText("companion.featuredWalk.settings", "打开设置"))) {
                guard let settings = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(settings)
            }, secondaryButton: .cancel())
        }
        return Alert(title: title, dismissButton: .default(Text(companionText("footprints.done", "完成"))))
    }

    private var dismissKeyboardOnConversationTap: some Gesture {
        TapGesture().onEnded { dismissKeyboardOnTranscriptTap() }
    }

    private func dismissKeyboardOnTranscriptTap() {
        guard !desktop, keyboardVisible || composerFocused else { return }
        dismissKeyboard(reason: "conversation-tap")
    }

    private var desktopHeader: some View {
        let writeMessage = companionText("companion.desktop.write", "写消息")
        return HStack(spacing: 8) {
            desktopIdentityButton
            Spacer(minLength: 0)
            CompanionIconButton(symbol: "square.and.pencil", label: writeMessage) { focusComposer = true }
                .keyboardShortcut("k", modifiers: .command)
                .help(writeMessage + " (⌘K)")
                .accessibilityIdentifier("companion.desktop.write")
            desktopHeaderActions
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(.horizontal, CompanionHomeStyle.inset)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) {
            Divider().padding(.horizontal, CompanionHomeStyle.inset).accessibilityHidden(true)
        }
        .disabled(surface != .now || sheet != nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.header")
    }

    private var header: some View {
        HStack(spacing: 8) {
            identityLabel
                .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let active = routeSession.active {
                CompanionIconButton(symbol: "figure.walk", label: active.placeName) {
                    selectTab(.nearby)
                    routeSession.reveal()
                }
                .accessibilityIdentifier("companion.activeRoute")
            }
            if isEditingConversation {
                CompanionIconButton(symbol: "keyboard.chevron.compact.down",
                                    label: companionText("companion.keyboard.hide", "收起键盘")) {
                    dismissKeyboard(reason: "header-keyboard")
                }
                .accessibilityIdentifier("companion.keyboard.dismiss")
            } else {
                TestFlightUpdateButton()
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(.horizontal, CompanionHomeStyle.inset)
        .padding(.vertical, 10)
        .frame(minHeight: 60)
        .overlay(alignment: .bottom) {
            Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
                .padding(.horizontal, CompanionHomeStyle.inset)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.header")
    }

    private var desktopIdentityButton: some View {
        Button(action: openIdentity) {
            identityLabel
                .padding(.trailing, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preferences.agentIdentity.displayName)
        .accessibilityValue(preferences.agentIdentity.displayName)
        .accessibilityHint(companionText("companion.identity.edit", "我的旅伴"))
        .accessibilityIdentifier("companion.identity.open")
    }

    private var identityLabel: some View {
        HStack(spacing: 8) {
            CompanionPortrait(style: preferences.agentIdentity.portrait, size: desktop ? 30 : 38)
                .frame(width: desktop ? 36 : 44, height: desktop ? 36 : 44)
                .background(CompanionHomeStyle.incoming, in: RoundedRectangle(cornerRadius: Radius.sm))
            Text(preferences.agentIdentity.displayName)
                .font(desktop ? .headline : .system(.title, design: .serif, weight: .semibold))
                .lineLimit(1).truncationMode(.tail)
        }
    }

    private var desktopHeaderActions: some View {
        Menu {
            Button(companionText("companion.identity.edit", "我的旅伴"), systemImage: "pencil") { openIdentity() }
            Button(companionText("companion.people.open", "选择这次的同行人"), systemImage: "person.2") { sheet = .people }
            if let active = routeSession.active {
                Button(active.placeName, systemImage: "figure.walk") { selectTab(.nearby); routeSession.reveal() }
            }
            Button(companionText("companion.journey.open", "行程与约定"), systemImage: "calendar") { sheet = .journey }
            Button(calendarCoordinationText("title"), systemImage: "calendar.badge.clock") {
                dismissKeyboard(reason: "calendar-coordination")
                sheet = .calendarCoordination(.overview)
            }
            .accessibilityIdentifier("calendarCoordination.open")
            Button(dailyBriefText("title"), systemImage: "sunrise") {
                dismissKeyboard(reason: "daily-brief")
                sheet = .dailyBrief(.overview)
            }
            .accessibilityIdentifier("dailyBrief.open")
            Button(companionText("companion.settings.open", "偏好与设置"), systemImage: "slider.horizontal.3") { sheet = .settings }
        } label: {
            Image(systemName: "line.3.horizontal").font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(companionText("companion.more", "更多")).accessibilityIdentifier("companion.more")
    }

    private func openTravelControl(_ control: MeSheet.TravelControl) {
        switch control {
        case .identity: openIdentity()
        case .people: sheet = .people
        case .journey: sheet = .journey
        case .calendar: sheet = .calendarCoordination(.overview)
        case .dailyBrief: sheet = .dailyBrief(.overview)
        }
    }

    private var dailyBriefDestination: String {
        guard let model = mapModel, let code = model.selectedCity,
              let city = model.availableCities.first(where: { $0.code == code }) else { return "" }
        return CompanionPlacePresentation.cityName(code: city.code, fallback: city.name)
    }

    private func openCalendarCoordinationForDraft() -> Bool {
        guard store.draftAttachments.isEmpty, store.draftQuote == nil, store.nextTurnResearchReference == nil else { return false }
        let draft = store.composerDraft
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = CalendarCoordinationLink.requestURL(in: value) {
            dismissKeyboard(reason: "calendar-coordination-link")
            NotificationService.shared.handleURL(url)
            return true
        }
        guard CalendarCoordinationIntent.canOpenDraft(for: draft) || CalendarCoordinationLink.isAddress(value) else { return false }
        dismissKeyboard(reason: "calendar-coordination-draft")
        sheet = .calendarCoordination(.draft(sourceText: draft, address: CalendarCoordinationLink.address(in: value)))
        return true
    }

    private func openDailyBriefPreviewForDraft() -> Bool {
        guard store.draftAttachments.isEmpty, store.draftQuote == nil, store.nextTurnResearchReference == nil,
              var draft = DailyBriefChatIntent.schedule(store.composerDraft) else { return false }
        draft.destination = dailyBriefDestination
        dismissKeyboard(reason: "daily-brief")
        sheet = .dailyBrief(.preview(draft, sourceText: store.composerDraft))
        return true
    }

    private func selectTab(_ value: CompanionPrimaryTab) {
        if value != .now { store.cancelVoiceTranscription(); messageTranscriber.cancel() }
        guard value != surface else { return }
        if desktop && surface == .nearby && sheet?.isMapTask == true { sheet = nil }
        traceHomeInput("select-tab-begin")
        Task {
            traceHomeInput("presentation-save-begin")
            _ = await store.savePresentationAsynchronously()
            traceHomeInput("presentation-save-end")
        }
        dismissKeyboard(reason: "select-tab")
        focusComposer = false
        mediaAudio.stopPlayback()
        visitedTabs.insert(value)
        surface = value
        if value == .now { store.restorePresentation() }
        traceHomeInput("select-tab-end")
    }

    private func openIdentity() {
        dismissKeyboard(reason: "open-identity")
        sheet = .identity
    }

    private func dismissKeyboard(reason: String) {
        traceHomeInput("dismiss-keyboard-" + reason)
        if isEditingConversation { beginConversationKeyboardResize() }
        focusComposer = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        keyboardVisible = false
        composerFocused = false
    }

    private func beginConversationKeyboardResize() {
        // Snapshot before focus or keyboard visibility collapses the recommendation and navigation.
        guard #available(iOS 18.0, *), !desktop, surface == .now, sheet == nil,
              scenePhase != .background else { return }
        conversationScrolling.beginKeyboardResize()
    }

    private func traceHomeInput(_ event: String) {
        #if DEBUG
        Self.inputLog.debug("event=\(event, privacy: .public) surface=\(String(describing: surface), privacy: .public) sheetPresent=\(sheet != nil) keyboardVisible=\(keyboardVisible)")
        #endif
    }

    private func traceKeyboardFrame(_ event: String, notification: Notification) {
        #if DEBUG
        let frame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        let known = frame != nil
        let height = Double(frame?.height ?? -1)
        let width = Double(frame?.width ?? -1)
        let minY = Double(frame?.minY ?? -1)
        Self.inputLog.debug("event=\(event, privacy: .public) endFrameKnown=\(known) endHeight=\(height) endWidth=\(width) endMinY=\(minY) surface=\(String(describing: surface), privacy: .public) keyboardVisible=\(keyboardVisible)")
        #endif
    }
    #if DEBUG
    private static let inputLog = Logger(subsystem: "com.solocompass.voice-composer", category: "focus")
    #endif

    private func openMedia(_ attachment: CompanionMediaAttachment) {
        if let place = attachment.place { showPlace(place.experienceID) }
        else { sheet = .media(attachment) }
    }

    private func showPlace(_ id: String) {
        guard let experience = experiences.getExperience(id: id) else { return }
        sheet = .place(experience, distanceOrigin: nil, usesGPS: false)
    }

    private func refreshProactiveSuggestion() async {
        guard !Task.isCancelled else { return }
        proactiveSuggestion = nil
        guard let entry = proactiveEntry else { return }
        let suggestion = await CompanionHomeAgent.proactiveSuggestion(
            aiService: aiService, experienceService: experiences, preferences: preferences,
            isCurrent: { proactiveEntry == entry }
        )
        guard !Task.isCancelled, proactiveEntry == entry else { return }
        proactiveSuggestion = suggestion
    }

    private func followUp(_ suggestion: CompanionHomeAgent.ProactiveSuggestion) {
        guard proactiveEntry != nil, !store.isWorking else { return }
        if store.composerDraft.isEmpty, store.draftAttachments.isEmpty, store.draftQuote == nil,
           store.nextTurnResearchReference == nil, store.nextTurnPlace == nil, store.nextTurnArea == nil,
           let id = suggestion.placeID, let place = experiences.getExperience(id: id) {
            _ = store.setNextTurnExperience(place)
        }
        store.composerDraft += (store.composerDraft.isEmpty ? "" : "\n\n") + suggestion.draft
        proactiveSuggestion = nil
        focusComposer = true
    }

    private func showMessageOnMap(_ entry: CompanionHomeEntry, _ selectedID: String?, inline: Bool) {
        if entry.requestsSearchArea == true && selectedID == nil {
            selectTab(.nearby)
            return
        }
        let ids = entry.mapPlaceIDs
        guard store.captureMapSource(messageID: entry.id, experienceIDs: ids) else { return }
        mapModel?.openMessageResults(ids, selectedID: selectedID)
        mapRevealToken &+= 1
        if !inline { selectTab(.nearby) }
    }

    private func returnToSource() {
        guard store.restoreMapSource() else {
            returnNotice = companionText("companion.map.sourceUnavailable", "原消息已不在本机，已保留当前对话和草稿。")
            selectTab(.now)
            return
        }
        selectTab(.now)
    }

    private func askAboutPlace(_ experience: Experience) {
        if store.mapSource != nil { returnToSource() } else { selectTab(.now) }
        guard store.setNextTurnExperience(experience) else { return }
        focusComposer = true
    }

    private func askAboutArea(_ scope: CompanionHomeAreaScope) {
        guard store.setNextTurnArea(scope.area, query: scope.query, category: scope.category,
            experienceIDs: scope.experienceIDs, latitudeDelta: scope.latitudeDelta,
            longitudeDelta: scope.longitudeDelta) else { return }
        if store.mapSource != nil { returnToSource() } else { selectTab(.now) }
        focusComposer = true
    }

    private enum WorkspaceRefreshMode { case off, read, sync }

    private var workspaceRefreshMode: WorkspaceRefreshMode {
        guard scenePhase == .active, workspace.canUseAccount else { return .off }
        if workspace.needsBackgroundSync { return .sync }
        return surface == .me ? .read : .off
    }

    private func refreshWorkspace() async {
        guard store.isTranscriptAccountCurrent else { return }
        await workspace.refresh {
            guard store.canPublishWorkspace else { return nil }
            return CompanionWorkspaceTurn.snapshot(store.entries) { id in
                guard let place = experiences.getExperience(id: id), let location = place.coordinate else { return nil }
                return CompanionWorkspacePlace(id: id, name: place.title,
                    latitude: location.latitude, longitude: location.longitude)
            }
        }
    }

    private func refreshResearchIdentity() async {
        guard store.isTranscriptAccountCurrent else { return }
        await TravelResearchService.shared.refreshIdentity()
        guard store.isTranscriptAccountCurrent else { return }
        if let reference = store.nextTurnResearchReference, reference.scopeRef != TravelResearchService.shared.currentScope.reference { _ = store.setNextTurnResearch(nil) }
    }

    private func authorizedResearchCityHint() -> TravelLocationHint? {
        guard let model = mapModel else { return nil }
        let location = LocationService.shared
        guard location.authorizationStatus == .authorizedWhenInUse || location.authorizationStatus == .authorizedAlways,
              let fix = location.currentLocation, fix.horizontalAccuracy >= 0, fix.horizontalAccuracy <= 5_000,
              Date().timeIntervalSince(fix.timestamp) >= -60, Date().timeIntervalSince(fix.timestamp) <= 900 else { return nil }
        let nearest = model.availableCities.map { city in
            (city, fix.distance(from: CLLocation(latitude: city.center.latitude, longitude: city.center.longitude)))
        }.min { $0.1 < $1.1 }
        guard let (city, distance) = nearest, distance <= 25_000 else { return nil }
        let name = CompanionPlacePresentation.cityName(code: city.code, fallback: city.name)
        return .init(label: "Authorized approximate city estimate: " + name + "; location snapshot: " + fix.timestamp.ISO8601Format() + "; search bias is public city center, not precise GPS.", longitude: city.center.longitude, latitude: city.center.latitude)
    }

    private func configureResearchService() {
        TravelResearchService.shared.configure(aiService: aiService)
        let ownerRef = TravelResearchService.shared.currentScope.reference
        store.configureResearch(responder: { [weak store] entries, area in
            guard let store, let input = entries.last(where: { $0.role == .user }), let admission = store.researchAdmission(for: input.id) else { throw CancellationError() }
            return try await TravelResearchService.shared.respond(entries: entries, area: area, progress: { _ in }, locationHint: {
                guard !CompanionNearbySearch.declinesLocation(CompanionHomeAgent.locationIntentText(input)) else { return nil }
                return authorizedResearchCityHint()
            },
                isAdmitted: { [weak store] in store?.researchAdmission(for: input.id) == admission },
                onAccepted: { [weak store] reference in
                    guard await store?.retainResearchCard(reference, replyTo: input.id, admission: admission) == true else { throw CancellationError() }
                })
        }, forget: { try TravelResearchService.shared.forgetLocalWorkspace(expectedOwnerRef: ownerRef) })
    }

    private func configureStore() {
        guard !didConfigure else { return }
        didConfigure = true
        store.configure(aiService: aiService, experienceService: experiences)
        let transcriber = messageTranscriber
        store.configureAudioTranscription { try await transcriber.transcribe($0) }
        configureResearchService()
    }

    private func configureTools(_ model: MapViewModel) {
        guard store.isTranscriptAccountCurrent else { return }
        mapModel = model
        if !didConfigure {
            configureStore()
            Task { await refreshResearchIdentity() }
        }
        // Ordinary messages receive only an explicitly selected public city
        // center. Precise map/GPS positions enter a model turn only through the
        // user's explicit one-question place/area action.
        store.configure(searchArea: { [weak model] in
            guard let model, let code = model.selectedCity, !code.hasPrefix("custom_"),
                  let city = model.availableCities.first(where: { $0.code == code }) else { return nil }
            return CompanionHomeSearchArea(
                name: CompanionPlacePresentation.cityName(code: city.code, fallback: city.name),
                latitude: city.center.latitude, longitude: city.center.longitude, cityCode: city.code)
        })
        if let source = store.mapSource { model.openMessageResults(source.experienceIDs) }
        guard toolRouter == nil else { return }
        let router = VoiceAgentToolRouter(mapViewModel: model, preferences: preferences, aiService: aiService)
        toolRouter = router
        store.configure(toolRouter: router)
    }
}

@MainActor
private struct CompanionJourneySheet: View {
    let store: CompanionHomeStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.activeCommitments.isEmpty {
                        Text(companionText("companion.commitments.empty", "还没有记下待办。对话会先问清楚，再把需要做的事留在这里。"))
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                    ForEach(store.activeCommitments) { commitment in
                        HStack(alignment: .top, spacing: 12) {
                            Button {
                                _ = store.completeCommitment(id: commitment.id)
                            } label: {
                                Image(systemName: "circle").frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(companionText("companion.commitments.complete", "标记完成") + "：" + commitment.title)
                            .accessibilityIdentifier("companion.commitment.complete.\(commitment.id)")
                            VStack(alignment: .leading, spacing: 8) {
                                Text(commitment.title).font(.body)
                                if !commitment.note.isEmpty {
                                    Text(commitment.note).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                                }
                                if let due = commitment.dueAt {
                                    Text(due, format: .dateTime.month().day().hour().minute())
                                        .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
                                }
                                Button(companionText("companion.commitments.discuss", "接着说这件事")) {
                                    store.composerDraft += (store.composerDraft.isEmpty ? "" : "\n\n") + commitment.title + "："
                                    dismiss()
                                }.font(.subheadline).frame(minHeight: 44)
                                    .accessibilityIdentifier("companion.commitment.discuss.\(commitment.id)")
                            }.padding(.vertical, 8)
                        }
                    }
                } header: {
                    Text(companionText("companion.commitments.active", "这几天的待办"))
                } footer: {
                    Text(companionText("companion.commitments.boundary", "这里记录要做的事；本机记录不会自动联系商家，也不代表正在后台监控。"))
                }
                Section(companionText("companion.journey.pending", "还在惦记的事")) {
                    let pending = store.entries.filter { $0.role == .user && $0.status != .delivered }
                    if pending.isEmpty {
                        Text(companionText("companion.journey.noPending", "暂时没有等待处理的对话。"))
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                    ForEach(pending) { entry in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(entry.text).font(.system(.body, design: .serif))
                            Button(companionText("companion.retry", "继续处理这件事")) {
                                dismiss()
                                Task { await store.retry(id: entry.id) }
                            }.disabled(store.isWorking)
                        }.padding(.vertical, 6)
                    }
                }
                Section(companionText("companion.journey.invites", "这次的约定")) {
                    if store.invites.isEmpty {
                        Text(companionText("companion.journey.noInvites", "在附近选一个地方，记下想一起去的人。"))
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                    ForEach(store.invites) { CompanionInviteCard(invite: $0).listRowBackground(Color.clear) }
                }
                if !store.commitments.filter({ $0.status == .done }).isEmpty {
                    Section(companionText("companion.commitments.finished", "已经完成")) {
                        ForEach(store.commitments.filter { $0.status == .done }) { commitment in
                            Label(commitment.title, systemImage: "checkmark.circle")
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                    }
                }
                if let error = store.errorMessage {
                    Section { Text(error).companionMetadata().foregroundStyle(.red) }
                }
            }
            .navigationTitle(companionText("companion.journey.open", "行程与约定"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button(companionText("companion.common.done", "完成")) { dismiss() }
            } }
        }
    }
}

private struct CompanionSourcesSheet: View {
    let entry: CompanionHomeEntry
    let store: CompanionHomeStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(entry.sourceTitles.enumerated()), id: \.offset) { _, title in
                        sourceRow(title)
                    }
                } footer: {
                    Text(companionText("companion.sources.hint", "这些是提供给本轮回应的参考资料，不代表营业或交通情况已经实时核实。出发前请再确认。"))
                }
            }
            .navigationTitle(companionText("companion.sources.open", "查看依据"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button(companionText("companion.common.done", "完成")) { dismiss() }
            } }
        }.presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private func sourceRow(_ title: String) -> some View {
        let parts = title.components(separatedBy: "\n")
        if let reference = AgentPrivateRecordReference(label: title) {
            NavigationLink {
                privateRecord(reference)
            } label: {
                Text(reference.source == .travelerNote
                     ? companionText("companion.memory.noteSource", "查看原始旅行者笔记")
                     : companionText("companion.memory.dialogueSource", "查看原始对话记录"))
                    .frame(minHeight: 44, alignment: .leading)
            }
        } else if parts.count > 1, let raw = parts.last, let url = URL(string: raw),
           ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
           let host = url.host, !host.isEmpty {
            Link(destination: url) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(parts.dropLast().joined(separator: "\n")).foregroundStyle(.primary)
                    Label(host, systemImage: "arrow.up.right").companionMetadata()
                }.frame(minHeight: 44, alignment: .leading)
            }
        } else { Text(title).textSelection(.enabled) }
    }

    @ViewBuilder
    private func privateRecord(_ reference: AgentPrivateRecordReference) -> some View {
        let unavailable = companionText("companion.memory.sourceUnavailable", "这条设备记录已删除或无法读取。")
        switch reference.source {
        case .travelerNote:
            if store.isTranscriptAccountCurrent, let note = TravelerNoteStore().authoredNoteForRecall(id: reference.id) {
                List {
                    Text(note.text).textSelection(.enabled)
                    Text(note.createdAt).companionMetadata()
                }.navigationTitle(companionText("companion.memory.noteSource", "查看原始旅行者笔记"))
            } else { Text(unavailable).padding() }
        case .dialogue:
            if let id = UUID(uuidString: reference.id),
               let record = store.savedDialogue(id: id) {
                let original = store.entries.first { $0.id == id && $0.role == .user }
                let reply = store.entries.first { $0.replyToID == id && $0.role == .companion }
                List {
                    Section(companionText("companion.memory.userStatement", "你写下的内容")) {
                        Text(original?.text ?? record.userText).textSelection(.enabled)
                    }
                    Section(companionText("companion.memory.previousReply", "当时的助手回复，未经核实")) {
                        Text(reply?.text ?? record.assistantText).textSelection(.enabled)
                    }
                    Text(record.occurredAt.formatted()).companionMetadata()
                }.navigationTitle(companionText("companion.memory.dialogueSource", "查看原始对话记录"))
            } else { Text(unavailable).padding() }
        }
    }
}
