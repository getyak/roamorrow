import XCTest
import SwiftUI
import CoreLocation
@testable import SoloCompass

/// UI audit harness: renders the interaction-gated core surfaces (detail sheet,
/// settings, onboarding, paywall, UGC create form, chat cards, shared visual
/// components) to XCTest attachments for human review. These are
/// screens `simctl` can't reach without driving navigation, so we render them
/// directly. No snapshot library ships — we assert only that a non-empty image
/// is produced; the PNGs themselves are eyeballed.
///
/// Two render strategies (per the established repo pattern):
///   • `render(_:)`  — ImageRenderer, lightweight self-sizing SwiftUI views.
///     Does NOT expand LazyVStack/ScrollView, so only for short/fixed content.
///   • `renderPage(_:)` — UIHostingController at a fixed 402×874 device frame,
///     for full pages wrapped in NavigationStack/ScrollView.
@MainActor
final class UIAuditSnapshotTests: XCTestCase {

    private static let outDir = ProcessInfo.processInfo.environment["UI_AUDIT_OUTPUT_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    // MARK: - Render helpers

    /// Lightweight ImageRenderer path for self-sizing components.
    private func render(_ view: some View, width: CGFloat = 393) -> UIImage? {
        let v = view
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, .light)
        let r = ImageRenderer(content: v)
        r.scale = 2
        return r.uiImage
    }

