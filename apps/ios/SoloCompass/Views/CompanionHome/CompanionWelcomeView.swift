import SwiftUI

struct CompanionWelcomeView: View {
    let onContinue: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                CompanionPortrait(style: .moss, size: 84)
                Text(verbatim: "Roamorrow")
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(companionText("companion.onboarding.privacy", "定位和麦克风由你授权。"))
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.secondaryInk)
            }
            .padding(.horizontal, 28)
            .padding(.top, 56)
            .padding(.bottom, 24)
            .frame(maxWidth: 520, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: onContinue) {
                Text(companionText("companion.onboarding.start", "开始同行"))
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(CompanionHomeStyle.paper)
                    .background(CompanionHomeStyle.ink, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("account.welcome.continue")
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(CompanionHomeStyle.paper)
            .overlay(alignment: .top) {
                Rectangle().fill(CompanionHomeStyle.line).frame(height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(CompanionHomeStyle.ink)
        .background { CompanionPaperSurface().ignoresSafeArea() }
        .interactiveDismissDisabled()
    }
}
