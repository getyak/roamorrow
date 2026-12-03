import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct CalendarCoordinationAgentSheet: View {
    let requestID: String
    let api: CalendarCoordinationClient
    @Environment(\.dismiss) private var dismiss
    @State private var connection: CalendarCoordinationClient.AgentConnection?
    @State private var busy = false
    @State private var notice: String?
    @State private var copiedToken = false

    var body: some View {
        NavigationStack {
            Form {
                if api.isCurrent {
                    Section {
                        Button(calendarCoordinationText("agent.issue")) {
                            run {
                                connection = try await api.issueAgentConnection(requestID)
                                copiedToken = false
                            }
                        }
                        .accessibilityIdentifier("calendarCoordination.agent.issue")
                    } footer: { Text(calendarCoordinationText("agent.scope")) }
                    if let connection, let expiry = connection.expiration {
                        Section {
                            Text(connection.cardURL.absoluteString).textSelection(.enabled)
                                .font(.footnote)
                            Button(calendarCoordinationText(copiedToken ? "agent.copied" : "agent.copyToken")) {
                                guard api.isCurrent, expiry > Date() else {
                                    notice = calendarCoordinationText("agent.expired")
                                    return
                                }
                                UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: connection.token]], options: [
                                    .localOnly: true, .expirationDate: min(expiry, Date().addingTimeInterval(120))
                                ])
                                copiedToken = true
                            }
                            .accessibilityIdentifier("calendarCoordination.agent.copyToken")
                            Text(expiry, format: .dateTime.hour().minute())
                                .font(.footnote).foregroundStyle(.secondary)
                        } header: { Text(calendarCoordinationText("agent.connection")) }
                        footer: { Text(calendarCoordinationText("agent.setup")) }
                    }
                    Section {
                        Button(role: .destructive) {
                            run {
                                try await api.revokeAgentConnection(requestID)
                                connection = nil
                                copiedToken = false
                                notice = calendarCoordinationText("agent.revoked")
                            }
                        } label: { Text(calendarCoordinationText("agent.revoke")) }
                        .accessibilityIdentifier("calendarCoordination.agent.revoke")
                    }
                }
                if busy { ProgressView() }
                if let notice { Text(notice).foregroundStyle(.secondary) }
            }
            .disabled(busy)
            .navigationTitle(calendarCoordinationText("agent.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(companionText("companion.common.done", "完成")) { dismiss() }
                }
            }
        }
        .onChange(of: api.isCurrent) { _, current in
            if !current { connection = nil; copiedToken = false; notice = nil }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard api.isCurrent, !busy else { return }
        busy = true
        notice = nil
        Task {
            defer { busy = false }
            do { try await action() }
            catch {
                if api.isCurrent, !Task.isCancelled { notice = calendarCoordinationText("agent.unavailable") }
            }
        }
    }
}
