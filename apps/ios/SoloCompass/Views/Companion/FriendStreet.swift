import SwiftUI

/// One explicit exchange carries the sender's sign and random per-street IDs.
/// It never exports the other storefront, location, dates or journal identity.
struct FriendStreet: Codable, Identifiable, Equatable, Sendable {
    enum Shop: String, Codable, CaseIterable, Identifiable, Sendable {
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
    }

    struct Card: Equatable, Sendable {
        let street: UUID
        let sender: UUID
        let sequence: Int
        let shop: Shop
        let invitation: Bool

        var url: URL? {
            let mode = invitation ? "invite" : "reply"
            return URL(string: "solocompass://street/v1/\(street)/\(sender)/\(sequence)/\(shop.rawValue)/\(mode)")
        }

        static func parse(_ url: URL) -> Self? {
            guard url.absoluteString.utf8.count <= 160, url.scheme == "solocompass", url.host == "street",
                  url.user == nil, url.password == nil, url.port == nil, url.fragment == nil, url.query == nil else { return nil }
            let parts = url.pathComponents
            guard parts.count == 7, parts[1] == "v1", let id = UUID(uuidString: parts[2]),
                  let sender = UUID(uuidString: parts[3]), sender != id, let sequence = Int(parts[4]),
                  (1...1_000_000).contains(sequence), let shop = Shop(rawValue: parts[5]),
                  ["invite", "reply"].contains(parts[6]) else { return nil }
            return Card(street: id, sender: sender, sequence: sequence, shop: shop, invitation: parts[6] == "invite")
        }
    }

    struct Chapter: Codable, Identifiable, Equatable, Sendable {
        let id: Date
        var mine: Shop?
        var theirs: Shop?
    }

    let id: UUID
    private let localID: UUID
    private var peerID: UUID?
    private var sequence = 0
    private var received = 0
    private(set) var mine: Shop?
    private(set) var theirs: Shop?
    private(set) var chapters: [Chapter] = []

    init(id: UUID = UUID()) { self.id = id; localID = UUID() }

    var outgoing: Card? {
        guard let mine else { return nil }
        return Card(street: id, sender: localID, sequence: sequence, shop: mine, invitation: peerID == nil)
    }

    mutating func choose(_ shop: Shop, now: Date) {
        mine = shop
        sequence += 1
        record(now)
    }

    mutating func accept(_ card: Card, now: Date) -> Bool {
        guard card.street == id, card.sender != localID, card.sequence > received,
              peerID == nil || peerID == card.sender,
              peerID != nil || card.invitation == (mine == nil) else { return false }
        peerID = card.sender
        received = card.sequence
        theirs = card.shop
        record(now)
        return true
    }

    private mutating func record(_ now: Date) {
        let start = Calendar.current.dateInterval(of: .weekOfYear, for: now)?.start ?? now
        let chapter = Chapter(id: start, mine: mine, theirs: theirs)
        chapters.removeAll { $0.id == start }
        chapters.insert(chapter, at: 0)
    }
}

