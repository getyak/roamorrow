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
        case .itinerary: return "book.closed"
        case .me: return "person.crop.circle"
        }
    }
}

/// Navigation stays separate from the composer and never owns conversation state.
@MainActor
struct CompanionNavigationBar: View {
    let selection: CompanionPrimaryTab
    let onSelect: (CompanionPrimaryTab) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(CompanionPrimaryTab.allCases) { tab in
                let selected = selection == tab
                Button {
                    guard !selected else { return }
                    Haptics.selection()
                    onSelect(tab)
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .symbolVariant(selected ? .fill : .none)
                            .font(.system(size: 18, weight: selected ? .semibold : .regular))
                            .frame(width: 37, height: 27)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(CompanionHomeStyle.seal.opacity(0.12))
                                }
                            }
                        if !typeSize.isAccessibilitySize {
                            Text(tab.title)
                                .font(.caption2.weight(selected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                    .foregroundStyle(selected ? CompanionHomeStyle.seal : CompanionHomeStyle.secondaryInk)
                    .animation(reduceMotion ? nil : Motion.press, value: selected)
                    .frame(maxWidth: .infinity, minHeight: 51)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityShowsLargeContentViewer { Label(tab.title, systemImage: tab.symbol) }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("companion.surface.\(tab.rawValue)")
            }
        }
        .padding(.horizontal, CompanionHomeStyle.inset)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
        .background {
            CompanionHomeStyle.desktopComposerSurface.ignoresSafeArea(edges: .bottom)
        }
        .overlay(alignment: .top) {
            Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.navigation")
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

    var isSplit: Bool { desktop && !largeText && tab == .now && width >= 960 }
    var mapPlacement: MapPlacement {
        if tab == .nearby { return .dedicated }
        if desktop && tab == .now { return isSplit ? .inline : .collapsedConversation }
        return .hidden
    }
    var showsMap: Bool { mapPlacement.isVisible }
    var conversationWidth: CGFloat { isSplit ? min(640, width * 0.47) : width }
    var mapWidth: CGFloat { isSplit ? width - conversationWidth : width }
}

/// The top bar stays available while typing and in a narrow Mac window.
@MainActor
struct CompanionDesktopNavigation: View {
    let selection: CompanionPrimaryTab
    let onSelect: (CompanionPrimaryTab) -> Void
    var onOpenLocalAgents: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var hovered: CompanionPrimaryTab?
    @State private var availableWidth: CGFloat = 0

    var body: some View {
        let showTitles = availableWidth >= 440 && !typeSize.isAccessibilitySize
        return HStack(spacing: 4) {
            ForEach(CompanionPrimaryTab.allCases) { tab in
                tabButton(tab, showTitle: showTitles)
            }
            if let onOpenLocalAgents {
                Spacer(minLength: 4)
                Button(action: onOpenLocalAgents) {
                    Label("acp.title", systemImage: "terminal")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 36)
                }
                .buttonStyle(.plain)
                .help(Text("acp.title"))
                .accessibilityLabel(Text("acp.title"))
                .accessibilityIdentifier("acp.open")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(CompanionHomeStyle.incoming)
        .overlay(alignment: .bottom) { Divider().accessibilityHidden(true) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.navigation")
    }

    private func tabButton(_ tab: CompanionPrimaryTab, showTitle: Bool) -> some View {
        let selected = selection == tab
        let shortcut = tab.desktopShortcut
        return Button { onSelect(tab) } label: {
            HStack(spacing: 7) {
                Image(systemName: tab.symbol)
                if showTitle { Text(tab.title) }
            }
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? CompanionHomeStyle.ink : CompanionHomeStyle.secondaryInk)
                .lineLimit(1)
                .padding(.horizontal, showTitle ? 12 : 8)
                .frame(minWidth: 44, minHeight: typeSize.isAccessibilitySize ? 44 : 36)
                .background(CompanionHomeStyle.accent.opacity(selected ? 0.17 : (hovered == tab ? 0.09 : 0)),
                            in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(shortcut))
        .help(tab.title + " (⌘" + String(shortcut) + ")")
        .onHover { over in
            if over { hovered = tab }
            else if hovered == tab { hovered = nil }
        }
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("companion.surface.\(tab.rawValue)")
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
