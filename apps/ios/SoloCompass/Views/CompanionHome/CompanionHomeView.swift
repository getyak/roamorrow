import SwiftUI
import UIKit
import CoreLocation
import OSLog

/// One persistent conversation and one map, with four independently reachable surfaces.
@MainActor
struct CompanionHomeView: View {
    let navigationReady: Bool

    @Environment(AIService.self) private var aiService
    @Environment(ExperienceService.self) private var experiences
    @Environment(UserPreferences.self) private var preferences
    @Environment(LiveActivityService.self) private var liveActivities
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: CompanionHomeStore
    @State private var workspace: CompanionWorkspace
    @Binding private var surface: CompanionPrimaryTab
    // The map is the home screen: exploration is the default entry. The
    // illustrated memory atlas stays reachable from the navigation bar.
    @State private var illustrated = false
    private var showsAtlas: Bool { illustrated && surface == .nearby && !desktop }
    @State private var visitedTabs: Set<CompanionPrimaryTab> = []
    @State private var sheet: CompanionHomePresentation?
    @State private var sheetIsPresented = false
    @State private var journeyDestination: CompanionPrimaryTab?
    @State private var memoryPreview: (id: UUID, change: AgentMemoryChange)?
    @State private var showingGuide = false
    @State private var guideProgress: (id: UUID, text: String)?
    @State private var didConfigure = false
    @State private var toolRouter: VoiceAgentToolRouter?
    @State private var cityBriefService = CityBriefService()
    @State private var mapModel: MapViewModel?
    @State private var mapRevealToken = 0
    @State private var mapSearchRequested = false
    @State private var footprintsRevealToken = 0
    @State private var tripQuestion: TripQuestion?
    @State private var composerID = UUID()
    @State private var focusComposer = false
    @State private var keyboardVisible = false
    @State private var composerFocused = false
    @State private var mediaAudio = CompanionAudioSession()
    @State private var messageTranscriber = CompanionAudioTranscriber()
    @State private var recordAfterDismiss = false
    @State private var routeSession = CompanionRouteSession()
    @State private var checks = CompanionChecks()
    @State private var footprintRecorder = FootprintRecorder.shared
    @State private var pendingJourneyReturn: UUID?
    @State private var presentedGuestCalendarID: String?
    @State private var returnNotice: String?
    @State private var socialDestination: MeSheet.SocialRequest?
    @State private var navigationError: String?
    @State private var linkedRouteError: String?
    @State private var navigationRevision = 0
    @SceneStorage("companion.desktop.conversationWidth") private var preferredWidth = 0.0

