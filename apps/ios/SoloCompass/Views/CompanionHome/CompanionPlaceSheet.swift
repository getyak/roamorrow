import CoreLocation
import SwiftUI

@MainActor
struct CompanionPlaceSheet: View {
  let experience: Experience
  let store: CompanionHomeStore
  var onInviteSaved: (() -> Void)? = nil
  var distance: String?
  @Environment(ExperienceService.self) private var experiences
  @State private var favoriteFailed = false
  @Environment(UserPreferences.self) private var preferences
  @Environment(\.dismiss) private var dismiss
  @State private var detent: PresentationDetent = .large
  @State private var date = Date().addingTimeInterval(3600)
  @State private var duration = 60
  @State private var note = ""
  @State private var inviteID = UUID()
  @State private var saved = false
  @State private var saving = false
  @State private var choosingPeople = false
  @State private var didRestore = false
  @State private var originalDraft: CompanionHomeInvite?
  @State private var localPeople: [CompanionHomePerson] = []
  @State private var showingCloseOptions = false
  @State private var invitationExpanded = false
  @State private var launchingDirections = false
  @State private var sourcesExpanded = false
  @State private var originalExpanded = false

  private var chinese: Bool {
    LanguageService.shared.effectiveLocale.language.languageCode?.identifier == "zh"
  }
  private var summary: String {
    CompanionPlacePresentation.summary(experience.oneLiner, chinese: chinese)
  }

  private var selectedPeople: [CompanionHomePerson] {
    localPeople
  }

  private var hasEdited: Bool {
    guard let originalDraft else { return false }
    return makeDraft() != originalDraft
  }

  var body: some View {
    placeContent
      .presentationDetents([.medium, .large], selection: $detent)
      .presentationDragIndicator(.visible)
      .onAppear {
        guard !didRestore else { return }
        restoreDraft()
        didRestore = true
      }
      .interactiveDismissDisabled(hasEdited || saving)
      .alert(companionMapText("companion.place.saveFailed", "暂时无法收藏，请重试"), isPresented: $favoriteFailed) {
        Button(companionMapText("companion.common.done", "完成"), role: .cancel) {}
      }
      .confirmationDialog(
        companionMapText("companion.place.unsavedTitle", "邀约还有未保存的修改"),
        isPresented: $showingCloseOptions, titleVisibility: .visible
      ) {
        Button(companionMapText("companion.place.save", "保存邀约草稿")) {
          Task { if await saveDraft() { onInviteSaved?(); dismiss() } }
        }
        Button(companionMapText("companion.place.discard", "放弃本次修改"), role: .destructive) { dismiss() }
        Button(companionMapText("companion.common.cancel", "取消"), role: .cancel) {}
      }

  }

