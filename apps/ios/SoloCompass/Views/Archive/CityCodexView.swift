import SwiftUI

/// P3.0 #303: "My City Codex" — every unlocked omen card, gridded.
public struct CityCodexView: View {

    public struct Entry: Hashable, Identifiable {
        public let id: Date
        public let cityCode: String
        public let line: String
        public let completed: Bool

        public init(id: Date, cityCode: String, line: String, completed: Bool) {
            self.id = id
            self.cityCode = cityCode
            self.line = line
            self.completed = completed
        }
    }

    public let entries: [Entry]
    public let isPro: Bool
    public let onUpsell: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    private var columns: [GridItem] {
        typeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 146), spacing: 12)]
    }

    public init(entries: [Entry], isPro: Bool, onUpsell: @escaping () -> Void) {
        self.entries = entries
        self.isPro = isPro
        self.onUpsell = onUpsell
    }

    @Environment(\.isEnabled) private var isEnabled

    public var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(entries) { entry in
                    tile(for: entry)
                }
            }
            .padding(20)

            if isEnabled && !isPro {
                upsellBar
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
            }
        }
        .background(CompanionHomeStyle.paper)
        .navigationTitle(NSLocalizedString("archive.codex.title", comment: "City collection"))
    }

    @ViewBuilder
    private func tile(for entry: Entry) -> some View {
        VStack(spacing: 6) {
            Text(entry.cityCode.uppercased())
                .font(.caption.weight(.semibold))
                .tracking(1.2)
                .foregroundColor(CompanionHomeStyle.accent)
            Text(entry.line)
                .font(.footnote)
                .foregroundColor(CompanionHomeStyle.ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text(entry.id, format: .dateTime.day().month(.abbreviated))
                .font(.caption2)
                .foregroundColor(CompanionHomeStyle.secondaryInk)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 108)
        .background(entry.completed ? CompanionHomeStyle.incoming : CompanionHomeStyle.composerSurface)
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(entry.completed ? CompanionHomeStyle.accent : CompanionHomeStyle.line, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .privacySensitive()
    }

    private var upsellBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(NSLocalizedString("archive.codex.upsell.free", comment: "City Codex free-tier explanation"))
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(CompanionHomeStyle.ink)
                Text(NSLocalizedString("archive.codex.upsell.pro", comment: "City Codex Pro-tier explanation"))
                    .font(.caption)
                    .foregroundColor(CompanionHomeStyle.secondaryInk)
            }
            Spacer()
            Button(NSLocalizedString("me.entitlement.upsell.title", comment: "View Pro plans"), action: onUpsell)
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(CompanionHomeStyle.accent)
                .foregroundColor(CompanionHomeStyle.paper)
                .cornerRadius(16)
        }
        .padding(14)
        .background(CompanionHomeStyle.composerSurface)
        .cornerRadius(14)
    }
}

#Preview {
    CityCodexView(
        entries: [
            .init(id: Date().addingTimeInterval(-86400), cityCode: "cmi", line: "Sit where the light is thin.", completed: true),
            .init(id: Date(), cityCode: "cmi", line: "Order the second cheapest coffee.", completed: false),
        ],
        isPro: false,
        onUpsell: {}
    )
}
