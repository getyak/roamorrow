import SwiftUI

struct FootprintFilmAdjustSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Bindable var model: FootprintFilmViewModel

    var body: some View {
        let items = model.adjustItems()
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if items.visible.isEmpty && items.hidden.isEmpty {
                        Text(model.copy.text("empty"))
                            .font(.system(.body, design: .serif))
                            .foregroundStyle(CompanionHomeStyle.ink)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 30)
                    } else {
                        if !items.visible.isEmpty {
                            Text(model.copy.text("adjust.clips"))
                                .font(.system(.headline, design: .serif))
                                .foregroundStyle(CompanionHomeStyle.ink)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(items.visible) { item in
                                visibleRow(item)
                            }
                        }
                        if !items.hidden.isEmpty {
                            Text(model.copy.text("adjust.hiddenSection"))
                                .font(.system(.headline, design: .serif))
                                .foregroundStyle(CompanionHomeStyle.ink)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.top, 4)
                            ForEach(items.hidden) { item in
                                hiddenRow(item)
                            }
                        }
                        Text(model.copy.text("adjust.hiddenNote"))
                            .font(.footnote)
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .background(CompanionHomeStyle.paper.ignoresSafeArea())
            .navigationTitle(model.copy.text("adjust.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(CompanionHomeStyle.paper, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.copy.text("undo")) { model.undo() }
                        .disabled(!model.canUndo)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("footprints.film.adjust.undo")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(model.copy.text("done")) { dismiss() }
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("footprints.film.adjust.done")
                }
            }
        }
        .tint(CompanionHomeStyle.accent)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task(id: model.planRevision) { await model.loadThumbnails() }
        .onChange(of: model.phase) { _, phase in
            if phase != .ready { dismiss() }
        }
    }

    private func visibleRow(_ item: FootprintFilmViewModel.AdjustItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Button {
                    if let index = item.shotIndex {
                        model.jumpToShot(index)
                        dismiss()
                    }
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        thumbnail(item)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(CompanionHomeStyle.ink)
                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(jumpLabel(item)))
                .accessibilityIdentifier("footprints.film.adjust.clip.\(item.token)")
                Spacer(minLength: 2)
                Button { model.toggleFocus(token: item.token) } label: {
                    Image(systemName: item.isFocus ? "star.fill" : "star")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(item.isFocus ? Color(red: 0.78, green: 0.50, blue: 0.10) : CompanionHomeStyle.secondaryInk)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(model.copy.text(item.isFocus ? "adjust.unfocus" : "adjust.focus")))
                .accessibilityAddTraits(item.isFocus ? .isSelected : [])
                .accessibilityIdentifier("footprints.film.adjust.focus.\(item.token)")
                Button { model.setHidden(true, token: item.token) } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(model.copy.text("adjust.hide")))
                .accessibilityIdentifier("footprints.film.adjust.hide.\(item.token)")
            }
            if item.allowedActions.count > 1 {
                Menu {
                    ForEach(item.allowedActions, id: \.self) { action in
                        Button {
                            model.setAction(action, token: item.token)
                        } label: {
                            if action == item.action {
                                Label(model.copy.text(action.captionKey), systemImage: "checkmark")
                            } else {
                                Text(model.copy.text(action.captionKey))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                        Text("\(model.copy.text("adjust.action")) · \(model.copy.text(item.action.captionKey))")
                            .font(.footnote.weight(.medium))
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 36)
                    .background(CompanionHomeStyle.incoming, in: Capsule())
                    .contentShape(Capsule())
                }
                .accessibilityLabel(Text("\(model.copy.text("adjust.action")): \(model.copy.text(item.action.captionKey))"))
                .accessibilityIdentifier("footprints.film.adjust.action.\(item.token)")
            }
        }
        .padding(10)
        .background(CompanionHomeStyle.desktopComposerSurface, in: .rect(cornerRadius: 15))
        .overlay {
            RoundedRectangle(cornerRadius: 15)
                .stroke(item.isFocus ? CompanionHomeStyle.accent.opacity(0.55) : CompanionHomeStyle.line,
                        lineWidth: item.isFocus ? 1.5 : 1)
        }
    }

    private func hiddenRow(_ item: FootprintFilmViewModel.AdjustItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .frame(width: 30, height: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                if let detail = item.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk.opacity(0.8))
                }
            }
            Spacer(minLength: 4)
            Button(model.copy.text("adjust.show")) { model.setHidden(false, token: item.token) }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .frame(minHeight: 44)
                .accessibilityIdentifier("footprints.film.adjust.show.\(item.token)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(CompanionHomeStyle.incoming.opacity(0.55), in: .rect(cornerRadius: 13))
    }

    @ViewBuilder
    private func thumbnail(_ item: FootprintFilmViewModel.AdjustItem) -> some View {
        let width: CGFloat = 54
        let height: CGFloat = 96
        if let shotIndex = item.shotIndex, let image = model.thumbnails[shotIndex] {
            Image(decorative: image, scale: 1, orientation: .up)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: width, height: height)
                .clipShape(.rect(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.black.opacity(0.08), lineWidth: 1))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.04, green: 0.16, blue: 0.17))
                ProgressView().tint(.white).controlSize(.small)
            }
            .frame(width: width, height: height)
            .accessibilityHidden(true)
        }
    }

    private func jumpLabel(_ item: FootprintFilmViewModel.AdjustItem) -> String {
        var parts = [item.title]
        if let detail = item.detail, !detail.isEmpty { parts.append(detail) }
        return parts.joined(separator: "，")
    }
}
