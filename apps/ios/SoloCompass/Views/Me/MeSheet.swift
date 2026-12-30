import SwiftData
import SwiftUI

/// The personal hub: identity, travel archive, people, then preferences.
struct MeSheet: View {
    var pendingRequestCount: Int = 0
    var embedded = false
    var desktop = false
    var onOpenSettings: (() -> Void)? = nil
    var onExplore: (() -> Void)? = nil
    var onConversation: (() -> Void)? = nil
    var onFootprintsMap: (() -> Void)? = nil
    var latestConversationAt: Date? = nil
    var workspace: CompanionWorkspace? = nil
    var refreshWorkspace: (() async -> Void)? = nil
    var onOpenSavedChats: (() -> Void)? = nil
    var socialRequest: SocialRequest? = nil

    struct SocialRequest: Equatable {
        enum Destination: Equatable {
            case messages(String), friends
        }
        private let id = UUID()
        let destination: Destination

        init(destination: Destination) {
            self.destination = destination
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(UserPreferences.self) private var preferences
    @Environment(\.modelContext) private var modelContext
    @State private var showingSettings = false
    @State private var account = EmailAccountService.shared
    @State private var footprints = FootprintRecorder.shared
    @State private var profile: TravelerHarnessClient.Profile?
    @State private var accountStatus: AccountStatus = .checking
    @State private var hasSavedChats = false
    @State private var admin = AdminService.shared
    @State private var path: [MeDestination] = []
    @State private var handledInitialDestination = false

    private enum MeDestination: Hashable {
        case messages(deepLinkConversationId: String?)
        case friends, archive, account, reauthenticate, footprints, agentActivity, accountMap
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if desktop {
                    desktopHub
                } else {
                    mobileHub
                }
            }
            .tint(CompanionHomeStyle.accent)
            .accessibilityIdentifier("me.hub")
            .navigationTitle(desktop ? "" : text("me.title"))
            .navigationBarTitleDisplayMode(desktop ? .inline : .large)
            .toolbar(desktop && path.isEmpty ? .hidden : .visible, for: .navigationBar)
            .toolbarBackground(desktop ? CompanionHomeStyle.desktopCanvas : CompanionHomeStyle.paper, for: .navigationBar)
            .toolbar {
                if !desktop || !embedded {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button(action: openSettings) {
                            Image(systemName: "gearshape")
                                .font(.body).frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .accessibilityLabel(text("me.settings"))
                        .accessibilityIdentifier("me.settings.toolbar")
                        if !embedded {
                            Button(NSLocalizedString("common.done", comment: "Done")) { dismiss() }
                        }
                    }
                }
            }
            .task(id: account.identityGeneration) {
                refreshSavedChats()
                await admin.refreshRole()
                if admin.canModerate { await admin.refreshReports() }
            }
            .onReceive(NotificationCenter.default.publisher(for: ChatHistoryStore.didChange)) { _ in
                refreshSavedChats()
            }
            .navigationDestination(for: MeDestination.self) { destination in
                switch destination {
                case .messages(let conversationId):
                    if !Secrets.usesFirstPartyAccountAuth { ConversationListView(deepLinkConversationId: conversationId) }
                case .friends:
                    if !Secrets.usesFirstPartyAccountAuth { FriendsHubView() }
                case .archive:
                    ArchiveView(modelContainer: modelContext.container)
                case .account:
                    AccountSetupView(isSettings: true)
                case .reauthenticate:
                    AccountSetupView(isSettings: true, reauthenticate: true)
                case .footprints:
                    FootprintJournalView(inHistory: true)
                case .agentActivity:
                    if let workspace, let refreshWorkspace {
                        MeAgentActivity(workspace: workspace, refresh: refreshWorkspace)
                    }
                case .accountMap:
                    if let workspace {
                        MeWorkspaceMap(places: accountPlaces(in: workspace))
                            .navigationTitle(text("me.cloud.map"))
                            .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView(onClose: { showingSettings = false })
            }
            .onAppear {
                guard !handledInitialDestination else { return }
                handledInitialDestination = true
                #if DEBUG
                if !Secrets.usesFirstPartyAccountAuth, ProcessInfo.processInfo.arguments.contains("-openFriends"), path.isEmpty {
                    path = [.friends]
                }
                if ProcessInfo.processInfo.arguments.contains("-openArchive"), path.isEmpty {
                    path = [.archive]
                }
                if ProcessInfo.processInfo.arguments.contains("-openSettings") { openSettings() }
                #endif
            }
            .onChange(of: socialRequest, initial: true) { _, request in
                guard !Secrets.usesFirstPartyAccountAuth else { return }
                switch request?.destination {
                case .messages(let id): path = [.messages(deepLinkConversationId: id)]
                case .friends: path = [.friends]
                case nil: break
                }
            }
            .onChange(of: account.identityGeneration) { _, _ in
                path = []
                profile = nil
                accountStatus = .checking
            }
        }
    }

    private func refreshSavedChats() {
        guard onOpenSavedChats != nil else { return }
        hasSavedChats = !ChatHistoryStore().recentSessions(limit: 1).isEmpty
    }

    @ViewBuilder private var savedChatEntry: some View {
        if let onOpenSavedChats, hasSavedChats {
            separator
            Button(action: onOpenSavedChats) {
                MeHubRow(symbol: "bubble.left.and.text.bubble.right", title: text("me.archive.savedChats"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("me.savedChats")
        }
    }

    private var mobileHub: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                NavigationLink {
                    MyProfileEditView()
                } label: {
                    MeProfileHeader()
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("me.profile.edit")
                travelRecords
                if workspace != nil {
                    MeHubSection(title: text("me.desktop.activity")) {
                        agentActivityEntry
                        if let workspace, !accountPlaces(in: workspace).isEmpty {
                            separator
                            accountMapEntry
                        }
                    }
                }
                if !Secrets.usesFirstPartyAccountAuth { peopleSection }
                settingsSection
                moderationSection
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 24)
            .frame(maxWidth: 640).frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
    }

    private var desktopHub: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(text("me.title"))
                        .font(.system(.largeTitle, design: .serif, weight: .semibold))
                        .foregroundStyle(CompanionHomeStyle.ink)
                        .accessibilityAddTraits(.isHeader)
                    desktopIdentity
                    if viewport.size.width >= 790 && !typeSize.isAccessibilitySize {
                        HStack(alignment: .top, spacing: 24) {
                            desktopTravel
                            desktopSettings.frame(width: min(340, viewport.size.width * 0.32))
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 24) {
                            desktopTravel
                            desktopSettings
                        }
                    }
                }
                .padding(.horizontal, viewport.size.width >= 790 ? 36 : 22)
                .padding(.top, 24)
                .padding(.bottom, 36)
                .frame(maxWidth: 1120)
                .frame(maxWidth: .infinity)
            }
        }
        .background(CompanionHomeStyle.desktopCanvas.ignoresSafeArea())
        .task(id: account.identityGeneration) { await loadAccountProfile() }
        .refreshable { await loadAccountProfile(); refreshAccountActivity() }
    }

