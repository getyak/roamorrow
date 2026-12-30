import SwiftUI
import CoreLocation

// MARK: - StopsList

/// Leg distances use only consecutive known coordinates. A missing record
/// keeps its place in the sequence and never joins the stops on either side.
public struct StopsList: View {
    let route: Route
    let onTapStop: (Experience) -> Void
    @Environment(ExperienceService.self) private var service

    public init(route: Route, onTapStop: @escaping (Experience) -> Void) {
        self.route = route
        self.onTapStop = onTapStop
    }

    public var body: some View {
        let stops = route.experienceIds.map { service.getExperience(id: $0) }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(stops.indices, id: \.self) { index in
                let last = index == stops.count - 1
                if let experience = stops[index] {
                    let leg = Self.distanceLabel(index: index, stops: stops)
                    Button {
                        onTapStop(experience)
                    } label: {
                        StopRow(index: index, experience: experience, distanceText: leg, isLast: last)
                            .frame(minHeight: HitTargetMetrics.minimum, alignment: .top)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(Self.rowAccessibilityLabel(index: index,
                        experience: experience, distanceText: leg)))
                    .accessibilityHint(Text(NSLocalizedString("stops.row.hint", comment: "Opens stop details")))
                    .accessibilityIdentifier("route.stop.\(index)")
                } else {
                    StopRow(index: index, experience: nil, distanceText: "", isLast: last)
                        .accessibilityElement(children: .combine)
                }
            }
        }
    }

    static func names(_ experience: Experience) -> [String] {
        let title = experience.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = experience.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [title] }
        if title.isEmpty || title.localizedCaseInsensitiveCompare(name) == .orderedSame { return [name] }
        return [name, title]
    }

    static func rowAccessibilityLabel(index: Int, experience: Experience, distanceText: String) -> String {
        let parts = [String(format: "%02d", index + 1)] + names(experience) + [distanceText]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    static func distanceLabel(index: Int, stops: [Experience?]) -> String {
        guard stops.indices.contains(index), let destination = stops[index] else { return "" }
        guard index > 0 else { return NSLocalizedString("stops.start", comment: "First stop label") }
        guard let amount = CompanionPlacePresentation.distanceAmount(to: destination.coordinate,
            from: stops[index - 1]?.coordinate) else { return "" }
        let format = companionMapText("route.detail.leg", "距上一站直线约 %@")
        return String(format: format, amount)
    }
}

private struct StopRow: View {
    let index: Int
    let experience: Experience?
    let distanceText: String
    let isLast: Bool
    @ScaledMetric(relativeTo: .footnote) private var numberSize: CGFloat = 30
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Text(String(format: "%02d", index + 1))
                .font(.footnote.monospacedDigit().weight(.semibold))
                .foregroundStyle(index == 0 ? CompanionHomeStyle.paper : CompanionHomeStyle.accent)
                .frame(width: numberSize, height: numberSize)
                .background(index == 0 ? CompanionHomeStyle.accent : CompanionHomeStyle.incoming, in: Circle())
                .padding(.top, 8)
            VStack(alignment: .leading, spacing: 5) {
                if let experience {
                    let names = StopsList.names(experience)
                    Text(names[0])
                        .font(.body.weight(.semibold))
                        .foregroundStyle(CompanionHomeStyle.ink)
                    if names.count > 1 {
                        Text(names[1]).font(.subheadline)
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                    if !distanceText.isEmpty {
                        Text(distanceText).font(.footnote.monospacedDigit())
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                } else {
                    Text(companionMapText("route.detail.stopMissing", "这一站的资料暂不可用"))
                        .font(.body)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 12)
            .padding(.bottom, 17)
            .frame(maxWidth: .infinity, alignment: .leading)
            if experience != nil, !typeSize.isAccessibilitySize {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .padding(.top, 16)
                    .accessibilityHidden(true)
            }
        }
        .background(alignment: .leading) {
            Rectangle()
                .fill(CompanionHomeStyle.accent.opacity(0.28))
                .frame(width: 1.5)
                .padding(.top, index == 0 ? 8 + numberSize / 2 : 0)
                .frame(width: numberSize, height: isLast ? 8 + numberSize / 2 : nil)
                .frame(maxHeight: .infinity, alignment: .top)
                .opacity(index == 0 && isLast ? 0 : 1)
        }
    }
}

// MARK: - Preview

#Preview("mekong-sunset route") {
    let now = Date()
    let recent = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? now

