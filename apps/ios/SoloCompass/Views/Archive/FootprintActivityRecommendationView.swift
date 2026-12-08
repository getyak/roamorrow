import SwiftUI

@MainActor
struct FootprintActivityRecommendationView: View {
    private enum Phase {
        case ready, working
        case unavailable(searchFailed: Bool)
        case route(FootprintActivityRouteRecommendation.Result)
    }

    let draft: FootprintActivityRecommendationDraft

    @Environment(AIService.self) private var ai
    @Environment(ExperienceService.self) private var experiences
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .ready
    @State private var requestID: UUID?
    @State private var savedID: RouteId?
    @State private var saveFailed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                if case .route = phase {
                    recommendation
                    journal
                } else {
                    journal
                    recommendation
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: 540)
            .frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .toolbarBackground(CompanionHomeStyle.paper, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .tint(CompanionHomeStyle.accent)
        .onChange(of: draft.isCurrent()) { _, current in
            if !current { dismiss() }
        }
        .task(id: requestID) {
            guard let requestID else { return }
            await generate(requestID)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(t("title"))
                .font(.system(.title, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            Text(draft.date.formatted(.dateTime.month(.wide).day().weekday(.wide)))
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }

    private var journal: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(t("evidence"))
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundStyle(CompanionHomeStyle.ink)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                ForEach(draft.evidence) { item in
                    HStack(spacing: 10) {
                        FootprintActivityStamp(symbol: item.kind.symbol, tint: FootprintReplayStyle.tint(item.kind))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.kind.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(CompanionHomeStyle.ink)
                            Text(t(item.isConfirmed ? "confirmed" : "estimated"))
                                .font(.caption)
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                        Spacer(minLength: 8)
                        if item.durationMinutes > 0 {
                            Text(String.localizedStringWithFormat(t("minutes"), item.durationMinutes))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        }
                    }
                    .padding(.vertical, 6)
                    .accessibilityElement(children: .combine)
                    if item.id != draft.evidence.last?.id {
                        Rectangle().fill(CompanionHomeStyle.line)
                            .frame(height: 1)
                            .padding(.leading, 44)
                    }
                }
            }
            Label(t("privacy"), systemImage: "lock")
                .font(.footnote)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
    }

    @ViewBuilder private var recommendation: some View {
        switch phase {
        case .ready:
            primaryButton(t("generate"), symbol: "sparkles", action: request)
                .accessibilityIdentifier("footprints.route.generate")
        case .working:
            ProgressView(t("generating"))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .accessibilityIdentifier("footprints.route.generating")
        case .unavailable(let searchFailed):
            VStack(alignment: .leading, spacing: 10) {
                let reason = searchFailed
                    ? NSLocalizedString("companion.nearby.searchUnavailable", comment: "Public map search unavailable")
                    : t("unavailable")
                Text(reason).font(.subheadline).foregroundStyle(.secondary)
                primaryButton(t("retry"), symbol: "arrow.clockwise", action: request)
            }
            .accessibilityIdentifier("footprints.route.unavailable")
        case .route(let proposal):
            proposedRoute(proposal)
        }
    }

    private func proposedRoute(_ proposal: FootprintActivityRouteRecommendation.Result) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 14) {
                Label(t(proposal.usedAgent ? "agent" : "local"),
                      systemImage: proposal.usedAgent ? "sparkles" : "iphone")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(FootprintPaperMap.mint)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(proposal.stops) { stop in
                        routeStop(stop, last: stop.id == proposal.stops.last?.id)
                    }
                }
                let distance = Measurement(value: Double(proposal.route.distanceMeters), unit: UnitLength.meters)
                    .formatted(.measurement(width: .abbreviated))
                Text(String.localizedStringWithFormat(t("distance"), distance))
                    .font(.footnote)
                    .foregroundStyle(FootprintPaperMap.paper.opacity(0.82))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .foregroundStyle(FootprintPaperMap.paper)
            .background {
                Canvas { context, size in
                    FootprintPaperMap.drawField(in: context, size: size, dark: true)
                }
                .accessibilityHidden(true)
                .overlay(FootprintPaperMap.sea.opacity(0.35))
            }
            .clipShape(.rect(cornerRadius: 24))
            .accessibilityIdentifier("footprints.route.result")
            Text(t(proposal.usesJournal ? "journalSummary" : "summary"))
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
            if saveFailed {
                Text(t("saveError")).font(.footnote).foregroundStyle(.secondary)
            }
            if savedID == proposal.route.id {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        savedConfirmation
                        Spacer()
                        savedLink(proposal)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        savedConfirmation
                        savedLink(proposal)
                    }
                }
                .padding(.horizontal, 14)
                .background(CompanionHomeStyle.outgoing, in: .rect(cornerRadius: 16))
            } else {
                primaryButton(t("save"), symbol: "bookmark") { save(proposal) }
                    .accessibilityIdentifier("footprints.route.save")
            }
        }
    }

    private func routeStop(_ stop: Experience, last: Bool) -> some View {
        let tint = stop.category == .coffee ? FootprintPaperMap.gold : FootprintPaperMap.mint
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                FootprintActivityStamp(symbol: stop.category.symbol, tint: tint)
                Text(stop.title)
                    .font(.system(.title3, design: .serif, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !last {
                Rectangle()
                    .fill(FootprintPaperMap.paper.opacity(0.35))
                    .frame(width: 1, height: 12)
                    .padding(.leading, 16.5)
                    .accessibilityHidden(true)
            }
        }
    }

    private var savedConfirmation: some View {
        Label(t("savedConfirmation"), systemImage: "checkmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(CompanionHomeStyle.accent)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func savedLink(_ proposal: FootprintActivityRouteRecommendation.Result) -> some View {
        NavigationLink {
            RouteDetailView(route: proposal.route)
        } label: {
            Label(t("saved"), systemImage: "arrow.right")
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(CompanionHomeStyle.accent)
        .accessibilityIdentifier("footprints.route.saved")
    }

    private func primaryButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(FootprintPaperMap.paper)
                .background(FootprintPaperMap.sea, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }

    private func t(_ key: String) -> String { FootprintText.text("route." + key) }

    private func request() {
        guard draft.isCurrent() else { dismiss(); return }
        saveFailed = false
        phase = .working
        requestID = UUID()
    }

    private func generate(_ request: UUID) async {
        do {
            let proposal = try await FootprintActivityRouteRecommendation.make(draft: draft, experiences: experiences, aiService: ai)
            guard !Task.isCancelled, requestID == request, draft.isCurrent() else { return }
            phase = .route(proposal)
        } catch {
            guard !Task.isCancelled, requestID == request, draft.isCurrent() else { return }
            phase = .unavailable(searchFailed: error as? FootprintActivityRouteRecommendation.Failure == .searchUnavailable)
        }
    }

    private func save(_ proposal: FootprintActivityRouteRecommendation.Result) {
        guard draft.isCurrent(), savedID != proposal.route.id else { return }
        let unseen = proposal.stops.filter { experiences.getExperience(id: $0.id) == nil }
        if !unseen.isEmpty {
            if proposal.usesJournal { experiences.appendGenerated(unseen) }
            else { experiences.mergeDiscovered(unseen) }
        }
        guard proposal.stops.allSatisfy({ experiences.getExperience(id: $0.id) != nil }) else {
            saveFailed = true
            return
        }
        do {
            try RouteStore().savePersisted(proposal.route)
            savedID = proposal.route.id
            saveFailed = false
        } catch {
            saveFailed = true
        }
    }
}
