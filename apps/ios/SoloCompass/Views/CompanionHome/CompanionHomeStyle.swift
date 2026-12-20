import SwiftUI

/// C's moss, cream and warm paper identity; functional text keeps its contrast.
enum CompanionHomeStyle {
    static let paper = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.075, green: 0.09, blue: 0.08, alpha: 1)
            : UIColor(red: 0.980, green: 0.969, blue: 0.941, alpha: 1)
    })
    static let desktopCanvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.075, green: 0.09, blue: 0.08, alpha: 1)
            : UIColor(red: 0.98, green: 0.982, blue: 0.974, alpha: 1)
    })
    static let ink = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.87, green: 0.90, blue: 0.84, alpha: 1)
            : UIColor(red: 0.14, green: 0.22, blue: 0.17, alpha: 1)
    })
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.75, green: 0.85, blue: 0.67, alpha: 1)
            : UIColor(red: 0.22, green: 0.35, blue: 0.27, alpha: 1)
    })
    static let secondaryInk = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.66, green: 0.72, blue: 0.65, alpha: 1)
            : UIColor(red: 0.35, green: 0.40, blue: 0.36, alpha: 1)
    })
    static let outgoing = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.20, green: 0.29, blue: 0.23, alpha: 1)
            : UIColor(red: 0.88, green: 0.92, blue: 0.86, alpha: 1)
    })
    static let incoming = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 0.13, green: 0.18, blue: 0.15, alpha: 1)
            : UIColor(red: 0.939, green: 0.945, blue: 0.902, alpha: 1)
    })
    // Chat has its own palette. The older incoming/outgoing fills also tint maps and filters.
    static let sentBubble = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.31, blue: 0.27, alpha: 1)
            : UIColor(red: 0.78, green: 0.91, blue: 0.86, alpha: 1)
    })
    static let receivedBubble = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.15, green: 0.17, blue: 0.18, alpha: 1)
            : UIColor(red: 0.93, green: 0.94, blue: 0.945, alpha: 1)
    })
    static let composerSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.15, blue: 0.13, alpha: 1)
            : UIColor(red: 1.0, green: 0.995, blue: 0.978, alpha: 1)
    })
    static let issue = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.98, green: 0.72, blue: 0.53, alpha: 1)
            : UIColor(red: 0.52, green: 0.29, blue: 0.14, alpha: 1)
    })
    static let reactionHeart = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.94, green: 0.57, blue: 0.52, alpha: 1)
            : UIColor(red: 0.65, green: 0.28, blue: 0.25, alpha: 1)
    })
    static let desktopComposerSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.15, blue: 0.13, alpha: 1)
            : UIColor(red: 0.997, green: 0.997, blue: 0.982, alpha: 1)
    })
    static func messageShape(outgoing: Bool, desktop: Bool = false) -> UnevenRoundedRectangle {
        let radius: CGFloat = desktop ? 16 : 19
        return UnevenRoundedRectangle(
            topLeadingRadius: radius,
            bottomLeadingRadius: desktop || outgoing ? radius : 6,
            bottomTrailingRadius: desktop || !outgoing ? radius : 6,
            topTrailingRadius: radius
        )
    }

    static let line = Color.primary.opacity(0.09)
    static let inset: CGFloat = 16
}

func companionText(_ key: String, _ fallback: String) -> String {
    NSLocalizedString(key, value: fallback, comment: "Continuous travel companion")
}

struct CompanionIconButton: View {
    let symbol: String
    let label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

extension View {
    /// A secondary hierarchy using the system's complete text-style metrics.
    func companionMetadata(weight: Font.Weight = .regular) -> some View {
        font(.subheadline.weight(weight))
    }
}

/// A quiet edge between a desktop pane and the window. Glass is reserved for controls.
struct CompanionDesktopPane: ViewModifier {
    var radius: CGFloat = 22
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .clipShape(shape)
            .background {
                shape.fill(CompanionHomeStyle.desktopCanvas)
                    .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.07), radius: 7, y: 2)
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [.white.opacity(scheme == .dark ? 0.16 : 0.72), .clear],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 1)
                    .overlay(shape.stroke(CompanionHomeStyle.ink.opacity(contrast == .increased ? 0.58 : 0.19),
                                          lineWidth: contrast == .increased ? 1.5 : 1 / scale))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

extension View {
    @ViewBuilder func desktopPane(_ enabled: Bool) -> some View {
        if enabled { modifier(CompanionDesktopPane()) } else { self }
    }

    @ViewBuilder func desktopToolbarTitle() -> some View {
        #if targetEnvironment(macCatalyst) && compiler(>=6.4.2)
        if #available(macCatalyst 27.2, *) {
            toolbarTitleAlignment(.leading)
        } else { self }
        #else
        self
        #endif
    }
}

struct CompanionDesktopBackdrop: View {
    var body: some View {
        LinearGradient(colors: [CompanionHomeStyle.incoming, CompanionHomeStyle.paper,
                                CompanionHomeStyle.outgoing],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}
