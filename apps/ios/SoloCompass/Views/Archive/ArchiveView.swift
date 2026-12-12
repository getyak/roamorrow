import SwiftUI
import SwiftData

/// A travel journal with real visits and records separated from previews.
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
            LazyVStack(alignment: .leading, spacing: 24) {
                if viewModel.isEmpty {
                    emptyState
                } else {
                    if let trip = viewModel.currentTrip {
                        tripCard(trip: trip)
                    }
                    ForEach(viewModel.groups) { group in
                        citySection(group: group)
                    }
                    capsuleSection
                    if Self.showsYearEndBanner(now: Date()) {
                        yearEndBookBanner
                    }
                }
                ritualsHub
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper)
        .navigationTitle(NSLocalizedString("archive.title", comment: "Travel archive title"))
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

    // MARK: - Read-only records and previews

    private var ritualsHub: some View {
        VStack(alignment: .leading, spacing: 24) {
            MeHubSection(title: NSLocalizedString("journeyRefinement.memories", comment: "Travel memories")) {
                recordRow(.cityCodex, title: NSLocalizedString("ux.ritual.codex", comment: "Cities"),
                          symbol: "book.closed")
                Divider().padding(.leading, 58)
                recordRow(.capsuleOpen, title: NSLocalizedString("ux.ritual.capsule", comment: "Capsule"),
                          symbol: "envelope.open")
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(NSLocalizedString("archive.rituals.title", comment: "Archive rituals section title"))
                    .font(.headline)
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(NSLocalizedString("archive.ritual.preview.note", comment: "Preview only"))
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: previewColumns, spacing: 10) {
                    ritualTile(NSLocalizedString("ux.ritual.omen", comment: "Travel ritual"), "sparkles", tap: .omen)
                    ritualTile(NSLocalizedString("ux.ritual.blindbox", comment: "Travel ritual"), "shippingbox", tap: .blindbox)
                    ritualTile(NSLocalizedString("ux.ritual.brag", comment: "Travel ritual"), "square.and.arrow.up", tap: .brag)
                    ritualTile(NSLocalizedString("ux.ritual.ost", comment: "Travel ritual"), "music.note", tap: .ost)
                    ritualTile(NSLocalizedString("ux.ritual.insight", comment: "Travel ritual"), "chart.bar", tap: .insight)
                }
            }
        }
        .accessibilityIdentifier("archive.ritualsHub")
    }

    private var previewColumns: [GridItem] {
        typeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 130), spacing: 10)]
    }

    private func recordRow(_ sheet: RitualsSheet, title: String, symbol: String) -> some View {
        Button { ritualsSheet = sheet } label: {
            MeHubRow(symbol: symbol, title: title)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("archive.ritualsTile.\(sheet.rawValue)")
    }

    private func ritualTile(_ label: String, _ symbol: String, tap: RitualsSheet) -> some View {
        Button { ritualsSheet = tap } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: symbol)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .accessibilityHidden(true)
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .padding(14)
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(NSLocalizedString("archive.ritual.preview.badge", comment: "Preview only"))
        .accessibilityIdentifier("archive.ritualsTile.\(tap.rawValue)")
    }

    @ViewBuilder
    private func ritualSheetContent(for sheet: RitualsSheet) -> some View {
        // These sheets display a read-only record or an explicit preview (I14).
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
            let entries = cityCodexEntries()
            if entries.isEmpty {
                ritualEmptyState(
                    text: NSLocalizedString(
                        "archive.codex.empty",
                        comment: "City codex empty state — records appear from real visits"
                    )
                )
            } else {
                CityCodexView(
                    entries: entries,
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
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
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
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(CompanionHomeStyle.ink)
                Text(NSLocalizedString("archive.bookManifest.subtitle", comment: "Travel book manifest preview subtitle"))
                    .font(.caption)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)

                VStack(alignment: .leading, spacing: 6) {
                    manifestRow(NSLocalizedString("journeyRefinement.year", comment: "Book year"), String(manifest.year))
                    manifestRow(NSLocalizedString("journeyRefinement.chapters", comment: "Book chapters"), manifest.chapters.count.formatted())
                    manifestRow(NSLocalizedString("journeyRefinement.pages", comment: "Estimated pages"), manifest.approxPageCount.formatted())
                    manifestRow(NSLocalizedString("journeyRefinement.cover", comment: "Cover"), manifest.coverCaption)
                }
                .padding(14)
                .background(CompanionHomeStyle.composerSurface)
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
        .background(CompanionHomeStyle.paper)
        .navigationTitle(ritualTitle(for: .bookManifest))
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
            VStack(alignment: .leading, spacing: 10) {
                Text(NSLocalizedString("archive.capsules.title", comment: "Archive time capsules section title"))
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                capsuleRow(label: NSLocalizedString("journeyRefinement.ready", comment: "Ready capsules"),
                           count: ripe.count, symbol: "envelope.badge")
                capsuleRow(label: NSLocalizedString("journeyRefinement.waiting", comment: "Waiting capsules"),
                           count: buried.count, symbol: "clock")
                capsuleRow(label: NSLocalizedString("journeyRefinement.opened", comment: "Opened capsules"),
                           count: opened.count, symbol: "envelope.open")
            }
        }
    }

    @ViewBuilder
    private func capsuleRow(label: String, count: Int, symbol: String) -> some View {
        HStack {
            Label(label, systemImage: symbol).font(.callout).foregroundStyle(CompanionHomeStyle.ink)
            Spacer()
            Text("\(count)").font(.callout.monospacedDigit()).foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(CompanionHomeStyle.composerSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(CompanionHomeStyle.line, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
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
        .background(CompanionHomeStyle.incoming)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Trip summary and city timelines

    private func tripCard(trip: ArchiveViewModel.TripSummary) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 18))
        return VStack(alignment: .leading, spacing: 12) {
            Text(trip.cityCode.uppercased())
                .font(.system(.title, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            layout {
                tripStat(trip.dayCount, label: NSLocalizedString("archive.trip.days", comment: "Day count label"))
                tripStat(trip.distinctExperienceCount, label: NSLocalizedString("archive.trip.places", comment: "Place count label"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(CompanionHomeStyle.outgoing, in: .rect(cornerRadius: 22))
        .privacySensitive()
    }

    private func tripStat(_ count: Int, label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(count, format: .number)
                .font(.title2.weight(.medium).monospacedDigit())
                .foregroundStyle(CompanionHomeStyle.ink)
            Text(label).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .accessibilityElement(children: .combine)
    }

    private func citySection(group: ArchiveViewModel.CityGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.cityCode.uppercased())
                    .font(.headline)
                    .foregroundStyle(CompanionHomeStyle.ink)
                Spacer()
                Text(String.localizedStringWithFormat(NSLocalizedString("archive.city.count", comment: "City visits"), group.visits.count))
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(group.visits) { visit in
                    if visit.id != group.visits.first?.id { Divider().padding(.leading, 34) }
                    visitRow(visit: visit)
                }
            }
            .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 18))
        }
        .privacySensitive()
    }

    private func visitRow(visit: ArchiveViewModel.VisitedExperience) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8))
                .foregroundStyle(CompanionHomeStyle.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(visit.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    Text(visit.visitedAt, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                    if visit.dwellSeconds >= 60 {
                        Text(Duration.seconds(visit.dwellSeconds / 60 * 60)
                            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                            .monospacedDigit()
                    }
                }
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(NSLocalizedString("archive.empty.title", comment: "No visits"), systemImage: "map")
                .foregroundStyle(CompanionHomeStyle.accent)
        } description: {
            Text(NSLocalizedString("journeyRefinement.empty", comment: "What the archive contains"))
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .padding(.vertical, 12)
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
                    .font(.headline)
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityAddTraits(.isHeader)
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
    }
}
