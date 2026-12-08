import SwiftUI
import SwiftData

/// Travel Archive tab (P1.1 #111).
///
/// Vertical bands:
/// 1. Trip summary card — current city, days, distinct Experience count.
/// 2. Timeline grouped by city, newest visit first.
/// 3. Capsule triage section (P2.4 #245).
/// 4. Rituals hub (P2/P3 goal-audit): a single row exposing every ritual
///    surface — Omen, Blindbox, CityCodex, Brag, OST, Insight, Capsule
///    open — so each shipped SwiftUI screen is reachable from the app,
///    not stranded behind a Preview.
/// 5. Year-end Travel Book banner (P3.4 #342, seasonal).
/// 6. Codex placeholder text.
public struct ArchiveView: View {

    @State private var viewModel: ArchiveViewModel
    @State private var ritualsSheet: RitualsSheet? = nil
    private let ritualsModelContainer: ModelContainer
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(modelContainer: ModelContainer, activeCityCode: String? = nil) {
        self.ritualsModelContainer = modelContainer
        _viewModel = State(initialValue: ArchiveViewModel(
            modelContainer: modelContainer,
            activeCityCode: activeCityCode
        ))
    }

    /// One case per ritual screen. `Identifiable` powers the sheet(item:)
    /// stack below so the map's UI stays clean when nothing is presented.
    enum RitualsSheet: String, Identifiable {
        case omen, blindbox, cityCodex, brag, ost, insight, capsuleOpen
        case liveActivity   // P2.2 audit preview (no real ActivityKit entitlement needed)
        case toolContract   // P2.1 / P3.5 audit preview (no chat UI needed)
        case bookManifest   // P3.4 audit preview (bypasses Nov/Dec gate)
        var id: String { rawValue }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                if viewModel.isEmpty {
                    emptyState
                    // Rituals hub is available even in empty state so a
                    // fresh install can preview each ritual surface
                    // before any visit is recorded (goal-audit directive).
                    ritualsHub
                } else {
                    if let trip = viewModel.currentTrip {
                        tripCard(trip: trip)
                    }
                    ForEach(viewModel.groups) { group in
                        citySection(group: group)
                    }
                    // P2.4 #245: capsule triage — buried / ripe / opened.
                    // Reads directly from `CapsuleStore.shared` so the
                    // section reflects the same rows the LiveActivity
                    // trigger uses. Silent when empty (no zero-state).
                    capsuleSection

                    // P3.4 #342: year-end Travel Book teaser. Only in
                    // Nov/Dec so the banner is a genuine seasonal moment
                    // rather than a permanent upsell.
                    if Self.showsYearEndBanner(now: Date()) {
                        yearEndBookBanner
                    }

                    // Rituals hub — makes every P2/P3 ritual surface
                    // reachable so the goal audit (see the "都是有显示的"
                    // directive) can screenshot each one.
                    ritualsHub
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .tint(CompanionHomeStyle.accent)
        .navigationTitle(NSLocalizedString("archive.title", comment: "Travel archive title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(CompanionHomeStyle.paper, for: .navigationBar)
        .onAppear {
            viewModel.refresh()
            #if DEBUG
            // Goal-audit entry point: `-ritualSheet <name>` pops the
            // corresponding ritual sheet on first appear so screenshots
            // can be captured without a tap on the grid tile.
            if let idx = ProcessInfo.processInfo.arguments.firstIndex(of: "-ritualSheet"),
               idx + 1 < ProcessInfo.processInfo.arguments.count,
               let sheet = RitualsSheet(rawValue: ProcessInfo.processInfo.arguments[idx + 1]) {
                ritualsSheet = sheet
            }
            #endif
        }
        .sheet(item: $ritualsSheet, content: ritualSheetContent(for:))
    }

    // MARK: - Rituals hub (P2/P3 goal-audit)

    @ViewBuilder
    private var ritualsHub: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(NSLocalizedString("archive.rituals.title", comment: "Archive rituals section title"))
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(
                columns: [GridItem(typeSize.isAccessibilitySize ? .flexible() : .adaptive(minimum: 142), spacing: 12)],
                spacing: 0
            ) {
                ritualTile(NSLocalizedString("ux.ritual.omen", comment: "Travel ritual"), "sparkles", tap: .omen)
                ritualTile(NSLocalizedString("ux.ritual.blindbox", comment: "Travel ritual"), "shippingbox", tap: .blindbox)
                ritualTile(NSLocalizedString("ux.ritual.codex", comment: "Travel ritual"), "book.closed", tap: .cityCodex)
                ritualTile(NSLocalizedString("ux.ritual.brag", comment: "Travel ritual"), "square.and.arrow.up.on.square", tap: .brag)
                ritualTile(NSLocalizedString("ux.ritual.ost", comment: "Travel ritual"), "music.note", tap: .ost)
                ritualTile(NSLocalizedString("ux.ritual.insight", comment: "Travel ritual"), "chart.bar.doc.horizontal", tap: .insight)
                ritualTile(NSLocalizedString("ux.ritual.capsule", comment: "Travel ritual"), "envelope.open", tap: .capsuleOpen)
            }
        }
        .accessibilityIdentifier("archive.ritualsHub")
    }