    init(surface: Binding<CompanionPrimaryTab>, navigationReady: Bool = true) {
        _surface = surface
        self.navigationReady = navigationReady
        let account = EmailAccountService.shared
        _workspace = State(initialValue: CompanionWorkspace.current())
        let generation = account.identityGeneration
        let scope = AgentTranscriptScope(owner: account.identity.flatMap { UUID(uuidString: $0.userID) })
        let legacyOwnerReference = account.identity.map { TravelIdentity.hash($0.userID) }
        _store = State(initialValue: CompanionHomeStore(transcriptScope: scope, legacyOwnerReference: legacyOwnerReference,
            isCurrentAccount: { account.identityGeneration == generation }))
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

    private var incomingLink: CompanionIncomingLink? {
        guard navigationReady, store.isTranscriptAccountCurrent else { return nil }
        let service = NotificationService.shared
        let guest = EmailAccountService.shared.identity == nil
        let calendar = service.pendingCalendarCoordinationID
        let ready = scenePhase == .active && store.canResolveCompanionReminder
        return .next(sheet: sheet, isPresented: sheetIsPresented,
                     calendarID: guest && calendar == presentedGuestCalendarID ? nil : calendar,
                     deepLink: service.pendingDeepLink,
                     reminder: ready ? service.pendingCompanionReminder : nil)
    }

    var body: some View {
        if store.isTranscriptAccountCurrent { companion }
        else { CompanionHomeStyle.paper.ignoresSafeArea() }
    }

    private var companion: some View {
        Group {
            if desktop {
                CompanionDesktopWorkspace(selection: surface, disabled: sheet != nil,
                    onSelect: selectTab, openSettings: { sheet = .settings }) {
                    workspaceViewport
                }
            } else {
                workspaceViewport
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !desktop && !showsAtlas && !keyboardVisible && !isEditingConversation {
                CompanionNavigationBar(selection: surface, onSelect: selectTab) {
                    selectTab(.nearby)
                    illustrated = true
                }
                    .background(surface == .me || surface == .itinerary ? CompanionHomeStyle.paper : Color.clear)
            }
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea(edges: .bottom))
        .tint(CompanionHomeStyle.accent)
        .environment(mediaAudio)
        .environment(store)
        .environment(\.presentTripQuestion, { question in
            guard store.isTranscriptAccountCurrent else { return }
            tripQuestion = question
            selectTab(.now)
            composerID = UUID()
            focusComposer = true
        })
        .onChange(of: sheet != nil) { _, presented in
            if presented {
                sheetIsPresented = true
                store.cancelVoiceTranscription()
                messageTranscriber.cancel()
            }
        }
        .sheet(item: $sheet, onDismiss: {
            let account = EmailAccountService.shared
            if store.notice?.requiresSignIn == true, account.identity != nil, !account.needsFirstPartyReauthentication {
                store.clearError()
            }
            let shouldRecord = recordAfterDismiss
            recordAfterDismiss = false
            sheetIsPresented = false
            if let target = journeyDestination {
                journeyDestination = nil
                if sheet == nil, store.isTranscriptAccountCurrent {
                    selectTab(target)
                    if target == .nearby { mapSearchRequested = true }
                    if target == .now && tripQuestion == nil {
                        showingGuide = false
                        focusComposer = true
                    }
                }
            }
            if shouldRecord && store.canStartRecording { Task { await mediaAudio.startRecording() } }
        }) { destination in
            switch destination {
            case .identity: CompanionIdentitySheet()
            case .savedChats:
                ChatHistoryListView(store: ChatHistoryStore(), onDismiss: { sheet = nil })
            case .signIn: NavigationStack { AccountSetupView(isSettings: true) }
            case .addMedia:
                CompanionAttachmentPicker(store: store, onRecord: { recordAfterDismiss = true })
            case .media(let attachment): CompanionMediaPreview(attachment: attachment)
            case .people: CompanionPeopleSheet(store: store)
            case .journey: journeySheet()
            case .street(let card): FriendStreetView(incoming: card)
            case .editInvite(let invite): CompanionInviteEditor(store: store, invite: invite)
            case .research(let reference):
                // Keep nested edits alive when a sync replaces the source row.
                TravelResearchDetail(reference: reference, service: .shared)
            case .footprintJournal: FootprintJournalView()
            case .footprintSetup: FootprintRecordingWelcome(recorder: footprintRecorder)
            case .reminder(let id): journeySheet(focusedReminderID: id)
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
            case .place(let experience, let distance):
                CompanionPlaceSheet(experience: experience, store: store,
                    onInviteSaved: { selectTab(.now) }, distance: distance)
            case .cities(let model, let onSelect):
                CompanionCitySheet(model: model, onSelectCity: onSelect)
            case .routeDetail(let route):
                NavigationStack {
                    RouteDetailView(route: route, onStartRoute: startRoute, dismissOnStart: false)
                        .safeAreaInset(edge: .top) {
                            if let linkedRouteError {
                                Text(linkedRouteError)
                                    .font(.footnote)
                                    .frame(maxWidth: .infinity)
                                    .padding()
                                    .background(.regularMaterial)
                            }
                        }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("common.done") { sheet = nil }
                            }
                        }
                }
            case .checks:
                CompanionChecksPanel(checks: checks, store: store)
            case .checkCompose:
                CompanionChecksPanel(checks: checks, store: store, compose: true)
            case .checkDraft(let prompt, let id):
                CompanionChecksPanel(checks: checks, store: store, prompt: prompt, target: id)
            case .checkTask(let id):
                CompanionChecksPanel(checks: checks, store: store, target: id)
            case .dailyBrief(let presentation):
                DailyBriefPanel(presentation: presentation, destination: dailyBriefDestination,
                                canAsk: canAskFromBrief, onAsk: askFromBrief) { sourceDraft in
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
        #if targetEnvironment(macCatalyst)
        .task {
            await store.refreshLocalAgents()
        }
        #endif
        .task(id: String(describing: scenePhase) + store.conversationID + String(navigationReady && store.canResolveCompanionReminder)) {
            await checks.monitor(store, active: navigationReady && scenePhase == .active && store.canResolveCompanionReminder)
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
            keyboardVisible = true
            traceKeyboardFrame("keyboard-will-show", notification: notification)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { notification in
            keyboardVisible = false
            traceKeyboardFrame("keyboard-will-hide", notification: notification)
        }
        .onChange(of: mediaAudio.completedRecording?.id) { _, id in
            if id != nil, let recording = mediaAudio.takeCompletedRecording() { _ = store.stageAttachment(recording) }
        }
        .onDisappear {
            #if targetEnvironment(macCatalyst)
            store.closeLocalAgents()
            #endif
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
        .onChange(of: store.agentSession.id) { _, _ in
            journeyDestination = nil
            mapSearchRequested = false
            tripQuestion = nil
            guideProgress = nil
            showingGuide = false
        }
        .onChange(of: TripWorkspace.currentScope) { _, _ in tripQuestion = nil }
        .onChange(of: EmailAccountService.shared.generation) { _, _ in
            guard store.isTranscriptAccountCurrent else { return }
            TravelResearchService.shared.invalidate()
            store.invalidateForegroundNearbySearch()
            _ = store.setNextTurnResearch(nil)
            Task { await refreshResearchIdentity() }
        }
        .onChange(of: store.locationAccess.isEnabled) { _, enabled in
            if !enabled { store.revokeCompanionLocation() }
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
                openJourneyIfCurrent()
                Task { await routeSession.refresh(experiences: experiences.allExperiences) }
            }
        }
        .onChange(of: sheetIsPresented) { _, presented in
            if !presented { openJourneyIfCurrent() }
        }
        .onChange(of: footprintRecorder.walkSession?.id) { _, _ in
            openJourneyIfCurrent()
        }
        .onChange(of: liveActivities.currentActivityID) { _, _ in
            Task { await routeSession.refresh(experiences: experiences.allExperiences) }
        }
        .onChange(of: incomingLink, initial: true) { _, link in
            guard let link, link == incomingLink else { return }
            presentIncomingLink(link)
        }
        .onReceive(NotificationCenter.default.publisher(for: RouteNavigationRequest.didRequestStart)) { note in
            guard navigationReady, let route = RouteNavigationRequest.route(from: note) else { return }
            startRoute(route)
        }
        .onReceive(NotificationCenter.default.publisher(for: RouteNavigationRequest.didRequestCitySelection)) { _ in
            guard navigationReady, let model = mapModel else { return }
            selectTab(.nearby)
            sheet = .cities(model, onSelect: { sheet = nil })
        }
        .alert("companion.link.title", isPresented: Binding(
            get: { navigationError != nil },
            set: { if !$0 { navigationError = nil } }
        )) {
            Button("common.done") { navigationError = nil }
        } message: {
            Text(navigationError ?? "")
        }
    }

    private func presentIncomingLink(_ link: CompanionIncomingLink) {
        let service = NotificationService.shared
        switch link {
        case .calendar(let id):
            selectTab(.now)
            sheet = .calendarCoordination(.request(id))
            // Retain the guest's invitation for the first sign-in, without
            // presenting it again each time this guest dismisses a sheet.
            if EmailAccountService.shared.identity == nil {
                presentedGuestCalendarID = id
            } else {
                presentedGuestCalendarID = nil
                service.pendingCalendarCoordinationID = nil
            }
        case .deepLink(let request):
            guard service.takeDeepLink(whenReady: navigationReady) == request else { return }
            presentNavigation(request)
        case .reminder:
            guard let id = service.takeCompanionReminderID(for: store,
                identityGeneration: EmailAccountService.shared.identityGeneration) else { return }
            dismissKeyboard(reason: "reminder")
            selectTab(.now)
            sheet = .reminder(id)
        }
    }

    private func presentNavigation(_ link: NotificationService.DeepLink) {
        navigationRevision &+= 1
        pendingJourneyReturn = nil
        switch link {
        case .experienceDetail(let id):
            guard let experience = experiences.getExperience(id: id) else {
                navigationError = companionText("companion.link.missingPlace", "这个地点当前不在本机资料中。")
                return
            }
            dismissKeyboard(reason: "open-link")
            sheet = .place(experience, distance: nil)
        case .routePreview(let id):
            guard let route = RouteStore().get(RouteId(rawValue: id)) else {
                navigationError = companionText("companion.link.missingRoute", "这条路线当前不在本机资料中。")
                return
            }
            dismissKeyboard(reason: "open-link")
            linkedRouteError = nil
            sheet = .routeDetail(route)
        case .chatConversation(let id):
            sheet = nil
            selectTab(.me)
            socialDestination = .init(destination: .messages(id))
        case .friendRequestInbox:
            sheet = nil
            selectTab(.me)
            socialDestination = .init(destination: .friends)
        case .dailyBrief(let id):
            dismissKeyboard(reason: "open-brief")
            selectTab(.now)
            sheet = .dailyBrief(.report(id))
        case .companionChecks:
            selectTab(.now)
            sheet = EmailAccountService.shared.identity == nil ? .signIn : .checks
        case .companionCheck(let checkId, _):
            // A tap on a check alert opens exactly that task, so the traveler
            // can change its time or drop it. The conversation stays one
            // dismissal away for continuing the thread, and the panel marks
            // the alert read as it loads.
            selectTab(.now)
            guard EmailAccountService.shared.identity != nil else { sheet = .signIn; return }
            dismissKeyboard(reason: "open-check")
            sheet = .checkTask(checkId)
        case .activeCompanionRoute:
            guard routeSession.active != nil else {
                navigationError = companionText("companion.link.noActiveRoute", "当前没有进行中的路线。")
                return
            }
            sheet = nil
            selectTab(.nearby)
            routeSession.reveal()
        case .street(let url):
            if let card = FriendStreet.Card.parse(url) { sheet = .street(card) }
        case .activeFootprintJourney(let id):
            pendingJourneyReturn = id
            openJourneyIfCurrent()
        }
    }

    private func journeySheet(focusedReminderID: UUID? = nil) -> some View {
        CompanionJourneySheet(store: store, focusedReminderID: focusedReminderID,
                              canCompose: tripQuestion == nil, navigate: { target in
            guard store.isTranscriptAccountCurrent else { return }
            journeyDestination = target
        })
    }

    private func openJourneyIfCurrent() {
        guard navigationReady, scenePhase == .active, store.isTranscriptAccountCurrent,
              incomingLink == nil, sheet == nil, !sheetIsPresented,
              footprintRecorder.journalSnapshot != nil,
              let pendingJourneyReturn, footprintRecorder.walkSession?.id == pendingJourneyReturn else { return }
        self.pendingJourneyReturn = nil
        dismissKeyboard(reason: "open-journey")
        sheet = .footprintJournal
    }

    private func startRoute(_ route: Route) {
        let revision = navigationRevision
        let sheetID = sheet?.id
        Task {
            let started = await routeSession.start(route: route)
            guard navigationRevision == revision, sheet?.id == sheetID else { return }
            if started {
                sheet = nil
                selectTab(.nearby)
            } else if case .routeDetail = sheet {
                linkedRouteError = routeSession.errorMessage
            } else {
                navigationError = routeSession.errorMessage
            }
        }
    }

    private var workspaceViewport: some View {
        // Hidden tabs keep their state, but must not determine the host's
        // ideal height through a long lazy conversation during tab changes.
        GeometryReader { viewport in
            let layout = CompanionHomeLayout(width: viewport.size.width, desktop: desktop,
                largeText: typeSize.isAccessibilitySize, tab: surface, preferredConversationWidth: preferredWidth)
            ZStack {
                if !desktop { CompanionHomeStyle.paper.ignoresSafeArea() }
                // Keep the map and composer stable during window and tab changes.
                CompanionNearbyView(sheet: $sheet, store: store, routeSession: routeSession,
                    placement: showsAtlas ? .hidden : layout.mapPlacement, desktop: desktop,
                    onModelReady: configureTools, onConversation: { selectTab(.now) }, onReturnToSource: returnToSource,
                    onAskPlace: askAboutPlace, onAskArea: askAboutArea, messageRevealToken: mapRevealToken,
                    footprintsRevealToken: footprintsRevealToken, searchRequested: $mapSearchRequested)
                    .frame(width: layout.mapWidth, height: viewport.size.height)
                    .desktopPane(desktop)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(layout.showsMap && !showsAtlas ? 1 : 0)
                    .allowsHitTesting(layout.showsMap && !showsAtlas)
                    .accessibilityHidden(!layout.showsMap || showsAtlas)
                if desktop || surface == .now || visitedTabs.contains(.now) {
                    conversationSurface(showsInlineMap: layout.isSplit)
                        .frame(width: layout.conversationWidth, height: viewport.size.height)
                        .desktopPane(desktop)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .opacity(surface == .now ? 1 : 0)
                        .allowsHitTesting(surface == .now)
                        .accessibilityHidden(surface != .now)
                }
                if showsAtlas {
                    AtlasHome(active: navigationReady && sheet == nil,
                        nextStop: routeSession.active?.placeName,
                        revealRoute: { illustrated = false; routeSession.reveal() },
                        standard: { illustrated = false },
                        search: { mapSearchRequested = true; illustrated = false },
                        trips: { selectTab(.itinerary) },
                        account: { selectTab(.me) }, conversation: { selectTab(.now) })
                }
                if layout.isSplit {
                    CompanionPaneDivider(layout: layout, preferredWidth: $preferredWidth)
                        .padding(.leading, layout.conversationWidth)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if surface == .itinerary || visitedTabs.contains(.itinerary) {
                    ItineraryListView(sourceCityCode: mapModel?.selectedCity, onJourney: { sheet = .journey })
                        .desktopPane(desktop)
                        .opacity(surface == .itinerary ? 1 : 0)
                        .allowsHitTesting(surface == .itinerary)
                        .accessibilityHidden(surface != .itinerary)
                }
                if surface == .me || visitedTabs.contains(.me) {
                    MeSheet(embedded: true, desktop: desktop, onOpenSettings: { sheet = .settings },
                        onExplore: { selectTab(.nearby) }, onConversation: { selectTab(.now) },
                        onFootprintsMap: { selectTab(.nearby); footprintsRevealToken &+= 1 },
                        latestConversationAt: surface == .me ? store.entries.last(where: { $0.status == .delivered })?.createdAt : nil,
                        workspace: workspace, refreshWorkspace: refreshWorkspace,
                        onOpenSavedChats: { sheet = .savedChats }, socialRequest: socialDestination)
                        .desktopPane(desktop)
                        .opacity(surface == .me ? 1 : 0)
                        .allowsHitTesting(surface == .me)
                        .accessibilityHidden(surface != .me)
                }
            }
            .frame(width: viewport.size.width, height: viewport.size.height)
        }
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
            if checks.restoring || checks.restoreFailed || (store.remoteActive > 0 && !store.isWorking) {
                HStack(spacing: 10) {
                    if checks.restoring {
                        ProgressView().controlSize(.small)
                        Text(companionText("companion.sync.loading", "正在恢复对话…"))
                    } else if checks.restoreFailed {
                        Image(systemName: "icloud.slash")
                        Text(companionText("companion.sync.failed", "对话尚未同步"))
                        Button(companionText("companion.sync.retry", "重试")) { Task { await checks.pullHistory(store) } }
                            .frame(minHeight: 44)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(companionText("companion.sync.active", "Agent 正在处理任务"))
                    }
                }
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                .frame(minHeight: 36)
                .accessibilityIdentifier("companion.accountSync")
            }
            if let returnNotice {
                HStack {
                    Text(returnNotice).font(.footnote)
                    Spacer()
                    CompanionIconButton(symbol: "xmark", label: companionText("companion.dismiss_notice", "关闭提示")) { self.returnNotice = nil }
                }.padding(.leading, 16).background(CompanionHomeStyle.incoming)
            }
            // Recreate the mobile timeline from its saved reading position when chat returns.
            // The hidden pane keeps the composer lifecycle while the timeline is offscreen.
            GeometryReader { viewport in
                if desktop || surface == .now {
                    if showingGuide || (store.timelineProjection.events.isEmpty && store.activeCommitments.isEmpty && store.notice == nil && !store.isWorking) {
                        CompanionWelcomeView(height: viewport.size.height, canClose: showingGuide,
                            canChat: canChat, action: handleGuide)
                            .disabled(!navigationReady || sheet != nil || store.isWorking)
                    } else {
                        CompanionConversation(store: store, desktop: desktop, guideProgress: guideProgress?.text,
                            isActive: surface == .now && sheet == nil && scenePhase != .background,
                            onSources: { sheet = .sources($0) },
                            onResearch: { reference in
                                guard store.isTranscriptAccountCurrent, sheet == nil,
                                      TravelResearchService.shared.visibleTask(reference) != nil else { return }
                                sheet = .research(reference)
                            },
                            onPlace: { showMessageOnMap($0, $1, inline: showsInlineMap) },
                            onCommitments: { sheet = .journey }, onEditInvite: { sheet = .editInvite($0) },
                            onMedia: openMedia,
                            onQuote: { quote in
                                store.setDraftQuote(quote)
                                focusComposer = true
                            })
                            .frame(width: viewport.size.width, height: viewport.size.height)
                            // Remove the outgoing lazy timeline immediately during tab fades.
                            .transition(.identity)
                            .simultaneousGesture(dismissKeyboardOnConversationTap)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onChange(of: store.entries.last?.id) { _, _ in showingGuide = false }
            if tripQuestion == nil, store.nextTurnResearchReference != nil {
                HStack {
                    Label(researchDraftLabel, systemImage: "text.book.closed").font(.footnote)
                    Spacer()
                    Button { _ = store.setNextTurnResearch(nil) } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                        .accessibilityLabel(travelText("travel.clearScope", "取消研究上下文"))
                }.padding(.leading, 16)
            }
            if let notice = store.notice, notice.requiresSignIn {
                let message = EmailAccountService.shared.identity == nil
                    ? companionText("companion.reply.guestSignIn", "登录后可以提问。这条消息保留在访客记录里。")
                    : notice.message
                Button { sheet = .signIn } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                            .accessibilityHidden(true)
                        Text(message).font(.subheadline).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(CompanionHomeStyle.accent)
                .padding(.horizontal, CompanionHomeStyle.inset)
                .accessibilityIdentifier("companion.signInForReply")
            }
            if surface == .now, sheet == nil { TripHistoryPicker(store: store) }
            if let question = tripQuestion {
                TripQuestionComposer(store: store, original: question, active: surface == .now && sheet == nil,
                                     desktop: desktop, focused: $composerFocused, close: {
                    tripQuestion = nil
                    focusComposer = false
                    composerFocused = false
                }).id(question.id)
            } else {
            if surface == .now, EmailAccountService.shared.identity == nil {
                Button { sheet = .signIn } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                            .accessibilityHidden(true)
                        Text(companionText("companion.composer.guestHint", "回复需要登录；草稿会先保留在本机。"))
                            .font(.footnote)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .padding(.horizontal, CompanionHomeStyle.inset)
                    .frame(minHeight: 32)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("companion.composer.guestHint")
            }
            CompanionComposer(text: $store.composerDraft, isWorking: store.isWorking, isActive: surface == .now && sheet == nil,
                desktop: desktop, onSend: { Task {
                    guard surface == .now, sheet == nil, scenePhase == .active else { return }
                    #if targetEnvironment(macCatalyst)
                    if store.selectedLocalAgent != nil {
                        await store.send()
                        return
                    }
                    #endif
                    if openCalendarCoordinationForDraft() { return }
                    await store.send()
                } }, onCancel: { store.cancel() }, store: store, companionName: preferences.agentIdentity.displayName,
                onAddMedia: { sheet = .addMedia }, onOpenMedia: openMedia,
                focusOnAppear: focusComposer, onFocusChange: { focused in
                    composerFocused = focused
                    if focused { focusComposer = false }
                })
                .disabled(checks.restoring && store.entries.isEmpty)
                .onChange(of: store.pendingPreview) { _, preview in
                    guard let preview else { return }
                    store.pendingPreview = nil
                    guard surface == .now, sheet == nil, scenePhase == .active else { return }
                    dismissKeyboard(reason: "agent-preview")
                    switch preview {
                    case .memory(let id, let change):
                        memoryPreview = (id, change)
                    case .dailyBrief(var draft):
                        draft.destination = dailyBriefDestination
                        sheet = .dailyBrief(.preview(draft, sourceText: ""))
                    case .check(let text, let id):
                        sheet = .checkDraft(text, id)
                    case .calendar(let text):
                        sheet = .calendarCoordination(.draft(sourceText: text, address: CalendarCoordinationLink.address(in: text)))
                    }
                }
                .confirmationDialog(companionText("companion.memory.confirm", "确认更新旅伴记忆？"),
                    isPresented: Binding(get: { memoryPreview != nil }, set: { if !$0 { memoryPreview = nil } }),
                    titleVisibility: .visible, presenting: memoryPreview) { preview in
                    Button(memoryChangeTitle(preview.change)) {
                        store.confirmMemoryChange(preview.change, id: preview.id)
                    }
                    Button(companionText("common.cancel", "取消"), role: .cancel) {}
                }
                .alert(companionText("companion.read.confirm", "允许旅伴读取并用于本次回答？"),
                       isPresented: Binding(get: { store.readRequest != nil }, set: { shown in
                            if !shown, let request = store.readRequest { store.decideRead(request.id, allow: false) }
                       }), presenting: store.readRequest) { request in
                    Button(companionText("companion.read.allow", "允许这次查询")) { store.decideRead(request.id, allow: true) }
                    Button(companionText("common.cancel", "取消"), role: .cancel) { store.decideRead(request.id, allow: false) }
                } message: { request in
                    Text(verbatim: request.scope)
                }
                .id(composerID)
                .padding(.bottom, desktop ? 16 : 0)
            }
        }
        .frame(maxWidth: desktop ? 700 : 640 + 2 * CompanionHomeStyle.inset)
        .frame(maxWidth: .infinity)
        .background((desktop ? CompanionHomeStyle.desktopCanvas : CompanionHomeStyle.paper).ignoresSafeArea(edges: .top))
    }

    private var researchDraftLabel: String {
        #if targetEnvironment(macCatalyst)
        if store.selectedLocalAgent != nil {
            return companionText("acp.composer.research", "请清除旅行研究上下文或切换到 Roamorrow 后发送。")
        }
        #endif
        return travelText("travel.composerScope", "下一条消息用于这份旅行研究")
    }

    private var dismissKeyboardOnConversationTap: some Gesture {
        TapGesture().onEnded {
            guard !desktop, keyboardVisible || composerFocused else { return }
            dismissKeyboard(reason: "conversation-tap")
        }
    }

    private var desktopHeader: some View {
        let writeMessage = companionText("companion.desktop.write", "写消息")
        return CompanionGlassGroup {
            HStack(spacing: 12) {
                identityButton
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    CompanionIconButton(symbol: "square.and.pencil", label: writeMessage) { focusComposer = true }
                        .keyboardShortcut("k", modifiers: .command)
                        .help(writeMessage + " (⌘K)")
                        .accessibilityIdentifier("companion.desktop.write")
                    Divider().frame(height: 16).accessibilityHidden(true)
                    headerActions
                }
                .padding(.horizontal, 3)
                .companionGlass(in: Capsule(), interactive: false)
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(.horizontal, CompanionHomeStyle.inset)
        .padding(.vertical, 14)
        .disabled(surface != .now || sheet != nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.header")
    }

    private var header: some View {
        ZStack {
            HStack {
                headerActions
                Spacer(minLength: 0)
                ZStack {
                    TestFlightUpdateButton()
                        .opacity(isEditingConversation ? 0 : 1)
                        .allowsHitTesting(!isEditingConversation)
                        .accessibilityHidden(isEditingConversation)
                    if isEditingConversation {
                        Button { dismissKeyboard(reason: "header-keyboard") } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .frame(width: 44, height: 44).contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(companionText("companion.keyboard.hide", "收起键盘"))
                        .accessibilityIdentifier("companion.keyboard.dismiss")
                    }
                }
                .frame(width: 44, height: 44)
            }
            identityButton
                .frame(maxWidth: 210)
                .padding(.horizontal, 52)
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .contain).accessibilityIdentifier("companion.header")
    }

    private var identityButton: some View {
        Button(action: openIdentity) {
            if desktop {
                HStack(spacing: 6) {
                    identityLabel
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                .padding(.leading, 4).padding(.trailing, 14)
                .frame(minHeight: 44)
                .companionGlass(in: Capsule())
                .contentShape(Capsule())
            } else {
                identityLabel
                    .padding(.leading, 5).padding(.trailing, 14)
                    .frame(minHeight: 44)
                    .companionGlass(in: Capsule())
                    .contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preferences.agentIdentity.displayName)
        .accessibilityHint(companionText("companion.identity.edit", "我的旅伴"))
        .help(companionText("companion.identity.edit", "我的旅伴"))
        .accessibilityIdentifier("companion.identity.open")
    }

    private var identityLabel: some View {
        HStack(spacing: 8) {
            CompanionPortrait(style: preferences.agentIdentity.portrait, size: 30)
                .frame(width: 36, height: 36)
                .background(CompanionHomeStyle.ink.opacity(0.06), in: Circle())
            Text(preferences.agentIdentity.displayName)
                .font(desktop ? .headline : .subheadline.weight(.semibold))
                .lineLimit(1).truncationMode(.tail)
        }
    }

    private func memoryChangeTitle(_ change: AgentMemoryChange) -> String {
        switch change {
        case .setDiningBudgetCNY(let amount):
            return String(format: companionText("companion.memory.setBudget", "日常用餐预算设为每人 %lld 元"), Int64(amount))
        case .forgetDiningBudget: return companionText("companion.memory.removeBudget", "忘记日常用餐预算")
        case .forgetHomeAddress: return companionText("companion.memory.removeHome", "忘记住址")
        }
    }

    private var canChat: Bool {
        #if targetEnvironment(macCatalyst)
        if store.selectedLocalAgent != nil { return true }
        #endif
        return EmailAccountService.shared.identity != nil
    }

    private func handleGuide(_ action: CompanionWelcomeView.Action) {
        guard navigationReady, surface == .now, sheet == nil, scenePhase == .active,
              store.isTranscriptAccountCurrent, !store.isWorking else { return }
        dismissKeyboard(reason: "welcome")
        switch action {
        case .close: showingGuide = false
        case .signIn: sheet = .signIn
        case .journal:
            sheet = footprintRecorder.isEnabled || desktop ? .footprintJournal : .footprintSetup
        case .checks:
            showingGuide = false
            sheet = EmailAccountService.shared.identity == nil ? .signIn : .checkCompose
        case .explore: selectTab(.nearby)
        case .trips: selectTab(.itinerary)
        case .brief:
            guard EmailAccountService.shared.identity != nil else { sheet = .signIn; return }
            let draft = DailyBriefScheduleDraft(destination: dailyBriefDestination)
            sheet = .dailyBrief(.preview(draft, sourceText: ""))
        case .ask(let prompt, let progress):
            guard canChat else { sheet = .signIn; return }
            guard guideProgress == nil else { return }
            let id = UUID()
            guideProgress = (id, progress)
            Task {
                defer { if guideProgress?.id == id { guideProgress = nil } }
                guard store.isTranscriptAccountCurrent, surface == .now, sheet == nil else { return }
                await store.sendSuggestion(prompt)
            }
        }
    }

    private var headerActions: some View {
        Menu {
            if surface == .now && !store.timelineProjection.events.isEmpty {
                Button(companionText("guide.menu", "旅伴能做什么？"), systemImage: "sparkles") {
                    dismissKeyboard(reason: "guide")
                    showingGuide = true
                }
                .disabled(store.isWorking)
                .accessibilityIdentifier("companion.guide.open")
            }
            Button(companionText("companion.people.open", "选择这次的同行人"), systemImage: "person.2") { sheet = .people }
            if let active = routeSession.active {
                Button(active.placeName, systemImage: "figure.walk") { selectTab(.nearby); routeSession.reveal() }
            }
            Divider()
            Button(companionText("companion.journey.open", "行程与约定"), systemImage: "calendar") { sheet = .journey }
            Button(calendarCoordinationText("title"), systemImage: "calendar.badge.clock") {
                dismissKeyboard(reason: "calendar-coordination")
                sheet = .calendarCoordination(.overview)
            }
            .accessibilityIdentifier("calendarCoordination.open")
            Button(checkText("title"), systemImage: "clock.badge.checkmark") {
                dismissKeyboard(reason: "checks")
                sheet = EmailAccountService.shared.identity == nil ? .signIn : .checks
            }.accessibilityIdentifier("companion.checks.open")
            Button(dailyBriefText("title"), systemImage: "sunrise") {
                dismissKeyboard(reason: "daily-brief")
                sheet = .dailyBrief(.overview)
            }
            .accessibilityIdentifier("dailyBrief.open")
            Divider()
            Button(companionText("companion.settings.open", "偏好与设置"), systemImage: "slider.horizontal.3") { sheet = .settings }
        } label: {
            Image(systemName: desktop ? "ellipsis" : "line.3.horizontal").font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .help(companionText("companion.more", "更多"))
        .accessibilityLabel(companionText("companion.more", "更多")).accessibilityIdentifier("companion.more")
    }

    private var canAskFromBrief: Bool {
        navigationReady && scenePhase == .active && canChat && !store.isWorking && store.isTranscriptAccountCurrent
    }

    private func askFromBrief(_ prompt: String, generation: UInt64) {
        let account = EmailAccountService.shared
        guard case .dailyBrief = sheet, canAskFromBrief, account.identityGeneration == generation else { return }
        sheet = nil
        showingGuide = false
        selectTab(.now)
        Task {
            guard canAskFromBrief, account.identityGeneration == generation, sheet == nil, surface == .now else { return }
            await store.sendSuggestion(prompt)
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
        guard CalendarCoordinationLink.address(in: value) != nil else { return false }
        dismissKeyboard(reason: "calendar-coordination-draft")
        sheet = .calendarCoordination(.draft(sourceText: draft, address: CalendarCoordinationLink.address(in: value)))
        return true
    }

    private func selectTab(_ value: CompanionPrimaryTab) {
        if value == .nearby { illustrated = false } else { mapSearchRequested = false }
        if value != .now { store.cancelVoiceTranscription(); messageTranscriber.cancel() }
        guard value != surface else { return }
        navigationRevision &+= 1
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
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { surface = value }
        if value == .now { store.restorePresentation() }
        traceHomeInput("select-tab-end")
    }

    private func openIdentity() {
        dismissKeyboard(reason: "open-identity")
        sheet = .identity
    }

    private func dismissKeyboard(reason: String) {
        traceHomeInput("dismiss-keyboard-" + reason)
        focusComposer = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        keyboardVisible = false
        composerFocused = false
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
        sheet = .place(experience, distance: nil)
    }

    private func showMessageOnMap(_ entry: CompanionHomeEntry, _ selectedID: String?, inline: Bool) {
        if entry.requestsSearchArea == true && selectedID == nil {
            selectTab(.nearby)
            return
        }
        let ids = entry.mapPlaceIDs
        guard store.captureMapSource(messageID: entry.id, experienceIDs: ids) else { return }
        mapModel?.openMessageResults(ids, selectedID: selectedID, places: entry.messageExperiences)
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
        guard store.setNextTurnExperience(experience) else { return }
        openConversationForMapQuestion()
    }

    private func askAboutArea(_ scope: CompanionHomeAreaScope) {
        guard store.setNextTurnArea(scope.area, query: scope.query, category: scope.category,
            experienceIDs: scope.experienceIDs, latitudeDelta: scope.latitudeDelta,
            longitudeDelta: scope.longitudeDelta) else { return }
        openConversationForMapQuestion()
    }

    private func openConversationForMapQuestion() {
        if store.mapSource != nil {
            // Let the historical row restore before a user opens the keyboard.
            returnToSource()
        } else {
            selectTab(.now)
            focusComposer = true
        }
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
        guard store.locationAccess.isEnabled, scenePhase == .active, let model = mapModel else { return nil }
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
        store.configureVoiceRecognition { try await transcriber.recognizeMessage($0) }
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
        if let source = store.mapSource, let entry = store.entries.first(where: { $0.id == source.messageID }) {
            model.openMessageResults(source.experienceIDs, places: entry.messageExperiences)
        }
        guard toolRouter == nil else { return }
        let cityToolsEnabled = FeatureFlags.cityOS || aiService.usesHostedModelRelay
        let router = VoiceAgentToolRouter(mapViewModel: model, preferences: preferences, aiService: aiService,
                                          cityBriefService: cityToolsEnabled ? cityBriefService : nil)
        toolRouter = router
        store.configure(toolRouter: router)
    }
}

struct CompanionJourneyItems {
    let active: [CompanionHomeCommitment]
    let finished: [CompanionHomeCommitment]
    let pending: [CompanionHomeEntry]
    let invites: [CompanionHomeInvite]
    var isEmpty: Bool { active.isEmpty && finished.isEmpty && pending.isEmpty && invites.isEmpty }

    init(commitments: [CompanionHomeCommitment], entries: [CompanionHomeEntry],
         invites: [CompanionHomeInvite], focused: UUID? = nil) {
        var open = commitments.filter { $0.status == .active }
        if let index = open.firstIndex(where: { $0.id == focused }) {
            let due = open.remove(at: index)
            open.insert(due, at: 0)
        }
        active = open
        finished = commitments.filter { $0.status == .done }
        pending = entries.filter { $0.role == .user && $0.status != .delivered }
        self.invites = invites
    }

    static func attachmentSummary(_ entry: CompanionHomeEntry) -> String? {
        guard let attachments = entry.attachments, !attachments.isEmpty else { return nil }
        let kinds: [(CompanionMediaAttachment.Kind, String)] = [
            (.image, companionText("companion.media.photos", "Photos")),
            (.audio, companionText("companion.media.voice", "Voice message")),
            (.file, companionText("companion.journey.file", "文件")),
            (.place, companionText("companion.media.place", "地点"))
        ]
        let parts = kinds.compactMap { kind, title -> String? in
            let count = attachments.filter { $0.kind == kind }.count
            return count == 0 ? nil : "\(title) × \(count)"
        }
        return (parts + [entry.createdAt.formatted(date: .abbreviated, time: .standard)]).joined(separator: " · ")
    }

    static func draft(for title: String, existing: String) -> String {
        let topic = title + companionText("companion.journey.separator", "：")
        if existing == topic || existing.hasSuffix("\n\n" + topic) { return existing }
        return existing.isEmpty ? topic : existing + "\n\n" + topic
    }
}

@MainActor
struct CompanionJourneySheet: View {
    let store: CompanionHomeStore
    @State private var editingInvite: CompanionHomeInvite?
    var focusedReminderID: UUID? = nil
    var canCompose = true
    var navigate: (CompanionPrimaryTab) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var heightClass

    var body: some View {
        let items = CompanionJourneyItems(commitments: store.commitments, entries: store.entries,
                                          invites: store.invites, focused: focusedReminderID)
        NavigationStack {
            Group {
                if items.isEmpty {
                    emptyPage
                } else {
                    collection(items)
                }
            }
            .background(CompanionHomeStyle.paper)
            .navigationTitle(companionText("companion.journey.open", "行程与约定"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button(companionText("companion.common.done", "完成")) { dismiss() }
                    .accessibilityIdentifier("companion.journey.close")
            } }
        }
        .tint(CompanionHomeStyle.accent)
        .sheet(item: $editingInvite) { CompanionInviteEditor(store: store, invite: $0) }
    }

    private func open(_ target: CompanionPrimaryTab) {
        navigate(target)
        dismiss()
    }

    private var emptyPage: some View {
        ScrollView {
            VStack(spacing: 24) {
                if !typeSize.isAccessibilitySize, heightClass != .compact {
                    Image("JourneyLetter").resizable().scaledToFit()
                        .frame(maxWidth: 210).accessibilityHidden(true)
                }
                Text(companionText("companion.journey.emptyTitle", "下一件想做的事"))
                    .font(.system(.title2, design: .serif).weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                VStack(spacing: 3) {
                    if canCompose {
                        shortcut(companionText("companion.journey.write", "跟旅伴聊聊"), symbol: "bubble.left",
                                 identifier: "companion.journey.write", destination: .now)
                        Divider().padding(.leading, 42)
                    }
                    shortcut(companionText("companion.journey.choosePlace", "搜个见面地点"), symbol: "map",
                             identifier: "companion.journey.choosePlace", destination: .nearby)
                }
                if let notice = store.notice, notice.replyID == nil {
                    Text(notice.message).companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: 400)
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .centerShortScrollContent()
    }

    private func shortcut(_ title: String, symbol: String, identifier: String, destination: CompanionPrimaryTab) -> some View {
        Button { open(destination) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 30).accessibilityHidden(true)
                Text(title).font(.body.weight(.medium)).foregroundStyle(CompanionHomeStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward").font(.footnote).accessibilityHidden(true)
            }
            .foregroundStyle(CompanionHomeStyle.accent)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func collection(_ items: CompanionJourneyItems) -> some View {
        List {
            if let notice = store.notice, notice.replyID == nil || items.pending.contains(where: { $0.id == notice.replyID }) {
                Section { Text(notice.message).companionMetadata().foregroundStyle(CompanionHomeStyle.issue) }
            }
            if !items.active.isEmpty {
                Section {
                    ForEach(items.active) { commitment in
                        taskRow(commitment).listRowBackground(CompanionHomeStyle.incoming)
                    }
                } header: {
                    Text(companionText("companion.commitments.active", "这几天的待办"))
                } footer: {
                    Text(companionText("companion.commitments.boundary", "待办保存在本机，不会自动联系商家或开启后台监控。"))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
            }
            if !items.pending.isEmpty {
                Section(companionText("companion.journey.pending", "待继续的对话")) {
                    ForEach(items.pending) { entry in
                        pendingRow(entry)
                            .listRowBackground(CompanionHomeStyle.incoming)
                    }
                }
            }
            if !items.invites.isEmpty {
                Section(companionText("companion.journey.invites", "这次的约定")) {
                    ForEach(items.invites) { invite in
                        CompanionInviteCard(invite: invite) { editingInvite = invite }
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
            }
            if !items.finished.isEmpty {
                Section(companionText("companion.commitments.finished", "已经完成")) {
                    ForEach(items.finished) { commitment in
                        Label(commitment.title, systemImage: "checkmark.circle")
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .listRowBackground(Color.clear)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("companion.journey.items")
    }

    private func pendingRow(_ entry: CompanionHomeEntry) -> some View {
        let media = CompanionJourneyItems.attachmentSummary(entry)
        let canRetry = store.notice?.permitsRetry(for: entry.id) != false
        let context = [entry.text.isEmpty ? nil : String(entry.text.prefix(100)), media]
            .compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 8) {
            if !entry.text.isEmpty { Text(entry.text).font(.body).lineLimit(4) }
            if let media {
                Text(media).companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            if entry.status == .working {
                ProgressView().controlSize(.small)
            } else {
                Button(canRetry ? companionText("companion.retry", "继续处理这件事")
                                 : companionText("companion.journey.write", "跟旅伴聊聊")) {
                    guard store.isTranscriptAccountCurrent else { return }
                    open(.now)
                    if canRetry {
                        Task {
                            guard store.notice?.permitsRetry(for: entry.id) != false else { return }
                            await store.retry(id: entry.id)
                        }
                    }
                }
                .frame(minHeight: 44)
                .buttonStyle(.borderless)
                .disabled(canRetry && store.isWorking)
                .accessibilityValue(context)
            }
        }.padding(.vertical, 6)
    }

    private func taskRow(_ item: CompanionHomeCommitment) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Button {
                guard store.isTranscriptAccountCurrent else { return }
                if store.completeCommitment(id: item.id) { Haptics.selection() }
            } label: {
                Image(systemName: "circle").font(.title3)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(CompanionHomeStyle.accent)
            .accessibilityLabel(companionText("companion.commitments.complete", "标记完成") + " · " + item.title)
            .accessibilityIdentifier("companion.commitment.complete.\(item.id)")
            VStack(alignment: .leading, spacing: 7) {
                if item.id == focusedReminderID {
                    Label(companionText("companion.reminder.due", "待办提醒"), systemImage: "bell")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.accent)
                }
                Text(item.title).font(.headline).foregroundStyle(CompanionHomeStyle.ink)
                if !item.note.isEmpty, item.note != item.title {
                    Text(item.note).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                if let due = item.dueAt {
                    Text(due, format: .dateTime.month().day().hour().minute())
                        .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                if canCompose {
                    Button {
                        guard store.isTranscriptAccountCurrent else { return }
                        store.composerDraft = CompanionJourneyItems.draft(for: item.title, existing: store.composerDraft)
                        open(.now)
                    } label: {
                        Text(companionText("companion.commitments.discuss", "接着说这件事"))
                            .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("companion.commitment.discuss.\(item.id)")
                }
            }
            .padding(.vertical, 10)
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
        } else if let url = CompanionSourceLink.url(in: title), let host = url.host {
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

extension CompanionHomeEntry {
    /// Keep provider-qualified identities. An OSM way and a node can share a
    /// number, and a MapKit hash is never an OpenStreetMap node.
    @MainActor var messageExperiences: [Experience] {
        (mapPlaces ?? []).compactMap { place in
            guard let provider = place.provider else { return nil }
            var tags: [String: String] = [:]
            if provider.type == "mapkit" { tags["source"] = "mapkit" }
            switch place.category {
            case "food": tags["amenity"] = "restaurant"
            case "park": tags["leisure"] = "park"
            case "museum", "attraction", "viewpoint", "hotel": tags["tourism"] = place.category
            default: tags["amenity"] = place.category
            }
            let poi = OverpassService.POI(osmId: provider.number, name: place.name, nameEn: nil,
                lat: place.latitude, lon: place.longitude, tags: tags)
            return AIService.skeletonExperience(from: poi, cityCode: MapViewModel.cityCode(for: poi.coordinate),
                                                id: place.id, osmType: provider.type, now: createdAt)
        }
    }
}
