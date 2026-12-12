import SwiftUI

/// Companion discovery list — shows anonymized companion posts from the
/// companion-discover Edge Function.
///
/// US-011: Each row shows emoji handle, blurb, dates, and categories.
/// No real user identities or coordinates are displayed.
/// US-012: Each row has a "Send request" button that opens the request sheet.
public struct DiscoverListView: View {
    let cityCode: String

    @State private var service: CompanionService
    @State private var selectedPost: DiscoverPost?
    @State private var requestActionIds: [String: String] = [:]
    /// US-016: post tapped to open the trust-gated [Add Friend] detail.
    @State private var addFriendTarget: DiscoverPost?
    @State private var sentRequestIds: Set<String> = []
    @State private var reportTarget: DiscoverPost?
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var showPostSheet = false

    public init(cityCode: String, service: CompanionService = .shared) {
        self.cityCode = cityCode
        _service = State(initialValue: service)
    }

    public var body: some View {
        Group {
            if service.isLoading {
                loadingView
            } else if let error = service.lastError {
                errorView(message: error)
            } else if service.discoverPosts.isEmpty {
                emptyStateView
            } else {
                postList
            }
        }
        .navigationTitle(NSLocalizedString("companion.discover.title", comment: "Discover nav title"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await loadPosts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(service.isLoading)
                .accessibilityLabel(NSLocalizedString("companion.discover.refresh.a11y", comment: "Refresh accessibility label"))
            }
        }
        .task { await loadPosts() }
        .overlay(alignment: .bottom) {
            if let msg = errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(msg)
                        .font(.subheadline)
                        .lineLimit(2)
                }
                .foregroundStyle(CT.savedRed)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(msg)
            }
        }
        .animation(.easeInOut, value: errorMessage)
        .overlay(alignment: .bottom) {
            if let msg = successMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                    Text(msg)
                        .font(.subheadline)
                        .lineLimit(2)
                }
                .foregroundStyle(CT.verifiedGreen)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel(msg)
            }
        }
        .animation(.easeInOut, value: successMessage)
        .sheet(item: $selectedPost) { post in
            SendRequestSheet(post: post, onSendAsync: { note in
                await sendRequest(to: post, note: note)
            })
        }
        .sheet(isPresented: $showPostSheet) {
            OpenForCompanionsSheet(itinerary: Self.newAvailabilityItinerary(cityCode: cityCode))
        }
        .sheet(item: $reportTarget) { post in
            ReportBlockSheet(
                targetPostId: post.id,
                targetLabel: post.handle
            ) {
                // Remove blocked post from the list immediately.
                service.discoverPosts.removeAll { $0.id == post.id }
            }
        }
        .sheet(item: $addFriendTarget) { post in
            DiscoverPostDetailView(post: post)
        }
    }

    // MARK: - Subviews

    private var loadingView: some View {
        ScrollView {
            CompanionSkeletonList(rows: 5)
        }
    }

    private func errorView(message: String) -> some View {
        ContentUnavailableView {
            Label(
                NSLocalizedString("companion.discover.error.title", comment: "Error title"),
                systemImage: "exclamationmark.triangle"
            )
        } description: {
            Text(message)
        } actions: {
            Button {
                Haptics.impact(.light)
                Task { await loadPosts() }
            } label: {
                Label(
                    NSLocalizedString("companion.discover.error.retry", comment: "Retry button"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.borderedProminent)
            .accessibilityHint(NSLocalizedString("companion.discover.error.retry.hint", comment: "Retry accessibility hint"))
        }
    }

    private var emptyStateView: some View {
        EmptyCompanionState(onPostTapped: { showPostSheet = true })
    }

    private var postList: some View {
        List {
            ForEach(service.discoverPosts, id: \.id) { post in
                DiscoverPostRow(
                    post: post,
                    hasSentRequest: sentRequestIds.contains(post.id),
                    onSendRequest: { selectedPost = post },
                    onReport: { reportTarget = post },
                    onAddFriend: { addFriendTarget = post }
                )
            }
        }
        .listStyle(.insetGrouped)
        .refreshable { await loadPosts() }
    }

    // MARK: - Actions

    private static func newAvailabilityItinerary(cityCode: String) -> Itinerary {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.timeZone = .current
        let now = Date()
        let startDate = fmt.string(from: now)
        let endDate = fmt.string(from: Calendar.current.date(byAdding: .day, value: 7, to: now) ?? now)
        let isoFmt = ISO8601DateFormatter()
        let ts = isoFmt.string(from: now)
        return Itinerary(
            id: ItineraryId(rawValue: "cta_\(cityCode)_\(UUID().uuidString)"),
            ownerId: DeviceIdentityService.shared.deviceID,
            title: cityCode,
            cityCode: cityCode,
            startDate: startDate,
            endDate: endDate,
            experienceIds: [],
            note: nil,
            openToCompanions: true,
            createdAt: ts,
            updatedAt: ts
        )
    }

    private func loadPosts() async {
        Haptics.impact(.light)
        let params = CompanionDiscoverParams(cityCode: cityCode)
        await service.fetchDiscovery(params: params)
    }

    private func sendRequest(to post: DiscoverPost, note: String?) async -> Result<Void, Error> {
        let actionId = requestActionIds[post.id] ?? UUID().uuidString
        requestActionIds[post.id] = actionId
        let result = await CompanionPostActionService.shared.perform(
            .request, postId: post.id, actionId: actionId, note: note
        )
        switch result {
        case .success:
            withAnimation(.easeInOut) { sentRequestIds.insert(post.id) }
            Haptics.notify(.success)
            let msg = NSLocalizedString("companion.request.sent.confirm", comment: "Companion request sent confirmation toast")
            successMessage = msg
            UIAccessibility.post(notification: .announcement, argument: msg)
            Task {
                try? await Task.sleep(for: .seconds(3))
                successMessage = nil
            }
        case .failure:
            break // The sheet owns its retained draft and retry feedback.
        }
        return result
    }
}

// MARK: - EmptyCompanionState

private struct EmptyCompanionState: View {
    let onPostTapped: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(NSLocalizedString("companion.discover.empty.title", comment: "No companions found title"),
                  systemImage: "person.2")
        } description: {
            Text(NSLocalizedString("companion.discover.empty.description", comment: "No companions found description"))
        } actions: {
            Button {
                Haptics.impact(.light)
                onPostTapped()
            } label: {
                Text(NSLocalizedString("companion.discover.empty.cta", comment: "Post your availability CTA"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityHint(NSLocalizedString("companion.discover.empty.cta.hint", comment: "Post availability hint"))
        }
    }
}

// MARK: - DiscoverPostRow

private struct DiscoverPostRow: View {
    let post: DiscoverPost
    let hasSentRequest: Bool
    let onSendRequest: () -> Void
    let onReport: () -> Void
    /// US-016: open the trust-gated [Add Friend] detail for this post.
    let onAddFriend: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                Text(post.handle)
                    .font(.system(size: 36))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(post.blurb)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)

                    if let from = post.activeFrom, let to = post.activeTo {
                        Text(formattedDateRange(from: from, to: to))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !post.categories.isEmpty {
                categoryPills
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { sendButton; addFriendButton }
                VStack(spacing: 8) { sendButton; addFriendButton }
            }
            .controlSize(.large)
        }
        .padding(.vertical, 8)
        .contextMenu {
            Button {
                onAddFriend()
            } label: {
                Label(
                    NSLocalizedString("friend.add.state.add", comment: "Add friend menu item"),
                    systemImage: "person.badge.plus"
                )
            }
            Button(role: .destructive) {
                onReport()
            } label: {
                Label(
                    NSLocalizedString("companion.report.block.menu", comment: "Report or block menu item"),
                    systemImage: "flag"
                )
            }
        }
    }

    private var categoryPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(post.categories, id: \.self) { cat in
                    Text(cat.capitalized)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(CT.actionTintAdaptive.opacity(0.12))
                        )
                        .foregroundStyle(CT.actionTintAdaptive)
                }
            }
        }
    }

    private var sendButton: some View {
        Button {
            Haptics.selection()
            onSendRequest()
        } label: {
            Label(
                hasSentRequest
                    ? NSLocalizedString("companion.request.sent", comment: "Request already sent")
                    : NSLocalizedString("companion.request.send", comment: "Send companion request"),
                systemImage: hasSentRequest ? "checkmark.circle.fill" : "paperplane"
            )
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(hasSentRequest ? .green : CT.actionTintAdaptive)
        .disabled(hasSentRequest)
        // No overlaid `.simultaneousGesture(DragGesture(minimumDistance:0))`
        // press-scale: this row sits in a List, where a zero-distance drag
        // competes with the list's own scroll recognizer and flashes a phantom
        // press-down as the user scrolls past. `.bordered` already provides a
        // system press state, so the hand-rolled scale was both redundant and a
        // scroll conflict. Matches the sibling addFriendButton.
    }

    /// US-016: opens the trust-gated [Add Friend] detail for this post.
    private var addFriendButton: some View {
        Button {
            Haptics.selection()
            onAddFriend()
        } label: {
            Label(
                NSLocalizedString("friend.add.state.add", comment: "Add friend"),
                systemImage: "person.badge.plus"
            )
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(CT.actionTintAdaptive)
    }

    private func formattedDateRange(from: String, to: String) -> String {
        guard let fromDate = CivilDay.parse(from), let toDate = CivilDay.parse(to) else {
            return "\(from) – \(to)"
        }
        let display = DateFormatter()
        display.dateStyle = .medium
        display.timeStyle = .none
        if fromDate == toDate { return display.string(from: fromDate) }
        return "\(display.string(from: fromDate)) – \(display.string(from: toDate))"
    }
}

// MARK: - Preview

#Preview("With posts") {
    NavigationStack {
        DiscoverListView(cityCode: "TYO")
    }
    .environment(UserPreferences())
}

#Preview("Empty state") {
    NavigationStack {
        DiscoverListView(cityCode: "DPS")
    }
    .environment(UserPreferences())
}

#Preview("Loading skeleton") {
    NavigationStack {
        ScrollView {
            CompanionSkeletonList(rows: 5)
        }
        .navigationTitle(NSLocalizedString("companion.discover.title", comment: "Discover nav title"))
        .navigationBarTitleDisplayMode(.large)
    }
    .environment(UserPreferences())
}
