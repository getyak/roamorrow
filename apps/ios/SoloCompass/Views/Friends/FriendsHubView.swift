import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// Keep the canonical validation shared with manual entry. Never turn an
/// arbitrary scan into a code by dropping characters inside it.
enum FriendCodeScan {
    static func parse(_ payload: String) -> FriendCode? {
        let tokens = payload.uppercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" }
        let codes = tokens.map(String.init).filter(FriendCode.isValidFormat)
        guard codes.count == 1, let code = codes.first else { return nil }
        return FriendCode(rawValue: code)
    }
}

/// The personal hub's Friends screen, with inline lookup and opt-in sharing.
struct FriendsHubView: View {
    @State private var service: FriendService
    private let autoRefresh: Bool

    // Inline add-by-code state (lifted from the old AddFriendSheet).
    @State private var typedCode = ""
    @State private var isRedeeming = false
    @State private var redeemError: String?
    @State private var resolvedProfile: FriendProfileData?
    @State private var isScanning = false
    @State private var scannedCode: FriendCode?
    @FocusState private var enteringCode: Bool
    @State private var isSending = false
    @State private var didSend = false

    // My shareable code (collapsible).
    @State private var showMyCode = false
    @State private var myCode: FriendCode?
    @State private var isLoadingMyCode = false
    @State private var myCodeError: String?
    @State private var didCopy = false

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(service: FriendService = .shared, autoRefresh: Bool = true, initiallyShowsMyCode: Bool = false) {
        _service = State(initialValue: service)
        self.autoRefresh = autoRefresh
        _showMyCode = State(initialValue: initiallyShowsMyCode)
        _myCode = State(initialValue: initiallyShowsMyCode ? service.myFriendCode : nil)
    }

    private var normalisedTyped: String {
        typedCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private var canRedeem: Bool {
        FriendCode.isValidFormat(normalisedTyped) && !isRedeeming
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                lookup
                myCodeSection

                if !service.incomingRequests.isEmpty || !service.friends.isEmpty {
                    relationships
                } else if service.isLoading {
                    ProgressView().padding(.vertical, 32)
                } else {
                    emptyHint
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(CompanionHomeStyle.paper)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(NSLocalizedString("me.friends", comment: "Friends"))
        .navigationBarTitleDisplayMode(.inline)
        .task { if autoRefresh { await service.refresh() } }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: redeemError)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: showMyCode)
        .sheet(isPresented: $isScanning, onDismiss: finishScan) { scannerSheet }
        .sheet(item: $resolvedProfile, onDismiss: { didSend = false }) { profile in previewSheet(profile: profile) }
    }

    private var cardBg: Color { CompanionHomeStyle.composerSurface }
    private var cardBorder: Color { CompanionHomeStyle.line }
    private var titleColor: Color { CompanionHomeStyle.ink }
    private var subtleColor: Color { CompanionHomeStyle.secondaryInk }

