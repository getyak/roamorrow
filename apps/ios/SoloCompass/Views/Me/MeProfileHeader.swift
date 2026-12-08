import SwiftUI

/// Real local identity, with a single clear route to profile editing.
struct MeProfileHeader: View {
    @Environment(UserPreferences.self) private var preferences
    @Environment(\.dynamicTypeSize) private var typeSize

    private var name: String {
        let handle = preferences.displayHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        return handle.isEmpty ? NSLocalizedString("me.profile.name", comment: "Default name") : handle
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 18))
        layout {
            Group {
                if preferences.companionAvatarEmoji == "🧭" {
                    Image(systemName: "safari")
                        .foregroundStyle(CompanionHomeStyle.ink)
                } else {
                    Text(preferences.companionAvatarEmoji)
                }
            }
                .font(.system(size: 34))
                .frame(width: 70, height: 70)
                .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 20))
                .overlay {
                    RoundedRectangle(cornerRadius: 20)
                        .strokeBorder(CompanionHomeStyle.seal.opacity(0.25), lineWidth: 1)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 7) {
                Text(name)
                    .font(.system(.largeTitle, design: .serif))
                    .foregroundStyle(CompanionHomeStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                Label(NSLocalizedString("me.profile.edit", comment: "Edit profile"), systemImage: "pencil")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CompanionHomeStyle.accent)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A quiet record of actual data; no progress or animated score is implied.
struct MeTravelCounts: View {
    let saved: Int
    let explored: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 32))
        layout {
            metric(saved, key: "me.stats.saved")
            metric(explored, key: "me.stats.explored")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityIdentifier("me.travel.counts")
    }

    private func metric(_ count: Int, key: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(count, format: .number)
                .font(.system(.largeTitle, design: .serif).weight(.regular))
                .foregroundStyle(CompanionHomeStyle.ink)
            Text(NSLocalizedString(key, comment: "Travel count"))
                .font(.subheadline).foregroundStyle(CompanionHomeStyle.secondaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
