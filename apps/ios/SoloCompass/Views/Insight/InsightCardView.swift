import SwiftUI

/// P3.3 #331: monthly insight card. Consumed by ArchiveView and by the
/// month-start notification's deep-link.
public struct InsightCardView: View {

    public let data: MonthlyInsightData
    public let onShare: () -> Void

    public init(data: MonthlyInsightData, onShare: @escaping () -> Void) {
        self.data = data
        self.onShare = onShare
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(monthLabel)
                    .font(.caption.weight(.semibold))
                    .tracking(1.4)
                    .foregroundColor(CompanionHomeStyle.accent)
                Spacer()
                if isEnabled {
                    Button(action: onShare) {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundColor(CompanionHomeStyle.secondaryInk)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(NSLocalizedString("brag.share.a11y", comment: "Share"))
                }
            }

            let layout = typeSize >= .xxLarge
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            layout {
                stat(value: data.visitCount.formatted(), label: NSLocalizedString("journeyRefinement.visits", comment: "Visits"))
                stat(value: data.uniqueExperienceCount.formatted(), label: NSLocalizedString("journeyRefinement.experiences", comment: "Distinct experiences"))
                if data.uniqueCityCount > 1 {
                    stat(value: data.uniqueCityCount.formatted(), label: NSLocalizedString("journeyRefinement.cities", comment: "Cities"))
                }
            }

            ForEach(data.insights, id: \.self) { line in
                HStack(alignment: .top, spacing: 6) {
                    Text("·")
                        .foregroundColor(CompanionHomeStyle.accent)
                    Text(line)
                        .font(.callout)
                        .foregroundColor(CompanionHomeStyle.ink)
                }
            }
        }
        .padding(20)
        .background(CompanionHomeStyle.composerSurface)
        .cornerRadius(20)
        .shadow(color: .black.opacity(0.06), radius: 10, y: 4)
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading) {
            Text(value)
                .font(.title2.weight(.semibold).monospacedDigit())
                .foregroundColor(CompanionHomeStyle.ink)
            Text(label)
                .font(.caption)
                .foregroundColor(CompanionHomeStyle.secondaryInk)
        }
        .accessibilityElement(children: .combine)
    }

    private var monthLabel: String {
        data.monthStart.formatted(.dateTime.year().month(.wide))
    }
}

#Preview {
    InsightCardView(
        data: .init(
            monthStart: Date(),
            visitCount: 24,
            uniqueExperienceCount: 18,
            uniqueCityCount: 2,
            topCategory: "coffee",
            dominantHourBand: "afternoon",
            insights: [
                "You logged 24 places this month.",
                "Your gravity: coffee.",
                "Your time of day was afternoon.",
            ],
            createdAt: Date()
        ),
        onShare: {}
    )
}