    let conf = Confidence(
        level: 4,
        lastVerifiedAt: recent,
        reason: "Preview",
        signals: .init(aiScrapeAgeDays: 7, passiveGpsHits30d: 24, activeReports30d: 8, trustedVerifications: 1)
    )

    let mekongExp = Experience(
        id: "exp_vte_mekong_riverside_sunset",
        title: "Watch the sun fall into Thailand from the Mekong promenade",
        oneLiner: "Plastic chairs, cheap Beerlao, and a river that swallows the sun in 12 minutes.",
        whyItMatters: "The Mekong here is the border.",
        category: .nature,
        location: ExperienceLocation(
            coordinates: [102.6093, 17.9633],
            cityCode: "VTE",
            addressHint: "Chao Anouvong Park, Quai Fa Ngum",
            placeNameLocal: "ແມ່ນ້ຳຂອງ",
            placeNameRomanized: "Mae Nam Khong"
        ),
        bestTimes: [TimeWindow(startHour: 17, endHour: 19)],
        durationMinutes: .init(min: 45, max: 90),
        howTo: [],
        realInconveniences: [],
        soloScore: SoloScore(
            overall: 9.0,
            breakdown: .init(seatingFriendly: 10, soloPatronRatio: 7, staffPressure: 10, soloPortioning: 9, ambianceFit: 9, safety: 9),
            basedOnCount: 22
        ),
        sources: [],
        confidence: conf,
        nearbyExperienceIds: [],
        stats: .init(completionCount: 22, averageRating: 4.8),
        status: .active,
        createdAt: recent,
        updatedAt: recent
    )

    let watExp = Experience(
        id: "exp_vte_wat_si_saket_morning",
        title: "Sit alone in the oldest surviving temple in Vientiane at dawn",
        oneLiner: "Clay Buddha niches, terracotta floor, and 6,840 ceramic figurines — all to yourself before 8am.",
        whyItMatters: "Wat Si Saket was built in 1818.",
        category: .culture,
        location: ExperienceLocation(
            coordinates: [102.6161, 17.9629],
            cityCode: "VTE",
            addressHint: "Lane Xang Ave, Vientiane",
            placeNameLocal: "ວັດສີສະເກດ",
            placeNameRomanized: "Wat Si Saket"
        ),
        bestTimes: [TimeWindow(startHour: 8, endHour: 10)],
        durationMinutes: .init(min: 30, max: 60),
        howTo: [],
        realInconveniences: [],
        soloScore: SoloScore(
            overall: 8.8,
            breakdown: .init(seatingFriendly: 9, soloPatronRatio: 6, staffPressure: 10, soloPortioning: 10, ambianceFit: 10, safety: 8),
            basedOnCount: 18
        ),
        sources: [],
        confidence: conf,
        nearbyExperienceIds: [],
        stats: .init(completionCount: 30, averageRating: 4.9),
        status: .active,
        createdAt: recent,
        updatedAt: recent
    )

    let route = Route(
        id: RouteId(rawValue: "mekong-sunset"),
        title: "Mekong Sunset",
        summary: "A 45-minute promenade walk that ends on a plastic chair facing Thailand.",
        experienceIds: ["exp_vte_mekong_riverside_sunset", "exp_vte_wat_si_saket_morning"],
        cityCode: "VTE",
        region: "Riverfront",
        estimatedDuration: 90,
        distanceMeters: 1200,
        pace: .relaxed,
        source: .editorial,
        verification: RouteVerification(status: .walkedBy, walkedByCount: 12, walkedBy: ["maya", "leo"])
    )

    let service = ExperienceService(seed: [mekongExp, watExp])

    ScrollView {
        StopsList(route: route, onTapStop: { _ in })
    }
    .environment(service)
    .background(Color(.systemGroupedBackground))
}
