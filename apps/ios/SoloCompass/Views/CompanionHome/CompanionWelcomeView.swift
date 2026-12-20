import SwiftUI

/// Local questions, not synthetic chat history. Only a paper-plane action submits a turn.
struct CompanionWelcomeView: View {
    enum Action {
        case ask(String, progress: String), brief(String), checks, journal, signIn, close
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
            VStack(alignment: .leading, spacing: 18) {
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
                if step == .start && height > (canClose ? 518 : 462) && !typeSize.isAccessibilitySize {
                    CompanionRoutePortrait().frame(maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(question).font(.system(.title, design: .rounded, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($readingQuestion)
                    Text(detail).font(.body).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .lineSpacing(3)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                if step == .trip && signedIn { destination }
                if step == .daily {
                    Label(dailyBriefText(DailyWalkIdea.key(for: Date.now)), systemImage: "sparkles")
                        .font(.subheadline).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
                        .accessibilityIdentifier("companion.guide.sample")
                }
                VStack(spacing: 0) { options }
                    .padding(.horizontal, 14)
                    .background(CompanionHomeStyle.composerSurface, in: .rect(cornerRadius: 22))
                    .overlay {
                        RoundedRectangle(cornerRadius: 22).strokeBorder(CompanionHomeStyle.line, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                if step == .start {
                    Text(companionText("guide.hint", "也可以直接在下面问我。"))
                        .font(.footnote).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .frame(maxWidth: .infinity)
                }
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
        case .start:
            return String(format: companionText("guide.hello", "你好，我是%@。"), preferences.agentIdentity.displayName)
        case .now: return companionText("guide.nowTitle", "试试用一种颜色散步。")
        case .trip: return companionText("guide.tripTitle", "第一站想去哪儿？")
        case .daily: return companionText("guide.dailyTitle", "几点看你的旅行简报？")
        }
    }

    private var detail: String {
        switch step {
        case .start:
            return companionText("guide.intro", "我是你的 AI 旅伴。可以陪你逛附近、排一段行程，也可以每天帮你留意值得去的地方。今天想怎么过？")
        case .now:
            return companionText("guide.walk", "挑一个喜欢的颜色，沿路找三次。比如一扇绿门、一辆绿车、树影里的绿。回来的路上，看看哪一个变了。")
        case .trip:
            if !signedIn { return companionText("guide.guestTrip", "登录后告诉我城市，我会帮你选两站，串成一段散步路线。") }
            return companionText("guide.tripDetail", "输入城市或街区，再选一种玩法。还没想好？可以先试试京都。")
        case .daily:
            return companionText("guide.dailyDetail", "每天送你一个散步点子。选个时间预览，确认后就能在应用里看简报。")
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

    private var divider: some View { Divider().padding(.leading, 48) }
    private var place: String {
        let name = city.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? companionText("guide.kyoto", "京都") : name
    }

    @ViewBuilder private var options: some View {
        switch step {
        case .start:
            option("now", "figure.walk", companionText("guide.now", "有点空，想出去走走")) { select(.now) }
            divider
            option("trip", "map", companionText("guide.trip", "要去一个新地方")) { select(.trip) }
            divider
            option("checks", "clock.badge.checkmark", checkText("guide")) { action(.checks) }
            divider
            option("daily", "sunrise", companionText("guide.daily", "想每天收到出门灵感")) { select(.daily) }
        case .now:
            if signedIn {
                ask("photo", "camera", companionText("guide.photo", "我有 10 分钟，给我一个用手机拍三张照片的小挑战。"))
                divider
                ask("coffee", "cup.and.saucer", companionText("guide.coffee", "帮我找附近适合一个人坐的咖啡馆。"))
            } else { signIn }
        case .trip:
            if signedIn {
                ask("slow", "figure.walk", String(format: companionText("guide.slow", "我在%@有两小时。帮我选两个值得慢慢逛的地方，先去哪儿？"), place))
                divider
                ask("food", "fork.knife", String(format: companionText("guide.food", "第一次去%@，想从当地早餐开始。吃什么，吃完去哪儿走走？"), place))
            } else { signIn }
        case .daily:
            if EmailAccountService.shared.identity != nil {
                option("early", "sunrise", companionText("guide.early", "早上 7:30 · 出门前")) { action(.brief("07:30")) }
                divider
                option("late", "sun.max", companionText("guide.late", "上午 9:00 · 慢慢来")) { action(.brief("09:00")) }
            } else { signIn }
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
            default: progress = companionText("guide.planningPhoto", "正在设计三张照片的小挑战…")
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
                    .frame(width: 36, height: 36).background(CompanionHomeStyle.incoming, in: Circle())
                    .accessibilityHidden(true)
                Text(verbatim: text).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: send ? "paperplane" : "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 12).contentShape(Rectangle())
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
