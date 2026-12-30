import SwiftUI

@MainActor
struct CompanionInviteCard: View {
    let invite: CompanionHomeInvite
    let edit: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(invite.status == .draft
                         ? companionText("companion.invite.draft", "邀约草稿 · 尚未发送")
                         : companionText("companion.invite.confirmed", "已确认的邀约"))
                        .companionMetadata(weight: .medium).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    Text(invite.placeName)
                        .font(.system(.title3, design: .serif, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize {
                    Image("JourneyLetter").resizable().scaledToFit().frame(width: 62)
                        .accessibilityHidden(true)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(invite.date, format: .dateTime.year().month().day().weekday().hour().minute())
                    .font(.subheadline.weight(.medium))
                Text(String(format: companionText("companion.invite.duration", "%d 分钟 · %@"), invite.durationMinutes,
                            timeZone.localizedName(for: .generic, locale: locale) ?? timeZone.identifier))
                    .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            if !invite.people.isEmpty {
                Label(invite.people.map(\.name).joined(separator: "、"), systemImage: "person.2")
                    .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            if !invite.note.isEmpty {
                Text(invite.note).font(.body).lineSpacing(3).textSelection(.enabled)
            }
            if invite.createdAt == nil {
                Text(companionText("companion.invite.legacy", "较早保存 · 创建时间未记录"))
                    .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            Divider()
            let actions = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 16))
            actions {
                if invite.status == .draft {
                    Button(action: edit) {
                        Label(companionText("companion.invite.edit", "修改草稿"), systemImage: "pencil")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("companion.invite.edit.\(invite.id)")
                }
                ShareLink(item: invite.shareText(timeZone: timeZone, locale: locale)) {
                    Label(invite.status == .draft
                          ? companionText("companion.invite.share", "分享这份草稿")
                          : companionText("companion.invite.shareConfirmed", "分享邀约"), systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("companion.invite.share.\(invite.id)")
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            .foregroundStyle(CompanionHomeStyle.accent)
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
        .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(CompanionHomeStyle.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion.invite.\(invite.id)")
    }
}

extension CompanionHomeInvite {
    func shareText(timeZone: TimeZone, locale: Locale) -> String {
        let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone)
        let duration = String(format: companionText("companion.invite.durationOnly", "%d 分钟"), durationMinutes)
        return [placeName, "\(date.formatted(format)) (\(timeZone.identifier))", duration, note]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

@MainActor
struct CompanionInviteFields: View {
    @Binding var date: Date
    @Binding var duration: Int
    @Binding var note: String
    let people: [CompanionHomePerson]
    let initialDuration: Int
    @Binding var choosingPeople: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale

    static func durations(including initial: Int) -> [Int] {
        Array(Set([30, 60, 90, 120, initial].filter { $0 > 0 })).sorted()
    }

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        Button { choosingPeople = true } label: {
            layout {
                Label(companionMapText("companion.place.people", "和谁一起"), systemImage: "person.2")
                if !stacked { Spacer(minLength: 0) }
                HStack {
                    Text(people.isEmpty ? companionMapText("companion.people.solo", "这次自己走")
                        : people.map(\.name).joined(separator: "、"))
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .multilineTextAlignment(stacked ? .leading : .trailing)
                    Image(systemName: "chevron.right").companionMetadata().accessibilityHidden(true)
                }
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("companion.place.people")
        let when = companionMapText("companion.place.date", "出发时间")
        ViewThatFits(in: .horizontal) {
            DatePicker(when, selection: $date).fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                Text(when)
                DatePicker(when, selection: $date, displayedComponents: .date).labelsHidden()
                DatePicker(when, selection: $date, displayedComponents: .hourAndMinute).labelsHidden()
            }
        }
        layout {
            Text(companionMapText("companion.place.timeZone", "时区"))
            if !stacked { Spacer(minLength: 0) }
            Text(timeZone.localizedName(for: .generic, locale: locale) ?? timeZone.identifier)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .companionMetadata()
        let durationLabel = companionMapText("companion.place.duration", "预计停留")
        layout {
            Text(durationLabel)
            if !stacked { Spacer(minLength: 0) }
            Picker(durationLabel, selection: $duration) {
                ForEach(Self.durations(including: initialDuration), id: \.self) { minutes in
                    Text(String(format: companionText("companion.invite.durationOnly", "%d 分钟"), minutes)).tag(minutes)
                }
            }
            .labelsHidden().pickerStyle(.menu).fixedSize().frame(minHeight: 44)
        }
        TextField(companionMapText("companion.place.note", "想一起做什么"), text: $note, axis: .vertical)
            .lineLimit(2...5).padding(12)
            .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 12))
            .accessibilityIdentifier("companion.place.inviteNote")
        if date <= Date() {
            Label(companionMapText("companion.place.past", "这个时间已经过去，请手动修改后再保存。"),
                  systemImage: "clock.badge.exclamationmark")
                .foregroundStyle(CompanionHomeStyle.issue).companionMetadata()
        }
    }
}

@MainActor
struct CompanionInviteEditor: View {
    let store: CompanionHomeStore
    let original: CompanionHomeInvite
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CompanionHomeInvite
    @State private var choosingPeople = false
    @State private var confirmingDiscard = false
    @State private var saving = false
    @State private var saveFailed = false

    init(store: CompanionHomeStore, invite: CompanionHomeInvite) {
        self.store = store
        original = invite
        _draft = State(initialValue: invite)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(draft.placeName).font(.system(.title2, design: .serif, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    CompanionInviteFields(date: $draft.date, duration: $draft.durationMinutes, note: $draft.note,
                        people: draft.people, initialDuration: original.durationMinutes, choosingPeople: $choosingPeople)
                    Text(companionMapText("companion.place.unsent", "草稿仅保存在本机，尚未发送，对方尚未确认。选择同行人不会共享任何位置。"))
                        .companionMetadata().foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                .foregroundStyle(CompanionHomeStyle.ink)
                .padding(20).frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
                .disabled(saving)
            }
            .background(CompanionHomeStyle.paper)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(companionText("companion.invite.edit", "修改草稿"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $choosingPeople) {
                CompanionPeopleSheet(store: store, isEmbedded: true, initialPeople: draft.people,
                                     draftOnly: true) { draft.people = $0 }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(companionText("companion.common.cancel", "取消")) {
                        if draft == original { dismiss() } else { confirmingDiscard = true }
                    }
                    .disabled(saving)
                    .accessibilityIdentifier("companion.invite.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(companionText("companion.invite.save", "保存")) { save() }
                        .disabled(draft == original || saving || draft.date <= Date())
                        .accessibilityIdentifier("companion.invite.save")
                }
            }
            .confirmationDialog(companionMapText("companion.place.unsavedTitle", "邀约还有未保存的修改"),
                                isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button(companionMapText("companion.place.discard", "放弃本次修改"), role: .destructive) { dismiss() }
                Button(companionMapText("companion.common.cancel", "取消"), role: .cancel) {}
            }
            .alert(companionText("companion.invite.saveFailed", "未能保存，请检查草稿和时间后重试。"), isPresented: $saveFailed) {
                Button(companionMapText("companion.common.done", "完成"), role: .cancel) {}
            }
        }
        .tint(CompanionHomeStyle.accent)
        .interactiveDismissDisabled(draft != original || saving)
    }

    private func save() {
        guard !saving, draft != original else { return }
        saving = true
        Task {
            let saved = await store.saveInvite(draft, replacing: original)
            saving = false
            if saved { dismiss() } else { saveFailed = true }
        }
    }
}
