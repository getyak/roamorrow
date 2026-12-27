import SwiftUI

enum CompanionPrimaryTab: String, CaseIterable, Identifiable {
    case now, nearby, itinerary, me
    var id: String { rawValue }
    var title: String {
        switch self {
        case .now: return companionText("companion.tab.conversation", "对话")
        case .nearby: return companionText("companion.tab.map", "地图")
        case .itinerary: return companionText("companion.tab.itinerary", "行程")
        case .me: return companionText("companion.tab.me", "我的")
        }
    }
    var symbol: String {
        switch self {
        case .now: return "bubble.left"
        case .nearby: return "map"
        case .itinerary: return "calendar"
        case .me: return "person.crop.circle"
        }
    }
}

/// The destination dock shares the workspace's selection and mounted content.
@MainActor
struct CompanionNavigationBar: View {
    let selection: CompanionPrimaryTab
    let onSelect: (CompanionPrimaryTab) -> Void
    let home: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var selectionShape

    var body: some View {
        HStack(spacing: 3) {
            Button(action: home) {
                Image(systemName: "chevron.backward").frame(width: 44,height: 48)
                    .foregroundStyle(CompanionHomeStyle.ink)
            }
            .accessibilityLabel(FootprintText.text("atlas.home"))
            .accessibilityIdentifier("atlas.return")
            ForEach(CompanionPrimaryTab.allCases) { tab in
                tabButton(tab)
            }
        }
        .padding(4)
        .background { dockBackground }
        .frame(maxWidth: 352)
        .padding(.horizontal, 20)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.navigation")
    }

    private func tabButton(_ tab: CompanionPrimaryTab) -> some View {
        let selected = selection == tab
        let title = tab == .now ? companionText("companion.tab.copilot", "旅伴") : tab.title
        return Button {
            guard !selected else { return }
            Haptics.selection()
            onSelect(tab)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: selected ? selectedSymbol(tab) : tab.symbol)
                    .font(.system(size: 18, weight: .medium))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                if !typeSize.isAccessibilitySize {
                    Text(title)
                        .font(.caption2.weight(selected ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            .foregroundStyle(selected ? CompanionHomeStyle.ink : CompanionHomeStyle.secondaryInk)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
            .background {
                if selected {
                    Capsule().fill(CompanionHomeStyle.accent.opacity(0.16))
                        .matchedGeometryEffect(id: "selection", in: selectionShape)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: tab.symbol) }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("companion.surface.\(tab.rawValue)")
    }

    @ViewBuilder private var dockBackground: some View {
        if reduceTransparency {
            Capsule().fill(CompanionHomeStyle.paper)
                .overlay(Capsule().strokeBorder(CompanionHomeStyle.line))
        } else if #available(iOS 26, *) {
            Capsule().fill(.clear)
                .glassEffect(.regular.tint(CompanionHomeStyle.paper.opacity(0.55)), in: .capsule)
        } else {
            Capsule().fill(.regularMaterial)
        }
    }

    private func selectedSymbol(_ tab: CompanionPrimaryTab) -> String {
        switch tab {
        case .now: return "bubble.left.fill"
        case .nearby: return "map.fill"
        case .itinerary: return "calendar"
        case .me: return "person.crop.circle.fill"
        }
    }
}

/// Keep the mounted map and conversation in one view tree when the window resizes.
struct CompanionHomeLayout {
    enum MapPlacement: Equatable {
        case hidden, collapsedConversation, inline, dedicated

        var isVisible: Bool { self == .inline || self == .dedicated }
    }

    let width: CGFloat
    let desktop: Bool
    let largeText: Bool
    let tab: CompanionPrimaryTab

    var preferredConversationWidth: CGFloat = 0

    var isSplit: Bool { desktop && !largeText && tab == .now && width >= 960 }
    var mapPlacement: MapPlacement {
        if tab == .nearby { return .dedicated }
        if desktop && tab == .now { return isSplit ? .inline : .collapsedConversation }
        return .hidden
    }
    var showsMap: Bool { mapPlacement.isVisible }
    var gutter: CGFloat { isSplit ? 12 : 0 }
    var conversationRange: ClosedRange<CGFloat> { 420...max(420, min(640, width - gutter - 500)) }
    var conversationWidth: CGFloat {
        guard isSplit else { return width }
        let desired = preferredConversationWidth > 0 ? preferredConversationWidth : (width - gutter) * 0.47
        return min(max(conversationRange.lowerBound, desired), conversationRange.upperBound)
    }
    var mapWidth: CGFloat { isSplit ? width - conversationWidth - gutter : width }
}

/// Keep the same SwiftUI children when moving the navigation between the top and leading edges.
struct CompanionDesktopWorkspace<Content: View>: View {
    let selection: CompanionPrimaryTab
    let disabled: Bool
    let onSelect: (CompanionPrimaryTab) -> Void
    let openSettings: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { proxy in
            let sidebar = proxy.size.width >= 1_080 && proxy.size.height >= 560 && !typeSize.isAccessibilitySize
            let layout = sidebar ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                CompanionDesktopNavigation(selection: selection, sidebar: sidebar,
                    showTitles: sidebar || (proxy.size.width >= 620 && !typeSize.isAccessibilitySize),
                    onSelect: onSelect, openSettings: openSettings)
                    .disabled(disabled)
                content()
                    .padding(.leading, sidebar ? 0 : 10)
                    .padding([.bottom, .trailing], 10)
                    .padding(.top, sidebar ? 10 : 0)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(CompanionDesktopBackdrop())
    }
}

@MainActor
private struct CompanionDesktopNavigation: View {
    let selection: CompanionPrimaryTab
    let sidebar: Bool
    let showTitles: Bool
    let onSelect: (CompanionPrimaryTab) -> Void
    let openSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Namespace private var highlight
    @State private var hovered: CompanionPrimaryTab?

    var body: some View {
        let axis = sidebar ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 4))
        axis {
            if sidebar {
                Image("RoamorrowMark")
                    .renderingMode(scheme == .dark ? .template : .original)
                    .resizable().scaledToFit().frame(width: 42, height: 42)
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .padding(.top, 12).padding(.bottom, 20).accessibilityHidden(true)
            } else {
                Spacer(minLength: 0)
            }
            ForEach(CompanionPrimaryTab.allCases) { tab in tabButton(tab) }
            Spacer(minLength: 0)
            settings
        }
        .padding(.horizontal, 8)
        .padding(.vertical, sidebar ? 16 : 8)
        .frame(width: sidebar ? 100 : nil)
        .frame(maxWidth: sidebar ? nil : .infinity, maxHeight: sidebar ? .infinity : nil)
        .foregroundStyle(CompanionHomeStyle.ink)
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.navigation")
    }

