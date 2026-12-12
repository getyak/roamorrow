import SwiftUI

/// P3.2 #322: Solo Brag card. Screenshot-friendly composition —
/// numbers + one line + one anchor.
public struct BragCardView: View {

    public let data: BragCardData
    public let onShare: () -> Void
    public let onWallpaper: () -> Void
    public let onVideoUnlock: () -> Void
    public let isVideoUnlocked: Bool

    public init(
        data: BragCardData,
        isVideoUnlocked: Bool,
        onShare: @escaping () -> Void,
        onWallpaper: @escaping () -> Void,
        onVideoUnlock: @escaping () -> Void
    ) {
        self.data = data
        self.isVideoUnlocked = isVideoUnlocked
        self.onShare = onShare
        self.onWallpaper = onWallpaper
        self.onVideoUnlock = onVideoUnlock
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize

    public var body: some View {
        VStack(spacing: 22) {
            Text(data.cityCode.uppercased())
                .font(.caption.weight(.semibold))
                .tracking(1.6)
                .foregroundColor(CompanionHomeStyle.accent)

            let layout = typeSize >= .xxLarge
                ? AnyLayout(VStackLayout(spacing: 12))
                : AnyLayout(HStackLayout(spacing: 20))
            layout {
                metric(value: "\(data.dayCount)", label: NSLocalizedString("brag.metric.days", comment: "days"))
                metric(value: "\(data.distinctExperienceCount)", label: NSLocalizedString("brag.metric.places", comment: "places"))
                metric(value: String(format: "%.1f", data.approxDistanceKm), label: NSLocalizedString("brag.metric.km", comment: "km"))
            }

            Text(data.headline)
                .font(.system(.title3, design: .serif, weight: .semibold))
                .foregroundColor(CompanionHomeStyle.ink)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            if let anchor = data.anchorExperienceTitle {
                Text(anchor)
                    .font(.callout.italic())
                    .foregroundColor(CompanionHomeStyle.secondaryInk)
            }

            if isEnabled {
                Divider().padding(.horizontal, 40)

                layout {
                    Button(action: onShare) {
                        Label(NSLocalizedString("brag.share", comment: "Share"), systemImage: "square.and.arrow.up")
                            .font(.callout.weight(.semibold))
                    }
                    .accessibilityLabel(Text(NSLocalizedString("brag.share.a11y", comment: "Share this card")))
                    Spacer()
                    Button(action: onWallpaper) {
                        Label(NSLocalizedString("brag.wallpaper", comment: "Wallpaper"), systemImage: "iphone")
                            .font(.callout)
                            .foregroundColor(CompanionHomeStyle.secondaryInk)
                    }
                    .accessibilityLabel(Text(NSLocalizedString("brag.wallpaper.a11y", comment: "Save the card to use as a wallpaper")))
                    Spacer()
                    // Video recap has no shipped capability yet — the old
                    // "Video · $1.99" button implied a purchase that does not
                    // exist. Shown as an honest preview chip, not an action.
                    Label(
                        NSLocalizedString("brag.video.preview", comment: "Video · preview"),
                        systemImage: "video"
                    )
                    .font(.callout)
                    .foregroundColor(CompanionHomeStyle.secondaryInk)
                    .accessibilityLabel(Text(NSLocalizedString("brag.video.preview.a11y", comment: "Video recap, preview only")))
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(24)
        .background(CompanionHomeStyle.composerSurface)
        .cornerRadius(24)
        .shadow(color: .black.opacity(0.08), radius: 14, y: 8)
        .padding(20)
    }

    @ViewBuilder
    private func metric(value: String, label: String) -> some View {
        VStack {
            Text(value)
                .font(.title.weight(.semibold).monospacedDigit())
                .foregroundColor(CompanionHomeStyle.ink)
            Text(label)
                .font(.caption)
                .foregroundColor(CompanionHomeStyle.secondaryInk)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    BragCardView(
        data: .init(
            cityCode: "cmi",
            dayCount: 6,
            distinctExperienceCount: 12,
            approxDistanceKm: 22.4,
            flourishes: .init(coffeesConsumed: 9),
            headline: "CMI — went slow, on purpose.",
            anchorExperienceTitle: "Kalare market alley",
            createdAt: Date()
        ),
        isVideoUnlocked: false,
        onShare: {},
        onWallpaper: {},
        onVideoUnlock: {}
    )
}
