import SwiftUI

/// The paper, jade and stamped route colors shared by the native app.
enum CompanionHomeStyle {
    static let paper = adaptive(light: 0xF5EFE4, dark: 0x171F1C)
    static let ink = adaptive(light: 0x23372F, dark: 0xF2EBDA)
    static let accent = adaptive(light: 0x345747, dark: 0xBBCEB0)
    static let secondaryInk = adaptive(light: 0x555E52, dark: 0xB6C0B1)
    static let seal = adaptive(light: 0x8D4934, dark: 0xE5AA8E)
    static let messageFailure = adaptive(light: 0xA3443C, dark: 0xF09D94)
    static let trail = adaptive(light: 0xA26427, dark: 0xE1AE69)
    static let incoming = adaptive(light: 0xEDE5D6, dark: 0x25312B)
    static let outgoing = adaptive(light: 0xDFE7D9, dark: 0x30443A)
    static let reactionHeart = seal
    static let desktopCanvas = paper
    static let desktopComposerSurface = adaptive(light: 0xFFF9EF, dark: 0x222D28)
    static let line = ink.opacity(0.13)
    static let inset: CGFloat = 20

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

/// A very light fiber texture for reading surfaces. It has no animated state.
struct CompanionPaperSurface: View {
    var body: some View {
        CompanionHomeStyle.paper.overlay {
            Canvas { context, size in
                guard size.width.isFinite, size.height.isFinite else { return }
                var fibers = Path()
                for row in 0..<min(120, Int(size.height / 8)) {
                    for column in 0..<min(120, Int(size.width / 12)) {
                        let variation = (row * 31 + column * 17) % 11
                        let x = CGFloat(column * 12 + variation)
                        let y = CGFloat(row * 8 + variation % 7)
                        fibers.move(to: CGPoint(x: x, y: y))
                        fibers.addLine(to: CGPoint(x: x + CGFloat(variation + 2) / 5, y: y + 0.5))
                    }
                }
                context.stroke(fibers, with: .color(CompanionHomeStyle.ink.opacity(0.065)),
                               style: StrokeStyle(lineWidth: 0.6, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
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
    }
}

extension View {
    /// A secondary hierarchy using the system's complete text-style metrics.
    func companionMetadata(weight: Font.Weight = .regular) -> some View {
        font(.subheadline.weight(weight))
    }
}
