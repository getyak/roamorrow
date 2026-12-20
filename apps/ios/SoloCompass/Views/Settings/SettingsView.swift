import SwiftData
import SwiftUI

public struct SettingsView: View {
    @Environment(UserPreferences.self) private var preferences
    @Environment(ExperienceService.self) private var experienceService
    @Environment(NotificationService.self) private var notificationService
    @Environment(SubscriptionService.self) private var subscriptionService
    @Environment(LanguageService.self) private var languageService
    @Environment(\.modelContext) private var modelContext
    @Environment(\.themeService) private var themeService
    var onClose: () -> Void
    var onDistanceCommitted: (() -> Void)?
    private var onClearAdditionalData: (@MainActor () -> Bool)?
    private var additionalExportFiles: (@MainActor () throws -> [PersonalDataExporter.File])?

    @State private var account = EmailAccountService.shared
    @State private var footprints = FootprintRecorder.shared
    @State private var showingClearConfirm = false
    // P2.0 #204: "Forget me" — wipes the AgentMemorySnapshot + TasteProfile
    // singletons so the Chat Agent no longer greets the user by past habits.
    // Separate confirm from the broader `showingClearConfirm` because this
    // one specifically targets AI-personalisation state, not routes /
    // favorites / preferences.
    @State private var showingForgetMeConfirm = false
    @State private var forgetMeToast: String?
    @State private var agentMemorySyncEnabled = false
    @State private var agentMemorySyncUpdateFailed = false
    // Data-sovereignty export twin of "Forget me". Renders the four
    // high-stickiness personal assets (visits / capsules / notes / taste) to
    // temp files and hands them to a share sheet so they survive device
    // migration. `exportedFileURLs` non-empty drives the share sheet; the toast
    // covers the empty-data case (nothing accrued yet → no files to share).
    @State private var exportedFileURLs: [URL] = []
    @State private var showingExportShare = false
    @State private var exportToast: String?
    @State private var restoreToast: String?
    @State private var restoreInFlight = false
    @State private var showingLanguageRestartAlert = false

    // Draft value shown in the label while the slider is being dragged.
    // Written to preferences.maxDistanceKm only on release.
    @State private var draftDistanceKm: Double? = nil

    @State private var isAnonymous: Bool?
    @State private var appleSignInInFlight = false
    @State private var appleSignInToast: String?
    @State private var appleSignInService = AppleSignInService()

    // US-012: Companion opt-in safety consent gate
    @State private var showingCompanionConsent = false

