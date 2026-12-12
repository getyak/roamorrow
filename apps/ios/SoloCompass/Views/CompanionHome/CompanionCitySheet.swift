import SwiftUI

@MainActor
struct CompanionCitySheet: View {
  @Bindable var model: MapViewModel
  var onSelectCity: (() -> Void)? = nil
  @Environment(\.dismiss) private var dismiss
  @State private var query = ""

  var body: some View {
    let cities = model.availableCities.filter {
      CompanionPlacePresentation.matchesCity(query: query, name: $0.name, code: $0.code)
    }
    NavigationStack {
      List {
        Section {
          ForEach(cities, id: \.code) { city in
            let selected = model.selectedCity.map { MapViewModel.cityCodeMatches(city.code, selected: $0) } ?? false
            Button {
              onSelectCity?()
              model.selectCity(city.code)
              dismiss()
            } label: {
              HStack(spacing: 12) {
                Image(systemName: selected ? "mappin.circle.fill" : "mappin.circle")
                  .font(.title2)
                  .foregroundStyle(selected ? CompanionHomeStyle.accent : CompanionHomeStyle.secondaryInk)
                  .accessibilityHidden(true)
                Text(CompanionPlacePresentation.cityName(code: city.code, fallback: city.name))
                  .font(.body.weight(selected ? .semibold : .regular))
                Spacer(minLength: 0)
                if selected {
                  Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .accessibilityHidden(true)
                }
              }
              .frame(minHeight: 44)
              .contentShape(Rectangle())
            }
            .foregroundStyle(CompanionHomeStyle.ink)
            .accessibilityIdentifier("companion.city.option.\(city.code)")
            .accessibilityAddTraits(selected ? .isSelected : [])
          }
        } footer: {
          if !cities.isEmpty {
            Text(companionMapText("companion.city.scope", "搜索已收录的城市。切换后地图移至该城市，你的原话和邀约草稿会保留。"))
          }
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .overlay {
        if cities.isEmpty {
          ContentUnavailableView.search(text: query.trimmingCharacters(in: .whitespacesAndNewlines))
        }
      }
      .safeAreaInset(edge: .top) {
        HStack(spacing: 10) {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(CompanionHomeStyle.secondaryInk).accessibilityHidden(true)
          TextField(companionMapText("companion.city.search", "搜索已收录城市"), text: $query)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .submitLabel(.search).accessibilityIdentifier("companion.city.search")
          if !query.isEmpty {
            Button {
              query = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(CompanionHomeStyle.secondaryInk)
            .accessibilityLabel(companionMapText("companion.city.clear", "清除搜索"))
          }
        }
        .frame(minHeight: 44).padding(.horizontal, 14)
        .background(
          Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14)
        )
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(CompanionHomeStyle.paper)
      }
      .navigationTitle(companionMapText("companion.city.title", "选择城市"))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(companionMapText("companion.common.cancel", "取消")) { dismiss() }
            .accessibilityIdentifier("companion.city.cancel")
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
  }
}
