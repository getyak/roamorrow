import SwiftUI
import AuthenticationServices

/// Account sign-in and settings. Optional sources stay in account settings.
@MainActor
struct AccountSetupView: View {
    @Environment(\.dismiss) private var dismiss
    let isSettings: Bool
    let reauthenticate: Bool
    let onComplete: () -> Void
    @State private var account = EmailAccountService.shared
    @State private var authorization = AccountBrowserAuthorization()
    @State private var nativeAppleAuthorization = AccountNativeAppleAuthorization()
    @State private var nativeAppleAvailable = false
    @State private var stage: Stage = .email
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var usesPassword = Secrets.usesFirstPartyAccountAuth
    @State private var enableFootprintSync = false
    @State private var capabilities: TravelerHarnessClient.Capabilities?
    @State private var chatRunsGeneration: UInt64?
    @State private var profile: TravelerHarnessClient.Profile?
    @State private var displayName = ""
    @State private var homeCity = ""
    @State private var interests = ""
    @State private var allowsCalendar = false
    @State private var allowsMail = false
    @State private var aiConsent = false
    @State private var working = false
    @State private var syncDisclosureReady = false
    @State private var confirmAccountDeletion = false
    @State private var deletionRequested = false
    @State private var notice: String?
    @State private var isError = false
    @State private var task: Task<Void, Never>?
    @FocusState private var focus: Field?
    private let client = TravelerHarnessClient()

    private enum Stage: Int { case email, connections, profile, welcome }
    private enum Field { case email, code, password }

    init(isSettings: Bool = false, reauthenticate: Bool = false, onComplete: @escaping () -> Void = {}) {
        self.isSettings = isSettings
        self.reauthenticate = reauthenticate || EmailAccountService.shared.needsFirstPartyReauthentication
        self.onComplete = onComplete
    }

    var body: some View {
        Group {
            if stage == .welcome { CompanionWelcomeView(onContinue: onComplete) }
            else { setupContent }
        }
        .tint(CompanionHomeStyle.accent)
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .interactiveDismissDisabled(!isSettings)
        .confirmationDialog(accountText("account.delete.title"), isPresented: $confirmAccountDeletion, titleVisibility: .visible) {
            Button(accountText("account.delete.submit"), role: .destructive) {
                run {
                    let owner = account.identity
                    try await client.requestAccountDeletion()
                    if let owner {
                        AccountSourceChatSession.clearPending(for: owner)
                        if let uuid = UUID(uuidString: owner.userID) { DeviceAgentMemoryStore.shared.discardDeletedAccount(uuid) }
                    }
                    deletionRequested = true
                }
            }
        } message: {
            Text(accountText("account.delete.detail"))
        }
        .alert(accountText("account.delete.received"), isPresented: $deletionRequested) {
            Button(accountText("account.delete.done"), role: .cancel) {}
        } message: {
            Text(accountText("account.delete.receivedDetail"))
        }
        .task {
            if let identity = account.identity {
                email = identity.email
                if !reauthenticate {
                    stage = isSettings ? .profile : .welcome
                    if isSettings { await loadProfile() }
                }
            }
            if stage == .email, let recipient = account.codeSentTo { email = recipient }
            if stage != .email { capabilities = try? await client.capabilities() }
        }
        .onDisappear {
            task?.cancel(); password = ""; code = ""
            if stage == .email && account.codeSentTo != nil { account.resetCode() }
        }
    }

