import SwiftUI

/// Floating utility buttons use system glass where available.
struct CompanionGlassSurface<S: Shape>: ViewModifier {
    var shape: S
    var interactive = true
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, *), !reduceTransparency, contrast != .increased {
            content
                .foregroundStyle(CompanionHomeStyle.ink)
                .glassEffect(.regular.tint(CompanionHomeStyle.paper.opacity(0.72)).interactive(interactive), in: shape)
        } else {
            content.companionMapPaper(in: shape)
        }
    }
}

private struct CompanionMapPaperSurface<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .foregroundStyle(CompanionHomeStyle.ink)
            .background(CompanionHomeStyle.paper, in: shape)
            .overlay {
                shape.stroke(CompanionHomeStyle.ink.opacity(contrast == .increased ? 0.55 : 0.16), lineWidth: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

extension View {
    func companionGlass<S: Shape>(in shape: S, interactive: Bool = true) -> some View {
        modifier(CompanionGlassSurface(shape: shape, interactive: interactive))
    }

    func companionMapPaper<S: Shape>(in shape: S) -> some View {
        modifier(CompanionMapPaperSurface(shape: shape))
    }
}

struct CompanionGlassGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @ViewBuilder var body: some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing: 12) { content() } }
        else { content() }
    }
}

struct CompanionMapFilters: View {
    let selected: ExperienceCategory?
    let isFavoriteFilter: Bool
    var onSelect: (ExperienceCategory) -> Void
    var body: some View {
        HStack(spacing: 0) {
            category(.coffee, title: companionText("companion.nearby.coffee", "咖啡"), symbol: "cup.and.saucer")
            category(.food, title: companionText("companion.nearby.food", "吃点"), symbol: "fork.knife")
            category(.nature, title: companionText("companion.nearby.walk", "走走"), symbol: "leaf")
        }
        .padding(.horizontal, 5)
        .companionMapPaper(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.nearby.filters")
    }
    private func category(_ category: ExperienceCategory, title: String, symbol: String) -> some View {
        let active = selected == category && !isFavoriteFilter
        return Button { onSelect(category) } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(active ? .semibold : .medium))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .foregroundStyle(active ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
                .background(active ? CompanionHomeStyle.accent : .clear, in: Capsule())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(active ? companionText("companion.filter.selected", "已选中，再点清除") : companionText("companion.filter.notSelected", "未选中"))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("companion.nearby.filter.\(category.rawValue)")
    }
}