    private var settings: some View {
        let title = companionText("me.settings", "设置")
        return Button(action: openSettings) {
            Image(systemName: "gearshape").font(.system(size: 19, weight: .medium))
                .frame(width: 40, height: 40).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .keyboardShortcut(",", modifiers: .command)
        .help(title + " (⌘,)")
        .accessibilityLabel(title)
        .accessibilityIdentifier("companion.desktop.settings")
    }

    private func tabButton(_ tab: CompanionPrimaryTab) -> some View {
        let selected = selection == tab
        let title = tab == .now ? companionText("companion.tab.copilot", "旅伴") : tab.title
        let axis = sidebar ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 7))
        let shape = RoundedRectangle(cornerRadius: sidebar ? 20 : 18, style: .continuous)
        return Button { onSelect(tab) } label: {
            axis {
                Image(systemName: tab.symbol)
                    .symbolVariant(selected ? .fill : .none)
                    .font(.system(size: sidebar ? 21 : 16, weight: .medium))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                if showTitles {
                    Text(title).font(sidebar ? .caption.weight(.semibold) : .subheadline.weight(.medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            .foregroundStyle(selected ? CompanionHomeStyle.accent : CompanionHomeStyle.secondaryInk)
            .padding(.horizontal, sidebar ? 4 : 12)
            .frame(width: sidebar ? 82 : nil, height: sidebar ? 68 : 40)
            .background {
                if selected {
                    shape.fill(CompanionHomeStyle.accent.opacity(0.08))
                        .companionGlass(in: shape)
                        .matchedGeometryEffect(id: "desktop-selection", in: highlight)
                } else if hovered == tab {
                    shape.fill(CompanionHomeStyle.accent.opacity(0.08))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(tab.desktopShortcut))
        .help(title + " (⌘" + String(tab.desktopShortcut) + ")")
        .onHover { over in
            if over { hovered = tab }
            else if hovered == tab { hovered = nil }
        }
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("companion.surface.\(tab.rawValue)")
    }
}

struct CompanionPaneDivider: View {
    let layout: CompanionHomeLayout
    @Binding var preferredWidth: Double
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @State private var startingWidth: CGFloat?

    var body: some View {
        let active = hovered || startingWidth != nil
        let label = companionText("companion.desktop.resize", "拖动调整对话宽度，双击还原")
        Capsule()
            .fill(CompanionHomeStyle.accent.opacity(active ? 0.85 : 0.32))
            .frame(width: active ? 4 : 3, height: active ? 68 : 38)
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: active)
            .frame(width: layout.gutter).frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            .onTapGesture(count: 2) { preferredWidth = 0 }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    let origin = startingWidth ?? layout.conversationWidth
                    startingWidth = origin
                    resize(to: origin + value.translation.width * (direction == .rightToLeft ? -1 : 1))
                }
                .onEnded { _ in startingWidth = nil })
            .help(label)
            .accessibilityRepresentation {
                Slider(value: Binding(get: { layout.conversationWidth }, set: { resize(to: $0) }),
                       in: layout.conversationRange) { Text(label) }
                    .accessibilityIdentifier("companion.desktop.resize")
            }
    }

    private func resize(to width: CGFloat) {
        let range = layout.conversationRange
        preferredWidth = min(range.upperBound, max(range.lowerBound, width))
    }
}

private extension CompanionPrimaryTab {
    var desktopShortcut: Character {
        switch self {
        case .now: return "1"
        case .nearby: return "2"
        case .itinerary: return "3"
        case .me: return "4"
        }
    }
}
