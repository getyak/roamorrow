import SwiftUI

/// Developer controls for OpenStreetMap queries.
struct DataSourceSettingsView: View {
    @State private var fetchLimit: Int = DataSourceSettings.poiFetchLimit
    @State private var state: ProbeState = .idle

    private enum ProbeState: Equatable {
        case idle
        case running
        case done(DataSourceProbe.Result)
    }

    var body: some View {
        List {
            fetchCountSection
            connectivitySection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("dev.dataSource.title", comment: "Data sources"))
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Fetch count

    private var fetchCountSection: some View {
        Section {
            Stepper(value: $fetchLimit,
                    in: DataSourceSettings.poiFetchLimitRange,
                    step: 5) {
                settingsIconRow(
                    icon: "dial.medium", color: .indigo,
                    label: NSLocalizedString("dev.dataSource.fetchCount.label", comment: "OpenStreetMap places"),
                    value: "\(fetchLimit)"
                )
            }
            .onChange(of: fetchLimit) { _, newValue in
                DataSourceSettings.poiFetchLimit = newValue
                Haptics.selection()
            }
        } header: {
            header("slider.horizontal.3",
                   NSLocalizedString("dev.dataSource.fetchCount.header", comment: "Fetch count"))
        } footer: {
            Text(NSLocalizedString("dev.dataSource.fetchCount.footer", comment: "Fetch count footer"))
        }
    }

    // MARK: - Connectivity

    private var connectivitySection: some View {
        Section {
            connectivityRow
        } header: {
            header("wifi",
                   NSLocalizedString("dev.dataSource.probe.header", comment: "Connectivity"))
        } footer: {
            Text(NSLocalizedString("dev.dataSource.probe.footer", comment: "Connectivity footer"))
        }
    }

    private var connectivityRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "globe.asia.australia")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.blue, in: RoundedRectangle(cornerRadius: 7))
                Text(NSLocalizedString("dev.dataSource.openMap.name", comment: "Data source name"))
                    .font(.body)
                Spacer()
                testButton
            }
            resultRow(state)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var testButton: some View {
        if state == .running {
            ProgressView()
                .accessibilityLabel(NSLocalizedString("dev.dataSource.openMap.name", comment: "Data source"))
                .accessibilityValue(NSLocalizedString("skeleton.loading", comment: "Testing"))
        } else {
            Button(NSLocalizedString("dev.dataSource.probe.test", comment: "Test")) {
                runProbe()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .accessibilityHint(NSLocalizedString("dev.dataSource.openMap.name", comment: "Data source"))
        }
    }

    @ViewBuilder
    private func resultRow(_ state: ProbeState) -> some View {
        if case let .done(result) = state {
            HStack(spacing: 6) {
                Image(systemName: result.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(result.ok ? .green : .red)
                Text(result.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let ms = result.latencyMs {
                    Spacer()
                    Text("\(ms) ms")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 40)
        }
    }

    private func runProbe() {
        state = .running
        Haptics.selection()
        Task {
            let result = await DataSourceProbe.probe()
            state = .done(result)
            Haptics.notify(result.ok ? .success : .error)
        }
    }

    // MARK: - Helpers

    private func header(_ symbol: String, _ label: String) -> some View {
        Label(label, systemImage: symbol)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
    }
}

#Preview {
    NavigationStack {
        DataSourceSettingsView()
    }
}