    /// Full-page path: hosts the view at device size and draws the layer tree,
    /// so ScrollView/Lazy content expands. Pumps the run loop briefly so
    /// `onAppear`-driven content settles before the snapshot.
    private func renderPage(_ view: some View, settle: TimeInterval = 0.3,
                            size: CGSize = CGSize(width: 402, height: 874),
                            appearance: UIUserInterfaceStyle = .light) -> UIImage {
        let host = UIHostingController(rootView: view)
        host.overrideUserInterfaceStyle = appearance
        host.view.frame = CGRect(origin: .zero, size: size)

        let window = UIWindow(frame: host.view.frame)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        if settle > 0 {
            RunLoop.main.run(until: Date().addingTimeInterval(settle))
        }
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds)
        return renderer.image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
    }

    private func write(_ image: UIImage?, _ name: String) throws {
        let img = try XCTUnwrap(image, "render produced no image for \(name)")
        XCTAssertGreaterThan(img.size.width, 0, "\(name): zero width")
        XCTAssertGreaterThan(img.size.height, 0, "\(name): zero height")
        let attachment = XCTAttachment(image: img)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let outDir = Self.outDir {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let data = try XCTUnwrap(img.pngData(), "\(name): pngData failed")
            try data.write(to: outDir.appendingPathComponent("\(name).png"))
        }
    }

    // MARK: - Shared environment chain

    /// The full service environment the map/detail/settings surfaces expect.
    /// Mirrors `SettingsSheetPresentationTests` so we don't trip SwiftUI's
    /// "no value for environment key" assertion.
    private func withServices(_ view: some View) -> some View {
        view
            .environment(LocationService())
            .environment(ExperienceService())
            .environment(AIService())
            .environment(UserPreferences())
            .environment(NotificationService.shared)
            .environment(SubscriptionService())
            .environment(CompanionService())
            .environment(PresenceService())
            .environment(BestNowClock.shared)
            .environment(LanguageService())
            .modelContainer(SoloCompassModelContainer.shared)
    }

    /// Prefer a Chiang Mai seed (richer card) when present, else first seed.
    private var primaryExperience: Experience {
        ExperienceService.hardcodedSeed.first(where: { $0.location.cityCode == "cmi" })
            ?? ExperienceService.hardcodedSeed.first!
    }

    func testDailyBriefShowsItsSourcesWithoutSendingOnOpen() throws {
        let data = Data(#"""
        {"id":"24644f13-5471-4c79-9746-cd579f7eb257","localDate":"2026-11-29","timeZone":"Asia/Shanghai",
         "destination":"杭州","createdAt":"2026-11-29T01:00:00Z","content":{
           "yesterday":{"date":"2026-11-28","coverage":"partial","visits":[{"city":"杭州","district":"西湖区"}]},
           "cafes":[{"id":"sample","name":"示例咖啡店","mapsURL":"https://maps.apple.com/","source":"Sample source"}]}}
        """#.utf8)
        let report = try JSONDecoder().decode(DailyBriefReport.self, from: data)
        let page = NavigationStack {
            List {
                DailyBriefReportSections(report: report, canAsk: true) { _ in
                    XCTFail("Opening a report must never send a message")
                }
            }
            .scrollContentBackground(.hidden)
            .background(CompanionHomeStyle.paper)
            .navigationTitle(dailyBriefText("title"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(CompanionHomeStyle.accent)
        try write(renderPage(page), "daily-brief")
        try write(renderPage(page.dynamicTypeSize(.xxLarge), size: CGSize(width: 375, height: 667),
                             appearance: .dark), "daily-brief-compact")
    }

    // MARK: - 1. ExperienceDetailView (most important)

    func testExperienceDetailPage() throws {
        let exp = primaryExperience
        let vm = ExperienceDetailViewModel(
            experience: exp,
            experienceService: ExperienceService(),
            aiService: AIService(),
            preferences: UserPreferences()
        )
        let page = withServices(
            NavigationStack {
                ExperienceDetailView(viewModel: vm) {}
            }
        )
        try write(renderPage(page, settle: 0.6), "experience-detail")
        let compact = withServices(
            NavigationStack {
                ExperienceDetailView(viewModel: vm, onAskSolo: { _ in })
            }
        )
        try write(renderPage(compact.dynamicTypeSize(.xxLarge), size: CGSize(width: 375, height: 667),
                             appearance: .dark), "experience-compact")
        try write(renderPage(compact.dynamicTypeSize(.accessibility2), size: CGSize(width: 375, height: 667)),
                  "experience-large")
    }

    func testExperienceCaveatsStayVisibleInDarkAppearance() throws {
        let page = ExperienceDetailView.caveat(.init(category: .crowds, text: "Timing may vary on busy days."))
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CT.pageAdaptive.ignoresSafeArea())
        try write(renderPage(page.dynamicTypeSize(.xxLarge), size: CGSize(width: 375, height: 245), appearance: .dark),
                  "experience-warning-dark")
    }

    func testExperienceNamesRetainLocalSpellingsWithoutRepeatingLabels() {
        XCTAssertEqual(ExperienceDetailView.displayNames(romanized: " Paris ", local: "PARIS"), ["Paris"])
        XCTAssertEqual(ExperienceDetailView.displayNames(romanized: "Kyoto", local: "京都"), ["Kyoto", "京都"])
        XCTAssertEqual(ExperienceDetailView.displayNames(romanized: nil, local: "京都"), ["京都"])
        XCTAssertTrue(ExperienceDetailView.displayNames(romanized: "  ", local: nil).isEmpty)
    }

    func testFavoriteAnimationIsInvisibleAtRest() throws {
        let tile = Color.white.frame(width: 96, height: 96)
        let plain = try XCTUnwrap(render(tile)?.pngData())
        let idle = try XCTUnwrap(render(tile.overlay { HeartBurstView(trigger: 0) })?.pngData())
        XCTAssertEqual(idle, plain, "A favorite animation must not suggest a saved state before a tap")
    }

    func testTripProposalReviewPages() throws {
        let proposal = TripProposal(tripId: nil, baseVersion: nil,
                                    summary: tripText("agent.catalogDraft", "Drafted from the local catalog."),
                                    plan: TripExamples.preview.plan)
        let page = NavigationStack {
            TripProposalReview(proposal: proposal, prior: nil, title: tripText("agent.preview", "Review your draft"),
                               editableName: .constant(proposal.plan.title)) {}
                .navigationTitle(tripText("agent.preview", "Review your draft"))
                .navigationBarTitleDisplayMode(.inline)
        }
        try write(renderPage(page), "trip-review")
        try write(renderPage(page.dynamicTypeSize(.xxLarge), size: CGSize(width: 375, height: 667),
                             appearance: .dark), "trip-review-compact")
        try write(renderPage(page.dynamicTypeSize(.accessibility2), size: CGSize(width: 375, height: 667)),
                  "trip-review-large")
    }

    // MARK: - 2. SettingsView

    func testSettingsPage() throws {
        let page = withServices(
            NavigationStack {
                SettingsView()
            }
        )
        try write(renderPage(page), "settings")
    }

    // MARK: - 3. FilterBarView (three selection states)
    //
    // The bar uses a horizontal ScrollView + a `.mask` driven by
    // `onPreferenceChange` width measurements. ImageRenderer doesn't run that
    // layout/preference plumbing, so the chips collapse to an empty capsule.
    // Host the bar in a real layout pass (over a tinted backdrop that stands in
    // for the map) and crop the snapshot to the bar's region.

    /// Renders `FilterBarView` on a backdrop at the top of a device-sized page,
    /// then crops to the top strip so the audit PNG is the bar only.
    private func renderFilterBar(_ bar: some View, _ name: String) throws {
        let page = ZStack(alignment: .top) {
            LinearGradient(
                colors: [Color(red: 0.62, green: 0.74, blue: 0.80), Color(red: 0.45, green: 0.60, blue: 0.55)],
                startPoint: .top, endPoint: .bottom
            )
            bar.padding(.top, 24)
        }
        let full = renderPage(page, settle: 0.4)
        // Crop the top ~190pt strip (×2 scale) to isolate the bar.
        let cropRect = CGRect(x: 0, y: 0, width: full.size.width * full.scale, height: 190 * full.scale)
        let cropped = full.cgImage.flatMap { $0.cropping(to: cropRect) }.map {
            UIImage(cgImage: $0, scale: full.scale, orientation: .up)
        }
        try write(cropped ?? full, name)
    }

    func testFilterBarCoffeeSelected() throws {
        let bar = FilterBarView(
            selectedCategory: .coffee,
            isNowSelected: false,
            nowCount: 3,
            onSelectNow: {},
            onSelectAll: {},
            onSelectCategory: { _ in }
        )
        .environment(UserPreferences())
        try renderFilterBar(bar, "filter-coffee")
    }

    func testFilterBarNowSelected() throws {
        let bar = FilterBarView(
            selectedCategory: nil,
            isNowSelected: true,
            nowCount: 3,
            onSelectNow: {},
            onSelectAll: {},
            onSelectCategory: { _ in }
        )
        .environment(UserPreferences())
        try renderFilterBar(bar, "filter-now")
    }

    func testFilterBarSavedSelected() throws {
        let bar = FilterBarView(
            selectedCategory: nil,
            isNowSelected: false,
            isFavoriteSelected: true,
            nowCount: 3,
            onSelectNow: {},
            onSelectAll: {},
            onSelectFavorite: {},
            onSelectCategory: { _ in }
        )
        .environment(UserPreferences())
        try renderFilterBar(bar, "filter-saved")
    }

    // MARK: - 4. Account setup

    func testTermsAndCompactDarkAppearance() throws {
        let consent = TermsConsentSheet(onAccept: {})
        try write(renderPage(consent), "consent")
        let compact = consent.environment(\.dynamicTypeSize, .accessibility1)
        try write(renderPage(compact, size: CGSize(width: 320, height: 568), appearance: .dark),
                  "consent-compact-dark")
    }

    func testOnboardingPage() throws {
        try write(renderPage(AccountSetupView()), "onboarding")
        try write(renderPage(AccountSetupView(), size: .init(width: 834, height: 1194)), "onboarding-tablet")
        try write(renderPage(AccountSetupView(), size: .init(width: 1194, height: 834), appearance: .dark),
                  "onboarding-wide-dark")
        try write(renderPage(AccountSetupView().environment(\.dynamicTypeSize, .accessibility3),
                             size: .init(width: 834, height: 1194)), "onboarding-tablet-large")
    }

    func testFirstLaunchRequiresTermsThenResumesAnInterruptedAccountChoice() {
        typealias Cover = SoloCompassApp.FirstLaunchCover
        XCTAssertEqual(Cover.resolve(accepted: false, completed: false), .terms)
        XCTAssertEqual(Cover.resolve(accepted: false, completed: true), .terms)
        XCTAssertEqual(Cover.resolve(accepted: true, completed: false), .onboarding)
        XCTAssertNil(Cover.resolve(accepted: true, completed: true))
    }

    func testLaunchAndOnboardingShareTheSameAdaptivePaper() throws {
        let launch = try XCTUnwrap(Bundle.main.infoDictionary?["UILaunchScreen"] as? [String: Any])
        let name = try XCTUnwrap(launch["UIColorName"] as? String)
        let color = try XCTUnwrap(UIColor(named: name))
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        XCTAssertNotEqual(color.resolvedColor(with: light), color.resolvedColor(with: dark))
        let paper = UIColor(CompanionHomeStyle.paper)
        for appearance in [light, dark] {
            let launchComponents = try XCTUnwrap(color.resolvedColor(with: appearance).cgColor.components)
            let paperComponents = try XCTUnwrap(paper.resolvedColor(with: appearance).cgColor.components)
            XCTAssertEqual(launchComponents.count, paperComponents.count)
            // SwiftUI and UIKit round the sRGB components differently when bridging.
            for (lhs, rhs) in zip(launchComponents, paperComponents) {
                XCTAssertEqual(lhs, rhs, accuracy: 0.000_001)
            }
        }
    }

    // MARK: - 5. PaywallView

    func testPaywallPage() throws {
        let page = NavigationStack { PaywallView() }
            .environment(SubscriptionService())
        try write(renderPage(page), "paywall")
    }

    // MARK: - 6. Chat cards

    func testChatExperienceCard() throws {
        let exp = primaryExperience
        let card = ChatExperienceCard(experience: exp) {}
            .padding(12)
            .background(CT.bgWarm)
        try write(render(card), "chat-experience-card")
    }

    func testChatRouteProposalCard() throws {
        let stops = Array(ExperienceService.hardcodedSeed.prefix(3))
        guard stops.count >= 2 else { throw XCTSkip("need ≥2 seed places") }
        let route = Route(
            id: RouteId(rawValue: "audit-route"),
            title: "黄昏河畔漫步",
            summary: "从老城出发,沿河走到日落观景点。",
            experienceIds: stops.map(\.id),
            cityCode: stops.first?.location.cityCode ?? "VTE",
            region: "Riverfront",
            estimatedDuration: 75,
            distanceMeters: 1400,
            pace: .relaxed,
            tags: ["nature"],
            source: .aiGenerated,
            reasonNow: "日落将至 · 30 分钟后是最佳光线"
        )
        let proposal = RouteProposal(
            route: route,
            stops: stops,
            stopReasons: stops.enumerated().map { i, _ in "第 \(i + 1) 站 · 适合此刻停留" }
        )
        let card = ChatRouteProposalCard(proposal: proposal, onAdopt: {}, onTapStop: { _ in })
            .padding(12)
            .background(CT.bgWarm)
        try write(renderPage(withServices(card), settle: 0.6), "chat-route-proposal")
    }

    func testChatReasoningTracePanel() throws {
        let steps = [
            ReasoningStep(kind: .thinking, label: "正在分析当下的时间与天气…"),
            ReasoningStep(kind: .tool, label: "🔍 搜索附近的安静咖啡馆…"),
            ReasoningStep(kind: .insight, label: "找到 3 个合适的地方"),
        ]
        let panel = ReasoningTracePanel(steps: steps)
            .padding(12)
            .background(CT.bgWarm)
        try write(render(panel), "chat-reasoning-trace")
    }

    // MARK: - 7. CreateExperienceSheet (UGC form)

    func testCreateExperienceSheet() throws {
        let sheet = CreateExperienceSheet(
            coordinate: CLLocationCoordinate2D(latitude: 18.7883, longitude: 98.9853),
            onSave: { _ in },
            onUseVoice: {},
            onCancel: {}
        )
        try write(renderPage(sheet), "create-experience")
    }

    // MARK: - 8. Shared visual components

    func testSoloScoreBadge() throws {
        let score = SoloScore(
            overall: 8.7,
            breakdown: .init(seatingFriendly: 9, soloPatronRatio: 8, staffPressure: 9, soloPortioning: 10, ambianceFit: 8, safety: 9),
            hint: "Order at the bar, sit upstairs.",
            basedOnCount: 14
        )
        let stack = VStack(spacing: 24) {
            SoloScoreBadge(score: score, style: .compact)
            SoloScoreBadge(score: score, style: .full)
        }
        .padding()
        .background(Color.white)
        try write(renderPage(stack, settle: 1.2), "solo-score-badge")
    }

    func testConfidenceBadge() throws {
        let confidence = Confidence(
            level: 4,
            lastVerifiedAt: Date(),
            reason: "Verified by trusted reporter",
            signals: .init(aiScrapeAgeDays: 7, passiveGpsHits30d: 24, activeReports30d: 8, trustedVerifications: 1)
        )
        let stack = VStack(spacing: 16) {
            ConfidenceBadge(confidence: confidence, compact: false)
            ConfidenceBadge(confidence: confidence, compact: true)
        }
        .padding()
        .background(Color.white)
        try write(render(stack), "confidence-badge")
    }

    func testSoloScoreBreakdownCard() throws {
        let score = SoloScore(
            overall: 7.8,
            breakdown: .init(seatingFriendly: 9, soloPatronRatio: 3, staffPressure: 9, soloPortioning: 8, ambianceFit: 2, safety: 9),
            hint: "Great seating and safety, but noisy and few solo patrons.",
            basedOnCount: 22
        )
        for expanded in [false, true] {
            let card = SoloScoreBreakdownCard(
                score: score, subtitle: "22 traveler signals", isEstimate: false,
                isExpanded: .constant(expanded), barsAppeared: .constant(true)
            ).padding().background(Color.white)
            try write(renderPage(card, settle: 0.3), expanded ? "solo-score-expanded" : "solo-score-collapsed")
        }
    }

    /// Empty city data still offers a useful personal countdown. These PNGs
    /// are review artifacts; nonempty pixels do not certify interaction quality.
    func testKitWithoutCityData() throws {
        let suite = "InteractionKitSnapshot.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UserPreferences(defaults: defaults)
        let page = KitSheet(kit: [], preferences: preferences,
                            complianceService: ComplianceService(preferences: preferences),
                            onDismiss: {})
        try write(renderPage(page), "kit-without-city-data")
        try write(renderPage(page.environment(\.dynamicTypeSize, .accessibility3)), "kit-without-city-data-large")
    }

    func testPersonalCountdownForm() throws {
        let suite = "InteractionEntrySnapshot.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = UserPreferences(defaults: defaults)
        let page = StayDatesSheet(preferences: preferences, onDismiss: {})
        try write(renderPage(page), "personal-countdown-form")
        try write(renderPage(page.environment(\.dynamicTypeSize, .accessibility5)), "personal-countdown-form-largest")
        preferences.visaLengthDays = 30
        preferences.visaEntryDate = Date()
        let filled = StayDatesSheet(preferences: preferences, onDismiss: {})
        try write(renderPage(filled), "personal-countdown-form-filled")
    }
    func testJourneySectionsIgnoreCancelledItemsAndPreserveUnsentText() {
        let a = CompanionHomeCommitment(title: "First")
        let b = CompanionHomeCommitment(title: "Second")
        let closed = CompanionHomeCommitment(title: "Old", status: .cancelled)
        let done = CompanionHomeCommitment(title: "Done", status: .done)
        let delivered = CompanionHomeEntry(role: .user, text: "Delivered", status: .delivered)
        let pending = CompanionHomeEntry(role: .user, text: "Retry", status: .failed)
        let error = CompanionHomeEntry(role: .companion, text: "Reply", status: .failed)
        XCTAssertTrue(CompanionJourneyItems(commitments: [closed], entries: [delivered, error], invites: []).isEmpty)
        let result = CompanionJourneyItems(commitments: [a, closed, b, done], entries: [delivered, pending, error],
                                            invites: [], focused: b.id)
        XCTAssertFalse(result.isEmpty)
        XCTAssertEqual(result.active, [b, a])
        XCTAssertEqual(result.finished, [done])
        XCTAssertEqual(result.pending.map(\.id), [pending.id])
        let blocked = CompanionHomeStore.Notice(message: "Sign in", replyID: pending.id, allowsRetry: false)
        XCTAssertFalse(blocked.permitsRetry(for: pending.id))
        XCTAssertTrue(blocked.permitsRetry(for: delivered.id))
        XCTAssertTrue(CompanionHomeStore.Notice(message: "Offline", replyID: pending.id).permitsRetry(for: pending.id))
        XCTAssertNil(CompanionJourneyItems.attachmentSummary(pending))
        var photo = CompanionHomeEntry(role: .user, text: "", status: .failed)
        let attachment = CompanionMediaAttachment(kind: .image, name: "private.png", mimeType: "image/png")
        photo.attachments = [attachment, attachment]
        let description = CompanionJourneyItems.attachmentSummary(photo)
        XCTAssertTrue(description?.contains("× 2") == true)
        XCTAssertFalse(description?.contains("private.png") == true)
        photo.createdAt.addTimeInterval(60)
        XCTAssertNotEqual(description, CompanionJourneyItems.attachmentSummary(photo))
        let draft = CompanionJourneyItems.draft(for: a.title, existing: "Unsent")
        XCTAssertTrue(draft.hasPrefix("Unsent\n\nFirst"))
        XCTAssertEqual(CompanionJourneyItems.draft(for: a.title, existing: draft), draft)
    }

    func testRouteDiagramNeverDrawsMissingStopsOrOverstatesPrecision() throws {
        XCTAssertEqual(RouteDetailView.displayTags([" Nature ", "nature", " ", "Local art", "LOCAL ART"]),
                       [ExperienceCategory.nature.localizedTitle, "Local art"])
        let stops = Array(ExperienceService.hardcodedSeed.prefix(3))
        XCTAssertEqual(stops.count, 3)
        let points = stops.map(\.coordinate)
        let diagram = try XCTUnwrap(RouteStopDiagram(points))
        XCTAssertEqual(diagram.coordinates.count, 3)
        XCTAssertGreaterThan(diagram.minimumDistance, 0)
        XCTAssertNil(RouteStopDiagram([]))
        XCTAssertNil(RouteStopDiagram([points[0], nil, points[2]]))
        let incomplete = RouteStopDiagram.knownMinimum([points[0], points[1], nil, points[2]])
        XCTAssertGreaterThan(incomplete, 1_000)
        XCTAssertNil(RouteStopDiagram.distanceLabel(meters: 500, minimum: incomplete))
        XCTAssertEqual(RouteStopDiagram.knownMinimum([points[0], nil, points[2]]), 0)
        XCTAssertNil(RouteStopDiagram([points[0], points[0]]))
        XCTAssertNil(RouteStopDiagram([points[0], .init(latitude: 92, longitude: 0)]))
        XCTAssertNil(RouteStopDiagram([.init(latitude: 1, longitude: -179), .init(latitude: 1, longitude: 179)]))
        XCTAssertNil(RouteStopDiagram.distanceLabel(meters: 0, minimum: nil))
        XCTAssertNil(RouteStopDiagram.distanceLabel(meters: 1400, minimum: 4900))
        XCTAssertNotNil(RouteStopDiagram.distanceLabel(meters: 5040, minimum: 4900))
        XCTAssertEqual(StopsList.distanceLabel(index: 2, stops: [stops[0], nil, stops[2]]), "")
        let label = StopsList.distanceLabel(index: 1, stops: stops)
        XCTAssertFalse(label.isEmpty)
        let speech = StopsList.rowAccessibilityLabel(index: 1, experience: stops[1], distanceText: label)
        XCTAssertTrue(speech.contains(stops[1].title))
        XCTAssertTrue(speech.contains(stops[1].shortName))
        XCTAssertTrue(speech.hasSuffix(label))
    }

    func testJourneyOnlyReadsLocalCommitmentsAndInvites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CompanionHomeStore(url: directory.appendingPathComponent("v1.json"))
        let page = CompanionJourneySheet(store: store, navigate: { _ in XCTFail("No navigation on open") })
        try write(renderPage(page, size: .init(width: 375, height: 667)), "journey-empty")
        try write(renderPage(page, size: .init(width: 375, height: 667), appearance: .dark), "journey-empty-dark")
        try write(renderPage(page.environment(\.dynamicTypeSize, .accessibility3),
                             size: .init(width: 375, height: 667)), "journey-empty-large")
        let request = try CompanionHomeFollowUpRequest(argumentsJSON: #"""
        {"action":"create","title":"确认前往美术馆的末班电车","note":"从书店出发","dueAt":"2027-05-09T09:00:00Z"}
        """#)
        let result = store.manageFollowUp(request, originEntryID: UUID())
        let item = try XCTUnwrap(result.commitment)
        let invite = CompanionHomeInvite(placeID: "example", placeName: "河畔书店", date: try XCTUnwrap(item.dueAt),
            createdAt: item.updatedAt, durationMinutes: 45, people: [], note: "看看新书")
        let saved = await store.saveInvite(invite)
        XCTAssertTrue(saved)
        let focus = CompanionJourneySheet(store: store, focusedReminderID: item.id)
        try write(renderPage(focus, appearance: .dark), "journey-active")
        try write(renderPage(focus.environment(\.dynamicTypeSize, .accessibility3)), "journey-large")
        let savedInvite = try XCTUnwrap(store.invites.first)
        let editor = CompanionInviteEditor(store: store, invite: savedInvite)
        try write(renderPage(editor, size: .init(width: 375, height: 667)), "invite-editor")
        try write(renderPage(editor.environment(\.dynamicTypeSize, .accessibility3), appearance: .dark), "invite-editor-large")
        XCTAssertEqual(store.invites, [savedInvite])
        XCTAssertEqual(store.activeCommitments.map(\.id), [item.id])
        XCTAssertEqual(store.invites.first?.status, .draft)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(store.composerDraft.isEmpty)
    }

    func testRouteDetailDock() throws {
        let stops = Array(ExperienceService.hardcodedSeed.prefix(3))
        let route = Route(id: RouteId(rawValue: "audit-route-detail"),
                          title: "黄昏河畔漫步", summary: "从老城出发，沿河走到日落观景点。",
                          experienceIds: stops.map(\.id), cityCode: stops.first?.location.cityCode ?? "VTE",
                          region: "Riverfront", estimatedDuration: 75, distanceMeters: 1400,
                          pace: .relaxed, tags: ["nature"], source: .aiGenerated)
        let page = withServices(NavigationStack { RouteDetailView(route: route) })
        try write(renderPage(page), "route-detail-dock")
        try write(renderPage(page, size: .init(width: 375, height: 667), appearance: .dark), "route-detail-dark")
        try write(renderPage(page.environment(\.dynamicTypeSize, .accessibility3)), "route-detail-dock-large")
    }

    func testCreateRouteForm() throws {
        let stops = Array(ExperienceService.hardcodedSeed.prefix(3))
        let page = withServices(NavigationStack {
            CreateRouteView(candidates: stops, cityCode: stops.first?.location.cityCode ?? "VTE",
                            userCoordinate: nil, onSave: { _ in })
        })
        try write(renderPage(page), "create-route-form")
    }

    func testActualAgentStatusLine() throws {
        let panel = VStack(alignment: .leading, spacing: 16) {
            AgentStatusLine(label: NSLocalizedString("agent.step.exploreNearby", comment: ""))
            ReasoningSummaryChip(summary: ReasoningSummary(summary: "找到 3 个合适的地方", detail: ["已搜索附近地点"]))
        }.padding().background(CT.bgWarm)
        try write(renderPage(panel, settle: 0.8), "chat-actual-status")
    }

}
