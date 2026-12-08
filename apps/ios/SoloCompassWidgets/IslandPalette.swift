import SwiftUI

/// The Roamorrow jade, paper and trail colors used over the system's Live Activity surfaces.
enum IP {
    // Trail gold stays legible against the black system island.
    static let accent       = hex(0x23372F)
    static let sunGold      = hex(0xE1AE69)
    static let sunGoldDeep  = hex(0xB98955)
    static let sunGoldSoft  = hex(0xF5E9D2)
    static let rec          = hex(0xC0492F)   // recording red

    // Warm paper for text and lines.
    static let cream        = hex(0xF5EFE4)
    static func cream(_ a: Double) -> Color { hex(0xF5EFE4).opacity(a) }

    // Avatar fallback colors used by the countdown member stack
    // (mirror styles.css inline avatar colors: #E89530 / #2F7DD1 + accent).
    static let avatarAmber = hex(0xE89530)
    static let avatarBlue  = hex(0x2F7DD1)

    // Low-emphasis icon tiles and separators.
    static let goldTile    = hex(0xE1AE69).opacity(0.18)
    static let goldPill    = hex(0xE1AE69).opacity(0.16)
    static let goldBorder  = hex(0xE1AE69).opacity(0.24)
    static let recTile     = hex(0xC0492F).opacity(0.20)

    static func hex(_ v: Int) -> Color {
        Color(
            .sRGB,
            red: Double((v >> 16) & 0xFF) / 255,
            green: Double((v >> 8) & 0xFF) / 255,
            blue: Double(v & 0xFF) / 255,
            opacity: 1
        )
    }
}

extension Font {
    /// Monospaced digits — the island spec puts every number in JetBrains Mono;
    /// SF Mono is the system stand-in. Used for countdowns, ETAs, durations.
    static func islandMono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
    /// System typography for short labels on the island.
    static func islandDisplay(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight)
    }
}
