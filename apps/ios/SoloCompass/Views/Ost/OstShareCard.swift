import SwiftUI

/// P3.1 #312: shareable "Today's OST" card. Screenshot-first design.
public struct OstShareCard: View {

    public let descriptor: OstPlaylistDescriptor
    public let onShare: () -> Void
    public let onRegenerate: () -> Void

    public init(
        descriptor: OstPlaylistDescriptor,
        onShare: @escaping () -> Void,
        onRegenerate: @escaping () -> Void
    ) {
        self.descriptor = descriptor
        self.onShare = onShare
        self.onRegenerate = onRegenerate
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let layout = typeSize >= .xxLarge
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                Text(NSLocalizedString("ost.today.title", comment: "Today's soundtrack title"))
                    .font(.system(.title2, design: .serif, weight: .semibold))
                    .foregroundColor(CompanionHomeStyle.ink)
                Spacer()
                Text(descriptor.style.rawValue.uppercased())
                    .font(.caption.weight(.semibold))
                    .foregroundColor(CompanionHomeStyle.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(CompanionHomeStyle.incoming)
                    .cornerRadius(8)
            }

            Text(String.localizedStringWithFormat(
                NSLocalizedString("journeyRefinement.soundtrack", comment: "Track and visit counts"),
                descriptor.trackIDs.count, descriptor.visitCount
            ))
                .font(.footnote)
                .foregroundColor(CompanionHomeStyle.secondaryInk)

            if isEnabled {
                Divider()

                layout {
                    Button(action: onShare) {
                        Label(NSLocalizedString("brag.share", comment: "Share"), systemImage: "square.and.arrow.up")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(CompanionHomeStyle.accent)
                            .foregroundColor(CompanionHomeStyle.paper)
                            .cornerRadius(16)
                    }
                    Spacer()
                    Button(action: onRegenerate) {
                        Label(NSLocalizedString("journeyRefinement.newStyle", comment: "New style"), systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout)
                            .foregroundColor(CompanionHomeStyle.secondaryInk)
                    }
                }
            }
        }
        .padding(20)
        .background(CompanionHomeStyle.composerSurface)
        .cornerRadius(20)
        .shadow(color: .black.opacity(0.05), radius: 10, y: 4)
        .padding(.horizontal, 20)
    }
}

#Preview {
    OstShareCard(
        descriptor: .init(
            trackIDs: ["1440833568", "1440833569"],
            style: .ambient,
            visitCount: 5,
            shareURL: nil,
            createdAt: Date()
        ),
        onShare: {},
        onRegenerate: {}
    )
}