    private var setupContent: some View {
        Group {
            if stage == .email { signInContent }
            else { profileContent }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .navigationTitle(isSettings && stage != .email ? accountText("settings.account") : "")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var signInContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(accountText(account.codeSentTo == nil ? "account.signInTitle" : "account.codeTitle"))
                        .font(.system(.largeTitle, design: .serif))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(signInSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 28)

                if account.codeSentTo == nil && !reauthenticate { footprintSignInContext }
                if showsSocialSignIn { socialSignIn }

                VStack(alignment: .leading, spacing: 12) {
                    emailFields
                    noticeLine
                    primaryButton
                    if account.codeSentTo != nil { codeActions }
                }

                if account.codeSentTo == nil && !Secrets.usesFirstPartyAccountAuth {
                    Button(accountText(usesPassword ? "account.useCode" : "account.usePassword")) {
                        account.resetCode(); usesPassword.toggle(); notice = nil; password = ""; code = ""
                        focus = usesPassword && !email.isEmpty ? .password : .email
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .disabled(working || account.isWorking)
                    .accessibilityIdentifier("account.credentialMode")
                }
                if !isSettings {
                    Button(accountText("account.guest")) { stage = .welcome }
                        .font(.subheadline)
                        .frame(minHeight: 44)
                        .disabled(working || account.isWorking)
                        .accessibilityIdentifier("account.guest")
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 28)
            .frame(maxWidth: 480, alignment: .leading).frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .task { nativeAppleAvailable = await account.firstPartyAppleAvailable() }
        .task {
            if !reauthenticate { await FootprintRecorder.shared.preloadLocalSyncDisclosure() }
            syncDisclosureReady = true
        }
    }

    private var footprintSignInContext: some View {
        Group {
            if ProcessInfo.processInfo.isMac {
                Label(accountText("account.footprints.mac"), systemImage: "map")
                    .font(.subheadline)
            } else {
                Toggle(isOn: $enableFootprintSync) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(accountText("account.footprints.sync")).font(.subheadline.weight(.semibold))
                        Text(accountText("account.footprints.upload")).font(.footnote)
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    }
                }
                .disabled(working || account.isWorking)
                .accessibilityIdentifier("account.footprints.sync")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 16))
    }

    private var showsSocialSignIn: Bool {
        account.codeSentTo == nil && (!Secrets.usesFirstPartyAccountAuth || nativeAppleAvailable)
    }

    private var socialSignIn: some View {
        VStack(spacing: 10) {
            if !Secrets.usesFirstPartyAccountAuth {
                socialSignInButton(.google) {
                    HStack(spacing: 12) {
                        Image("GoogleSignInMark").resizable().scaledToFit().frame(width: 18, height: 18)
                        Text(accountText("account.social.google")).font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(Color(white: 0.12))
                    .background(.white, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(white: 0.46), lineWidth: 1))
                }
            }

            socialSignInButton(.apple) {
                AppleSignInArtwork().frame(maxWidth: .infinity).frame(height: 44)
            }

            HStack(spacing: 12) {
                Rectangle().fill(CompanionHomeStyle.secondaryInk.opacity(0.24)).frame(height: 1)
                Text(accountText("account.social.orEmail")).font(.footnote).fixedSize()
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                Rectangle().fill(CompanionHomeStyle.secondaryInk.opacity(0.24)).frame(height: 1)
            }
            .padding(.top, 8)
            .accessibilityHidden(true)
        }
    }