    private var lookup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(NSLocalizedString("friends.add.mode.addFriend", comment: "Add friend"))
                .font(.headline)
                .foregroundStyle(titleColor)
                .accessibilityAddTraits(.isHeader)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                codeField
                Button {
                    enteringCode = false
                    Haptics.impact(.light)
                    isScanning = true
                } label: {
                    if typeSize.isAccessibilitySize {
                        Label(NSLocalizedString("friends.redeem.scan", comment: "Scan code"), systemImage: "qrcode.viewfinder")
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 48)
                    } else {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 21, weight: .medium))
                            .frame(width: 48, height: 48)
                            .background(CompanionHomeStyle.outgoing, in: .rect(cornerRadius: 14))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(CompanionHomeStyle.accent)
                .disabled(isRedeeming)
                .accessibilityLabel(NSLocalizedString("friends.inline.scan.a11y", comment: "Scan friend QR"))
            }
            if let redeemError {
                Label(redeemError, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(CompanionHomeStyle.issue)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
    }

    private var codeField: some View {
        HStack(spacing: 4) {
            TextField(NSLocalizedString("friends.inline.search.placeholder", comment: "Friend code"),
                      text: $typedCode, prompt: Text(verbatim: "SOLO-XXXX-XXXX"))
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .focused($enteringCode)
                .privacySensitive()
                .disabled(isRedeeming)
                .onChange(of: typedCode) { _, newValue in
                    let upper = newValue.uppercased()
                    if upper != newValue { typedCode = upper }
                    redeemError = nil
                }
                .onSubmit {
                    if canRedeem {
                        Task { await redeem() }
                    } else {
                        redeemError = NSLocalizedString("friends.redeem.error.format", comment: "Invalid code")
                    }
                }
            if isRedeeming {
                ProgressView().frame(width: 44, height: 44)
            } else {
                Button {
                    Task { await redeem() }
                } label: {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.title2)
                        .foregroundStyle(canRedeem ? CompanionHomeStyle.accent : subtleColor.opacity(0.45))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canRedeem)
                .accessibilityLabel(NSLocalizedString("friends.inline.lookup.a11y", comment: "Look up friend"))
            }
        }
        .padding(.leading, 14).padding(.trailing, 2).padding(.vertical, 2)
        .background(cardBg, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(enteringCode ? CompanionHomeStyle.accent : cardBorder, lineWidth: enteringCode ? 1.5 : 1)
                .allowsHitTesting(false)
        }
    }

    // MARK: - My friend code (collapsible)

    private var myCodeSection: some View {
        VStack(spacing: 0) {
            Button {
                Haptics.selection()
                enteringCode = false
                showMyCode.toggle()
                if showMyCode, myCode == nil { Task { await loadMyCode() } }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(CompanionHomeStyle.accent)
                        .frame(width: 28)
                    Text(
                        showMyCode
                            ? NSLocalizedString("friends.inline.myCode.hide", comment: "Hide my code")
                            : NSLocalizedString("friends.inline.myCode.show", comment: "Show my code")
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(titleColor)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(subtleColor)
                        .rotationEffect(.degrees(showMyCode ? 180 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showMyCode {
                Divider().overlay(cardBorder)
                myCodeExpanded
                    .privacySensitive()
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(cardBorder, lineWidth: 1)
                )
        )
    }

    @ViewBuilder
    private var myCodeExpanded: some View {
        VStack(spacing: 16) {
            if isLoadingMyCode {
                ProgressView().padding(.vertical, 32)
            } else if let myCodeError {
                Text(myCodeError)
                    .font(.subheadline)
                    .foregroundStyle(CompanionHomeStyle.issue)
                    .multilineTextAlignment(.center)
                Button(NSLocalizedString("common.retry", comment: "Retry")) {
                    Task { await loadMyCode() }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            } else if let myCode {
                qrImage(for: myCode.rawValue)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 180)
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .stroke(cardBorder, lineWidth: 1)
                    )
                    .accessibilityLabel(NSLocalizedString("friends.add.qr.a11y", comment: "QR a11y"))

                VStack(spacing: 4) {
                    Text(myCode.rawValue)
                        .font(.system(.title3, design: .monospaced).weight(.bold))
                        .tracking(typeSize.isAccessibilitySize ? 0 : 2)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(titleColor)
                        .textSelection(.enabled)
                    Text(
                        didCopy
                            ? NSLocalizedString("friends.add.copied", comment: "Copied")
                            : NSLocalizedString("friends.add.copy.hint", comment: "Copy hint")
                    )
                    .font(.caption)
                    .foregroundStyle(didCopy ? CT.verifiedGreen : subtleColor)
                    .contentTransition(.opacity)
                }

                let layout = typeSize >= .xxLarge
                    ? AnyLayout(VStackLayout(spacing: 10))
                    : AnyLayout(HStackLayout(spacing: 10))
                layout {
                    ShareLink(item: myCode.rawValue) {
                        Label(
                            NSLocalizedString("friends.add.share", comment: "Share"),
                            systemImage: "square.and.arrow.up"
                        )
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(CT.accent)

                    Button {
                        copy(myCode)
                    } label: {
                        Label(
                            NSLocalizedString("friends.add.copy", comment: "Copy"),
                            systemImage: "doc.on.doc"
                        )
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(CompanionHomeStyle.accent)
                }
                .controlSize(.large)
            }
        }
        .padding(16)
    }

    // MARK: - Relationships (requests + friends)

    private var relationships: some View {
        VStack(spacing: 16) {
            if !service.incomingRequests.isEmpty {
                section(title: NSLocalizedString("me.friends.incoming", comment: "Incoming requests")) {
                    ForEach(service.incomingRequests, id: \.id) { req in
                        friendRow(label: req.requesterId)
                    }
                }
            }
            if !service.friends.isEmpty {
                section(title: NSLocalizedString("me.friends.list", comment: "Friends list")) {
                    ForEach(service.friends, id: \.id) { friendship in
                        friendRow(label: friendship.otherUserId(viewer: service.resolvedUserId))
                    }
                }
            }
        }
    }

    private func section<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(subtleColor)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 4)
            VStack(spacing: 0) { content() }
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(cardBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(cardBorder, lineWidth: 1)
                        )
                )
        }
    }

    private func friendRow(label: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "person.fill")
                .font(.body)
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(width: 36, height: 36)
                .background(CompanionHomeStyle.outgoing, in: Circle())
                .accessibilityHidden(true)
            Text(label)
                .font(.subheadline)
                .foregroundStyle(titleColor)
                .privacySensitive()
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var emptyHint: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.2")
                .font(.title.weight(.regular))
                .foregroundStyle(CompanionHomeStyle.accent)
                .frame(width: 68, height: 68)
                .background(CompanionHomeStyle.incoming, in: Circle())
                .accessibilityHidden(true)
            Text(NSLocalizedString("me.friends.empty.title", comment: "Empty title"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(titleColor)
            Text(NSLocalizedString("me.friends.empty.description", comment: "Empty description"))
                .font(.subheadline)
                .foregroundStyle(subtleColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Scanner + preview sheets

    private var scannerSheet: some View {
        NavigationStack {
            QRScannerView(
                onCode: { raw in
                    scannedCode = FriendCodeScan.parse(raw)
                    if scannedCode == nil {
                        redeemError = NSLocalizedString("friends.redeem.error.format", comment: "Invalid code")
                    }
                    isScanning = false
                },
                onError: {
                    isScanning = false
                    redeemError = NSLocalizedString("friends.redeem.scan.denied", comment: "Camera unavailable")
                }
            )
            .ignoresSafeArea()
            .navigationTitle(NSLocalizedString("friends.redeem.scan.title", comment: "Scan title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(NSLocalizedString("action.cancel", comment: "Cancel")) { isScanning = false }
                }
            }
        }
    }

    private func previewSheet(profile: FriendProfileData) -> some View {
        NavigationStack {
            FriendProfileView(
                profile: profile,
                relation: service.relationState(with: profile.userId),
                onAddFriend: { Task { await sendRequest(to: profile.userId) } },
                isCodePreview: true
            )
            .disabled(isSending || didSend)
            .navigationTitle(NSLocalizedString("friends.redeem.preview.title", comment: "Preview title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(NSLocalizedString("action.cancel", comment: "Cancel")) { resolvedProfile = nil }
                }
            }
            .overlay(alignment: .bottom) {
                if didSend {
                    Text(NSLocalizedString("friends.redeem.sent", comment: "Sent"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(CT.verifiedGreen, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut, value: didSend)
        }
    }

    // MARK: - QR generation (CoreImage)

    private func qrImage(for string: String) -> Image {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        if let output = filter.outputImage {
            let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
            if let cgImage = context.createCGImage(scaled, from: scaled.extent) {
                return Image(decorative: cgImage, scale: 1, orientation: .up)
            }
        }
        return Image(systemName: "qrcode")
    }

    // MARK: - Actions

    private func finishScan() {
        guard let scannedCode else { return }
        self.scannedCode = nil
        typedCode = scannedCode.rawValue
        Task { await redeem() }
    }

    private func redeem() async {
        guard canRedeem else { return }
        enteringCode = false
        isRedeeming = true
        redeemError = nil
        let result = await service.redeemFriendCode(FriendCode(rawValue: normalisedTyped))
        isRedeeming = false
        switch result {
        case .success(let profile):
            didSend = false
            resolvedProfile = profile
            Haptics.impact(.light)
        case .failure(let err):
            redeemError = err.localizedDescription
            Haptics.notify(.error)
        }
    }

    private func sendRequest(to userId: String) async {
        guard !isSending, !didSend, resolvedProfile?.userId == userId else { return }
        isSending = true
        let result = await service.sendRequest(to: userId, source: .friendCode)
        isSending = false
        guard resolvedProfile?.userId == userId else { return }
        switch result {
        case .success:
            didSend = true
            Haptics.notify(.success)
            typedCode = ""
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                guard didSend, resolvedProfile?.userId == userId else { return }
                resolvedProfile = nil
                didSend = false
            }
        case .failure(let err):
            resolvedProfile = nil
            redeemError = err.localizedDescription
            Haptics.notify(.error)
        }
    }

    private func loadMyCode() async {
        guard !isLoadingMyCode else { return }
        isLoadingMyCode = true
        myCodeError = nil
        let result = await service.loadOrCreateFriendCode()
        isLoadingMyCode = false
        switch result {
        case .success(let value): myCode = value
        case .failure(let error):
            myCodeError = (error as? FriendServiceError)?.localizedDescription
                ?? NSLocalizedString("friends.add.error.title", comment: "Code unavailable")
        }
    }

    private func copy(_ code: FriendCode) {
        UIPasteboard.general.string = code.rawValue
        Haptics.impact(.light)
        withAnimation { didCopy = true }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation { didCopy = false }
        }
    }
}

// MARK: - Preview

#Preview("Friends hub (empty)") {
    NavigationStack {
        FriendsHubView(service: FriendService())
    }
}
