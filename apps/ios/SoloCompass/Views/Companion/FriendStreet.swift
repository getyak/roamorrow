import SwiftUI

/// Only the two participants' explicit, fixed shop messages count. The street
/// has no second store and is reconstructed from this one DM's visible history.
struct FriendStreet {
    enum Shop: String, CaseIterable, Identifiable {
        case cafe, books, garden, bakery, music, art
        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .cafe: "cup.and.saucer.fill"
            case .books: "books.vertical.fill"
            case .garden: "leaf.fill"
            case .bakery: "birthday.cake.fill"
            case .music: "music.note"
            case .art: "paintpalette.fill"
            }
        }
        var name: String { FootprintText.text("street." + rawValue) }
        // A fixed vocabulary allows participants using different languages to
        // recognize the same shop, including after a language change.
        var message: String {
            switch self {
            case .cafe: "🏘 ☕️ 多坐一会儿 · Stay a little longer"
            case .books: "🏘 📚 再读一页 · One more page"
            case .garden: "🏘 🌿 绿意来信 · Green letters"
            case .bakery: "🏘 🥐 明早见 · See you tomorrow"
            case .music: "🏘 🎵 再听一首 · One more song"
            case .art: "🏘 🎨 画到日落 · Paint until sunset"
            }
        }
    }

    struct Chapter: Identifiable {
        let id: Date
        var mine: Shop?
        var theirs: Shop?
    }

    let mine: Shop?
    let theirs: Shop?
    let chapters: [Chapter]

    init?(conversation: Conversation, user: String, messages: [ChatMessage]) {
        guard conversation.type == .friendDirect, !user.isEmpty, user != "local",
              conversation.participantIds.count == 2, conversation.participantIds.contains(user),
              let friend = conversation.participantIds.first(where: { $0 != user && !$0.isEmpty }) else { return nil }
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .gmt
        var byWeek: [Date: Chapter] = [:]
        var mine: Shop?
        var theirs: Shop?
        let valid = messages.compactMap { message -> (Date, ChatMessage, Shop)? in
            guard message.conversationId == conversation.id, message.senderId == user || message.senderId == friend,
                  message.attachments?.isEmpty != false, message.body.hasPrefix("🏘 "),
                  let shop = Shop.allCases.first(where: { $0.message == message.body }),
                  let sent = CompanionEventTime.date(from: message.createdAt) else { return nil }
            return (sent, message, shop)
        }
        for (sent, message, shop) in valid.sorted(by: { $0.0 < $1.0 }) {
            guard let week = calendar.dateInterval(of: .weekOfYear, for: sent)?.start else { continue }
            if message.senderId == user {
                mine = shop
                byWeek[week, default: Chapter(id: week)].mine = shop
            } else {
                theirs = shop
                byWeek[week, default: Chapter(id: week)].theirs = shop
            }
        }
        self.mine = mine
        self.theirs = theirs
        chapters = byWeek.values.sorted { $0.id > $1.id }
    }
}

struct FriendStreetView: View {
    let conversation: Conversation
    let user: String
    let service: ChatService
    @State private var choice: FriendStreet.Shop?
    @State private var sending = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func t(_ key: String) -> String { FootprintText.text("street." + key) }
    var body: some View {
        NavigationStack {
            ScrollView {
                if let street = FriendStreet(conversation: conversation, user: user, messages: service.messages),
                   service.belongsTo(user) {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .bottom, spacing: 6) {
                            building(choice ?? street.mine, color: Color(red: 0.63, green: 0.28, blue: 0.16))
                            building(street.theirs, color: Color(red: 0.23, green: 0.36, blue: 0.43))
                        }
                        .padding(.horizontal, 12).padding(.top, 42).padding(.bottom, 26)
                        .background {
                            ZStack(alignment: .bottom) {
                                Color(red: 0.91, green: 0.90, blue: 0.80)
                                Circle().fill(Color(red: 0.95, green: 0.75, blue: 0.38))
                                    .frame(width: 50).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                    .padding(16)
                                Color(red: 0.77, green: 0.68, blue: 0.54).frame(height: 34)
                            }
                        }
                        .clipShape(.rect(cornerRadius: 22))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: choice)
                        Text(t("prompt")).font(.title3.weight(.semibold))
                        Text(t("privacy")).font(.subheadline).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132))], spacing: 10) {
                            ForEach(FriendStreet.Shop.allCases) { shop in
                                Button { choice = shop; failed = false } label: {
                                    Label(shop.name, systemImage: shop.symbol)
                                        .frame(maxWidth: .infinity, minHeight: 46)
                                        .background(FootprintStyle.accent.opacity(choice == shop ? 0.2 : 0.06),
                                                    in: .rect(cornerRadius: 14))
                                }.accessibilityAddTraits(choice == shop ? .isSelected : [])
                            }
                        }
                        if let choice {
                            Text(choice.message).font(.callout)
                            Button {
                                sending = true
                                Task {
                                    defer { sending = false }
                                    guard service.belongsTo(user) else { failed = true; return }
                                    let outcome = await service.send(choice.message)
                                    if outcome == .sent { self.choice = nil }
                                    else { failed = true }
                                }
                            } label: {
                                Label(t("send"), systemImage: "paperplane").frame(maxWidth: .infinity, minHeight: 34)
                            }.buttonStyle(.borderedProminent).disabled(sending || service.isSending)
                        }
                        if failed { Text(t("failed")).foregroundStyle(.secondary) }
                        ForEach(street.chapters) { week in
                            Divider()
                            VStack(alignment: .leading, spacing: 6) {
                                Text(week.id, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
                                Text([week.mine?.name, week.theirs?.name].compactMap { $0 }.joined(separator: " × "))
                                    .font(.headline)
                            }
                        }
                    }.padding(20)
                } else {
                    Text(t("unavailable")).padding()
                }
            }
            .navigationTitle(t("title")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("common.done", comment: "")) { dismiss() }
                }
            }
        }
        .tint(FootprintStyle.accent)
    }

    private func building(_ shop: FriendStreet.Shop?, color: Color) -> some View {
        VStack(spacing: 0) {
            UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18).fill(color).frame(height: 18)
            Text(shop?.name ?? t("waiting")).font(.system(.callout, design: .serif, weight: .bold))
                .foregroundStyle(color).multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 46)
            HStack(spacing: 0) {
                ForEach(0..<11, id: \.self) { i in
                    Rectangle().fill(i.isMultiple(of: 2) ? color : Color.white)
                }
            }.frame(height: 14)
            HStack(spacing: 6) {
                Image(systemName: shop?.symbol ?? "ellipsis")
                    .font(.title2).foregroundStyle(Color(red: 0.96, green: 0.81, blue: 0.51))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Color(red: 0.14, green: 0.29, blue: 0.24))
                Rectangle().fill(color).frame(width: 28, height: 62)
                    .overlay(Circle().fill(.white).frame(width: 4).padding(4), alignment: .trailing)
            }.padding(.horizontal, 8)
        }
        .background(Color(red: 1, green: 0.93, blue: 0.78))
        .accessibilityElement(children: .combine)
    }
}
