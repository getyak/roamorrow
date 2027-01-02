import SwiftUI
import SwiftData
import UIKit
import UserNotifications

/// US-021: receives the APNs remote-notification callbacks that SwiftUI's
/// `App` lifecycle does not expose, and forwards the device token to
/// `PushTokenService`. Wired in via `@UIApplicationDelegateAdaptor`.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        if launchOptions?[.location] != nil, TermsConsentSheet.hasAccepted {
            FootprintRecorder.shared.refresh(foreground: false)
        }
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in await PushTokenService.shared.handle(deviceToken: deviceToken) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        Task { @MainActor in PushTokenService.shared.handleRegistrationFailure(error) }
    }


}

/// US-023: bridges UNUserNotificationCenter tap/foreground callbacks to the
/// NotificationService so tapping a `friend_request` banner deep-links to the
/// inbox, and a banner shown while the app is foregrounded is still visible.
final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let request = response.notification.request
        let userInfo = request.content.userInfo
        let identifier = request.identifier
        let isCalendarTrigger = request.trigger is UNCalendarNotificationTrigger
        let actionId = response.actionIdentifier
        Task { @MainActor in
            let notifications = NotificationService.shared
            if let reaction = CompanionChecks.notificationReaction(action: actionId, payload: userInfo) {
                do { try await DailyBriefClient().reactToCheck(reaction.0, feedback: reaction.1) }
                catch { notifications.handleRemotePayload(userInfo) }
            } else if !notifications.routeCompanionReminderTap(action: actionId, identifier: identifier,
                isCalendarTrigger: isCalendarTrigger, identityGeneration: EmailAccountService.shared.identityGeneration) {
                notifications.handleActionResponse(actionIdentifier: actionId, userInfo: userInfo)
            }
            completionHandler()
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

@main
struct SoloCompassApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var memoryAccount = EmailAccountService.shared

    init() {
        let preferences = UserPreferences()
        _preferences = State(initialValue: preferences)
        _firstLaunchCover = State(initialValue: Self.initialCover(completed: preferences.hasCompletedOnboarding))

        // #68: ExperienceCardView uses bare `AsyncImage(url:)`, which talks to
        // `URLSession.shared` and therefore shares `URLCache.shared`. The
        // system default is ~4MB memory / ~20MB disk — too small for a map
        // scrolling 40+ category thumbnails. Bumping the shared cache before
        // any image fires lets cards hit cache on the second pass instead of
        // re-downloading. 50MB mem / 200MB disk keeps disk usage modest
        // (images are small JPEGs). Must run before App body materializes any
        // view that triggers a fetch.
        URLCache.shared = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 200 * 1024 * 1024
        )

        // Start Sentry as early as possible so we catch crashes during the
        // rest of App init / first render. No-op when DSN is empty.
        SentryService.bootstrap()

        // US-023: own the notification-center delegate so a tapped friend-request
        // banner routes to the inbox deep link (and foreground banners still show).
        UNUserNotificationCenter.current().delegate = NotificationDelegate.shared

        // US-026: register the departure / join-request categories so their quick
        // actions ("我已出发 / 查看路线", "接受 / 查看申请") attach to the banners.
        SCNotificationCategory.registerAll()
        _ = CompanionTravelSignals.shared

        #if DEBUG
        _qaStreetWalk = State(initialValue: ProcessInfo.processInfo.arguments.contains("-uiTestStreetWalk")
            ? FootprintStreetWalkDraft.qaFixture() : nil)
        #else
        _qaStreetWalk = State(initialValue: nil)
        #endif
    }

    @State private var locationService = LocationService.shared
    @State private var experienceService = ExperienceService()
    @State private var routeStore = RouteStore()
    @State private var didPrepareRoutes = false
    // Traveler co-build layer (notes + corrections). Shares the global SwiftData
    // container; the detail page reads it via @Environment.
    @State private var travelerNoteStore = TravelerNoteStore()
    // Share the global SwiftData container so AIService's quota tracking
    // (AIUsageRecord) and synthesis cache (AISynthesisCacheRecord) actually
    // persist. A bare AIService() leaves modelContext nil, silently disabling
    // both — which masks why Explore never escapes skeleton mode.
    @State private var aiService = AIService(useSharedCache: true)
    @State private var preferences: UserPreferences
    @State private var companionSurface: CompanionPrimaryTab = {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-devDesktopWorkspace") { return .now }
        #endif
        return ProcessInfo.processInfo.isMac ? .now : .nearby
    }()
    @State private var notificationService = NotificationService.shared
    // US-026: Live Activities / Dynamic Island controller. Started/ended from
    // the route, companion-countdown, recording, and AI-compile flows.
    @State private var liveActivityService = LiveActivityService.shared
    @State private var subscriptionService = SubscriptionService()
    @State private var languageService = LanguageService.shared
    @State private var companionService = CompanionService.shared
    @State private var presenceService = PresenceService.shared
    // Single 60s clock feeding every BestNowBadge (US-023). One timer for all
    // badges instead of one TimelineView per badge.
    @State private var bestNowClock = BestNowClock.shared
    private let supabaseClient = SupabaseClient.shared
    private let themeService = ThemeService.shared

    /// First-launch gate state machine. Terms then Onboarding were previously
    /// driven by two separate `.fullScreenCover` modifiers on different views
    /// in the tree — SwiftUI silently drops one when stacked, which let a
    /// fresh install skip onboarding entirely. A single enum-driven cover
    /// keeps the sequence intact and transitions Terms → Onboarding without
    /// a dismiss/re-present race.
    enum FirstLaunchCover: Identifiable {
        case terms
        case onboarding
        var id: Int { self == .terms ? 0 : 1 }

        static func resolve(accepted: Bool, completed: Bool) -> Self? {
            guard accepted else { return .terms }
            return completed ? nil : .onboarding
        }
    }

    @State private var dismissingOnboarding = false
    @State private var firstLaunchCover: FirstLaunchCover?
    @State private var qaStreetWalk: FootprintStreetWalkDraft?

    private static func initialCover(completed: Bool) -> FirstLaunchCover? {
        #if DEBUG
        // Reopen the account setup for debug launch audits.
        if ProcessInfo.processInfo.arguments.contains("-forceOnboarding") {
            return .onboarding
        }
        // Slice C rubric entry point: `-devSkipOnboarding` bypasses BOTH
        // the terms cover AND the onboarding cover so a fresh sim install
        // can go straight to CompassMapView for Explore-Mode e2e capture.
        // Only usable in DEBUG builds; sets the underlying UserDefaults
        // flags in-line so the app treats it as an ordinary "already
        // consented" state rather than a special-cased shortcut.
        if ProcessInfo.processInfo.arguments.contains("-devSkipOnboarding") {
            UserDefaults.standard.set(true, forKey: "SoloCompass.hasAcceptedTerms")
            return nil
        }
        #endif
        return FirstLaunchCover.resolve(accepted: TermsConsentSheet.hasAccepted, completed: completed)
    }

    var body: some Scene {
        WindowGroup {
            // Keep a stable presenter. Mounting the map behind the account
            // cover exposed its controls to VoiceOver on iPad.
            ZStack {
                if let qaStreetWalk {
                    FootprintStreetWalkView(draft: qaStreetWalk)
                } else if firstLaunchCover == nil && TermsConsentSheet.hasAccepted {
                    CompanionHomeView(surface: $companionSurface, navigationReady:
                        preferences.hasCompletedOnboarding && didPrepareRoutes)
                } else {
                    CompanionHomeStyle.paper.ignoresSafeArea()
                }
            }
                .id(memoryAccount.identityGeneration)
                .modifier(FootprintSession(ready: !dismissingOnboarding && firstLaunchCover == nil &&
                    TermsConsentSheet.hasAccepted && preferences.hasCompletedOnboarding))
                .environment(locationService)
                .environment(experienceService)
                .environment(travelerNoteStore)
                .environment(aiService)
                .environment(preferences)
                .environment(notificationService)
                .environment(liveActivityService)
                .environment(subscriptionService)
                .environment(languageService)
                .environment(companionService)
                .environment(presenceService)
                .environment(bestNowClock)
                .environment(supabaseClient)
                .environment(\.themeService, themeService)
                .onOpenURL { url in
                    notificationService.handleURL(url)
                }
                .fullScreenCover(item: $firstLaunchCover, onDismiss: { dismissingOnboarding = false }) { cover in
                    // Terms + data-use disclosure — App Store 5.1.1 / PIPL /
                    // GDPR require affirmative consent before any data is
                    // collected. fullScreenCover (not sheet) so the user
                    // can't swipe-dismiss; TermsConsentSheet also calls
                    // .interactiveDismissDisabled() for belt-and-suspenders.
                    // Onboarding lives on the same cover so SwiftUI can't
                    // arbitrate two stacked fullScreenCovers and drop one.
                    switch cover {
                    case .terms:
                        TermsConsentSheet(
                            onAccept: {
                                // Transition straight to onboarding (or finish
                                // the gate if already done) instead of letting
                                // the cover fully dismiss and re-present —
                                // that race is exactly what hid onboarding on
                                // fresh installs.
                                firstLaunchCover = FirstLaunchCover.resolve(accepted: TermsConsentSheet.hasAccepted,
                                    completed: preferences.hasCompletedOnboarding)
                            },
                            onDecline: {
                                // Per Apple 5.1.1 / PIPL / GDPR: refusal must NOT
                                // grant silent access. Keep the cover up — the
                                // sheet itself swaps to a permanent disabled-state
                                // screen with a "Review again" button. The
                                // `acceptedKey` UserDefaults bit stays unset, so
                                // the gate also re-fires next launch.
                            }
                        )
                    case .onboarding:
                        AccountSetupView {
                            dismissingOnboarding = true
                            preferences.completeOnboarding()
                            firstLaunchCover = nil
                        }
                    }
                }
                .onAppear {
                    #if DEBUG
                    // Slice C rubric: pair to the init-time skip above. Make
                    // the preferences-side flags reflect "already consented"
                    // so downstream gates (Explore consent, first-run cover)
                    // don't re-fire. Idempotent — each setter no-ops if the
                    // flag is already true.
                    if ProcessInfo.processInfo.arguments.contains("-devSkipOnboarding") {
                        if !preferences.hasCompletedOnboarding {
                            preferences.completeOnboarding()
                        }
                        if !preferences.hasAcceptedExploreConsent {
                            preferences.acceptExploreConsent()
                        }
                    }
                    if ProcessInfo.processInfo.arguments.contains("-uiTestFootprintFilmQAExport") {
                        Task { await FootprintFilmQAExport.runIfRequested() }
                    }
                    #endif
                    runBootstrapIfConsented()
                }
                .onChange(of: firstLaunchCover) { _, cover in
                    // The stable presenter has already appeared by the time
                    // consent is complete. Resume bootstrap when the cover closes.
                    if cover == nil { runBootstrapIfConsented() }
                }
                .onChange(of: memoryAccount.identityGeneration) { _, _ in
                    DeviceAgentMemoryStore.shared.accountStateChanged()
                    configurePersonalSync()
                }
                .task(id: scenePhase) {
                    configurePersonalSync()
                    guard scenePhase == .active else { return }
                    while !Task.isCancelled {
                        DeviceAgentMemoryStore.shared.refresh()
                        do { try await Task.sleep(for: .seconds(30)) }
                        catch { return }
                        PersonalSync.shared.pollIfIdle()
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active, firstLaunchCover == nil,
                          TermsConsentSheet.hasAccepted, preferences.hasCompletedOnboarding else { return }
                    Task { await PushTokenService.shared.refreshDailyBriefRegistration() }
                }
        }
        .modelContainer(SoloCompassModelContainer.shared)
    }

    /// Bind personal records to the signed-in account after consent.
    @MainActor
    private func configurePersonalSync() {
        guard TermsConsentSheet.hasAccepted, preferences.hasCompletedOnboarding else { return }
        PersonalSync.shared.configure(preferences, notes: travelerNoteStore, active: scenePhase == .active)
    }

    /// Touches location, push, AI cache, Supabase session, outbox sync, seed
    /// loaders — none of which may run before affirmative consent (App Store
    /// 5.1.1 / PIPL / GDPR). Idempotent across re-entry — each Task wraps a
    /// service that is itself idempotent.
    @MainActor
    private func runBootstrapIfConsented() {
        // Block bootstrap while EITHER cover (terms or onboarding) is up.
        // Terms is the legal gate; onboarding is the UX gate but doesn't
        // expose any data-out surface, so we only hard-block on terms.
        guard TermsConsentSheet.hasAccepted else { return }

        // TipKit bootstrap — registers the tip database + bumps the
        // cold-launch counter that `FilterBarTip.rules` reads. Idempotent
        // / non-throwing; tips just no-op on failure.
        SoloCompassTips.bootstrap()

        locationService.preferences = preferences
        locationService.notificationService = notificationService

        // P1.1 #110: passive visit recorder. Chains onto LocationService's
        // region enter/exit callbacks; the model container injection lets it
        // write VisitRecord rows from a foreground geofence dwell.
        VisitTrackingService.shared.setModelContainer(SoloCompassModelContainer.shared)
        VisitTrackingService.shared.attach()

        // P2.0 #201/#202: wire the singleton MemoryDigestService so the
        // Chat Agent can read the AgentMemorySnapshot when building each
        // fresh system prompt, and update it after each completed turn.
        // Same setModelContainer pattern as VisitTrackingService.
        MemoryDigestService.shared.setModelContainer(SoloCompassModelContainer.shared)
        let memory = DeviceAgentMemoryStore.shared
        let account = memoryAccount
        let client = TravelerHarnessClient(account: account)
        memory.configure(owner: { account.identity.flatMap { UUID(uuidString: $0.userID) } },
                         isEnabled: { !Secrets.usesLocalOnlyRuntime && AgentMemorySyncPreference.isEnabled($0) },
                         exchange: client.syncAgentMemory)
        memory.refresh()

        // P2.4 #243: capsule persistence wrapper. Same setModelContainer
        // pattern; consumed by CapsuleComposeView (#241), CapsuleOpenView
        // (#242), Archive capsule section (#245), VisitTrackingService
        // (region enter matcher), and ProactiveNudgeScheduler (#244 year
        // end review).
        CapsuleStore.shared.setModelContainer(SoloCompassModelContainer.shared)

        // Data-sovereignty export twin of ForgetMeService. Same
        // setModelContainer pattern; lets Settings render the four
        // high-stickiness personal assets (visits / capsules / notes /
        // taste) to shareable files so they survive device migration.
        PersonalDataExporter.shared.setModelContainer(SoloCompassModelContainer.shared)

        // US-020: cold-start TTI must not block on a serial main-thread
        // init chain. Each piece of bootstrap below is independent — no
        // ordering dependency between pruning check-ins, wiring the
        // repository, importing seed routes, loading the user directory,
        // or refreshing the subscription entitlement. Dispatching each
        // into its own Task lets the WindowGroup body complete (and the
        // map render) without waiting on any of them.

        Task { @MainActor in preferences.pruneStaleCheckIns() }

        Task { @MainActor in
            preferences.attachRepository(experienceService.repo)
            // The service is built before preferences exist, so its first seed
            // pass cannot record version state. Attach and re-run so corrected
            // bundled copy reaches returning users' stores.
            experienceService.repo.attachPreferences(preferences)
            experienceService.repo.importSeedIfNeeded()
            experienceService.reload()
        }

        Task { await notificationService.checkAuthorizationStatus() }

        // US-021: on a warm launch, re-register for remote push only when
        // the user already granted permission. Refreshes a possibly-rotated
        // APNs token without showing a prompt.
        Task { await PushTokenService.shared.registerIfAuthorized() }

        Task {
            await subscriptionService.loadProducts()
            await subscriptionService.refreshEntitlement()
        }
        Task { await DeviceIdentityService.shared.bootstrap() }
        SyncService.shared.start()
        configurePersonalSync()

        Task { @MainActor in UserDirectory.shared.loadIfNeeded() }

        Task { @MainActor in
            let knownExperienceIds = Set(experienceService.allExperiences.map(\.id))
            routeStore.importSeedIfNeeded(knownExperienceIds: knownExperienceIds)
            didPrepareRoutes = true
        }
    }
}
