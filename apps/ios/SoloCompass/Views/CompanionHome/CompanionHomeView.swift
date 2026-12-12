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
    @State private var visitedTabs: Set<CompanionPrimaryTab> = [.now]
    @State private var sheet: CompanionHomePresentation?
    @State private var sheetIsPresented = false
    @State private var didConfigure = false
    @State private var toolRouter: VoiceAgentToolRouter?
    @State private var cityBriefService = CityBriefService()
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
    @State private var footprintRecorder = FootprintRecorder.shared
    @State private var pendingJourneyReturn: UUID?
    @State private var returnNotice: String?
    @State private var socialDestination: MeSheet.SocialRequest?
    @State private var navigationError: String?
    @State private var linkedRouteError: String?
    @State private var navigationRevision = 0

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

    private var presentableCompanionReminder: NotificationService.CompanionReminderTap? {
        let notifications = NotificationService.shared
        guard navigationReady, scenePhase == .active, store.canResolveCompanionReminder,
              sheet == nil, !sheetIsPresented, notifications.pendingDeepLink == nil else { return nil }
        return notifications.pendingCompanionReminder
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
                    .background(surface == .me || surface == .itinerary ? CompanionHomeStyle.paper : Color.clear)
            }
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea(edges: .bottom))
        .tint(CompanionHomeStyle.accent)
        .environment(mediaAudio)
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
            case .journey: CompanionJourneySheet(store: store)
            case .footprintJournal: FootprintJournalView()
            case .reminder(let id): CompanionJourneySheet(store: store, focusedReminderID: id)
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
        #if targetEnvironment(macCatalyst)
        .task {
            await store.refreshLocalAgents()
        }
        #endif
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
                openJourneyIfCurrent()
                Task { await routeSession.refresh(experiences: experiences.allExperiences) }
            }
        }
        .onChange(of: footprintRecorder.walkSession?.id) { _, _ in
            openJourneyIfCurrent()
        }
        .onChange(of: liveActivities.currentActivityID) { _, _ in
            Task { await routeSession.refresh(experiences: experiences.allExperiences) }
        }
        .onChange(of: navigationReady ? NotificationService.shared.pendingCalendarCoordinationID : nil, initial: true) { _, id in
            guard let id else { return }
            selectTab(.now)
            sheet = .calendarCoordination(.request(id))
            // Retain an incoming invitation through the first sign-in.
            if EmailAccountService.shared.identity != nil {
                NotificationService.shared.pendingCalendarCoordinationID = nil
            }
        }
        .onChange(of: navigationReady ? NotificationService.shared.pendingDeepLink : nil, initial: true) { _, link in
            guard link != nil, let request = NotificationService.shared.takeDeepLink(whenReady: navigationReady) else { return }
            presentNavigation(request)
        }
        .onChange(of: presentableCompanionReminder, initial: true) { _, reminder in
            guard reminder != nil,
                  let id = NotificationService.shared.takeCompanionReminderID(for: store,
                      identityGeneration: EmailAccountService.shared.identityGeneration) else { return }
            dismissKeyboard(reason: "reminder")
            selectTab(.now)
            sheet = .reminder(id)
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
            sheet = .place(experience, distanceOrigin: nil, usesGPS: false)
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
        case .activeCompanionRoute:
            guard routeSession.active != nil else {
                navigationError = companionText("companion.link.noActiveRoute", "当前没有进行中的路线。")
                return
            }
            sheet = nil
            selectTab(.nearby)
            routeSession.reveal()
        case .activeFootprintJourney(let id):
            pendingJourneyReturn = id
            openJourneyIfCurrent()
        }
    }

    private func openJourneyIfCurrent() {
        guard navigationReady, scenePhase == .active, store.isTranscriptAccountCurrent,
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

    private var desktopNavigation: some View {
        CompanionDesktopNavigation(selection: surface, onSelect: selectTab)
    }

    private var workspaceViewport: some View {
        // Hidden tabs keep their state, but must not determine the host's
        // ideal height through a long lazy conversation during tab changes.
        GeometryReader { viewport in
            let layout = CompanionHomeLayout(width: viewport.size.width, desktop: desktop,
                largeText: typeSize.isAccessibilitySize, tab: surface)
            ZStack {
                CompanionHomeStyle.paper.ignoresSafeArea()
                // Keep the map and composer stable during window and tab changes.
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
                    ItineraryListView(sourceCityCode: mapModel?.selectedCity)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button(companionText("companion.journey.open", "行程与约定")) { sheet = .journey }
                            }
                        }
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
                    CompanionConversation(store: store, desktop: desktop, isActive: surface == .now && sheet == nil && scenePhase != .background, onSources: { sheet = .sources($0) },
                        onPlace: { showMessageOnMap($0, $1, inline: showsInlineMap) },
                        onCommitments: { sheet = .journey }, onMedia: openMedia,
                        onPrompt: sendSuggestion,
                        onQuote: { quote in
                            store.setDraftQuote(quote)
                            focusComposer = true
                        })
                        .frame(width: viewport.size.width, height: viewport.size.height)
                        // Remove the outgoing lazy timeline immediately during tab fades.
                        .transition(.identity)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .simultaneousGesture(dismissKeyboardOnConversationTap)
            if store.nextTurnResearchReference != nil {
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
            CompanionComposer(text: $store.composerDraft, isWorking: store.isWorking, isActive: surface == .now && sheet == nil,
                desktop: desktop, onSend: { Task {
                    guard surface == .now, sheet == nil, scenePhase == .active else { return }
                    #if targetEnvironment(macCatalyst)
                    if store.selectedLocalAgent != nil {
                        await store.send()
                        return
                    }
                    #endif
                    if openCalendarCoordinationForDraft() || openDailyBriefPreviewForDraft() { return }
                    await store.send()
                } }, onCancel: { store.cancel() }, store: store, companionName: preferences.agentIdentity.displayName,
                onAddMedia: { sheet = .addMedia }, onOpenMedia: openMedia,
                focusOnAppear: focusComposer, onFocusChange: { focused in
                    composerFocused = focused
                    if focused { focusComposer = false }
                })
                .id(composerID)
                .padding(.bottom, desktop ? 16 : 0)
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
        return HStack(spacing: 8) {
            identityButton
            Spacer(minLength: 0)
            CompanionIconButton(symbol: "square.and.pencil", label: writeMessage) { focusComposer = true }
                .keyboardShortcut("k", modifiers: .command)
                .help(writeMessage + " (⌘K)")
                .accessibilityIdentifier("companion.desktop.write")
            headerActions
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
                identityLabel
                    .padding(.trailing, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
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

    private func sendSuggestion(_ prompt: String) {
        guard surface == .now, sheet == nil, scenePhase == .active, !store.isWorking else { return }
        Task { await store.sendSuggestion(prompt) }
    }

    private var headerActions: some View {
        Menu {
            Button(companionText("companion.identity.edit", "我的旅伴"), systemImage: "pencil") { openIdentity() }
            if !desktop && isEditingConversation {
                Button(companionText("companion.keyboard.hide", "收起键盘"), systemImage: "keyboard.chevron.compact.down") {
                    dismissKeyboard(reason: "menu-hide")
                }
                .accessibilityIdentifier("companion.keyboard.menuDismiss")
            }
            if surface == .now && !store.entries.isEmpty {
                Menu(companionText("companion.prompt.menu", "发送推荐问题"), systemImage: "paperplane") {
                    ForEach(CompanionConversation.suggestions, id: \.symbol) { item in
                        Button(item.text, systemImage: item.symbol) { sendSuggestion(item.text) }
                    }
                }
                .disabled(store.isWorking)
            }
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
            Divider()
            Button(companionText("companion.settings.open", "偏好与设置"), systemImage: "slider.horizontal.3") { sheet = .settings }
        } label: {
            Image(systemName: "line.3.horizontal").font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .help(companionText("companion.more", "更多"))
        .accessibilityLabel(companionText("companion.more", "更多")).accessibilityIdentifier("companion.more")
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
        sheet = .place(experience, distanceOrigin: nil, usesGPS: false)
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
        let cityToolsEnabled = FeatureFlags.cityOS || aiService.usesHostedModelRelay
        let router = VoiceAgentToolRouter(mapViewModel: model, preferences: preferences, aiService: aiService,
                                          cityBriefService: cityToolsEnabled ? cityBriefService : nil)
        toolRouter = router
        store.configure(toolRouter: router)
    }
}

@MainActor
private struct CompanionJourneySheet: View {
    let store: CompanionHomeStore
    var focusedReminderID: UUID? = nil
    @Environment(\.dismiss) private var dismiss

    private var orderedCommitments: [CompanionHomeCommitment] {
        let active = store.activeCommitments
        guard let focused = active.first(where: { $0.id == focusedReminderID }) else { return active }
        return [focused] + active.filter { $0.id != focused.id }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.activeCommitments.isEmpty {
                        Text(companionText("companion.commitments.empty", "还没有记下待办。对话会先问清楚，再把需要做的事留在这里。"))
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                    ForEach(orderedCommitments) { commitment in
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
                                if commitment.id == focusedReminderID {
                                    Label(companionText("companion.reminder.due", "待办提醒"), systemImage: "bell")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(CompanionHomeStyle.accent)
                                }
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
