import MapKit
import SwiftUI

/// Account copies are displayed in their own timeline. They cannot resume a
/// local execution journal or run a previously approved action.
@MainActor
struct MeAgentActivity: View {
    let workspace: CompanionWorkspace
    let refresh: () async -> Void
    @State private var confirmClear = false

    var body: some View {
        List {
            Section {
                Toggle(label("me.cloud.enable"), isOn: Binding(
                    get: { workspace.uploadEnabled },
                    set: { enabled in
                        workspace.setUpload(enabled)
                        Task { await refresh() }
                    }))
                    .disabled(!workspace.canEnableUpload)
                    .accessibilityIdentifier("me.cloud.enable")
                if let key = statusKey {
                    Text(label(key)).font(.subheadline).foregroundStyle(.secondary)
                }
            } footer: {
                Text(label("me.cloud.disclosure"))
            }

            if !workspace.turns.isEmpty {
                Section {
                    ForEach(workspace.turns) { turn in
                        NavigationLink {
                            MeAgentTurnView(turn: turn, workspace: workspace)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(turn.userText).lineLimit(2)
                                Text(turn.occurredAt, format: .dateTime.year().month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text(label("me.cloud.conversations"))
                }
                .accessibilityIdentifier("me.cloud.history")
            }
            if workspace.canClearCloud {
                Button(label("me.cloud.clear"), role: .destructive) { confirmClear = true }
                    .accessibilityIdentifier("me.cloud.clear")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(label("me.desktop.agentActivity"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await refresh() }
                } label: {
                    Label(label("account.chatRuns.refresh"), systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .disabled(workspace.isWorking)
                .accessibilityIdentifier("me.cloud.refresh")
            }
        }
        .refreshable { await refresh() }
        .confirmationDialog(label("me.cloud.clear"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(label("me.cloud.clear"), role: .destructive) {
                Task { await workspace.clearCloud() }
            }
        } message: {
            Text(label("me.cloud.clearDetail"))
        }
    }

    private var statusKey: String? {
        switch workspace.status {
        case .idle, .loading: "me.desktop.checking"
        case .unavailable: "me.desktop.unavailable"
        case .clearedElsewhere: "me.cloud.clearedElsewhere"
        case .ready: workspace.turns.isEmpty ? "me.cloud.empty" : nil
        }
    }
}

@MainActor
private struct MeAgentTurnView: View {
    let turn: CompanionWorkspaceTurn
    let workspace: CompanionWorkspace

    var body: some View {
        ScrollView {
            if let turn = workspace.turns.first(where: { $0.id == turn.id }) {
                VStack(alignment: .leading, spacing: 18) {
                    Text(turn.occurredAt, format: .dateTime.year().month().day().hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                    message(turn.userText, symbol: "person.crop.circle", title: "me.cloud.you")
                    message(turn.assistantText, symbol: "sparkle", title: "me.desktop.agent")
                    if !turn.places.isEmpty {
                        MeWorkspaceMap(places: turn.places)
                            .frame(minHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 15))
                    }
                }
                .padding(24)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(label("me.desktop.agent"))
        .navigationBarTitleDisplayMode(.inline)
        .background(CompanionHomeStyle.desktopCanvas)
    }

    private func message(_ text: String, symbol: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(label(title), systemImage: symbol).font(.subheadline.weight(.semibold))
                .foregroundStyle(CompanionHomeStyle.accent)
            Text(text).textSelection(.enabled).foregroundStyle(CompanionHomeStyle.ink)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CompanionHomeStyle.incoming, in: .rect(cornerRadius: 14))
    }
}

@MainActor
struct MeWorkspaceMap: View {
    let places: [CompanionWorkspacePlace]
    @State private var coordinateSpace = MapKitCoordinateSpace.shared

    var body: some View {
        Map {
            ForEach(places) { place in
                if let coordinate = coordinateSpace.mapCoordinate(place.coordinate) {
                    Marker(place.name, coordinate: coordinate).tint(CompanionHomeStyle.accent)
                }
            }
        }
        .task(id: calibrationTargets) {
            await MapCalibrationTarget.refresh(calibrationTargets, using: coordinateSpace)
        }
        .accessibilityIdentifier("me.cloud.map")
    }
    private var calibrationTargets: [MapCalibrationTarget] {
        MapCalibrationTarget.targets(for: places.map(\.coordinate))
    }
}

private func label(_ key: String) -> String { NSLocalizedString(key, comment: "Account travel activity") }