    @ViewBuilder
    private func ritualTile(_ label: String, _ symbol: String, tap: RitualsSheet) -> some View {
        Button {
            ritualsSheet = tap
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 23)
                    .accessibilityHidden(true)
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .overlay(alignment: .top) { archiveRule }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("archive.ritualsTile.\(tap.rawValue)")
    }

    @ViewBuilder
    private func ritualSheetContent(for sheet: RitualsSheet) -> some View {
        // Every ritual surface in this hub is an explicit PREVIEW (I14): the
        // inner cards are noninteractive illustrations with a genuine Close.
        // None of their buttons may pretend to share, buy, launch or send —
        // there is no backend capability behind them yet.
        RitualPreviewScaffold(
            title: ritualTitle(for: sheet),
            isReadOnlyRecord: sheet == .capsuleOpen || sheet == .cityCodex,
            onClose: { ritualsSheet = nil }
        ) {
            ritualPreviewBody(for: sheet)
        }
    }

    private func ritualTitle(for sheet: RitualsSheet) -> String {
        switch sheet {
        case .omen:
            return NSLocalizedString("archive.ritual.omen.title", comment: "Today's Omen")
        case .blindbox:
            return NSLocalizedString("archive.ritual.blindbox.title", comment: "Blindbox trip")
        case .cityCodex:
            return NSLocalizedString("archive.ritual.cityCodex.title", comment: "City Codex")
        case .brag:
            return NSLocalizedString("archive.ritual.brag.title", comment: "Solo Brag")
        case .ost:
            return NSLocalizedString("archive.ritual.ost.title", comment: "Today's OST")
        case .insight:
            return NSLocalizedString("archive.ritual.insight.title", comment: "Monthly Insight")
        case .capsuleOpen:
            return NSLocalizedString("archive.ritual.capsuleOpen.title", comment: "Time capsule")
        case .liveActivity:
            return NSLocalizedString("archive.ritual.liveActivity.title", comment: "Live activity preview")
        case .toolContract:
            return NSLocalizedString("archive.ritual.toolContract.title", comment: "Tool contract preview")
        case .bookManifest:
            return NSLocalizedString("archive.ritual.bookManifest.title", comment: "Travel Book")
        }
    }

    @ViewBuilder
    private func ritualPreviewBody(for sheet: RitualsSheet) -> some View {
        switch sheet {
        case .omen:
            ScrollView {
                OmenCardView(
                    data: OmenComposeService.shared.compose(
                        tasteDescriptors: viewModel.groups.map(\.cityCode)
                    ),
                    onMicroTaskDone: {}
                )
                .padding(.vertical, 24)
            }
        case .blindbox:
            BlindboxLaunchView(
                onLaunch: { _ in },
                onDismiss: {}
            )
        case .cityCodex:
            if cityCodexEntries().isEmpty {
                ritualEmptyState(
                    text: NSLocalizedString(
                        "archive.codex.empty",
                        comment: "City codex empty state — records appear from real visits"
                    )
                )
            } else {
                CityCodexView(
                    entries: cityCodexEntries(),
                    isPro: false,
                    onUpsell: {}
                )
            }
        case .brag:
            ScrollView {
                BragCardView(
                    data: bragData(),
                    isVideoUnlocked: false,
                    onShare: {},
                    onWallpaper: {},
                    onVideoUnlock: {}
                )
                .padding(.vertical, 24)
            }
        case .ost:
            ScrollView {
                OstShareCard(
                    descriptor: ostDescriptor(),
                    onShare: {},
                    onRegenerate: {}
                )
                .padding(.vertical, 24)
            }
        case .insight:
            ScrollView {
                InsightCardView(
                    data: insightData(),
                    onShare: {}
                )
                .padding(.vertical, 24)
            }
        case .capsuleOpen:
            if let payload = ripeCapsulePayload() {
                CapsuleOpenView(
                    payload: payload,
                    onDismiss: {},
                    onReply: {}
                )
            } else {
                // No fabricated "A note from you" — a real empty state (I15).
                ritualEmptyState(
                    text: NSLocalizedString(
                        "archive.capsule.empty",
                        comment: "No ripe capsule empty state"
                    )
                )
            }
        case .liveActivity:
            LiveActivityAllKindsPreview()
        case .toolContract:
            ToolRouterContractPreview()
        case .bookManifest:
            travelBookManifestPreview
        }
    }

