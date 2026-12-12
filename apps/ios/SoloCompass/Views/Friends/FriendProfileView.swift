import SwiftUI

/// FriendProfileView — read-only profile of *another* user (US-009).
///
/// Mirrors the `MyProfileEditView` (a.k.a. `CompanionProfileView`) identity
/// layout — large emoji on a warm gradient, handle, bio, languages with
/// flags — but presents it as a non-editable card so the viewer can decide to
/// add / invite / message the person.
///
/// The view is intentionally driven by a plain value (`FriendProfileData`) plus
/// a `FriendRelationState`, so it is previewable and unit-testable without
/// wiring into `FriendService`. Callers resolve the relation (via
/// `FriendService.relationState(with:)`) and the public profile, then hand both
/// in along with the action callbacks.
public struct FriendProfileView: View {
    /// The other user's public identity + trust signals.
    public let profile: FriendProfileData
    /// Relationship between the current user and this profile's owner.
    public let relation: FriendRelationState

    /// Non-friend → "Add Friend".
    public var onAddFriend: () -> Void
    /// Friend → "Message".
    public var onMessage: () -> Void
    /// Friend → "Invite to meetup".
    public var onInvite: () -> Void
    let isCodePreview: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    public init(
        profile: FriendProfileData,
        relation: FriendRelationState,
        onAddFriend: @escaping () -> Void = {},
        onMessage: @escaping () -> Void = {},
        onInvite: @escaping () -> Void = {},
        isCodePreview: Bool = false
    ) {
        self.profile = profile
        self.relation = relation
        self.onAddFriend = onAddFriend
        self.onMessage = onMessage
        self.onInvite = onInvite
        self.isCodePreview = isCodePreview
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                if !profile.bio.isEmpty { bioCard }
                if !profile.languages.isEmpty { languagesCard }
                trustStatRow
            }
            .padding(16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { actionDock }
    }

    // MARK: - Header (large emoji on gradient + handle)