struct FriendStreetView: View {
    let incoming: FriendStreet.Card?
    @State private var streets: [FriendStreet] = []
    @State private var current: UUID?
    @State private var choice: FriendStreet.Shop?
    @State private var pasted = ""
    @State private var error: String?
    @State private var journal: FootprintJournalIdentity?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var recorder: FootprintRecorder { .shared }
    private var active: FriendStreet? { streets.first { $0.id == current } }
    private var offered: FriendStreet.Card? {
        guard let url = URL(string: pasted.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return FriendStreet.Card.parse(url)
    }
    private func t(_ key: String) -> String { FootprintText.text("street." + key) }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let journal, journal == recorder.journalIdentity {
                    VStack(alignment: .leading, spacing: 18) {
                        if !streets.isEmpty {
                            Menu {
                                ForEach(streets) { street in
                                    Button(title(street)) { current = street.id; choice = nil }
                                }
                                Button(t("new")) { current = nil; choice = nil }
                            } label: {
                                Label(active.map(title) ?? t("new"), systemImage: "chevron.up.chevron.down")
                            }
                        }
                        scene
                        if !pasted.isEmpty {
                            if let offered {
                                Text(t("received") + " · " + offered.shop.name).font(.headline)
                                Text(t("trust")).font(.footnote).foregroundStyle(.secondary)
                                Button(t("accept")) { receive(offered) }.buttonStyle(.borderedProminent)
                            } else { Text(t("invalid")).foregroundStyle(.secondary) }
                            Button(NSLocalizedString("common.cancel", comment: "")) { pasted = ""; error = nil }
                        } else {
                            picker
                            if let card = active?.outgoing, let url = card.url, choice == nil {
                                ShareLink(item: url.absoluteString) {
                                    Label(t("send") + " · " + card.shop.name, systemImage: "square.and.arrow.up")
                                        .frame(maxWidth: .infinity, minHeight: 36)
                                }.buttonStyle(.borderedProminent)
                                Text(t("trust")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        TextField(t("paste"), text: $pasted).textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("street.invitation")
                        if let error { Text(error).foregroundStyle(.secondary) }
                        ForEach(active?.chapters ?? []) { week in
                            Divider()
                            VStack(alignment: .leading, spacing: 6) {
                                Text(week.id, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
                                Text([week.mine?.name, week.theirs?.name].compactMap { $0 }.joined(separator: " × "))
                                    .font(.headline)
                            }
                        }
                    }.padding(20)
                } else { Text(t("unavailable")).padding() }
            }
            .navigationTitle(t("title")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(NSLocalizedString("common.done", comment: "")) { dismiss() }
                        .accessibilityIdentifier("street.done")
                }
            }
        }
        .tint(FootprintStyle.accent)
        .onAppear {
            guard journal == nil, let owner = recorder.journalIdentity, let saved = recorder.streets(for: owner) else { return }
            journal = owner
            streets = saved
            current = incoming?.street ?? saved.first?.id
            pasted = incoming?.url?.absoluteString ?? ""
        }
        .onChange(of: recorder.journalIdentity) { _, value in if journal != value { dismiss() } }
    }

    private func title(_ street: FriendStreet) -> String {
        [street.mine?.name, street.theirs?.name].compactMap { $0 }.joined(separator: " × ")
    }

    private var picker: some View {
        Group {
            Text(t("prompt")).font(.title3.weight(.semibold))
            Text(t("privacy")).font(.subheadline).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132))], spacing: 10) {
                ForEach(FriendStreet.Shop.allCases) { shop in
                    Button { choice = shop; error = nil } label: {
                        Label(shop.name, systemImage: shop.symbol)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(FootprintStyle.accent.opacity(choice == shop ? 0.2 : 0.06),
                                        in: .rect(cornerRadius: 14))
                    }.accessibilityAddTraits(choice == shop ? .isSelected : [])
                }
            }
            if let choice {
                Button(t("save")) {
                    var street = active ?? FriendStreet()
                    street.choose(choice, now: .now)
                    save(street)
                }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func receive(_ card: FriendStreet.Card) {
        var street = streets.first { $0.id == card.street } ?? FriendStreet(id: card.street)
        guard street.accept(card, now: .now) else { error = t("invalid"); return }
        save(street)
    }

    private func save(_ street: FriendStreet) {
        guard let journal, let updated = recorder.saveStreet(street, in: journal, replacing: streets) else {
            error = t("failed")
            return
        }
        streets = updated
        current = street.id
        choice = nil
        pasted = ""
        error = nil
    }

    private var scene: some View {
        HStack(alignment: .bottom, spacing: 6) {
            building(choice ?? active?.mine, color: Color(red: 0.63, green: 0.28, blue: 0.16))
            building(offered?.shop ?? active?.theirs, color: Color(red: 0.23, green: 0.36, blue: 0.43))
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