    private var desktopIdentity: some View {
        let destination: MeDestination = accountStatus == .expired ? .reauthenticate : .account
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) { desktopIdentityLabel; desktopAccountAction(destination) }
            VStack(alignment: .leading, spacing: 16) { desktopIdentityLabel; desktopAccountAction(destination) }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(CompanionHomeStyle.line)
                .allowsHitTesting(false)
        }
    }

    private var desktopIdentityLabel: some View {
        HStack(spacing: 16) {
            Image(systemName: account.identity == nil ? "safari" : "person.crop.circle.fill")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(width: 56, height: 56)
                .background(CompanionHomeStyle.desktopComposerSurface, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                let email = account.identity?.email
                let name = profile?.display_name.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(name.flatMap { $0.isEmpty ? nil : $0 } ?? email ?? text("me.desktop.guest"))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .privacySensitive()
                    .accessibilityIdentifier("me.desktop.identity")
                if name?.isEmpty == false, let email {
                    Text(email).font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .privacySensitive()
                }
                Label(text(accountStatusKey), systemImage: accountStatusSymbol)
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    .accessibilityIdentifier("me.desktop.accountStatus")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func desktopAccountAction(_ destination: MeDestination) -> some View {
        NavigationLink(value: destination) {
            Text(account.identity == nil ? text("account.signIn") :
                    (destination == .reauthenticate ? FootprintText.text("syncSignInAgain") : text("me.desktop.manageAccount")))
                .fixedSize()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .accessibilityIdentifier("me.desktop.account")
    }

    private var desktopTravel: some View {
        VStack(alignment: .leading, spacing: 20) {
            MeHubSection(title: text("me.desktop.activity")) {
                if let onConversation {
                    Button(action: onConversation) {
                        MeHubRow(symbol: "bubble.left", title: text("me.desktop.agent"),
                            subtitle: latestConversationAt?.formatted(date: .abbreviated, time: .shortened)
                                ?? text("me.desktop.conversationDetail"))
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("me.desktop.conversation")
                    separator
                }
                agentActivityEntry
                if let workspace, !accountPlaces(in: workspace).isEmpty {
                    separator
                    accountMapEntry
                }
                separator
                Button { onExplore?() } label: {
                    MeHubRow(symbol: "map", title: text("me.desktop.map"), subtitle: text("me.desktop.mapDetail"))
                }
                .buttonStyle(.plain).accessibilityIdentifier("me.desktop.map")
                separator
                NavigationLink(value: MeDestination.footprints) {
                    MeHubRow(symbol: "point.topleft.down.to.point.bottomright.curvepath",
                        title: text("footprints.title"), subtitle: footprintDetail)
                }
                .buttonStyle(.plain).accessibilityIdentifier("me.desktop.footprints")
                if let onFootprintsMap, footprints.isAccountReady, footprints.hasStarted {
                    separator
                    Button(action: onFootprintsMap) {
                        MeHubRow(symbol: "map.circle", title: text("me.desktop.footprintsMap"))
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("me.desktop.footprintsMap")
                }
            }
            travelRecords
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var desktopSettings: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !Secrets.usesFirstPartyAccountAuth { peopleSection }
            settingsSection
            moderationSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var travelRecords: some View {
        MeHubSection(title: desktop ? text("me.desktop.onThisMac") : nil) {
            if !preferences.favoritedExperiences.isEmpty || !preferences.completedExperiences.isEmpty {
                MeTravelCounts(saved: preferences.favoritedExperiences.count,
                               explored: preferences.completedExperiences.count)
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .background(CompanionHomeStyle.outgoing.opacity(0.65))
            }
            if !desktop {
                NavigationLink(value: MeDestination.footprints) {
                    MeHubRow(symbol: "point.topleft.down.to.point.bottomright.curvepath",
                        title: text("footprints.mapJournal"),
                        subtitle: footprints.hasStarted ? footprints.recordingStatus : text("footprints.setupTitle"))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("me.footprints")
                separator
            }
            NavigationLink(value: MeDestination.archive) {
                MeHubRow(symbol: "book.closed", title: text("me.archive.title"), subtitle: text("me.archive.detail"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("me.archive")
            savedChatEntry
            if !desktop && preferences.favoritedExperiences.isEmpty {
                separator
                emptyGuidance
            }
        }
    }

    private var settingsSection: some View {
        MeHubSection(title: text("me.section.account")) {
            if desktop {
                NavigationLink {
                    MyProfileEditView()
                } label: {
                    MeHubRow(symbol: "person.text.rectangle", title: text("me.profile.edit"))
                }
                .buttonStyle(.plain).accessibilityIdentifier("me.profile.edit")
                separator
            }
            EntitlementBanner()
            if desktop {
                separator
                Button(action: openSettings) {
                    MeHubRow(symbol: "slider.horizontal.3", title: text("me.settings"),
                             subtitle: text("me.settings.detail"))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("me.settings")
            }
        }
    }

    @ViewBuilder private var moderationSection: some View {
        if admin.canModerate {
            MeHubSection(title: text("me.admin.section")) {
                NavigationLink {
                    ModerationView()
                } label: {
                    MeHubRow(symbol: "shield.lefthalf.filled", title: text("me.moderation"),
                             badge: admin.reports.filter { $0.resolvedAt == nil }.count)
                }.buttonStyle(.plain)
            }
        }
    }

    private enum AccountStatus { case checking, connected, unavailable, expired }

    private var accountStatusSymbol: String {
        if Secrets.usesLocalOnlyRuntime { return "desktopcomputer" }
        guard account.identity != nil else { return "person.crop.circle" }
        switch accountStatus {
        case .checking: return "arrow.triangle.2.circlepath"
        case .connected: return "checkmark.circle"
        case .unavailable, .expired: return "exclamationmark.circle"
        }
    }

    private var accountStatusKey: String {
        if Secrets.usesLocalOnlyRuntime { return "me.desktop.localMode" }
        guard account.identity != nil else { return "me.desktop.guestDetail" }
        switch accountStatus {
        case .checking: return "me.desktop.checking"
        case .connected: return "me.desktop.connected"
        case .unavailable: return "me.desktop.unavailable"
        case .expired: return "harness.error.signInRequired"
        }
    }

    private var footprintDetail: String {
        guard let status = footprints.syncIndicator else {
            return FootprintText.text(account.identity == nil ? "syncSignInDetail" : "macJournalSyncDetail")
        }
        if status == .synced, let time = footprints.lastSyncedAt {
            return String.localizedStringWithFormat(text("me.desktop.footprintsSynced"),
                time.formatted(date: .abbreviated, time: .shortened))
        }
        return FootprintText.text(status.labelKey)
    }

    private func loadAccountProfile() async {
        guard let owner = account.identity else { return }
        let generation = account.identityGeneration
        do {
            let loaded = try await TravelerHarnessClient().profile()
            guard !Task.isCancelled, account.identity == owner, account.identityGeneration == generation else { return }
            profile = loaded
            accountStatus = .connected
        } catch {
            guard !Task.isCancelled, account.identity == owner, account.identityGeneration == generation else { return }
            accountStatus = (error as? TravelerHarnessClient.Failure) == .signInRequired ? .expired : .unavailable
        }
    }

    private func refreshAccountActivity() {
        footprints.syncNow()
        Task { await refreshWorkspace?() }
    }

    private var agentActivityEntry: some View {
        NavigationLink(value: account.identity == nil ? MeDestination.account : .agentActivity) {
            MeHubRow(symbol: "icloud", title: text("me.desktop.agentActivity"),
                subtitle: text("me.desktop.agentActivityDetail"))
        }
        .buttonStyle(.plain).accessibilityIdentifier("me.desktop.agentActivity")
    }

    private var accountMapEntry: some View {
        NavigationLink(value: MeDestination.accountMap) {
            MeHubRow(symbol: "mappin.and.ellipse", title: text("me.cloud.map"), subtitle: text("me.cloud.mapDetail"))
        }
        .buttonStyle(.plain).accessibilityIdentifier("me.cloud.openMap")
    }

    private func accountPlaces(in workspace: CompanionWorkspace) -> [CompanionWorkspacePlace] {
        guard workspace.canUseAccount else { return [] }
        var seen: Set<String> = []
        return workspace.turns.flatMap(\.places).filter { seen.insert($0.id).inserted }
    }

    private var peopleSection: some View {
        MeHubSection(title: text("me.section.people")) {
            NavigationLink { FriendsHubView() } label: {
                MeHubRow(symbol: "person.2", title: text("me.friends"), badge: pendingRequestCount)
            }
            .buttonStyle(.plain).accessibilityIdentifier("me.friends")
            separator
            NavigationLink { ConversationListView() } label: {
                MeHubRow(symbol: "bubble.left.and.bubble.right", title: text("me.messages"))
            }
            .buttonStyle(.plain).accessibilityIdentifier("me.messages")
            separator
            NavigationLink { CompanionProfileView() } label: {
                MeHubRow(symbol: "figure.2.arms.open", title: text("me.companion"))
            }
            .buttonStyle(.plain).accessibilityIdentifier("me.companion")
        }
    }

    private var emptyGuidance: some View {
        Button {
            if let onExplore { onExplore() } else { dismiss() }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "map")
                    .font(.title3).frame(width: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(text("me.empty.explore")).font(.body.weight(.medium))
                    Text(text("me.empty.note"))
                        .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "arrow.up.right").font(.caption.weight(.medium))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(CompanionHomeStyle.accent)
        .accessibilityIdentifier("me.explore")
    }

    private var separator: some View {
        Rectangle().fill(CompanionHomeStyle.line).frame(height: 0.5).padding(.leading, 58)
    }

    private func openSettings() {
        if let onOpenSettings { onOpenSettings() } else { showingSettings = true }
    }

    private func text(_ key: String) -> String { NSLocalizedString(key, comment: "Personal hub") }
}

// MARK: - Map avatar bubble

/// US-007: the top-right entry point into `MeSheet`. Lives in the map's
/// safe-area overlay (never the status bar). Shows a red dot when there are
/// pending friend requests so the hub is discoverable at a glance.
struct MapAvatarBubble: View {
    let hasPendingRequests: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Text(CompanionProfile.sample.avatarEmoji)
                    .font(.system(size: 22))
                    .frame(width: 44, height: 44)
                    // Plain thin material, NOT glassSurface: this bubble floats over the
                    // raw map in the top overlay row, and glass surfaces are forbidden
                    // over the map (markers scroll under it → sunGold vibrancy fringe).
                    // Thin material was the goal (regular too heavy) without glass.
                    .background(.thinMaterial, in: Circle())
                    .elevation(.card)

                if hasPendingRequests {
                    Circle()
                        .fill(CT.savedRed)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .offset(x: 2, y: -2)
                }
            }
        }
        .accessibilityLabel(Text(NSLocalizedString("me.avatar.a11y", comment: "Open personal hub")))
        .accessibilityValue(
            hasPendingRequests
                ? Text(NSLocalizedString("me.avatar.a11y.pending", comment: "Pending friend requests"))
                : Text("")
        )
        .accessibilityIdentifier("mapAvatarBubble")
    }
}

#Preview("MeSheet") {
    MeSheet(pendingRequestCount: 2)
        .environment(UserPreferences())
        .environment(SubscriptionService())
}