  private var placeContent: some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          placeOverview
          if navigationCoordinate != nil { directions }
          hero
          placeFacts
          DisclosureGroup(isExpanded: $invitationExpanded) {
            VStack(alignment: .leading, spacing: 18) {
              Button {
                choosingPeople = true
              } label: {
                HStack {
                  Label(companionMapText("companion.place.people", "和谁一起"), systemImage: "person.2")
                  Spacer()
                  Text(
                    selectedPeople.isEmpty
                      ? companionMapText("companion.people.solo", "这次自己走")
                      : selectedPeople.map(\.name).joined(separator: "、")
                  )
                  .foregroundStyle(CompanionHomeStyle.secondaryInk).multilineTextAlignment(.trailing)
                  Image(systemName: "chevron.right").companionMetadata()
                }.frame(minHeight: 44)
              }.foregroundStyle(.primary).accessibilityIdentifier("companion.place.people")
              DatePicker(companionMapText("companion.place.date", "出发时间"), selection: $date)
                .onChange(of: date) { _, _ in
                  saved = false
                }
              LabeledContent(
                companionMapText("companion.place.timeZone", "时区"),
                value: TimeZone.current.identifier
              )
              .companionMetadata()
              Picker(companionMapText("companion.place.duration", "预计停留"), selection: $duration) {
                ForEach([30, 60, 90, 120], id: \.self) { minutes in
                  Text("\(minutes) " + companionMapText("companion.place.minutes", "分钟")).tag(
                    minutes)
                }
              }.onChange(of: duration) { _, _ in
                saved = false
              }
              TextField(
                companionMapText("companion.place.note", "想一起做什么"), text: $note, axis: .vertical
              )
              .padding(12)
              .background(CompanionHomeStyle.composerSurface, in: RoundedRectangle(cornerRadius: 12))
              .accessibilityIdentifier("companion.place.inviteNote")
              .lineLimit(2...5).onChange(of: note) { _, _ in
                saved = false
              }
              if date <= Date() {
                Label(
                  companionMapText("companion.place.past", "这个时间已经过去，请手动修改后再保存。"),
                  systemImage: "clock.badge.exclamationmark"
                )
                .foregroundStyle(CompanionHomeStyle.issue).companionMetadata()
              }
              Button {
                Task {
                  if await saveDraft() {
                    onInviteSaved?()
                    dismiss()
                  }
                }
              } label: {
                HStack {
                  if saving { ProgressView() }
                  Text(
                    saved
                      ? companionMapText("companion.place.saved", "已保存 · 未发送")
                      : companionMapText("companion.place.save", "保存邀约草稿"))
                }.frame(maxWidth: .infinity, minHeight: 44)
              }
              .buttonStyle(.borderedProminent).tint(CompanionHomeStyle.accent)
              .disabled(saving || date <= Date())
              .accessibilityIdentifier("companion.place.saveInvite")
              if let error = store.errorMessage {
                Text(error).companionMetadata().foregroundStyle(.red)
              }
              Text(
                companionMapText("companion.place.unsent", "草稿仅保存在本机，尚未发送，对方尚未确认。选择同行人不会共享任何位置。")
              )
              .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
              if hasEdited {
                Text(companionMapText("companion.place.unsavedHint", "修改尚未保存。请保存草稿，或点完成选择放弃修改。"))
                  .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
              }
            }.padding(.top, 18)
          } label: {
            Label(companionMapText("companion.place.invite", "约一次同行"), systemImage: "person.2")
              .font(.headline).foregroundStyle(CompanionHomeStyle.ink)
              .frame(minHeight: 44)
              .accessibilityIdentifier("companion.place.invite")
          }
          Divider()
          originalMaterial
          DisclosureGroup(isExpanded: $sourcesExpanded) {
            VStack(alignment: .leading, spacing: 14) {
              Text(
                companionMapText(
                  "companion.place.notLiveVerified", "来源记录不等于本次实时核验；营业安排、收费和设施请向地点确认。")
              )
              .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
              if experience.sources.isEmpty {
                Text(companionMapText("companion.place.noSource", "暂无可核实来源，请在出发前确认。"))
              }
              ForEach(Array(experience.sources.enumerated()), id: \.offset) { _, source in
                VStack(alignment: .leading, spacing: 4) {
                  if let url = CompanionPlacePresentation.sourceURL(source) {
                    Link(destination: url) {
                      Label(CompanionPlacePresentation.sourceName(source), systemImage: "arrow.up.right.square")
                        .frame(minHeight: 44, alignment: .leading)
                    }
                  } else {
                    Text(CompanionPlacePresentation.sourceName(source))
                  }
                  LabeledContent(companionMapText("companion.place.recordDate", "资料标注日期")) {
                    Text(source.verifiedAt, format: .dateTime.year().month().day())
                  }
                  .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
              }
              if !experience.confidence.reason.isEmpty,
                !chinese || CompanionPlacePresentation.isChinese(experience.confidence.reason) {
                Text(experience.confidence.reason).companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
              }
            }.padding(.top, 12)
          } label: {
            Label(
              companionMapText("companion.place.sources", "来源与核实"), systemImage: "text.book.closed"
            )
            .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
            .frame(minHeight: 44)
          }
        }
        .frame(maxWidth: 620, alignment: .leading)
        .padding(.horizontal, 20).padding(.vertical, CompanionHomeStyle.inset)
        .frame(maxWidth: .infinity)
      }
      .background(CompanionHomeStyle.paper)
      .scrollDismissesKeyboard(.interactively)
      .tint(CompanionHomeStyle.accent)
      .navigationDestination(isPresented: $choosingPeople) {
        CompanionPeopleSheet(store: store, isEmbedded: true, initialPeople: localPeople) { people in
          localPeople = people
          saved = false
        }
      }
      .navigationTitle(companionMapText("companion.panel.detail", "查看地点")).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(companionMapText("companion.common.done", "完成")) {
            guard hasEdited else { dismiss(); return }
            showingCloseOptions = true
          }
          .disabled(saving)
          .accessibilityIdentifier("companion.place.close")
        }
        ToolbarItem(placement: .topBarLeading) {
          Button {
            guard experiences.togglePlaceFavorite(experience, in: preferences) else {
              favoriteFailed = true
              return
            }
            Haptics.selection()
          } label: {
            Image(systemName: preferences.favoritedExperiences.contains(experience.id) ? "heart.fill" : "heart")
              .foregroundStyle(preferences.favoritedExperiences.contains(experience.id)
                ? CompanionHomeStyle.reactionHeart : CompanionHomeStyle.ink)
              .frame(minWidth: 44, minHeight: 44)
          }
          .accessibilityLabel(
            preferences.favoritedExperiences.contains(experience.id)
              ? companionMapText("companion.place.unsave", "取消收藏")
              : companionMapText("companion.place.favorite", "收藏地点")
          )
          .accessibilityAddTraits(preferences.favoritedExperiences.contains(experience.id) ? .isSelected : [])
          .accessibilityIdentifier("companion.place.favorite")
        }
      }
    }
  }

  private var placeOverview: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(experience.category.localizedTitle, systemImage: experience.category.symbol)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(CompanionHomeStyle.accent)
      Text(experience.shortName)
        .font(.system(.title, design: .serif).weight(.semibold))
        .foregroundStyle(CompanionHomeStyle.ink)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
        .textSelection(.enabled)
      if let distance {
        Label(distance, systemImage: "location")
          .companionMetadata()
          .foregroundStyle(CompanionHomeStyle.secondaryInk)
      }
      let text = (experience.isUserCreated ? experience.oneLiner : summary).trimmingCharacters(in: .whitespacesAndNewlines)
      if !experience.oneLiner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !text.isEmpty, text != experience.shortName
      {
        Text(text)
          .font(.body).lineSpacing(3)
          .foregroundStyle(CompanionHomeStyle.ink)
          .fixedSize(horizontal: false, vertical: true)
      }
      Text(companionMapText("companion.place.sourceUnverified", "收录资料 · 出发前请核实"))
        .font(.footnote)
        .foregroundStyle(CompanionHomeStyle.secondaryInk)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var directions: some View {
    Button(action: openDirections) {
      HStack(spacing: 8) {
        if launchingDirections { ProgressView().tint(CompanionHomeStyle.paper) }
        Label(
          companionMapText("companion.place.directions", "步行导航"),
          systemImage: "arrow.triangle.turn.up.right.diamond"
        )
      }
      .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(CompanionPlaceNavigationButtonStyle(isPrimary: !invitationExpanded))
    .disabled(navigationCoordinate == nil || launchingDirections)
    .accessibilityIdentifier("companion.place.directions")
  }

  @ViewBuilder private var placeFacts: some View {
    let location = experience.location
    let facts = CompanionPlacePresentation.Facts(address: location.addressHint, hours: location.openingHours,
                                                 priceLevel: location.priceLevel, website: location.website)
    if !facts.isEmpty {
      VStack(alignment: .leading, spacing: 12) {
        if let address = facts.address {
          LabeledContent(companionMapText("companion.place.addressOriginal", "地址（保留原文便于导航）"), value: address)
            .textSelection(.enabled)
        }
        if let hours = facts.hours {
          LabeledContent(companionMapText("companion.place.hours", "营业时间（资料标注）"), value: hours)
        }
        if let price = facts.priceLevel {
          LabeledContent(companionMapText("companion.place.price", "价格档位（资料标注）"), value: "\(price.formatted())/4")
        }
        if let url = facts.website {
          Link(companionMapText("companion.place.website", "查看地点网站"), destination: url)
            .frame(minHeight: 44)
        }
      }
      .font(.subheadline)
      .foregroundStyle(CompanionHomeStyle.secondaryInk)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("companion.place.facts")
      Divider()
    }
  }

  /// Original material is one tap away, including untranslated details.
  @ViewBuilder private var originalMaterial: some View {
    let original = [experience.title, experience.oneLiner, experience.whyItMatters]
      + experience.howTo.map(\.text) + experience.realInconveniences.map(\.text)
    let displayed = experience.isUserCreated ? experience.oneLiner : summary
    let lines = original.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && $0 != experience.shortName && $0 != displayed }
    if !lines.isEmpty {
      DisclosureGroup(isExpanded: $originalExpanded) {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
            Text(line).fixedSize(horizontal: false, vertical: true)
          }
        }
        .font(.subheadline)
        .foregroundStyle(CompanionHomeStyle.ink)
        .textSelection(.enabled)
        .padding(.top, 8)
      } label: {
        Label(companionMapText("companion.place.original", "查看资料原文"), systemImage: "doc.text")
          .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
          .frame(minHeight: 44)
      }
      .accessibilityIdentifier("companion.place.original")
    }
  }

  @ViewBuilder
  private var hero: some View {
    if experience.isUserCreated, let raw = experience.location.photoUrls?.first,
      let url = URL(string: raw), url.isFileURL, let image = UIImage(contentsOfFile: url.path)
    {
      VStack(alignment: .leading, spacing: 7) {
        Image(uiImage: image).resizable().scaledToFill()
          .frame(maxWidth: .infinity).frame(height: 210).clipped()
          .clipShape(RoundedRectangle(cornerRadius: 22)).accessibilityHidden(true)
        Text(companionMapText("companion.place.userPhoto", "用户添加的照片 · 拍摄地点未核实"))
          .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
      }
    } else if let raw = experience.location.photoUrls?.first,
      let url = URL(string: raw), ["https", "http"].contains(url.scheme ?? ""),
      !isAtmospherePhoto(url)
    {
      AsyncImage(url: url) { phase in
        switch phase {
        case .success(let image):
          VStack(alignment: .leading, spacing: 7) {
            image.resizable().scaledToFill()
              .frame(maxWidth: .infinity).frame(height: 210).clipped()
              .clipShape(RoundedRectangle(cornerRadius: 22))
              .accessibilityHidden(true)
            Text(photoCredit(url)).font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
          }
        default:
          EmptyView()
        }
      }
    }
  }

  private func isAtmospherePhoto(_ url: URL) -> Bool {
    let host = url.host?.lowercased() ?? ""
    return host == "unsplash.com" || host.hasSuffix(".unsplash.com")
  }

  private func photoCredit(_ url: URL) -> String {
    let host = url.host?.lowercased() ?? ""
    if host == "unsplash.com" || host.hasSuffix(".unsplash.com") {
      return companionMapText("companion.place.photoAtmosphere", "氛围参考 · Unsplash")
    }
    return companionMapText("companion.place.photoReference", "资料配图 · 拍摄地点未核实")
  }

  private var navigationCoordinate: CLLocationCoordinate2D? {
    guard let coordinate = experience.coordinate, NavigationLauncher.isValidDestination(coordinate) else { return nil }
    return coordinate
  }

  private func openDirections() {
    guard !launchingDirections, let coordinate = navigationCoordinate else { return }
    let name = experience.location.placeNameLocal.flatMap { $0.isEmpty ? nil : $0 } ?? experience.shortName
    launchingDirections = true
    Task {
      defer { launchingDirections = false }
      await NavigationLauncher.openWalkingDirections(to: coordinate, name: name)
    }
  }

  private func restoreDraft() {
    if let draft = store.invites.last(where: { $0.placeID == experience.id && $0.status == .draft }) {
      inviteID = draft.id
      date = draft.date
      duration = draft.durationMinutes
      note = draft.note
      localPeople = draft.people
    } else {
      localPeople = store.people.filter { store.selectedPeopleIDs.contains($0.id) }
    }
    originalDraft = makeDraft()
  }

  private func makeDraft() -> CompanionHomeInvite {
    CompanionHomeInvite(
      id: inviteID, placeID: experience.id,
      placeName: experience.shortName, date: date, durationMinutes: duration,
      people: selectedPeople, note: note, status: .draft)
  }

  @discardableResult
  private func saveDraft() async -> Bool {
    guard !saving else { return false }
    guard date > Date() else { invitationExpanded = true; return false }
    saving = true
    store.clearError()
    saved = await store.saveInvite(makeDraft())
    saving = false
    if saved { originalDraft = makeDraft() }
    else { invitationExpanded = true }
    return saved
  }
}

private struct CompanionPlaceNavigationButtonStyle: ButtonStyle {
  let isPrimary: Bool
  @Environment(\.isEnabled) private var isEnabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.body.weight(.medium))
      .foregroundStyle(isPrimary ? CompanionHomeStyle.paper : CompanionHomeStyle.ink)
      .padding(.horizontal, 16).padding(.vertical, 4)
      .background(
        isPrimary ? CompanionHomeStyle.ink : CompanionHomeStyle.accent.opacity(0.08),
        in: RoundedRectangle(cornerRadius: 16)
      )
      .opacity(!isEnabled ? 0.55 : configuration.isPressed ? 0.72 : 1)
  }
}