    public init(
        onClose: @escaping () -> Void = {},
        onDistanceCommitted: (() -> Void)? = nil,
        onClearAdditionalData: (@MainActor () -> Bool)? = nil,
        additionalExportFiles: (@MainActor () throws -> [PersonalDataExporter.File])? = nil
    ) {
        self.onClose = onClose
        self.onDistanceCommitted = onDistanceCommitted
        self.onClearAdditionalData = onClearAdditionalData
        self.additionalExportFiles = additionalExportFiles
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        AccountSetupView(isSettings: true)
                    } label: {
                        accountRow
                    }
                    .accessibilityIdentifier("settings.emailAccount")
                    if account.identity != nil && !Secrets.usesLocalOnlyRuntime {
                        let sync = PersonalSync.shared
                        Toggle(isOn: Binding(get: { sync.enabled }, set: sync.setEnabled)) {
                            Text(NSLocalizedString("personalSync.title", comment: ""))
                        }
                        .accessibilityIdentifier("settings.personalSync")
                        Text(NSLocalizedString("personalSync.detail", comment: ""))
                            .font(.footnote).foregroundStyle(.secondary)
                        if sync.enabled {
                            Button { sync.refresh() } label: {
                                Label(NSLocalizedString(sync.status, comment: ""), systemImage: "arrow.triangle.2.circlepath")
                            }
                            .disabled(sync.status == "personalSync.running")
                            .accessibilityIdentifier("settings.personalSync.status")
                        }
                    }
                }

                Section {
                    NavigationLink {
                        FootprintConnectionView()
                    } label: {
                        overviewRow("link", title: "footprints.agent",
                                    detail: NSLocalizedString("settings.connections.detail", comment: "MCP connection summary"))
                    }
                    .accessibilityIdentifier("settings.connectedApps")

                    NavigationLink {
                        FootprintSettingsView()
                    } label: {
                        overviewRow("point.topleft.down.to.point.bottomright.curvepath",
                                    title: "footprints.settingsTitle", detail: footprintSettingsSummary)
                    }
                    .accessibilityIdentifier("settings.footprints")

                    if preferences.visaEntryDate != nil || preferences.visaReminderEnabled {
                        NavigationLink {
                            List {
                                StayCountdownControl(preferences: preferences,
                                                     complianceService: ComplianceService(preferences: preferences))
                            }
                            .navigationTitle(Text("today.entry.personalCountdown"))
                        } label: {
                            overviewRow("calendar", title: "today.entry.personalCountdown")
                        }
                    }
                }

                Section {
                    NavigationLink { preferencesPage } label: {
                        overviewRow("slider.horizontal.3", title: "settings.preferences.title")
                    }
                    NavigationLink { subscriptionPage } label: {
                        overviewRow("creditcard", title: "settings.subscription", detail: entitlementLabel)
                    }
                    NavigationLink { dataPage } label: {
                        overviewRow("hand.raised", title: "settings.privacy.title")
                    }
                }

                Section {
                    NavigationLink { AboutSettingsView(privacyPage: dataPage) } label: {
                        overviewRow("info.circle", title: "settings.about.title", detail: AppBuildInfo.display)
                    }
                    .accessibilityIdentifier("settings.about")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(CompanionHomeStyle.paper)
            .navigationTitle(NSLocalizedString("settings.title", comment: "Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(NSLocalizedString("settings.done", comment: "Done")) {
                        onClose()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var footprintSettingsSummary: String {
        guard let sync = footprints.syncIndicator else { return FootprintText.text("deviceOnly") }
        return FootprintText.text(sync.labelKey)
    }

    private var accountRow: some View {
        HStack(spacing: 14) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 42, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(CompanionHomeStyle.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(accountText(account.identity == nil ? "account.signIn" : "settings.account"))
                    .font(.headline)
                if let email = account.identity?.email {
                    Text(email)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func overviewRow(_ symbol: String, title: String, detail: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(minWidth: 26)
                .accessibilityHidden(true)
            settingsValueLabel(NSLocalizedString(title, comment: "Settings destination"), value: detail)
        }
        .frame(minHeight: 36)
        .accessibilityElement(children: .combine)
    }

    private var preferencesPage: some View {
        List {
            appearanceSection
            discoverySection
            tasteSection
            if !Secrets.usesFirstPartyAccountAuth { companionSection }
            if !Secrets.usesFirstPartyAccountAuth,
               preferences.aiProvider != .deepseek || !preferences.aiApiKey.isEmpty
                || !preferences.aiBaseURL.isEmpty || !preferences.aiModelName.isEmpty {
                Section {
                    NavigationLink {
                        AIProviderSettingsView()
                    } label: {
                        overviewRow("brain", title: "ai.provider.settings.title")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("settings.preferences.title", comment: "Preferences"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingCompanionConsent) {
            CompanionSafetyConsentSheet(onAccepted: { preferences.companionEnabled = true })
                .environment(preferences)
        }
    }

    private var tasteSection: some View {
        Section {
            NavigationLink {
                TravelStyleSettingsView()
                    .environment(preferences)
            } label: {
                settingsIconRow(
                    icon: "figure.walk", color: .blue,
                    label: NSLocalizedString("settings.travelStyle", comment: "Travel Style"),
                    value: preferences.soloTravelStyle.localizedTitle
                )
            }

            NavigationLink {
                CategoryPreferencesView()
                    .environment(preferences)
            } label: {
                settingsIconRow(
                    icon: "square.grid.2x2", color: .pink,
                    label: NSLocalizedString("settings.preferences", comment: "Category Preferences"),
                    value: String(
                        format: NSLocalizedString("settings.categories.value", comment: "Loved/hidden counts"),
                        preferences.preferredCategories.count,
                        preferences.dislikedCategories.count
                    )
                )
            }

            NavigationLink {
                VisibleCategoriesView()
                    .environment(preferences)
            } label: {
                settingsIconRow(
                    icon: "line.3.horizontal.decrease.circle", color: .indigo,
                    label: NSLocalizedString("settings.filter.visible_categories", comment: "Visible categories"),
                    value: "\(preferences.visibleCategories.count)/\(ExperienceCategory.allCases.count)"
                )
            }

            NavigationLink {
                CustomTagsView()
                    .environment(preferences)
            } label: {
                settingsIconRow(
                    icon: "tag", color: .purple,
                    label: NSLocalizedString("settings.filter.custom_tags", comment: "Custom tags"),
                    value: "\(preferences.customTags.count)"
                )
            }
        } header: {
            settingsSectionHeader("heart", label: NSLocalizedString("settings.personalize", comment: "Your Taste"))
        } footer: {
            Text(NSLocalizedString("settings.personalize.footer", comment: "Taste section footer"))
        }
    }

    // MARK: - 2. Discovery

    private var discoverySection: some View {
        Section {
            let displayedKm = draftDistanceKm ?? preferences.maxDistanceKm
            VStack(alignment: .leading, spacing: 8) {
                settingsIconRow(
                    icon: "location.magnifyingglass", color: .green,
                    label: NSLocalizedString("settings.maxDistance", comment: "Max Distance"),
                    value: Self.distanceLabel(displayedKm)
                )
                .accessibilityHidden(true)
                Slider(
                    value: Binding(
                        get: { draftDistanceKm ?? preferences.maxDistanceKm },
                        set: { draftDistanceKm = $0 }
                    ),
                    in: 1...25,
                    step: 0.5,
                    onEditingChanged: { editing in
                        if !editing, let draft = draftDistanceKm {
                            preferences.maxDistanceKm = draft
                            draftDistanceKm = nil
                            onDistanceCommitted?()
                        }
                    }
                )
                .tint(CompanionHomeStyle.accent)
                .accessibilityLabel(NSLocalizedString("settings.maxDistance", comment: "Max Distance"))
                .accessibilityValue(Self.distanceLabel(displayedKm))
            }

            Toggle(isOn: Binding(
                get: { preferences.notificationsEnabled },
                set: { enabled in
                    preferences.notificationsEnabled = enabled
                    if enabled {
                        Task { await notificationService.requestAuthorization() }
                    }
                }
            )) {
                settingsIconLabel(
                    icon: "bell.badge", color: .red,
                    label: NSLocalizedString("settings.notifications", comment: "Notifications")
                )
            }
        } header: {
            settingsSectionHeader("location.circle", label: NSLocalizedString("settings.discovery", comment: "Discovery"))
        } footer: {
            Text(NSLocalizedString("settings.discovery.footer", comment: "Discovery section footer"))
        }
    }

    // MARK: - 3. Appearance & Language

    private var appearanceSection: some View {
        Section {
            Picker(selection: Binding(
                get: { themeService.selectedOption },
                set: { themeService.selectedOption = $0 }
            )) {
                ForEach(ThemeService.ThemeOption.allCases) { option in
                    Text(option.localizedName).tag(option)
                }
            } label: {
                settingsIconLabel(
                    icon: "circle.lefthalf.filled", color: .indigo,
                    label: NSLocalizedString("settings.theme", comment: "Theme")
                )
            }
            .pickerStyle(.menu)

            Toggle(isOn: Binding(
                get: { HapticService.shared.isEnabled },
                set: { newValue in
                    HapticService.shared.isEnabled = newValue
                    if newValue {
                        HapticService.shared.impact(style: .light)
                    }
                }
            )) {
                settingsIconLabel(
                    icon: "hand.tap.fill", color: .purple,
                    label: NSLocalizedString("settings.haptics.toggle", comment: "Haptic Feedback")
                )
            }
            .accessibilityLabel(NSLocalizedString("settings.haptics.toggle.a11y", comment: "Toggle haptic feedback"))

            // Language collapsed from 3 checkmark rows to one menu picker.
            // A *real* change still schedules the restart alert (US-044).
            Picker(selection: Binding(
                get: { languageService.current },
                set: { option in
                    Haptics.selection()
                    if languageService.setLanguage(option) {
                        showingLanguageRestartAlert = true
                    }
                }
            )) {
                ForEach(LanguageService.Option.allCases) { option in
                    Text(languageOptionLabel(option)).tag(option)
                }
            } label: {
                settingsIconLabel(
                    icon: "globe", color: .blue,
                    label: NSLocalizedString("settings.language", comment: "Language")
                )
            }
            .pickerStyle(.menu)
        } header: {
            settingsSectionHeader("paintpalette", label: NSLocalizedString("settings.appearanceLanguage", comment: "Appearance & Language"))
        } footer: {
            Text(NSLocalizedString("settings.language.footer", comment: "Language footer"))
        }
        .alert(
            NSLocalizedString("settings.language.restart.title", comment: "Restart required"),
            isPresented: $showingLanguageRestartAlert
        ) {
            Button(NSLocalizedString("settings.language.restart.ok", comment: "OK")) {}
        } message: {
            Text(NSLocalizedString("settings.language.restart.message", comment: "Restart message"))
        }
    }

    private func languageOptionLabel(_ option: LanguageService.Option) -> String {
        switch option {
        case .system:
            return NSLocalizedString("settings.language.system", comment: "Follow system")
        case .english:
            return NSLocalizedString("settings.language.english", comment: "English")
        case .simplifiedChinese:
            return NSLocalizedString("settings.language.zh-Hans", comment: "Simplified Chinese")
        }
    }

    // MARK: - 4. Companion (US-012)

    /// US-012: Single experimental opt-in gate for the companion feature.
    /// false→true requires accepting the safety consent sheet; true→false
    /// is persisted immediately with no confirmation. When enabled, one hub
    /// link replaces the former 5 inline NavigationLinks.
    private var companionSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { preferences.companionEnabled },
                set: { newValue in
                    if newValue && !preferences.companionEnabled {
                        // false → true: gate behind safety consent
                        showingCompanionConsent = true
                    } else {
                        if !newValue { ProactiveNudgeScheduler.shared.setCompanionEventsEnabled(false) }
                        preferences.companionEnabled = newValue
                    }
                }
            )) {
                settingsIconLabel(
                    icon: "person.2.fill", color: .pink,
                    label: NSLocalizedString("settings.companion.toggle", comment: "Companion toggle label")
                )
            }

            if preferences.companionEnabled {
                NavigationLink {
                    CompanionHubView()
                        .environment(preferences)
                } label: {
                    settingsIconLabel(
                        icon: "person.2.wave.2", color: .teal,
                        label: NSLocalizedString("settings.companion.hub", comment: "Companion hub link")
                    )
                }

                FootprintReminderToggle(recorder: footprints)
            }
        } header: {
            settingsSectionHeader(
                "person.2",
                label: NSLocalizedString("settings.companion.header", comment: "Companion (Experimental) section header")
            )
        } footer: {
            Text(NSLocalizedString("settings.companion.footer", comment: "Companion section footer"))
        }
    }

    private var subscriptionPage: some View {
        List {
            settingsIconRow(
                icon: "crown", color: .orange,
                label: NSLocalizedString("settings.subscription", comment: "Subscription"),
                value: entitlementLabel
            )

            Button {
                Task { await runRestore() }
            } label: {
                HStack {
                    Text(NSLocalizedString("settings.restore", comment: "Restore purchases"))
                    Spacer()
                    if restoreInFlight {
                        ProgressView()
                    }
                }
            }
            .disabled(restoreInFlight)

            if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
                Link(destination: url) {
                    Label(NSLocalizedString("settings.manage", comment: "Manage subscription"), systemImage: "arrow.up.right.square")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("settings.subscription", comment: "Subscription"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            restoreToast ?? "",
            // Writable binding so any dismiss path clears the toast;
            // `.constant(...)` stayed true and could immediately re-present.
            isPresented: Binding(
                get: { restoreToast != nil },
                set: { if !$0 { restoreToast = nil } }
            ),
            actions: {
                Button(NSLocalizedString("common.ok", comment: "OK")) {
                    restoreToast = nil
                }
            }
        )
    }

    @ViewBuilder
    private var appleIDRow: some View {
        if isAnonymous == true {
            Button {
                Task { await runAppleLink() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "applelogo")
                        .frame(width: 28)
                        .foregroundStyle(.primary)
                    Text(NSLocalizedString("settings.saveWithApple", comment: "Save with Apple"))
                    Spacer()
                    if appleSignInInFlight {
                        ProgressView()
                    }
                }
            }
            .disabled(appleSignInInFlight)
            .foregroundStyle(.primary)
        } else if isAnonymous == false {
            HStack(spacing: 10) {
                Image(systemName: "applelogo")
                    .frame(width: 28)
                    .foregroundStyle(.secondary)
                Text(NSLocalizedString("settings.linkedToAppleID", comment: "Linked to Apple ID"))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "checkmark").foregroundStyle(.green)
            }
        }
    }

    private func runAppleLink() async {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              let window = scene.keyWindow else { return }

        appleSignInInFlight = true
        defer { appleSignInInFlight = false }

        let result = await appleSignInService.link(
            presentationAnchor: window,
            context: modelContext
        )

        switch result {
        case .linked:
            isAnonymous = false
            appleSignInToast = NSLocalizedString("settings.appleLink.success", comment: "Apple link success")
        case .cancelled:
            break  // silent — user deliberately dismissed the sheet
        case .failed:
            appleSignInToast = NSLocalizedString("settings.appleLink.failure", comment: "Apple link failure")
        }
    }

    private var dataPage: some View {
        List {
            if !Secrets.usesLocalOnlyRuntime {
                let access = CompanionLocationAccess.forOwner(account.identity.flatMap { UUID(uuidString: $0.userID) })
                Section {
                    Toggle(isOn: Binding(get: { access.isEnabled }, set: { access.setEnabled($0) })) {
                        Text(NSLocalizedString("settings.companionLocation", comment: "Allow location for Companion"))
                    }
                    .accessibilityIdentifier("settings.companionLocation")
                } footer: {
                    Text(NSLocalizedString("settings.companionLocation.detail", comment: "Scope of Companion location access"))
                }
            }
            if !Secrets.usesLocalOnlyRuntime, let owner = account.identity.flatMap({ UUID(uuidString: $0.userID) }) {
                Section {
                    Toggle(isOn: Binding(
                        get: { agentMemorySyncEnabled },
                        set: { enabled in
                            guard DeviceAgentMemoryStore.shared.setSyncEnabled(enabled, for: owner) else {
                                agentMemorySyncUpdateFailed = true
                                return
                            }
                            agentMemorySyncEnabled = enabled
                        }
                    )) {
                        Text(NSLocalizedString("settings.agentMemorySync", comment: "Agent memory sync toggle"))
                    }
                    .accessibilityIdentifier("settings.agentMemorySync")
                } footer: {
                    Text(NSLocalizedString("settings.agentMemorySync.detail", comment: "What Agent memory sync uploads"))
                }
                .onChange(of: owner, initial: true) { _, owner in
                    agentMemorySyncEnabled = AgentMemorySyncPreference.isEnabled(owner)
                }
            }
            dataAboutSection
            if FeatureFlags.backendSync, DeviceIdentityService.shared.anonymousUserId != nil,
               account.identity == nil {
                Section {
                    appleIDRow
                }
                .task { isAnonymous = await SupabaseClient.shared.isAnonymous }
                .alert(
                    appleSignInToast ?? "",
                    isPresented: Binding(
                        get: { appleSignInToast != nil },
                        set: { if !$0 { appleSignInToast = nil } }
                    )
                ) {
                    Button(NSLocalizedString("common.ok", comment: "OK")) { appleSignInToast = nil }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("settings.privacy.title", comment: "Data & Privacy"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(NSLocalizedString("settings.agentMemorySync.updateFailed", comment: "Sync preference update failed"),
               isPresented: $agentMemorySyncUpdateFailed) {
            Button(NSLocalizedString("common.ok", comment: "OK"), role: .cancel) { }
        }
        // P2.0 #204: forget-me result toast. Writable-binding pattern (see
        // the restoreToast alert above for why `.constant` was wrong).
        .alert(
            forgetMeToast ?? "",
            isPresented: Binding(
                get: { forgetMeToast != nil },
                set: { if !$0 { forgetMeToast = nil } }
            ),
            actions: {
                Button(NSLocalizedString("common.ok", comment: "OK")) {
                    forgetMeToast = nil
                }
            }
        )
        // Data-export result toast — covers the empty-data and write-failure
        // cases (success opens the share sheet instead of a toast). Same
        // writable-binding pattern as the two alerts above.
        .alert(
            exportToast ?? "",
            isPresented: Binding(
                get: { exportToast != nil },
                set: { if !$0 { exportToast = nil } }
            ),
            actions: {
                Button(NSLocalizedString("common.ok", comment: "OK")) {
                    exportToast = nil
                }
            }
        )
    }

    @ViewBuilder
    private var dataAboutSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { preferences.includeMapInExport },
                set: { preferences.includeMapInExport = $0 }
            )) {
                settingsIconLabel(
                    icon: "map", color: .teal,
                    label: NSLocalizedString("settings.exportMapPreview", comment: "Include map preview in exports")
                )
            }

            Button {
                let result = PersonalDataExporter.shared.exportEverything()
                let extraFiles: [PersonalDataExporter.File]
                do { extraFiles = try additionalExportFiles?() ?? [] }
                catch {
                    exportToast = NSLocalizedString("settings.exportData.toast.failure", comment: "Export write failed")
                    return
                }
                if result.isEmpty && extraFiles.isEmpty {
                    exportToast = NSLocalizedString(
                        "settings.exportData.toast.empty",
                        comment: "Export empty (nothing accrued yet)"
                    )
                    return
                }
                exportedFileURLs = Self.writeExportFiles(result.files + extraFiles)
                if exportedFileURLs.isEmpty {
                    exportToast = NSLocalizedString(
                        "settings.exportData.toast.failure",
                        comment: "Export write failed"
                    )
                } else {
                    showingExportShare = true
                }
            } label: {
                settingsIconLabel(
                    icon: "square.and.arrow.up", color: .blue,
                    label: NSLocalizedString("settings.exportData", comment: "Export my data")
                )
            }
            .sheet(isPresented: $showingExportShare) {
                DataExportActivitySheet(items: exportedFileURLs)
            }

            Button(role: .destructive) {
                showingForgetMeConfirm = true
            } label: {
                settingsIconLabel(
                    icon: "brain.head.profile", color: .orange,
                    label: NSLocalizedString("settings.forgetMe", comment: "Forget me")
                )
            }
            .confirmationDialog(
                NSLocalizedString("settings.forgetMe.confirm.title", comment: "Forget me confirm title"),
                isPresented: $showingForgetMeConfirm,
                titleVisibility: .visible
            ) {
                Button(NSLocalizedString("settings.forgetMe.confirm.action", comment: "Forget me action"), role: .destructive) {
                    let ok = MemoryDigestService.shared.forgetMe()
                    if !ok {
                        forgetMeToast = NSLocalizedString("settings.forgetMe.toast.failure", comment: "Forget me failure")
                    } else if DeviceAgentMemoryStore.shared.hasPendingCloudErasure {
                        forgetMeToast = NSLocalizedString("settings.agentMemorySync.erasurePending", comment: "Cloud erasure queued")
                    } else {
                        forgetMeToast = NSLocalizedString("settings.forgetMe.toast.success", comment: "Forget me success")
                    }
                }
                Button(NSLocalizedString("common.cancel", comment: "Cancel"), role: .cancel) {}
            } message: {
                Text(NSLocalizedString("settings.forgetMe.confirm.message", comment: "Forget me message"))
            }

            Button(role: .destructive) {
                showingClearConfirm = true
            } label: {
                settingsIconLabel(
                    icon: "trash", color: .red,
                    label: NSLocalizedString("settings.clearData", comment: "Clear all data")
                )
            }
            .confirmationDialog(
                NSLocalizedString("settings.clearData.confirm.title", comment: "Clear all data confirm"),
                isPresented: $showingClearConfirm,
                titleVisibility: .visible
            ) {
                Button(NSLocalizedString("settings.clearData.confirm.action", comment: "Clear"), role: .destructive) {
                    guard onClearAdditionalData?() != false else {
                        exportToast = NSLocalizedString("companion.clear_failed", value: "本机记录未能全部清除，请稍后重试。", comment: "Clear failure")
                        return
                    }
                    preferences.completedExperiences = []
                    preferences.favoritedExperiences = []
                    preferences.favoritedAt = [:]
                    preferences.visitHistory = [:]
                    preferences.pendingCheckIns = [:]
                    preferences.preferredCategories = []
                    preferences.dislikedCategories = []
                    experienceService.repo.clearAllUserData()
                }
                Button(NSLocalizedString("common.cancel", comment: "Cancel"), role: .cancel) {}
            } message: {
                Text(onClearAdditionalData == nil
                     ? NSLocalizedString("settings.clearData.confirm.message", comment: "Clear all data message")
                     : NSLocalizedString("companion.clear_confirm", value: "这会永久清除当前旅行对话、草稿、待办、同行选择、已完成体验、收藏与偏好。已保存的对话可从「我的」单独管理。已分享的副本仍在接收方。", comment: "Companion clear scope"))
            }
        }
        Section { LegalDocumentLinks() }
    }

    /// Write each exported `File` to a uniquely-scoped temp directory and
    /// return the URLs for the share sheet. A per-export subdirectory keeps
    /// filenames stable (the share target shows `roamorrow-visits-….csv`,
    /// not a UUID) while still avoiding collisions across repeat exports. A
    /// failed write aborts the export so a partial set cannot look complete.
    private static func writeExportFiles(_ files: [PersonalDataExporter.File]) -> [URL] {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("data-export-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var urls: [URL] = []
            for file in files {
                let url = dir.appendingPathComponent(file.filename)
                try file.contents.write(to: url, atomically: true, encoding: .utf8)
                urls.append(url)
            }
            return urls
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return []
        }
    }

    private var entitlementLabel: String {
        switch subscriptionService.entitlement {
        case .pro:        return NSLocalizedString("subscription.tier.pro", comment: "Subscription tier: Pro")
        case .proTrial:   return NSLocalizedString("subscription.tier.proTrial", comment: "Subscription tier: Pro trial")
        case .proExpired: return NSLocalizedString("subscription.tier.expired", comment: "Subscription tier: expired")
        case .free:       return NSLocalizedString("subscription.tier.free", comment: "Subscription tier: Free")
        }
    }

    private func runRestore() async {
        guard !restoreInFlight else { return }
        restoreInFlight = true
        defer { restoreInFlight = false }
        let success = await subscriptionService.restorePurchases()
        let outcome = RestoreOutcome.resolve(success: success, lastError: subscriptionService.lastError)
        restoreToast = outcome.message ?? NSLocalizedString("restore.success", comment: "Restore result")
    }

    static func distanceLabel(_ km: Double, locale: Locale = .current) -> String {
        if locale.measurementSystem == .us {
            return String(format: "%.1f mi", locale: locale, km * 0.621371)
        }
        // A 0.5 km step must remain distinguishable above 10 km, too.
        let format = km.rounded() == km ? "%.0f km" : "%.1f km"
        return String(format: format, locale: locale, km)
    }
}

// MARK: - Shared row helpers

/// US-020: Apple Settings-style section header with subheadline medium weight.
func settingsSectionHeader(_ symbol: String, label: String) -> some View {
    Label(label, systemImage: symbol)
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)
}

/// Keep values on one line when possible. Long translations and larger text
/// wrap beneath the title, still aligned to its leading edge.
@ViewBuilder
private func settingsValueLabel(_ label: String, value: String?) -> some View {
    if let value, !value.isEmpty {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Text(label).fixedSize()
                Spacer(minLength: 0)
                Text(value).foregroundStyle(.secondary).monospacedDigit().fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                Text(value).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    } else {
        Text(label)
    }
}

private func settingsGlyph(_ icon: String, color: Color) -> some View {
    Image(systemName: icon)
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(.white)
        .frame(width: 30, height: 30)
        .background(color, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
}

func settingsIconLabel(icon: String, color: Color, label: String) -> some View {
    HStack(spacing: 10) {
        settingsGlyph(icon, color: color)
        Text(label)
    }
}

func settingsIconRow(icon: String, color: Color, label: String, value: String) -> some View {
    HStack(spacing: 10) {
        settingsGlyph(icon, color: color)
        settingsValueLabel(label, value: value)
    }
    .accessibilityElement(children: .combine)
}

// MARK: - Travel Style (child page)

/// #130: The former inline 4-row travel style section, now a child page.
struct TravelStyleSettingsView: View {
    @Environment(UserPreferences.self) private var preferences

    var body: some View {
        List {
            Section {
                ForEach(UserPreferences.SoloTravelStyle.allCases) { style in
                    let isSelected = preferences.soloTravelStyle == style
                    Button {
                        Haptics.selection()
                        preferences.soloTravelStyle = style
                    } label: {
                        HStack(spacing: 12) {
                            settingsGlyph(travelStyleIcon(style), color: travelStyleColor(style))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(style.localizedTitle).font(.body)
                                Text(style.localizedDescription).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if isSelected {
                                Image(systemName: "checkmark").foregroundStyle(CompanionHomeStyle.accent)
                                    .fontWeight(.semibold).accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            } footer: {
                Text(NSLocalizedString("settings.travelStyle.footer", comment: "Travel style footer"))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("settings.travelStyle", comment: "Travel Style"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func travelStyleIcon(_ style: UserPreferences.SoloTravelStyle) -> String {
        switch style {
        case .explorer: return "map"
        case .worker: return "laptopcomputer"
        case .foodie: return "fork.knife"
        case .cultureSeeker: return "building.columns"
        }
    }

    private func travelStyleColor(_ style: UserPreferences.SoloTravelStyle) -> Color {
        switch style {
        case .explorer: return .blue
        case .worker: return .purple
        case .foodie: return .orange
        case .cultureSeeker: return .brown
        }
    }
}

// MARK: - Category Preferences (child page)

/// #130: Merges the former "Preferred" + "Hidden" sections into one page —
/// tap to love, swipe left to hide, hidden list underneath.
struct CategoryPreferencesView: View {
    @Environment(UserPreferences.self) private var preferences

    var body: some View {
        List {
            Section {
                ForEach(ExperienceCategory.allCases) { category in
                    let isPreferred = preferences.preferredCategories.contains(category)
                    let isDisliked = preferences.dislikedCategories.contains(category)
                    // Real Button (not a tap gesture) so VoiceOver / Switch
                    // Control get an activatable control with a selected state.
                    Button {
                        togglePreferred(category)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: category.symbol)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(category.color, in: Radius.shape(7))
                            Text(category.localizedTitle)
                            Spacer()
                            if isPreferred {
                                Image(systemName: "heart.fill").foregroundStyle(.pink)
                            } else if isDisliked {
                                Image(systemName: "hand.thumbsdown.fill").foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(category.localizedTitle))
                    .accessibilityValue(Text(categoryPreferenceStateLabel(isPreferred: isPreferred, isDisliked: isDisliked)))
                    .accessibilityAddTraits(isPreferred ? [.isSelected] : [])
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) { toggleDisliked(category) } label: {
                            Label(NSLocalizedString("settings.hide", comment: "Hide"), systemImage: "eye.slash")
                        }
                    }
                }
            } footer: {
                Text(NSLocalizedString("settings.preferences.footer", comment: "Category preferences footer"))
            }

            if !preferences.dislikedCategories.isEmpty {
                Section {
                    ForEach(preferences.dislikedCategories) { category in
                        HStack(spacing: 12) {
                            Image(systemName: category.symbol)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.secondary, in: Radius.shape(7))
                            Text(category.localizedTitle).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                Haptics.selection()
                                preferences.dislikedCategories.removeAll { $0 == category }
                            } label: {
                                // 44pt target for a small glyph + a contextual
                                // label naming which category comes back.
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                    .frame(width: HitTargetMetrics.minimum, height: HitTargetMetrics.minimum)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(String(
                                format: NSLocalizedString(
                                    "settings.hidden.remove.a11y",
                                    comment: "Show %@ again"
                                ),
                                category.localizedTitle
                            )))
                        }
                    }
                } header: {
                    settingsSectionHeader("eye.slash", label: NSLocalizedString("settings.hidden", comment: "Hidden Categories"))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("settings.preferences", comment: "Category Preferences"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func togglePreferred(_ category: ExperienceCategory) {
        Haptics.selection()
        preferences.dislikedCategories.removeAll { $0 == category }
        if preferences.preferredCategories.contains(category) {
            preferences.preferredCategories.removeAll { $0 == category }
        } else {
            preferences.preferredCategories.append(category)
        }
    }

    /// Spoken state for the row so VoiceOver reads back preferred/hidden, not
    /// just the category name. Pure so tests can pin the three states.
    static func categoryPreferenceState(isPreferred: Bool, isDisliked: Bool) -> String {
        if isPreferred {
            return NSLocalizedString("settings.category.state.preferred", comment: "Preferred")
        }
        if isDisliked {
            return NSLocalizedString("settings.category.state.hidden", comment: "Hidden")
        }
        return NSLocalizedString("settings.category.state.neutral", comment: "Not set")
    }

    private func categoryPreferenceStateLabel(isPreferred: Bool, isDisliked: Bool) -> String {
        Self.categoryPreferenceState(isPreferred: isPreferred, isDisliked: isDisliked)
    }

    private func toggleDisliked(_ category: ExperienceCategory) {
        Haptics.notify(.warning)
        preferences.preferredCategories.removeAll { $0 == category }
        if preferences.dislikedCategories.contains(category) {
            preferences.dislikedCategories.removeAll { $0 == category }
        } else {
            preferences.dislikedCategories.append(category)
        }
    }
}

// MARK: - Companion Hub (child page)

/// #130: Single destination replacing the former 5 inline companion
/// NavigationLinks in the main settings list.
struct CompanionHubView: View {
    @Environment(UserPreferences.self) private var preferences

    var body: some View {
        List {
            Section {
                NavigationLink {
                    CompanionProfileView()
                        .environment(preferences)
                } label: {
                    settingsIconLabel(
                        icon: "person.crop.circle", color: .indigo,
                        label: NSLocalizedString("settings.companion.profile", comment: "Companion profile link")
                    )
                }

                NavigationLink {
                    MyRequestsListView()
                } label: {
                    settingsIconLabel(
                        icon: "tray.and.arrow.up", color: .orange,
                        label: NSLocalizedString("settings.companion.requests", comment: "My recruitment requests link")
                    )
                }

                NavigationLink {
                    CompanionConversationsListView()
                } label: {
                    settingsIconLabel(
                        icon: "bubble.left.and.bubble.right", color: .teal,
                        label: NSLocalizedString("settings.companion.conversations", comment: "Joined conversations link")
                    )
                }

                // US-032: Discover recruiting routes
                NavigationLink {
                    DiscoverRecruitingRoutesView()
                        .environment(preferences)
                } label: {
                    settingsIconLabel(
                        icon: "map.fill", color: .green,
                        label: NSLocalizedString("settings.companion.discover.routes", comment: "Discover recruiting routes link")
                    )
                }

                // US-034: My hosted routes (approval queue entry point)
                NavigationLink {
                    MyHostedRoutesListView()
                } label: {
                    settingsIconLabel(
                        // anti-pattern-lint:allow standard Apple SF Symbol for key access, not gamification
                        icon: "person.badge.key.fill", color: .purple,
                        label: NSLocalizedString("settings.companion.hosted.routes", comment: "My hosted routes link")
                    )
                }
            } footer: {
                Text(NSLocalizedString("settings.companion.footer", comment: "Companion section footer"))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("settings.companion.hub", comment: "Companion hub"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Group Conversations List (US-037)

/// Lists all group-route conversations the current user participates in.
/// Replaces the US-012 stub with live SwiftData reads.
struct CompanionConversationsListView: View {
    @Environment(\.modelContext) private var modelContext
    // Use an explicit SortDescriptor array rather than the bare KeyPath +
    // `order:` overload of @Query. Under SWIFT_STRICT_CONCURRENCY=complete the
    // KeyPath overload triggers a "sending KeyPath risks data races" warning;
    // SortDescriptor is Sendable, so this form is clean.
    @Query(
        filter: #Predicate<ConversationRecord> { $0.type == "groupRoute" },
        sort: [SortDescriptor(\ConversationRecord.createdAt, order: .reverse)]
    ) private var records: [ConversationRecord]

    private var currentUserId: String? {
        DeviceIdentityService.shared.anonymousUserId
    }

    private var myGroupConversations: [Conversation] {
        let uid = currentUserId ?? ""
        return records.map(\.asValue).filter { $0.participantIds.contains(uid) }
    }

    var body: some View {
        List {
            if myGroupConversations.isEmpty {
                Text(NSLocalizedString(
                    "settings.companion.conversations.empty",
                    comment: "Empty state for joined conversations"
                ))
                .foregroundStyle(.secondary)
                .font(.subheadline)
            } else {
                ForEach(myGroupConversations) { conv in
                    NavigationLink {
                        ChatView(conversation: conv, currentUserId: currentUserId)
                    } label: {
                        GroupConversationRow(conversation: conv, modelContext: modelContext)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString(
            "settings.companion.conversations",
            comment: "Joined conversations title"
        ))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - GroupConversationRow

private struct GroupConversationRow: View {
    let conversation: Conversation
    let modelContext: ModelContext

    private var route: Route? {
        guard let rid = conversation.routeId else { return nil }
        return RouteStore(context: modelContext).get(RouteId(rawValue: rid))
    }

    private var memberCount: Int { conversation.participantIds.count }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.teal, in: RoundedRectangle(cornerRadius: 9))

            VStack(alignment: .leading, spacing: 3) {
                Text(route?.title ?? NSLocalizedString(
                    "companion.chat.group.unknownRoute",
                    comment: "Unknown route placeholder for group chat row"
                ))
                .font(.subheadline.weight(.medium))
                .lineLimit(1)

                Text(String(
                    format: NSLocalizedString(
                        "companion.chat.group.memberCount",
                        comment: "Group member count label, e.g. '3 members'"
                    ),
                    memberCount
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - SoloTravelStyle display helpers

extension UserPreferences.SoloTravelStyle {
    var localizedTitle: String {
        NSLocalizedString("style.\(rawValue).title", comment: "Travel style title")
    }
    var localizedDescription: String {
        NSLocalizedString("style.\(rawValue).description", comment: "Travel style description")
    }
}

#Preview {
    SettingsView()
        .environment(UserPreferences())
        .environment(LanguageService())
}

// MARK: - Visible Categories (US-007)

/// Multi-select list of the 8 built-in ExperienceCategory cases. Toggling a
/// checkbox writes through to `UserPreferences.visibleCategories` immediately,
/// which persists via the existing UserDefaults Codable blob.
struct VisibleCategoriesView: View {
    @Environment(UserPreferences.self) private var preferences

    var body: some View {
        List {
            Section {
                ForEach(ExperienceCategory.allCases) { category in
                    let isOn = preferences.visibleCategories.contains(category)
                    Button {
                        toggle(category)
                    } label: {
                        HStack(spacing: 12) {
                            settingsGlyph(category.symbol, color: category.color)
                            Text(category.localizedTitle)
                            Spacer(minLength: 0)
                            if isOn {
                                Image(systemName: "checkmark").foregroundStyle(CompanionHomeStyle.accent)
                                    .fontWeight(.semibold).accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(category.localizedTitle))
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            } footer: {
                Text(NSLocalizedString(
                    "settings.filter.visible_categories.footer",
                    comment: "Filter bar visible categories footer"
                ))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString(
            "settings.filter.visible_categories",
            comment: "Visible categories"
        ))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toggle(_ category: ExperienceCategory) {
        Haptics.selection()
        var next = preferences.visibleCategories
        if next.contains(category) {
            next.remove(category)
        } else {
            next.insert(category)
        }
        preferences.visibleCategories = next
    }
}

#Preview {
    NavigationStack {
        VisibleCategoriesView()
            .environment(UserPreferences())
    }
}

// MARK: - Custom Tags (US-009)

/// Management screen for `UserPreferences.customTags`. Lets the user add new
/// free-form tags via an inline text field + "Add" button, and remove existing
/// tags via swipe-to-delete. Mutations write through to `UserPreferences`
/// immediately, which `FilterBarView` observes and re-renders.
struct CustomTagsView: View {
    @Environment(UserPreferences.self) private var preferences

    @State private var draft: String = ""
    @State private var errorMessage: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    TextField(
                        NSLocalizedString(
                            "settings.filter.custom_tags.add_placeholder",
                            comment: "New tag placeholder"
                        ),
                        text: $draft
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($fieldFocused)
                    .onSubmit { addDraft() }
                    .onChange(of: draft) { _, _ in errorMessage = nil }

                    Button {
                        addDraft()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                    }
                    .accessibilityLabel(NSLocalizedString(
                        "settings.filter.custom_tags.add",
                        comment: "Add tag"
                    ))
                    .buttonStyle(.plain)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if preferences.customTags.isEmpty {
                    Text(NSLocalizedString(
                        "settings.filter.custom_tags.empty_state",
                        comment: "Empty custom tags hint"
                    ))
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                } else {
                    ForEach(preferences.customTags, id: \.self) { tag in
                        HStack(spacing: 12) {
                            Image(systemName: "tag.fill")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.purple, in: RoundedRectangle(cornerRadius: 7))
                            Text(tag)
                            Spacer()
                        }
                    }
                    .onDelete(perform: deleteTags)
                }
            } footer: {
                Text(NSLocalizedString(
                    "settings.filter.custom_tags.footer",
                    comment: "Custom tags footer"
                ))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString(
            "settings.filter.custom_tags",
            comment: "Custom tags"
        ))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func addDraft() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Haptics.notify(.error)
            errorMessage = NSLocalizedString(
                "settings.filter.custom_tags.empty_error",
                comment: "Empty tag error"
            )
            return
        }
        if preferences.customTags.contains(trimmed) {
            Haptics.notify(.error)
            errorMessage = NSLocalizedString(
                "settings.filter.custom_tags.duplicate_error",
                comment: "Duplicate tag error"
            )
            return
        }
        preferences.customTags.append(trimmed)
        Haptics.notify(.success)
        draft = ""
        errorMessage = nil
    }

    private func deleteTags(at offsets: IndexSet) {
        Haptics.impact(.light)
        var next = preferences.customTags
        next.remove(atOffsets: offsets)
        preferences.customTags = next
    }
}

#Preview {
    NavigationStack {
        CustomTagsView()
            .environment(UserPreferences())
    }
}

/// Wraps `UIActivityViewController` so the Settings data-export button can hand
/// the rendered files to the system share sheet. Mirrors the private wrapper in
/// `ShareSheet.swift`; kept file-private here to avoid coupling Settings to the
/// Experience share module.
private struct DataExportActivitySheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
