import SwiftUI

/// Local questions, not synthetic chat history. Only a paper-plane action submits a turn.
struct CompanionWelcomeView: View {
    enum Action {
        case ask(String, progress: String), brief, checks, journal, explore, trips, signIn, close
    }
    private enum Step { case start, now, trip, daily }
    let height: CGFloat
    let canClose: Bool
    let signedIn: Bool
    let action: (Action) -> Void

    @Environment(UserPreferences.self) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var step: Step = .start
    @State private var city = ""
    @FocusState private var editingCity: Bool
    @AccessibilityFocusState private var readingQuestion: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if canClose || step != .start {
                    HStack {
                        if step != .start {
                            Button { select(.start) } label: {
                                Label(companionText("guide.back", "换个想法"), systemImage: "chevron.left")
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }.accessibilityIdentifier("companion.guide.back")
                        }
                        Spacer()
                        if canClose {
                            CompanionIconButton(symbol: "xmark", label: companionText("guide.close", "回到对话")) {
                                action(.close)
                            }.accessibilityIdentifier("companion.guide.close")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                }
                if step == .start && !typeSize.isAccessibilitySize && height > (canClose ? 466 : 414)
                    && preferences.agentIdentity.portrait == .moss {
                    Image("CompanionRiver")
                        .resizable().scaledToFit()
                        .frame(maxHeight: min(136, height * 0.22))
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(question).font(.system(.title, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($readingQuestion)
                    if let detail {
                        Text(detail).font(.body).foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .lineSpacing(3)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                if step == .trip && signedIn { destination }
                VStack(spacing: 0) { options }
                    .padding(.horizontal, 4)
            }
            .frame(maxWidth: 448, alignment: .leading)
            .frame(maxWidth: .infinity, minHeight: max(0, height - 32), alignment: .center)
            .padding(.horizontal, 20).padding(.vertical, 16)
            .foregroundStyle(CompanionHomeStyle.ink)
            .tint(CompanionHomeStyle.accent)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("companion.guide")
        .onChange(of: step) { _, _ in readingQuestion = true }
    }

    private func select(_ next: Step) {
        editingCity = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { step = next }
    }

    private var question: String {
        switch step {
        case .start: return companionText("guide.startTitle", "今天想怎么走？")
        case .now: return companionText("guide.nowTitle", "在附近走走")
        case .trip: return companionText("guide.tripTitle", "第一站想去哪儿？")
        case .daily: return companionText("guide.dailyTitle", "旅行晨报")
        }
    }

    private var detail: String? {
        switch step {
        case .start: return nil
        case .now: return companionText("guide.walk", "可以先逛逛地图。登录后，旅伴还能为你设计一段散步。")
        case .trip:
            return signedIn ? companionText("guide.tripDetail", "填入目的地，或直接从附近出发。")
                : companionText("guide.guestTrip", "自己安排行程，或登录后请旅伴帮忙。")
        case .daily: return companionText("guide.dailyDetail", "登录后可选择城市和时间，确认后再开启晨报。")
        }
    }

    private var destination: some View {
        HStack {
            Image(systemName: "mappin.and.ellipse").foregroundStyle(CompanionHomeStyle.accent).accessibilityHidden(true)
            TextField(companionText("guide.city", "城市或街区"), text: $city)
                .focused($editingCity).textContentType(.addressCity).submitLabel(.done)
                .onSubmit { editingCity = false }
                .accessibilityIdentifier("companion.guide.city")
            if !city.isEmpty {
                Button { city = "" } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(companionText("guide.clear", "清空地点"))
            }
        }
        .padding(.horizontal, 16).frame(minHeight: 52)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
    }

    private var divider: some View { Divider().padding(.leading, 38) }

    @ViewBuilder private var options: some View {
        switch step {
        case .start:
            if signedIn {
                ask("walk", "figure.walk", companionText("guide.challenge", "给我一个十分钟的散步摄影挑战。"))
                divider
                ask("coffee", "cup.and.saucer", companionText("guide.coffee", "找一家适合独处的附近咖啡馆。"))
            } else {
                option("now", "figure.walk", companionText("guide.now", "在附近走走")) { select(.now) }
            }
            divider
            option("trip", "map", companionText("guide.trip", "规划一段行程")) { select(.trip) }
            divider
            option("checks", "clock.badge.checkmark", checkText("guide")) { action(.checks) }
            divider
            option("daily", "sunrise", companionText("guide.daily", "订阅旅行晨报")) {
                if EmailAccountService.shared.identity != nil { action(.brief) }
                else { select(.daily) }
            }
        case .now:
            option("explore", "map", companionText("guide.explore", "打开地图")) { action(.explore) }
            divider
            signIn
        case .trip:
            if signedIn {
                let place = city.trimmingCharacters(in: .whitespacesAndNewlines)
                ask("slow", "figure.walk", place.isEmpty
                    ? companionText("guide.slowNearby", "帮我在附近安排两小时的散步。")
                    : String(format: companionText("guide.slow", "帮我在%@安排两小时的散步。"), place))
                divider
                ask("food", "fork.knife", place.isEmpty
                    ? companionText("guide.foodNearby", "在附近吃顿早餐，接着去哪儿走走？")
                    : String(format: companionText("guide.food", "去%@吃什么早餐，吃完去哪儿走走？"), place))
            } else {
                option("trips", "calendar", companionText("companion.tab.itinerary", "行程")) { action(.trips) }
                divider
                signIn
            }
        case .daily:
            signIn
            divider
            option("journal", "book.closed", companionText("guide.journal", "记录沿途足迹")) { action(.journal) }
        }
    }

    private var signIn: some View {
        option("signIn", "person.crop.circle", companionText("guide.signIn", "登录后继续")) { action(.signIn) }
    }

    private func ask(_ id: String, _ icon: String, _ text: String) -> some View {
        option(id, icon, text, send: true) {
            let progress: String
            switch id {
            case "slow": progress = companionText("guide.planningWalk", "正在安排两小时的散步路线…")
            case "food": progress = companionText("guide.planningFood", "正在找早餐和饭后散步的去处…")
            case "coffee": progress = companionText("guide.planningCafe", "正在找适合独处的咖啡馆…")
            default: progress = companionText("guide.planningChallenge", "正在构思散步挑战…")
            }
            action(.ask(text, progress: progress))
        }
            .accessibilityHint(companionText("guide.send", "发送这条消息"))
    }

    private func option(_ id: String, _ icon: String, _ text: String, send: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.body.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
                Text(verbatim: text).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: send ? "paperplane" : "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10).frame(minHeight: 52).contentShape(Rectangle())
        }
        .buttonStyle(.plain).hoverEffect(.highlight)
        .accessibilityIdentifier("companion.guide." + id)
    }
}

extension View {
    @ViewBuilder func centerShortScrollContent() -> some View {
        if #available(iOS 18, *) {
            defaultScrollAnchor(.center, for: .alignment)
        } else { self }
    }
}

/// Keep the form mounted across resizes so entering a code or password isn't interrupted.
struct CompanionDesktopWelcome<Content: View>: View {
    @ViewBuilder var content: () -> Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 900 && proxy.size.height >= 560 && !typeSize.isAccessibilitySize
            let margin: CGFloat = wide ? 32 : 12
            HStack(spacing: 0) {
                if wide { photograph.frame(width: min(510, proxy.size.width * 0.405)) }
                content()
            }
            .frame(maxWidth: wide ? 1_080 : 540, maxHeight: 840)
            .modifier(CompanionDesktopPane(radius: 28))
            .padding(margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(CompanionDesktopBackdrop())
    }

    private var photograph: some View {
        GeometryReader { proxy in
            Image("TripKyotoStreet")
                .resizable().scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                .clipped()
                .accessibilityHidden(true)
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                   startPoint: UnitPoint(x: 0.5, y: 0.48), endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 22) {
                        Text(companionText("companion.onboarding.title", "把城市，\n慢慢走近。"))
                            .font(.system(size: 46, weight: .medium, design: .serif))
                            .lineSpacing(3).minimumScaleFactor(0.75)
                        HStack(spacing: 6) {
                            Image(systemName: "mappin.and.ellipse").accessibilityHidden(true)
                            Text(tripText("example.kyoto", "Kyoto"))
                            Spacer()
                            Link("663highland", destination: URL(string: "https://commons.wikimedia.org/wiki/File:150124_At_Yasakakamimachi_Kyoto_Japan02n.jpg")!)
                            Text("·")
                            Link("CC BY 2.5", destination: URL(string: "https://creativecommons.org/licenses/by/2.5/")!)
                        }
                        .font(.caption.weight(.medium)).tint(.white)
                    }
                    .foregroundStyle(.white)
                    .padding(32)
                }
        }
    }
}