    private func ritualEmptyState(text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(CompanionHomeStyle.seal)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.vertical, 56)
    }

    @ViewBuilder
    private var travelBookManifestPreview: some View {
        let (visits, exps) = loadRawVisitPair()
        let manifest = BookComposeService.shared.compose(
            forYear: Calendar.current.component(.year, from: Date()),
            visits: visits,
            experiences: exps
        )
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(NSLocalizedString("archive.bookManifest.title", comment: "Travel book manifest preview title"))
                    .font(.system(.title3, design: .serif, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                Text(NSLocalizedString("archive.bookManifest.subtitle", comment: "Travel book manifest preview subtitle"))
                    .font(.caption)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)

                VStack(alignment: .leading, spacing: 6) {
                    manifestRow("Year",         String(manifest.year))
                    manifestRow("Chapters",     "\(manifest.chapters.count) week-blocks")
                    manifestRow("Approx pages", "\(manifest.approxPageCount) pp")
                    manifestRow("Cover",        manifest.coverCaption)
                }
                .padding(14)
                .background(CompanionHomeStyle.incoming)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(CompanionHomeStyle.line, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 14))

                yearEndBookBanner
                    .accessibilityIdentifier("archive.bookBanner.forced")
            }
            .padding(20)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .navigationTitle("Travel Book")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func manifestRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.callout).foregroundStyle(CompanionHomeStyle.ink)
            Spacer()
            Text(value).font(.system(.callout, design: .monospaced))
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }

    // MARK: - Ritual data assembly (real fetch, deterministic fallback)

    /// Load the raw VisitRecord+ExperienceRecord pair. ArchiveViewModel
    /// already caches decorated rows but drops raw VisitRecord fields
    /// (coords, dwellSeconds arrays) that the composers need, so a
    /// dedicated read is cheaper than plumbing more through the VM.
    private func loadRawVisitPair() -> (visits: [VisitRecord], exps: [Experience]) {
        let ctx = ModelContext(ritualsModelContainer)
        let visits: [VisitRecord]
        do {
            var d = FetchDescriptor<VisitRecord>(
                sortBy: [SortDescriptor(\.visitedAt, order: .reverse)]
            )
            d.fetchLimit = 200
            visits = try ctx.fetch(d)
        } catch {
            visits = []
        }
        // Ritual composers need Experience objects but the visit set can
        // reference dozens of ids. #Predicate can't capture a `[String]`
        // in a Sendable KeyPath, so we fetch all records once and filter
        // in Swift. Archive is browsing-grade and the fetchLimit above
        // bounds this to 200 visits worst case.
        let ids = Set(visits.map(\.experienceId))
        let expRecs: [ExperienceRecord]
        if ids.isEmpty {
            expRecs = []
        } else {
            do {
                let all = try ctx.fetch(FetchDescriptor<ExperienceRecord>())
                expRecs = all.filter { ids.contains($0.id) }
            } catch {
                expRecs = []
            }
        }
        return (visits, expRecs.map { $0.asValue })
    }

    private func bragData() -> BragCardData {
        let (visits, exps) = loadRawVisitPair()
        let city = viewModel.currentTrip?.cityCode
            ?? viewModel.groups.first?.cityCode
            ?? "cmi"
        return BragCardComposer.shared.compose(
            cityCode: city,
            visits: visits,
            experiences: exps
        )
    }

    private func insightData() -> MonthlyInsightData {
        let (visits, exps) = loadRawVisitPair()
        return MonthlyInsightService.shared.compose(
            visits: visits,
            experiences: exps
        )
    }

    private func ostDescriptor() -> OstPlaylistDescriptor {
        let (visits, _) = loadRawVisitPair()
        return MusicService.shared.composeOst(for: visits, style: .jazz)
    }

    /// One real archive record used to build codex cards. Pure input shape so
    /// the entry-building rules are unit-testable without SwiftData.
    struct CodexSourceRecord: Equatable {
        let cityCode: String
        let visitedAt: Date
        let title: String
    }

    /// Real codex entries built from actual visit history (I15): one card per
    /// visited city, dated by that city's newest REAL visit and carrying the
    /// real title of the experience last visited there. No invented dates, no
    /// fabricated per-day omen lines, no fake completion progression — an
    /// entry exists only because the user really visited.
    static func codexEntries(from records: [CodexSourceRecord]) -> [CityCodexView.Entry] {
        // Newest visit per city (records are newest-first per city already,
        // but don't rely on it), capped at six cards.
        var newestPerCity: [String: CodexSourceRecord] = [:]
        for record in records {
            if let existing = newestPerCity[record.cityCode], existing.visitedAt >= record.visitedAt {
                continue
            }
            newestPerCity[record.cityCode] = record
        }
        return newestPerCity.values
            .sorted { $0.visitedAt > $1.visitedAt }
            .prefix(6)
            .map { record in
                CityCodexView.Entry(
                    id: record.visitedAt,
                    cityCode: record.cityCode,
                    line: record.title,
                    completed: true
                )
            }
    }

    private func cityCodexEntries() -> [CityCodexView.Entry] {
        Self.codexEntries(from: viewModel.groups.flatMap { group in
            group.visits.map {
                CodexSourceRecord(cityCode: group.cityCode, visitedAt: $0.visitedAt, title: $0.title)
            }
        })
    }

    /// Real ripe capsule if one exists (I15). `nil` means "nothing to show" —
    /// callers render a clear empty state instead of fabricated personal
    /// history (the old placeholder invented a 90-day-old note).
    private func ripeCapsulePayload() -> CapsuleOpenView.PayloadRender? {
        guard let ripe = CapsuleStore.shared.ripeCapsules().first,
              let text = String(data: ripe.contentBlob, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return CapsuleOpenView.PayloadRender(
            title: NSLocalizedString("archive.capsule.open.title", comment: "A note from you"),
            bodyText: text,
            buriedAt: ripe.createdAt,
            contextLine: nil
        )
    }

    // MARK: - P2.4 #245 capsule section

    @ViewBuilder
    private var capsuleSection: some View {
        let ripe = CapsuleStore.shared.ripeCapsules()
        let buried = CapsuleStore.shared.buriedUnripeCapsules()
        let opened = CapsuleStore.shared.openedCapsules()
        if ripe.isEmpty && buried.isEmpty && opened.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text(NSLocalizedString("archive.capsules.title", comment: "Archive time capsules section title"))
                    .font(.system(.title3, design: .serif, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .padding(.bottom, 9)
                    .accessibilityAddTraits(.isHeader)
                capsuleRow(label: "Ripe to open", count: ripe.count, accent: CompanionHomeStyle.seal)
                capsuleRow(label: "Still buried", count: buried.count, accent: CompanionHomeStyle.trail)
                capsuleRow(label: "Already unwrapped", count: opened.count, accent: CompanionHomeStyle.secondaryInk)
            }
        }
    }

    @ViewBuilder
    private func capsuleRow(label: String, count: Int, accent: Color) -> some View {
        HStack {
            Circle().fill(accent).frame(width: 6, height: 6)
            Text(label).font(.callout).foregroundStyle(CompanionHomeStyle.ink)
            Spacer()
            Text(count, format: .number).font(.callout.monospacedDigit())
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .padding(.vertical, 10)
        .overlay(alignment: .top) { archiveRule }
    }

    // MARK: - P3.4 #342 year-end banner

    static func showsYearEndBanner(now: Date, calendar: Calendar = Calendar.current) -> Bool {
        #if DEBUG
        // Goal-audit entry point: `-forceYearEndBanner` overrides the
        // Nov/Dec gate so the P3.4 banner can be captured year-round.
        if ProcessInfo.processInfo.arguments.contains("-forceYearEndBanner") {
            return true
        }
        #endif
        let month = calendar.component(.month, from: now)
        return month >= 11
    }

    @ViewBuilder
    private var yearEndBookBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(NSLocalizedString("archive.book.yearEnd.title", comment: "Year-end travel book banner title"))
                .font(.system(.headline, design: .serif))
                .foregroundStyle(CompanionHomeStyle.ink)
            Text(NSLocalizedString("archive.book.yearEnd.subtitle", comment: "Year-end travel book banner subtitle"))
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
    }

    // MARK: - Trip card

    @ViewBuilder
    private func tripCard(trip: ArchiveViewModel.TripSummary) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text(trip.cityCode.uppercased())
                    .font(.system(.largeTitle, design: .serif))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Image(systemName: "mappin.and.ellipse")
                    .font(.title2.weight(.light))
                    .foregroundStyle(CompanionHomeStyle.seal)
                    .accessibilityHidden(true)
            }
            archiveRule
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 24))
            layout {
                statChip(
                    value: trip.dayCount,
                    label: NSLocalizedString("archive.trip.days", comment: "Day count label")
                )
                statChip(
                    value: trip.distinctExperienceCount,
                    label: NSLocalizedString("archive.trip.places", comment: "Place count label")
                )
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.outgoing, in: .rect(cornerRadius: 20))
    }

    private func statChip(value: Int, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value, format: .number)
                .font(.system(.title2, design: .serif))
                .foregroundStyle(CompanionHomeStyle.ink)
            Text(label)
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - City section

    @ViewBuilder
    private func citySection(group: ArchiveViewModel.CityGroup) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.cityCode.uppercased())
                    .font(.system(.title2, design: .serif))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(String.localizedStringWithFormat(
                    NSLocalizedString("archive.city.count", comment: "City visit count"), group.visits.count
                ))
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.trailing)
            }
            archiveRule
            VStack(spacing: 0) {
                ForEach(group.visits) { visit in
                    visitRow(visit: visit)
                }
            }
            .background(alignment: .leading) {
                if group.visits.count > 1 {
                    Rectangle().fill(CompanionHomeStyle.line)
                        .frame(width: 1)
                        .padding(.leading, 5)
                        .padding(.vertical, 20)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    private func visitRow(visit: ArchiveViewModel.VisitedExperience) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .strokeBorder(CompanionHomeStyle.seal, lineWidth: 1.5)
                .background(CompanionHomeStyle.paper, in: Circle())
                .frame(width: 11, height: 11)
                .padding(.top, 5)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(visit.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.ink)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { visitMetadata(visit) }
                    VStack(alignment: .leading, spacing: 4) { visitMetadata(visit) }
                }
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func visitMetadata(_ visit: ArchiveViewModel.VisitedExperience) -> some View {
        Text(visit.visitedAt.formatted(date: .abbreviated, time: .shortened))
        if visit.dwellSeconds >= 60 {
            let duration = Duration.seconds(visit.dwellSeconds)
            Text(duration.formatted(.units(allowed: [.minutes], width: .abbreviated)))
                .monospacedDigit()
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(CompanionHomeStyle.seal)
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            Text(NSLocalizedString("archive.empty.title", comment: "Empty archive title"))
                .font(.system(.largeTitle, design: .serif))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            Text(NSLocalizedString("archive.empty.subtitle", comment: "Empty archive subtitle"))
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(25)
        .padding(.vertical, 14)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 20))
    }

    private var archiveRule: some View {
        Rectangle()
            .fill(CompanionHomeStyle.line)
            .frame(height: 1)
            .accessibilityHidden(true)
    }
}

