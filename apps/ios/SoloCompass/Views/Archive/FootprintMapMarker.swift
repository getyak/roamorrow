import SwiftUI

struct FootprintGlyph: View {
    var icon: FootprintStopIcon = .pin
    var isPhoto = false
    var size: CGFloat = 15

    var body: some View {
        Image("Maki/" + (isPhoto ? "heart" : icon.asset))
            .resizable()
            .renderingMode(.template)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension FootprintStopIcon {
    static func displayed(for entry: FootprintEntry, category: ExperienceCategory? = nil) -> Self {
        entry.stopIcon ?? entry.suggestedStopIcon ?? category.flatMap(forCategory) ?? .pin
    }

    var markerColor: Color {
        switch self {
        case .coffee, .bakery: Color(red: 0.51, green: 0.31, blue: 0.20)
        case .food: Color(red: 0.58, green: 0.25, blue: 0.19)
        case .home, .work, .transit: Color(red: 0.20, green: 0.35, blue: 0.50)
        case .lodging, .bar: Color(red: 0.42, green: 0.30, blue: 0.52)
        case .landmark, .shopping: Color(red: 0.48, green: 0.35, blue: 0.17)
        case .outdoors, .pin: Color(red: 0.12, green: 0.36, blue: 0.31)
        }
    }
}

struct FootprintMapMarker: View {
    enum Prominence {
        case nearby, saved, selected

        var diameter: CGFloat {
            switch self {
            case .nearby: 22
            case .saved: 29
            case .selected: 34
            }
        }

        var glyphSize: CGFloat {
            switch self {
            case .nearby: 13
            case .saved: 16
            case .selected: 19
            }
        }
    }

    let icon: FootprintStopIcon
    var prominence: Prominence = .saved
    var isPhoto = false

    private var color: Color {
        isPhoto ? Color(red: 0.60, green: 0.27, blue: 0.35) : icon.markerColor
    }

    var body: some View {
        let isNearby = prominence == .nearby
        FootprintGlyph(icon: icon, isPhoto: isPhoto, size: prominence.glyphSize)
            .foregroundStyle(isNearby ? color : .white)
            .frame(width: prominence.diameter, height: prominence.diameter)
            .background(isNearby ? .white : color, in: Circle())
            .overlay {
                Circle().strokeBorder(isNearby ? color.opacity(0.40) : .white,
                                      lineWidth: prominence == .selected ? 2 : 1.25)
            }
            .shadow(color: .black.opacity(isNearby ? 0.12 : 0.24), radius: 2, y: 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}
