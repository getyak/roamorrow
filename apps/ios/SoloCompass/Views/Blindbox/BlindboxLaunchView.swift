import SwiftUI

/// P2.3 #230: full-screen launch UI for a blindbox trip.
public struct BlindboxLaunchView: View {

    public enum Duration: String, CaseIterable, Identifiable {
        case oneHour = "1h"
        case threeHours = "3h"
        case allDay = "all-day"

        public var id: String { rawValue }
        var title: String {
            if self == .allDay { return NSLocalizedString("trip.import.allDay", comment: "All day") }
            return String.localizedStringWithFormat(NSLocalizedString("route.duration.hours", comment: "Hours"), Int(hours))
        }
        public var hours: Double {
            switch self {
            case .oneHour: return 1
            case .threeHours: return 3
            case .allDay: return 8
            }
        }
    }

    @State private var selected: Duration = .threeHours
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var typeSize
    public let onLaunch: (Duration) -> Void
    public let onDismiss: () -> Void

    public init(
        onLaunch: @escaping (Duration) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.onLaunch = onLaunch
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ZStack {
            LinearGradient(
                colors: [CompanionHomeStyle.paper, CompanionHomeStyle.outgoing],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Scrollable content + pinned actions (I13): large Dynamic
                // Type must never push the buttons off screen.
                ScrollView {
                    VStack(spacing: 28) {
                        Spacer(minLength: 8)
                        Image(systemName: "shippingbox")
                            .font(.largeTitle.weight(.light))
                            .foregroundStyle(CompanionHomeStyle.accent)
                            .accessibilityHidden(true)
                        Text(NSLocalizedString("blindbox.launch.title", comment: "Blindbox launch title"))
                            .font(.system(.largeTitle, design: .serif, weight: .semibold))
                            .foregroundStyle(CompanionHomeStyle.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(NSLocalizedString("blindbox.launch.subtitle", comment: "Blindbox launch explanation"))
                            .font(.callout)
                            .foregroundStyle(CompanionHomeStyle.secondaryInk)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 28)

                        if isEnabled {
                            if typeSize.isAccessibilitySize {
                                durationPicker.pickerStyle(.menu)
                            } else {
                                durationPicker.pickerStyle(.segmented).padding(.horizontal, 28)
                            }
                        } else {
                            Label(Duration.allCases.map(\.title).formatted(.list(type: .or)), systemImage: "clock")
                                .font(.subheadline)
                                .foregroundStyle(CompanionHomeStyle.accent)
                                .padding(.horizontal, 20)
                        }
                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity)
                }

                if isEnabled {
                    VStack(spacing: 8) {
                        Button(NSLocalizedString("blindbox.launch.open", comment: "Open")) { onLaunch(selected) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        Button(NSLocalizedString("blindbox.launch.notNow", comment: "Not now"), action: onDismiss)
                            .frame(minHeight: HitTargetMetrics.minimum)
                            .padding(.bottom, 20)
                    }
                }
            }
            .tint(CompanionHomeStyle.accent)
        }
    }

    private var durationPicker: some View {
        Picker(NSLocalizedString("blindbox.launch.duration", comment: "Duration"), selection: $selected) {
            ForEach(Duration.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}

#Preview {
    BlindboxLaunchView(onLaunch: { _ in }, onDismiss: {})
}
