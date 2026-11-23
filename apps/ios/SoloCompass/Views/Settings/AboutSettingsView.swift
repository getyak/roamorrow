import SwiftUI
import UIKit

enum AppBuildInfo {
    static var version: String { bundleValue("CFBundleShortVersionString") }
    static var build: String { bundleValue("CFBundleVersion") }
    static var display: String { "\(version) (\(build))" }

    private static func bundleValue(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "—"
    }
}

struct AboutSettingsView<PrivacyPage: View>: View {
    let privacyPage: PrivacyPage
    @AppStorage("roamorrow.localDeveloperMode") private var developerMode = false
    @State private var copied = false

    var body: some View {
        List {
            Section {
                LabeledContent("settings.about.version", value: AppBuildInfo.version)
                    .accessibilityIdentifier("settings.about.version")
                LabeledContent("settings.about.build", value: AppBuildInfo.build)
                    .accessibilityIdentifier("settings.about.build")
                Button {
                    UIPasteboard.general.string = "Roamorrow \(AppBuildInfo.display)"
                    copied = true
                } label: {
                    Label {
                        Text(NSLocalizedString(copied ? "settings.about.copied" : "settings.about.copy",
                                               comment: "Copy version action"))
                    } icon: {
                        Image(systemName: "doc.on.doc")
                    }
                }
                .accessibilityIdentifier("settings.about.copy")
            } header: {
                Text(verbatim: "Roamorrow")
            }

            Section {
                Toggle("settings.about.developerMode", isOn: $developerMode)
                    .accessibilityIdentifier("settings.about.developerMode")
                if developerMode {
                    NavigationLink {
                        LocalFootprintToolsView(privacyPage: privacyPage)
                    } label: {
                        Label("settings.about.localData", systemImage: "externaldrive")
                    }
                    .accessibilityIdentifier("settings.about.localData")
                }
            } footer: {
                Text("settings.about.developerModeDetail")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("settings.about.title")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LocalFootprintToolsView<PrivacyPage: View>: View {
    let privacyPage: PrivacyPage
    @State private var recorder = FootprintRecorder.shared
    @State private var presentedJournal: FootprintJournalIdentity?
    @State private var resultMessage: String?

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    FootprintSettingsView()
                } label: {
                    Label("footprints.settingsTitle", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                Button("settings.about.clearFootprintCopies", role: .destructive) {
                    presentedJournal = recorder.journalIdentity
                }
                .disabled(!recorder.canClearDownloadedCopies)
                .accessibilityIdentifier("settings.about.clearFootprintCopies")
            } footer: {
                Text("settings.about.clearFootprintCopiesDetail")
            }

            Section {
                NavigationLink {
                    privacyPage
                } label: {
                    Label("settings.about.manageLocalData", systemImage: "hand.raised")
                }
            }
        }
        .navigationTitle("settings.about.localData")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "settings.about.clearFootprintCopies",
            isPresented: Binding(get: { presentedJournal != nil }, set: { if !$0 { presentedJournal = nil } }),
            titleVisibility: .visible,
            presenting: presentedJournal
        ) { journal in
            Button("settings.about.clearFootprintCopies", role: .destructive) { clearCopies(for: journal) }
            Button("common.cancel", role: .cancel) {}
        } message: { _ in
            Text("settings.about.clearFootprintCopiesDetail")
        }
        .alert(
            resultMessage ?? "",
            isPresented: Binding(get: { resultMessage != nil }, set: { if !$0 { resultMessage = nil } })
        ) {
            Button("common.ok") { resultMessage = nil }
        }
    }

    private func clearCopies(for journal: FootprintJournalIdentity) {
        do {
            let removed = try recorder.clearDownloadedCopies(for: journal)
            resultMessage = removed == 0
                ? NSLocalizedString("settings.about.noFootprintCopies", comment: "No downloaded copies")
                : String.localizedStringWithFormat(
                    NSLocalizedString("settings.about.clearedFootprintCopies", comment: "Number of copies cleared"),
                    removed
                )
        } catch {
            resultMessage = NSLocalizedString("settings.about.clearFootprintCopiesFailed", comment: "Clear copies failed")
        }
    }
}