    private var header: some View {
        VStack(spacing: 12) {
            Text(profile.avatarEmoji)
                .font(.system(size: 72))
                .frame(width: 120, height: 120)
                .background(
                    Circle().fill(CompanionHomeStyle.composerSurface.opacity(0.5))
                )
                .overlay(
                    Circle().stroke(CompanionHomeStyle.composerSurface.opacity(0.7), lineWidth: 2)
                )
                .accessibilityHidden(true)

            Text(profile.displayHandle.isEmpty
                 ? NSLocalizedString("friend.profile.handle.placeholder", comment: "Fallback when a friend has no handle")
                 : profile.displayHandle)
                .font(.title2.weight(.bold))
                .foregroundStyle(CompanionHomeStyle.ink)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(
            LinearGradient(
                colors: [CompanionHomeStyle.incoming, CompanionHomeStyle.outgoing],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - Bio

    private var bioCard: some View {
        profileCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(NSLocalizedString("friend.profile.bio.header", comment: "Bio card header"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                Text(profile.bio)
                    .font(.body)
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Languages with flags

    private var languagesCard: some View {
        profileCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(NSLocalizedString("friend.profile.languages.header", comment: "Languages card header"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
                FlowRow(spacing: 8) {
                    ForEach(profile.languages, id: \.self) { code in
                        languageChip(code)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func languageChip(_ code: String) -> some View {
        HStack(spacing: 6) {
            Text(LanguageDisplay.flag(for: code))
            Text(LanguageDisplay.name(for: code))
                .font(.subheadline)
                .foregroundStyle(CompanionHomeStyle.ink)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            Capsule().fill(CompanionHomeStyle.outgoing)
        )
    }

    // MARK: - Trust-signal stat row

    private var trustStatRow: some View {
        profileCard {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 16))
                : AnyLayout(HStackLayout(spacing: 0))
            layout {
                statItem(
                    value: profile.placesWalked,
                    label: NSLocalizedString("friend.profile.stat.placesWalked", comment: "Places walked stat label")
                )
                if !dynamicTypeSize.isAccessibilitySize { statDivider }
                statItem(
                    value: profile.routesJoined,
                    label: NSLocalizedString("friend.profile.stat.routesJoined", comment: "Routes joined stat label")
                )
                if !dynamicTypeSize.isAccessibilitySize { statDivider }
                statItem(
                    value: profile.friendCount,
                    label: NSLocalizedString("friend.profile.stat.friends", comment: "Friend count stat label")
                )
            }
        }
    }

    private func statItem(value: Int, label: String) -> some View {
        VStack(spacing: 4) {
            Text("\(value)")
                .font(.title3.weight(.bold))
                .foregroundStyle(CompanionHomeStyle.ink)
            Text(label)
                .font(.caption2)
                .foregroundStyle(CompanionHomeStyle.secondaryInk)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var statDivider: some View {
        Rectangle()
            .fill(CompanionHomeStyle.line)
            .frame(width: 1, height: 32)
    }

    // MARK: - Bottom fixed action dock

    @ViewBuilder
    private var actionDock: some View {
        VStack(spacing: 10) {
            switch relation {
            case .accepted where isCodePreview:
                Label(NSLocalizedString("friends.connected.label", comment: "Already connected"), systemImage: "person.2.fill")
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(minHeight: 44)
            case .accepted:
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 12))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    dockButton(
                        title: NSLocalizedString("friend.profile.action.message", comment: "Message a friend"),
                        systemImage: "bubble.left.and.bubble.right.fill",
                        prominent: true,
                        action: onMessage
                    )
                    dockButton(
                        title: NSLocalizedString("friend.profile.action.invite", comment: "Invite a friend to a meetup"),
                        systemImage: "person.2.fill",
                        prominent: false,
                        action: onInvite
                    )
                }
            case .none, .pending, .blocked:
                dockButton(
                    title: relation == .pending
                        ? NSLocalizedString("friend.profile.action.requestPending", comment: "Friend request already pending")
                        : NSLocalizedString("friend.profile.action.addFriend", comment: "Add friend"),
                    systemImage: relation == .pending ? "clock.fill" : "person.badge.plus",
                    prominent: true,
                    enabled: relation == .none,
                    action: onAddFriend
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(
            CompanionHomeStyle.composerSurface
                .overlay(alignment: .top) {
                    Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func dockButton(
        title: String,
        systemImage: String,
        prominent: Bool,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                Text(title)
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .foregroundStyle(prominent ? CompanionHomeStyle.paper : CompanionHomeStyle.accent)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(prominent ? CompanionHomeStyle.accent : CompanionHomeStyle.outgoing)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(prominent ? Color.clear : CompanionHomeStyle.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.55)
    }

    // MARK: - Shared profile card container

    @ViewBuilder
    private func profileCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(CompanionHomeStyle.composerSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(CompanionHomeStyle.line, lineWidth: 1)
            )
    }
}

// MARK: - FriendProfileData

/// Read-only view model for another user's profile. Pure value type so the
/// view can be previewed and tested without `FriendService`/`CompanionService`.
public struct FriendProfileData: Equatable, Sendable, Identifiable {
    /// `Identifiable` conformance for `.sheet(item:)` — the user is the identity.
    public var id: String { userId }
    public let userId: String
    public let displayHandle: String
    public let avatarEmoji: String
    public let bio: String
    public let languages: [String]
    /// Trust signal: experiences walked.
    public let placesWalked: Int
    /// Trust signal: companion routes joined / completed.
    public let routesJoined: Int
    /// Trust signal: number of confirmed friends (shown by default).
    public let friendCount: Int

    public init(
        userId: String,
        displayHandle: String,
        avatarEmoji: String,
        bio: String,
        languages: [String],
        placesWalked: Int,
        routesJoined: Int,
        friendCount: Int
    ) {
        self.userId = userId
        self.displayHandle = displayHandle
        self.avatarEmoji = avatarEmoji
        self.bio = bio
        self.languages = languages
        self.placesWalked = placesWalked
        self.routesJoined = routesJoined
        self.friendCount = friendCount
    }
}

// MARK: - LanguageDisplay (flag + localized name for ISO codes)

/// Maps ISO 639-1 language codes to a representative flag emoji and a localized
/// language name. Kept local to the friends profile surface; the flag is a
/// best-effort visual hint, not a country claim.
enum LanguageDisplay {
    private static let flags: [String: String] = [
        "en": "🇬🇧", "zh": "🇨🇳", "ja": "🇯🇵", "ko": "🇰🇷",
        "es": "🇪🇸", "fr": "🇫🇷", "de": "🇩🇪", "pt": "🇵🇹",
        "it": "🇮🇹", "th": "🇹🇭", "ar": "🇸🇦", "hi": "🇮🇳",
        "ru": "🇷🇺", "nl": "🇳🇱", "tr": "🇹🇷", "vi": "🇻🇳",
    ]

    static func flag(for code: String) -> String {
        flags[code.lowercased()] ?? "🏳️"
    }

    static func name(for code: String) -> String {
        let lower = code.lowercased()
        if let localized = Locale.current.localizedString(forLanguageCode: lower) {
            return localized.capitalized
        }
        return code.uppercased()
    }
}

// MARK: - FlowRow (wrapping HStack for language chips)

/// Minimal wrapping layout so language chips flow onto multiple lines instead
/// of clipping. Uses SwiftUI `Layout` (iOS 16+).
private struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rows: [[CGSize]] = [[]]
        var rowWidth: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if rowWidth + size.width > maxWidth, !(rows.last?.isEmpty ?? true) {
                rows.append([])
                rowWidth = 0
            }
            rows[rows.count - 1].append(size)
            rowWidth += size.width + spacing
        }
        let height = rows.reduce(0) { acc, row in
            acc + (row.map(\.height).max() ?? 0) + spacing
        } - spacing
        return CGSize(width: maxWidth == .infinity ? rowWidth : maxWidth, height: max(0, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Previews

#Preview("Non-friend") {
    FriendProfileView(
        profile: .previewSample,
        relation: .none
    )
}

#Preview("Friend") {
    FriendProfileView(
        profile: .previewSample,
        relation: .accepted
    )
}

#Preview("Pending") {
    FriendProfileView(
        profile: .previewSample,
        relation: .pending
    )
}

extension FriendProfileData {
    static let previewSample = FriendProfileData(
        userId: "user_preview_b",
        displayHandle: "wanderlust_mei",
        avatarEmoji: "🌊",
        bio: "Solo traveler, 12 countries. Coffee shops and hidden temples. Always up for a sunrise hike.",
        languages: ["en", "zh", "ja"],
        placesWalked: 47,
        routesJoined: 8,
        friendCount: 23
    )
}
