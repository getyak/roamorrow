import SwiftUI

/// Canonical public documents. Their bilingual content retains the published
/// legal documents; verify the deployed destinations before release.
enum LegalDocuments {
    static let privacyPolicy = URL(string: "https://roamorrow.com/privacy")
    static let termsOfService = URL(string: "https://roamorrow.com/terms")
}

/// Keep the same semantic links reachable before consent, in Settings and before purchase.
struct LegalDocumentLinks: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let url = LegalDocuments.privacyPolicy {
                document(NSLocalizedString("terms.links.privacy", comment: "Privacy policy"), url: url)
            }
            if let url = LegalDocuments.termsOfService {
                document(NSLocalizedString("terms.links.tos", comment: "Terms of service"), url: url)
            }
        }
        .font(.subheadline.weight(.medium))
        .tint(CompanionHomeStyle.accent)
    }

    private func document(_ title: String, url: URL) -> some View {
        Link(destination: url) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
    }
}

/// Keep a fixed action area only when there is enough room left for the
/// disclosure or profile form. Otherwise actions scroll with the content.
enum OnboardingLayout {
    static func pinsActions(verticalSizeClass: UserInterfaceSizeClass?, typeSize: DynamicTypeSize) -> Bool {
        verticalSizeClass != .compact && !typeSize.isAccessibilitySize
    }
}

/// First-launch Terms of Service + Privacy Policy + data-use disclosure.
/// App Store 审核 (Guideline 5.1.1) and PIPL/GDPR require a clear,
/// accept-or-quit gate before the app processes any personal data. We
/// piggyback the data-use summary (#63) into the same sheet so the user
/// reads everything once instead of being interrupted twice.
///
/// Storage: a single bool `SoloCompass.hasAcceptedTerms` in UserDefaults,
/// read at app launch via `TermsConsentSheet.hasAccepted`. No SwiftData /
/// UserPreferences snapshot involvement — the bit must survive every model
/// migration and codec failure, so it stays at the cheapest persistent layer.
public struct TermsConsentSheet: View {
    /// User confirmed acceptance — caller dismisses + bootstraps the rest of
    /// the app (location request, etc.).
    public var onAccept: () -> Void

    /// User refused. Caller usually exits or shows a "the app needs this to
    /// work" screen — Apple permits refuse-then-degrade but not silent-collect.
    public var onDecline: () -> Void

    private static let acceptedKey = "SoloCompass.hasAcceptedTerms"

    public static var hasAccepted: Bool {
        UserDefaults.standard.bool(forKey: acceptedKey)
    }

    /// Local refused-state. When true we render a permanent disabled-state
    /// screen instead of the consent form, keeping the fullScreenCover up so
    /// no map / AI / Supabase bootstrap runs (App Store 5.1.1 / PIPL: refusal
    /// must NOT silently grant access). User can tap "Review again" to return.
    @State private var declined: Bool = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    public init(onAccept: @escaping () -> Void, onDecline: @escaping () -> Void = {}) {
        self.onAccept = onAccept
        self.onDecline = onDecline
    }

    public var body: some View {
        Group {
            if declined {
                declinedScreen
            } else {
                consentScreen
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .tint(CompanionHomeStyle.accent)
        .background(CompanionHomeStyle.paper.ignoresSafeArea())
        .interactiveDismissDisabled()
    }

    private var pinsActions: Bool {
        OnboardingLayout.pinsActions(verticalSizeClass: verticalSizeClass, typeSize: dynamicTypeSize)
    }

    private var consentScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .font(.title)
                        .foregroundStyle(CompanionHomeStyle.accent)
                        .accessibilityHidden(true)
                    Text(NSLocalizedString("terms.title", comment: "Sheet title"))
                        .font(.system(.largeTitle, design: .serif))
                        .accessibilityAddTraits(.isHeader)
                    Text(NSLocalizedString("terms.intro", comment: "One-paragraph intro"))
                        .font(.body)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                        .lineSpacing(3)
                }

                VStack(alignment: .leading, spacing: 16) {
                    Text(NSLocalizedString("terms.dataUse.title", comment: "Data use header"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    disclosure("terms.dataUse.location", icon: "location")
                    disclosure("terms.dataUse.chat", icon: "bubble.left.and.bubble.right")
                    disclosure("terms.dataUse.noContacts", icon: "camera")
                    disclosure("terms.dataUse.noTrackers", icon: "lock.icloud")
                }

                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                    Text(NSLocalizedString("terms.links.title", comment: "Documents header"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, 8)
                    LegalDocumentLinks()
                }

                if !pinsActions { consentActions }
            }
            .padding(24)
            .frame(maxWidth: 600, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if pinsActions {
                VStack(spacing: 0) {
                    Divider()
                    consentActions
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                        .frame(maxWidth: 600)
                }
                .background(CompanionHomeStyle.paper)
            }
        }
    }

    private var consentActions: some View {
        VStack(spacing: 6) {
            Button {
                UserDefaults.standard.set(true, forKey: Self.acceptedKey)
                onAccept()
            } label: {
                Text(NSLocalizedString("terms.button.accept", comment: "Accept all"))
                    .font(.headline)
                    .foregroundStyle(CompanionHomeStyle.paper)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Button(role: .cancel) {
                declined = true
                onDecline()
            } label: {
                Text(NSLocalizedString("terms.button.decline", comment: "Decline"))
                    .font(.body)
                    .foregroundStyle(CompanionHomeStyle.accent)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .multilineTextAlignment(.center)
    }

    private var declinedScreen: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "hand.raised.fill")
                        .font(.largeTitle)
                        .foregroundStyle(CompanionHomeStyle.accent)
                        .accessibilityHidden(true)
                    Text(NSLocalizedString("terms.declined.title", comment: "Refused gate title"))
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(NSLocalizedString("terms.declined.body", comment: "Refused gate body"))
                        .font(.body)
                        .lineSpacing(3)
                        .foregroundStyle(CompanionHomeStyle.secondaryInk)
                    Button {
                        declined = false
                    } label: {
                        Text(NSLocalizedString("terms.declined.review", comment: "Return to consent"))
                            .font(.headline)
                            .foregroundStyle(CompanionHomeStyle.paper)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }

    private func disclosure(_ key: String, icon: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(minWidth: 24)
                .accessibilityHidden(true)
            Text(NSLocalizedString(key, comment: "Data use summary"))
                .font(.subheadline)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#Preview {
    TermsConsentSheet(onAccept: {}, onDecline: {})
}
