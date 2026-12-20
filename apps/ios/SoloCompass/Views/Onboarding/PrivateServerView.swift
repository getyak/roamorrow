import SwiftUI
import PhotosUI
import CoreImage
#if !targetEnvironment(macCatalyst)
import VisionKit
#endif

struct PrivateServerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var server = ""
    @State private var password = ""
    @State private var invitation: PrivateConnection?
    @State private var image: PhotosPickerItem?
    @State private var scanner = false
    @State private var issue: String?
    @State private var needsSettings = false
    @State private var working = false
    @State private var attempt: Task<Void, Never>?
    let prepare: EmailAccountService.PrepareNewAccount?
    let connected: @MainActor () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label(accountText("private.title"), systemImage: "macbook.and.iphone")
                        .font(.system(.title2, design: .serif).weight(.semibold))
                    Text(accountText("private.subtitle")).font(.subheadline).foregroundStyle(.secondary)
                    #if targetEnvironment(macCatalyst)
                    Button {
                        openURL(URL(string: "roamorrow-host://setup")!) { ok in
                            if !ok { issue = accountText("private.missing") }
                        }
                    } label: {
                        Label(accountText("private.setup"), systemImage: "server.rack").foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("private.deploy")
                    #else
                    Button {
                        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable { scanner = true }
                        else { issue = accountText("private.noCamera") }
                    } label: {
                        Label(accountText("private.scan"), systemImage: "qrcode.viewfinder")
                            .font(.headline).foregroundStyle(.white).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("private.scan")
                    .sheet(isPresented: $scanner) {
                        NavigationStack {
                            InvitationScanner { raw in scanner = false; read(raw) }
                                .navigationTitle(accountText("private.scan"))
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar { Button(accountText("private.cancel")) { scanner = false } }
                        }
                    }
                    #endif
                    PhotosPicker(selection: $image, matching: .images) {
                        Label(accountText("private.photo"), systemImage: "photo").frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .task(id: image) {
                        guard let image else { return }
                        defer { self.image = nil }
                        guard let bytes = try? await image.loadTransferable(type: Data.self),
                              let ci = CIImage(data: bytes),
                              let reader = CIDetector(ofType: CIDetectorTypeQRCode, context: nil),
                              let raw = reader.features(in: ci).compactMap({ ($0 as? CIQRCodeFeature)?.messageString }).first else {
                            issue = accountText("private.invalid"); return
                        }
                        read(raw)
                    }
                    Divider()
                    if let invitation {
                        if invitation.lan != nil {
                            Label(accountText("private.local"),systemImage:"wifi").font(.callout)
                        }
                        Text(invitation.origin.absoluteString).font(.body.monospaced()).textSelection(.enabled)
                        Button(accountText("private.manual")) { self.invitation = nil; issue = nil; needsSettings = false }
                    } else {
                        VStack(alignment: .leading, spacing: 9) {
                            Text(accountText("private.manual")).font(.headline)
                            TextField(accountText("private.name"), text: $server)
                                .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                                .accessibilityIdentifier("private.server")
                            SecureField(accountText("private.password"), text: $password)
                                .textContentType(.password).accessibilityIdentifier("private.password")
                        }.textFieldStyle(.roundedBorder).controlSize(.large)
                    }
                    Text(accountText("private.scope")).font(.footnote).foregroundStyle(.secondary)
                    DisclosureGroup(accountText("private.how")) {
                        Text(accountText("private.guide")).font(.subheadline).padding(.top, 8)
                    }
                }
                .padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity)
                .allowsHitTesting(!working)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) { connectionBar }
            .background(CompanionHomeStyle.paper)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(accountText("private.cancel")) { attempt?.cancel(); dismiss() }
                }
            }
        }
        .tint(CompanionHomeStyle.accent)
        .onDisappear { attempt?.cancel(); password = ""; invitation = nil }
    }

    private var connectionBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue {
                Text(issue)
                    .font(.callout)
                    .foregroundStyle(CompanionHomeStyle.issue)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("private.issue")
                if needsSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                    Button(accountText("private.openSettings")) { openURL(settings) }
                        .accessibilityIdentifier("private.openSettings")
                }
            }
            Button(action: connect) {
                Text(accountText(working ? "private.connecting" : "private.connect"))
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .overlay(alignment: .leading) {
                        if working { ProgressView().tint(.white).padding(.leading, 6) }
                    }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("private.connect")
            .disabled(invitation == nil && (server.isEmpty || password.isEmpty))
            .allowsHitTesting(!working)
        }
        .transaction { $0.animation = nil }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
    }

    private func read(_ raw: String) {
        needsSettings = false
        invitation = PrivateConnection(qr: raw)
        password = ""
        issue = invitation == nil ? accountText("private.invalid") : nil
    }

    private func connect() {
        guard !working else { return }
        guard let origin = invitation?.origin ?? PrivateConnection.origin(server) else {
            issue = accountText("private.badServer"); return
        }
        working = true
        // Keep the current message in place while retrying, including during keyboard dismissal.
        let code = invitation
        attempt = Task { @MainActor in
            defer { working = false }
            do {
                try await EmailAccountService.shared.connectPrivate(origin, password: password, ticket: code?.ticket, lan: code?.lan, prepareNewAccount: prepare)
                password = ""
                connected()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                needsSettings = error is PrivateRoute.AccessIssue
                switch error {
                case PrivateRoute.AccessIssue.localNetwork: issue = accountText("private.localDenied")
                case PrivateRoute.AccessIssue.wirelessData: issue = accountText("private.wirelessDenied")
                case EmailAccountService.Failure.rejected:
                    issue = accountText(code == nil ? "private.wrongPassword" : "private.expired")
                case EmailAccountService.Failure.network:
                    issue = accountText(code?.lan == nil ? "private.tailnet" : "private.wifi")
                default: issue = error.localizedDescription
                }
                UIAccessibility.post(notification: .announcement, argument: issue)
            }
        }
    }
}

#if !targetEnvironment(macCatalyst)
private struct InvitationScanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeCoordinator() -> Delegate { Delegate(found) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() } catch { Task { @MainActor in found("") } }
        return scanner
    }
    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Delegate) {
        scanner.stopScanning()
    }
    @MainActor final class Delegate: NSObject, DataScannerViewControllerDelegate {
        var found: ((String) -> Void)?
        init(_ found: @escaping (String) -> Void) { self.found = found }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let qr) in addedItems {
                if let value = qr.payloadStringValue { found?(value); found = nil; scanner.stopScanning(); break }
            }
        }
    }
}
#endif
