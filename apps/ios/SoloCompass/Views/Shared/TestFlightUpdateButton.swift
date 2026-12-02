import SwiftUI
import UIKit

struct TestFlightUpdateButton: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var release: TestFlightUpdate?
    @State private var nextCheckAt: ContinuousClock.Instant?
    @State private var isOpening = false
    @State private var showOpenError = false

    private static let testFlightURLs = [
        "itms-beta://beta.itunes.apple.com/v1/app/6766460734",
        "itms-beta://"
    ]

    var body: some View {
        ZStack {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if let release {
                Button {
                    Task { await openTestFlight(release) }
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(CT.actionTintAdaptive)
                        .frame(width: 32, height: 32)
                        .background(.thinMaterial, in: Circle())
                        .overlay { Circle().strokeBorder(CT.actionTintAdaptive.opacity(0.3)) }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isOpening)
                .accessibilityLabel("appUpdate.available")
                .accessibilityValue(Text(verbatim: release.version))
                .accessibilityHint("appUpdate.open.hint")
                .accessibilityIdentifier("app.testFlightUpdate")
            }
        }
        .task(id: scenePhase) { await checkForUpdatesWhileActive() }
        .alert("appUpdate.open.failure.title", isPresented: $showOpenError) {
            Button("appUpdate.open.failure.dismiss", role: .cancel) { }
        } message: {
            Text("appUpdate.open.failure.message")
        }
    }

    private func checkForUpdatesWhileActive() async {
        guard scenePhase == .active else { return }
        #if DEBUG
        if let fixture = UserDefaults.standard.string(forKey: "testflightUpdateFixture") {
            let version = fixture == "current" ? AppBuildInfo.version : fixture
            apply(TestFlightUpdate(version: version, build: AppBuildInfo.build, minimumOS: "17.0",
                                   expiresAt: Int(Date.now.timeIntervalSince1970) + 3600))
            return
        }
        #endif
        guard await AppBuildInfo.isTestFlightInstall(), !Task.isCancelled else { return }
        let clock = ContinuousClock()
        while !Task.isCancelled {
            if let release, !release.isUnexpired(at: .now) { self.release = nil }
            if let nextCheckAt, nextCheckAt > clock.now {
                do { try await clock.sleep(until: nextCheckAt) } catch { return }
            }
            await refresh()
        }
    }

    private func refresh() async {
        let latest = await TestFlightUpdateClient.latest()
        guard !Task.isCancelled else { return }
        nextCheckAt = ContinuousClock.now.advanced(by: .seconds(300))
        apply(latest)
    }

    private func apply(_ latest: TestFlightUpdate?) {
        let isAvailable = latest?.isAvailable(installedVersion: AppBuildInfo.version, installedBuild: AppBuildInfo.build,
                                              os: ProcessInfo.processInfo.operatingSystemVersion, now: .now) == true
        release = isAvailable ? latest : nil
    }

    private func openTestFlight(_ release: TestFlightUpdate) async {
        guard !isOpening else { return }
        guard release.isUnexpired(at: .now) else {
            self.release = nil
            return
        }
        isOpening = true
        defer { isOpening = false }
        for url in Self.testFlightURLs.compactMap(URL.init(string:)) {
            if await UIApplication.shared.open(url) { return }
        }
        showOpenError = true
    }
}
