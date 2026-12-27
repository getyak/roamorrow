import SwiftUI

/// Small map-owned controls. The host owns presentation, conversations and
/// external work; this view only changes deterministic map browsing state.
@MainActor
struct MapWorkspaceControls<Context: View>: View {
    @Bindable var viewModel: MapViewModel
    let context: Context
    var sourceLabel: String? = nil
    var onReturnToConversation: (() -> Void)? = nil
    var onAskSelected: ((Experience) -> Void)? = nil
    var onOpenSavedList: (() -> Void)? = nil
    var onBrowse: ((String?) -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if typeSize.isAccessibilitySize {
                context.companionGlass(in: Capsule())
            }
            ViewThatFits(in: .horizontal) {
                modeRow(compact: false)
                modeRow(compact: true)
            }
            .padding(2)
            .companionGlass(in: Capsule())

            savedControls

            if let sourceLabel, let onReturnToConversation {
                Button(action: onReturnToConversation) {
                    HStack(spacing: 8) {
                        Text(sourceLabel).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                        Spacer(minLength: 4)
                        Label(localized("map.workspace.source.return"), systemImage: "arrow.uturn.backward")
                            .labelStyle(.iconOnly)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .companionGlass(in: Capsule())
                .accessibilityLabel(sourceLabel + ", " + localized("map.workspace.source.return"))
                .accessibilityIdentifier("map.workspace.source.return")
            }

            actionControls
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.workspace.controls")
    }

    // Footprints has its own control beside search. Keep city names readable at large text sizes.
    private func modeRow(compact: Bool) -> some View {
        HStack(spacing: 2) {
            if !typeSize.isAccessibilitySize {
                context
                Divider().frame(height: 16).accessibilityHidden(true)
            }
            modeButton(.nearby, key: "map.workspace.nearby", compact: compact)
            modeButton(.saved, key: "map.workspace.saved", compact: compact)
        }
        .fixedSize(horizontal: !compact, vertical: false)
    }

    @ViewBuilder private var savedControls: some View {
        if viewModel.mapBrowseMode == .saved {
            HStack(spacing: 8) {
                savedScopeMenu
                if let onOpenSavedList {
                    Button(action: onOpenSavedList) {
                        Image(systemName: "list.bullet")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .companionGlass(in: Circle())
                    .accessibilityLabel(localized("map.workspace.saved.list"))
                    .accessibilityIdentifier("map.workspace.saved.list")
                }
            }
        }
    }

    @ViewBuilder private var actionControls: some View {
        if let onAskSelected, let selected = viewModel.selectedExperience {
            Button { onAskSelected(selected) } label: {
                Label(localized("map.workspace.askSelected"), systemImage: "bubble.left")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .companionGlass(in: Capsule())
            .accessibilityIdentifier("map.workspace.askSelected")
        }
    }

    private func modeButton(_ mode: MapWorkspaceBrowseMode, key: String, compact: Bool) -> some View {
        let selected = viewModel.mapBrowseMode == mode
        let showsResults = mode == .nearby && selected && viewModel.messageResultIDs != nil
        return selectorButton(label: localized(showsResults ? "map.workspace.results" : key), selected: selected,
                              identifier: "map.workspace.mode.\(mode.rawValue)",
                              symbol: mode == .saved ? "heart" : "map", compact: compact, showsResults: showsResults) {
            browse(mode)
        }
    }

    func browse(_ mode: MapWorkspaceBrowseMode) {
        let reselected = mode == viewModel.mapBrowseMode
        let clearResults = reselected && mode == .nearby && viewModel.messageResultIDs != nil
        viewModel.setMapBrowseMode(mode)
        if clearResults { viewModel.searchThisArea() }
        // A mode change can restore exactly the same stop ID while a walk
        // occupies the panel. Make that selection visible even without an ID change.
        onBrowse?(reselected ? nil : viewModel.selectedExperience?.id)
    }

    private func selectorButton(label: String, selected: Bool, identifier: String,
                                symbol: String, compact: Bool, showsResults: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if compact {
                    Image(systemName: showsResults ? "xmark.circle" : symbol)
                        .font(.system(size: 17, weight: selected ? .semibold : .regular))
                } else {
                    Text(label).lineLimit(1)
                    if showsResults { Image(systemName: "xmark.circle").accessibilityHidden(true) }
                }
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .padding(.horizontal, compact ? 0 : 9)
            .frame(minWidth: 44, minHeight: 36)
            .foregroundStyle(selected ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
            .background(selected ? CompanionHomeStyle.accent : .clear, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .help(showsResults ? localized("map.workspace.results.clearHint") : label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(showsResults ? localized("map.workspace.results.clearHint") : "")
        .accessibilityIdentifier(identifier)
    }

    private var savedScopeMenu: some View {
        Menu {
            ForEach(MapWorkspaceFavoriteScope.allCases) { scope in
                Button {
                    viewModel.setMapFavoriteScope(scope)
                } label: {
                    if scope == viewModel.mapFavoriteScope {
                        Label(scopeLabel(scope), systemImage: "checkmark")
                    } else {
                        Text(scopeLabel(scope))
                    }
                }
            }
        } label: {
            Label(scopeLabel(viewModel.mapFavoriteScope), systemImage: "chevron.down")
                .font(.subheadline)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .companionGlass(in: Capsule())
        .accessibilityIdentifier("map.workspace.saved.scope")
    }

    private func scopeLabel(_ scope: MapWorkspaceFavoriteScope) -> String {
        localized(scope == .currentCity ? "map.workspace.saved.currentCity" : "map.workspace.saved.all")
    }

    private func localized(_ key: String) -> String {
        NSLocalizedString(key, comment: "Map workspace control")
    }
}