    private func socialSignInButton<Artwork: View>(
        _ provider: EmailAccountService.Provider, @ViewBuilder artwork: () -> Artwork
    ) -> some View {
        Button {
            focus = nil
            run(cancellationNotice: "account.social.cancelled") {
                if Secrets.usesFirstPartyAccountAuth && provider == .apple {
                    try await account.signInWithNativeApple(reauthenticate: reauthenticate,
                        prepareNewAccount: prepareNewFootprintAccount, authorize: nativeAppleAuthorization.authenticate)
                } else {
                    try await account.signIn(provider: provider, reauthenticate: reauthenticate,
                        prepareNewAccount: prepareNewFootprintAccount, authenticate: authorization.authenticate)
                }
                finishSignIn()
            }
        } label: {
            artwork().accessibilityHidden(true)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(primaryActionUnavailable)
        .opacity(primaryActionUnavailable ? 0.62 : 1)
        .accessibilityLabel(accountText("account.social.\(provider.rawValue)"))
        .accessibilityIdentifier("account.social.\(provider.rawValue)")
    }

    private var signInSubtitle: String {
        if let recipient = account.codeSentTo {
            return String(format: accountText("account.codeRecipient"), recipient)
        }
        if Secrets.usesFirstPartyAccountAuth { return accountText("account.firstParty.subtitle") }
        return accountText(reauthenticate ? "account.social.reauthenticate" : "account.social.subtitle")
    }

    private var profileContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(accountText("account.title.\(stage.rawValue)"))
                        .font(.system(.largeTitle, design: .serif)).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(accountText("account.subtitle.\(stage.rawValue)"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk).lineSpacing(5)
                }
                switch stage {
                case .email, .welcome: EmptyView()
                case .connections: connectionFields
                case .profile: profileFields
                }
                noticeLine
            }.padding(.horizontal, 24).padding(.vertical, 24).frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { footer }
    }

    @ViewBuilder private var noticeLine: some View {
        if let notice {
            Text(notice).font(.footnote).lineSpacing(4)
                .foregroundStyle(isError ? Color.red : CompanionHomeStyle.secondaryInk)
                .accessibilityIdentifier("account.notice")
                .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private var emailFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            if account.codeSentTo != nil {
                inputLabel("account.code")
                TextField(accountText("account.code"), text: $code)
                    .textContentType(.oneTimeCode).keyboardType(.numberPad)
                    .focused($focus, equals: .code)
                    .accountInput().accessibilityIdentifier("account.code")
                    .disabled(working)
            } else {
                inputLabel("account.email")
                TextField(accountText("account.email.placeholder"), text: $email)
                    .textContentType(.emailAddress).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .email)
                    .submitLabel(usesPassword ? .next : .go)
                    .onSubmit { if usesPassword { focus = .password } else { performPrimary() } }
                    .accountInput().accessibilityIdentifier("account.email")
                    .disabled(working || reauthenticate)
                if usesPassword {
                    inputLabel("account.password")
                    SecureField(accountText("account.password"), text: $password)
                        .textContentType(.password)
                        .focused($focus, equals: .password)
                        .submitLabel(.go).onSubmit(performPrimary)
                        .accountInput().accessibilityIdentifier("account.password")
                        .disabled(working)
                }
            }
        }
    }

    private var codeActions: some View {
        let layout = AnyLayout(HStackLayout(alignment: .center, spacing: 16))
        let stacked = AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
        return ViewThatFits(in: .horizontal) {
            codeActions(using: layout)
            codeActions(using: stacked)
        }
    }

    private func codeActions(using layout: AnyLayout) -> some View {
        layout {
            if !reauthenticate {
                Button(accountText("account.changeEmail")) {
                    account.resetCode(); code = ""; notice = nil; focus = .email
                }.accessibilityIdentifier("account.changeEmail").frame(minHeight: 44)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(0, Int(ceil(60 - context.date.timeIntervalSince(account.lastCodeSentAt ?? .distantPast))))
                Button(remaining == 0 ? accountText("account.resendCode") : String(format: accountText("account.resendIn"), remaining)) {
                    run { try await account.requestCode(email: email); code = ""; focus = .code }
                }
                .disabled(remaining > 0)
                .accessibilityIdentifier("account.resendCode")
                .frame(minHeight: 44)
            }
        }
        .font(.subheadline).disabled(working || account.isWorking)
    }

    private var connectionFields: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let connection = profile?.google, connection.connected {
                Label(accountText("account.google.connected"), systemImage: "checkmark.circle")
                Text(connection.email).font(.subheadline).textSelection(.enabled)
            } else {
                Toggle(isOn: $allowsCalendar) {
                    sourceLabel("calendar", title: "account.calendar", detail: "account.calendar.detail")
                }.accessibilityIdentifier("account.calendar")
                Divider()
                Toggle(isOn: $allowsMail) {
                    sourceLabel("envelope", title: "account.mail", detail: "account.mail.detail")
                }.accessibilityIdentifier("account.mail")
                Button(accountText("account.google.connect")) { run { try await connectGoogle() } }
                    .buttonStyle(.bordered).controlSize(.large)
                    .disabled(capabilities?.google != true || (!allowsMail && !allowsCalendar) || working)
                    .accessibilityIdentifier("account.google.connect")
                if capabilities?.google != true {
                    Text(accountText("account.google.unavailable")).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Text(accountText("account.google.disclosure")).font(.footnote).foregroundStyle(.secondary).lineSpacing(5)
        }
    }

    private var profileFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let identity = account.identity {
                Label(identity.email, systemImage: "checkmark.seal").font(.subheadline)
                    .accessibilityIdentifier("account.verifiedEmail")
            }
            inputLabel("account.name")
            TextField(accountText("account.name.placeholder"), text: $displayName)
                .textContentType(.nickname).accountInput().accessibilityIdentifier("account.name")
            inputLabel("account.city")
            TextField(accountText("account.city.placeholder"), text: $homeCity)
                .accountInput().accessibilityIdentifier("account.city")
            inputLabel("account.interests")
            TextField(accountText("account.interests.placeholder"), text: $interests, axis: .vertical)
                .lineLimit(2...4).accountInput().accessibilityIdentifier("account.interests")
            Text(accountText("account.profile.source")).font(.footnote).foregroundStyle(.secondary)
            Divider().padding(.vertical, 6)
            Toggle(accountText("account.ai.consent"), isOn: $aiConsent)
                .font(.subheadline).accessibilityIdentifier("account.ai.consent")
            Text(accountText("account.ai.disclosure")).font(.footnote).foregroundStyle(.secondary).lineSpacing(5)
            if isSettings {
                if let owner = account.identity, let profile, owner.userID == profile.user_id,
                   chatRunsGeneration == account.identityGeneration {
                    NavigationLink {
                        AccountSourceChatView(owner: owner, generation: account.identityGeneration,
                            allowsContext: profile.ai_context_consent, account: account, client: client)
                    } label: {
                        Label(accountText("account.chatRuns.title"), systemImage: "text.bubble")
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("account.chatRuns.open")
                }
                Button(accountText("account.sources.manage")) { stage = .connections; notice = nil }
                    .accessibilityIdentifier("account.sources.manage")
                if profile?.google.connected == true {
                    Button(accountText("account.google.disconnect"), role: .destructive) {
                        run {
                            let result = try await client.disconnectGoogle()
                            await loadProfile()
                            notice = accountText(result.provider_revocation_confirmed
                                ? "account.google.disconnected" : "account.google.disconnectedLocal")
                        }
                    }.accessibilityIdentifier("account.google.disconnect")
                }
                Button(accountText("account.signOut"), role: .destructive) {
                    run {
                        if let owner = account.identity { AccountSourceChatSession.clearPending(for: owner) }
                        await account.signOut()
                        profile = nil; displayName = ""; homeCity = ""; interests = ""; aiConsent = false
                        email = ""; password = ""; stage = .email
                    }
                }.accessibilityIdentifier("account.signOut")
                if account.identity != nil {
                    Button(accountText("account.delete.title"), role: .destructive) {
                        confirmAccountDeletion = true
                    }
                    .disabled(working || account.isWorking)
                    .accessibilityIdentifier("account.delete")
                    if let subscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions") {
                        Link(accountText("account.delete.subscriptions"), destination: subscriptionsURL)
                            .font(.footnote)
                    }
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 12) {
            primaryButton
            if stage == .profile && profile == nil {
                Button(accountText("account.retry")) { run { await loadProfile() } }
            }
        }.padding(.horizontal, 24).padding(.vertical, 18).frame(maxWidth: 560).frame(maxWidth: .infinity)
            .background(CompanionHomeStyle.paper)
    }

    private var primaryButton: some View {
        Button(action: performPrimary) {
            HStack(spacing: 10) {
                if working || account.isWorking { ProgressView().tint(CompanionHomeStyle.paper) }
                Text(primaryTitle).font(.body.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(CompanionHomeStyle.paper)
            .background(CompanionHomeStyle.accent, in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .opacity(primaryActionUnavailable && !working ? 0.58 : 1)
        .disabled(primaryActionUnavailable)
        .accessibilityIdentifier("account.continue")
    }

    private var primaryActionUnavailable: Bool {
        working || account.isWorking || (stage == .email && !syncDisclosureReady) || (stage == .profile && profile == nil)
    }

    private func performPrimary() {
        guard !primaryActionUnavailable else { return }
        switch stage {
        case .email: run { try await authenticate() }
        case .connections: stage = .profile; notice = nil
        case .profile:
            run {
                try await saveProfile()
                if isSettings { dismiss() } else { stage = .welcome }
            }
        case .welcome: onComplete()
        }
    }

    private var primaryTitle: String {
        switch stage {
        case .email: return accountText(usesPassword || account.codeSentTo != nil ? "account.signIn" : "account.sendCode")
        case .connections: return accountText(profile?.google.connected == true ? "account.next" : "account.google.skip")
        case .profile: return accountText(isSettings ? "account.save" : "account.saveContinue")
        case .welcome: return accountText("account.next")
        }
    }

    private func inputLabel(_ key: String) -> some View { Text(accountText(key)).font(.subheadline.weight(.medium)) }

    private func sourceLabel(_ symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title3).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(accountText(title)).font(.headline)
                Text(accountText(detail)).font(.footnote).foregroundStyle(.secondary).lineSpacing(3)
            }
        }
    }

    private func run(cancellationNotice: String = "account.google.cancelled", _ operation: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        notice = nil; isError = false; working = true
        task = Task { @MainActor in
            defer {
                if Task.isCancelled && account.codeSentTo != nil { account.resetCode() }
                working = false; task = nil
            }
            do { try await operation() }
            catch is CancellationError { }
            catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                notice = accountText(cancellationNotice)
            } catch {
                isError = true
                notice = (error as? LocalizedError)?.errorDescription ?? accountText("harness.error.unavailable")
            }
        }
    }

    private func authenticate() async throws {
        if usesPassword {
            try await account.signIn(email: email, password: password, reauthenticate: reauthenticate,
                                     prepareNewAccount: prepareNewFootprintAccount)
        } else if account.codeSentTo != nil {
            try await account.verifyCode(code, reauthenticate: reauthenticate, prepareNewAccount: prepareNewFootprintAccount)
        } else {
            try await account.requestCode(email: email)
            focus = .code
            return
        }
        finishSignIn()
    }

    private var prepareNewFootprintAccount: EmailAccountService.PrepareNewAccount? {
        guard !reauthenticate, !ProcessInfo.processInfo.isMac else { return nil }
        let enabled = enableFootprintSync
        return { owner in
            try FootprintRecorder.saveSignInCloudPreference(enabled, owner: owner)
        }
    }

    private func finishSignIn() {
        password = ""
        code = ""
        focus = nil
        if isSettings { dismiss() } else { stage = .welcome }
    }

    private func loadProfile() async {
        let owner = account.identity
        let generation = account.identityGeneration
        do {
            let value = try await client.profile()
            guard !Task.isCancelled, account.identity == owner, account.identityGeneration == generation else { return }
            profile = value; displayName = value.display_name; homeCity = value.home_city
            interests = value.interests.joined(separator: ", "); aiConsent = value.ai_context_consent
        } catch {
            guard !Task.isCancelled, account.identity == owner, account.identityGeneration == generation else { return }
            isError = true
            notice = (error as? LocalizedError)?.errorDescription ?? accountText("harness.error.unavailable")
            return
        }
        guard isSettings, !reauthenticate, chatRunsGeneration != generation else { return }
        let available = (try? await client.chatRunsAvailable()) == true
        guard !Task.isCancelled, account.identity == owner, account.identityGeneration == generation else { return }
        chatRunsGeneration = available ? generation : nil
    }

    private func saveProfile() async throws {
        guard profile != nil else { throw TravelerHarnessClient.Failure.unavailable }
        let values = interests.replacingOccurrences(of: "，", with: ",").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        profile = try await client.save(.init(display_name: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            home_city: homeCity.trimmingCharacters(in: .whitespacesAndNewlines), interests: values, ai_context_consent: aiConsent))
        notice = accountText("account.saved")
    }

    private func connectGoogle() async throws {
        let result = try await client.startGoogle(calendar: allowsCalendar, mail: allowsMail)
        try await authorization.authorize(result.authorization_url)
        await loadProfile()
        guard profile?.google.connected == true else { throw TravelerHarnessClient.Failure.unavailable }
        notice = accountText("account.google.connected")
    }
}

private struct AppleSignInArtwork: UIViewRepresentable {
    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(type: .signIn, style: .black)
        button.cornerRadius = 8
        button.isUserInteractionEnabled = false
        return button
    }

    func updateUIView(_ button: ASAuthorizationAppleIDButton, context: Context) {}
}

private extension View {
    func accountInput() -> some View {
        padding(.horizontal, 14).padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(CompanionHomeStyle.line) }
    }
}