// MARK: - Ritual preview scaffold

/// Chrome for the rituals hub's preview sheets (I14): an explicit "Preview"
/// note, the card rendered as a NONINTERACTIVE illustration — none of its
/// buttons has a backend capability behind it and none may pretend to share,
/// buy, launch or send — and a genuine Close action.
struct RitualPreviewScaffold<Content: View>: View {
    let title: String
    let isReadOnlyRecord: Bool
    let onClose: () -> Void
    private let content: Content

    init(
        title: String,
        isReadOnlyRecord: Bool = false,
        onClose: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.isReadOnlyRecord = isReadOnlyRecord
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(.headline, design: .serif, weight: .semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                Spacer()
                Button(NSLocalizedString("common.close", comment: "Close"), action: onClose)
                    .font(.subheadline)
                    .frame(minWidth: HitTargetMetrics.minimum, minHeight: HitTargetMetrics.minimum)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            HStack(spacing: 6) {
                Image(systemName: "eye")
                Text(NSLocalizedString(isReadOnlyRecord ? "archive.record.readOnly.badge" : "archive.ritual.preview.badge", comment: "Record or preview"))
                    .fontWeight(.semibold)
            }
            .font(.caption)
            .foregroundStyle(CompanionHomeStyle.secondaryInk)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(CompanionHomeStyle.incoming, in: Capsule())

            Text(NSLocalizedString(isReadOnlyRecord ? "archive.record.readOnly.note" : "archive.ritual.preview.note", comment: "Available actions"))
                .font(.caption)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 8)

            // Unsupported actions stay disabled; real record text and dates
            // remain available to VoiceOver rather than hiding the whole tree.
            content
                .disabled(true)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .tint(CompanionHomeStyle.accent)
    }
}
