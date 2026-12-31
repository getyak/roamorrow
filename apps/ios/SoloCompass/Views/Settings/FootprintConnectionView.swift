import SwiftUI
import UIKit

@MainActor
struct FootprintConnectionView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var recorder = FootprintRecorder.shared
    @State private var account = EmailAccountService.shared
    @State private var status: FootprintCloudStatus?
    @State private var statusGeneration: UInt64?
    @State private var statusUnavailable = false
    @State private var retryCount = 0
    @State private var endpointCopied = false
    @State private var confirmation: Revocation?
    @State private var revoking = false
    @State private var message: String?

    private enum Revocation: String, Identifiable {
        case oauth, legacy
        var id: Self { self }
        var titleKey: String { self == .oauth ? "mcp.revoke" : "footprints.revoke" }
        var detailKey: String { self == .oauth ? "mcp.revokeDetail" : "footprints.revokeDetail" }
        var resultKey: String { self == .oauth ? "mcp.revoked" : "footprints.revoked" }
    }

    private struct StatusQuery: Equatable {
        let generation: UInt64
        let accountReady: Bool
        let grantRevision: Int
        let retryCount: Int
        let active: Bool
    }

    private var currentStatus: FootprintCloudStatus? {
        statusGeneration == account.identityGeneration ? status : nil
    }

    private func t(_ key: String) -> String { NSLocalizedString(key, comment: "Footprint connections") }

    var body: some View {
        Form {
            if account.identity == nil {
                Section {
                    NavigationLink {
                        AccountSetupView(isSettings: true)
                    } label: {
                        Label(accountText("account.signIn"), systemImage: "person.crop.circle")
                    }
                    .accessibilityIdentifier("footprints.connectSignIn")
                } footer: {
                    Text(t("mcp.signInRequired"))
                }
            } else {
                connectionSection

                if recorder.isAccountReady && !Secrets.usesLocalOnlyRuntime {
                    Section {
                        Toggle(t("footprints.cloud"), isOn: Binding(
                            get: { recorder.cloudEnabled },
                            set: { recorder.setCloud($0) }
                        ))
                        .accessibilityIdentifier("footprints.mcp.sync")
                        if let state = recorder.syncIndicator {
                            Label(t("footprints." + state.labelKey), systemImage: state.symbol)
                        }
                    } footer: {
                        Text(t(recorder.cloudEnabled ? "footprints.cloudDetail" : "mcp.syncOff"))
                    }
                }

                if currentStatus?.agentAccess == true {
                    Section {
                        Button(t("footprints.revoke"), role: .destructive) { confirmation = .legacy }
                            .accessibilityIdentifier("footprints.revokeGrant")
                    } footer: {
                        Text(t("mcp.legacyDetail"))
                    }
                }
            }
        }
        .navigationTitle(t("footprints.agent"))
        .navigationBarTitleDisplayMode(.inline)
        .disabled(revoking)
        .task(id: StatusQuery(generation: account.identityGeneration, accountReady: recorder.isAccountReady,
                              grantRevision: recorder.grantRevision,
                              retryCount: retryCount, active: scenePhase == .active)) {
            if scenePhase == .active && recorder.isAccountReady { await refreshStatus() }
        }
        .onChange(of: account.identityGeneration) { _, _ in
            status = nil
            statusGeneration = nil
            statusUnavailable = false
            endpointCopied = false
            confirmation = nil
            message = nil
        }
        .alert(item: $confirmation) { action in
            Alert(title: Text(t(action.titleKey)), message: Text(t(action.detailKey)),
                  primaryButton: .destructive(Text(t(action.titleKey))) { revoke(action) },
                  secondaryButton: .cancel(Text(t("footprints.cancel"))))
        }
    }

    private var connectionSection: some View {
        Section {
            if currentStatus?.oauthConnected == true {
                Label(t("mcp.connected"), systemImage: "checkmark.circle")
                    .accessibilityIdentifier("footprints.codexConnected")
            }
            if currentStatus?.oauthAvailable == true, let endpoint = recorder.endpoint {
                VStack(alignment: .leading, spacing: 8) {
                    Text(endpoint.absoluteString)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    Button(t(endpointCopied ? "footprints.endpointCopied" : "footprints.copyEndpoint"),
                           systemImage: endpointCopied ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.string = endpoint.absoluteString
                        endpointCopied = true
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("footprints.copyEndpoint")
                    .task(id: endpointCopied) {
                        guard endpointCopied else { return }
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        endpointCopied = false
                    }
                }
                Text(t("mcp.instructions"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if statusGeneration == account.identityGeneration && statusUnavailable {
                Label(t("footprints.connectionError"), systemImage: "exclamationmark.circle")
                    .foregroundStyle(CompanionHomeStyle.issue)
                Button(t("mcp.retry"), systemImage: "arrow.clockwise") {
                    statusUnavailable = false
                    retryCount += 1
                }
            } else if recorder.endpoint == nil || currentStatus != nil {
                Text(t("mcp.unavailable")).foregroundStyle(.secondary)
            } else {
                ProgressView().accessibilityLabel(t("mcp.loading"))
            }
            if currentStatus?.oauthConnected == true {
                Button(t("mcp.revoke"), role: .destructive) { confirmation = .oauth }
                    .accessibilityIdentifier("footprints.revokeOAuth")
            }
        } header: {
            Text(t("mcp.title"))
        } footer: {
            Text(t("mcp.scope"))
            if let message {
                Text(message).accessibilityAddTraits(.updatesFrequently)
            }
        }
    }

    private func refreshStatus() async {
        let generation = account.identityGeneration
        let grantRevision = recorder.grantRevision
        guard recorder.isAccountReady, recorder.endpoint != nil else { return }
        do {
            let value = try await recorder.cloudStatus()
            guard !Task.isCancelled, account.identityGeneration == generation,
                  recorder.grantRevision == grantRevision else { return }
            status = value
            statusGeneration = generation
            statusUnavailable = false
        } catch {
            guard !Task.isCancelled, account.identityGeneration == generation,
                  recorder.grantRevision == grantRevision else { return }
            status = nil
            statusGeneration = generation
            statusUnavailable = true
        }
    }

    private func revoke(_ action: Revocation) {
        let generation = account.identityGeneration
        guard account.identity != nil else { return }
        revoking = true
        message = nil
        Task {
            defer { revoking = false }
            guard account.identityGeneration == generation else { return }
            do {
                switch action {
                case .oauth: try await recorder.revokeOAuth()
                case .legacy: try await recorder.revokeGrant()
                }
                guard account.identityGeneration == generation else { return }
                status = nil
                statusUnavailable = false
                message = t(action.resultKey)
            } catch {
                if account.identityGeneration == generation { message = t("footprints.connectionError") }
            }
        }
    }
}
