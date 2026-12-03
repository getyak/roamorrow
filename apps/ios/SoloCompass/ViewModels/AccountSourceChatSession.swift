import AuthenticationServices
import CryptoKit
import Foundation
import Observation

/// A single account's private conversation with the account-source worker.
@Observable @MainActor
final class AccountSourceChatSession {
    typealias Run = TravelerHarnessClient.ChatRun
    private static let maximumQuestionLength = 4_000

    struct Submission: Codable {
        let id: UUID
        let message: String
        let createdAt: Date

        // Keep the retry window within the server's 24-hour run retention.
        var expiresAt: Date { createdAt.addingTimeInterval(24 * 60 * 60) }
    }

    var question = ""
    private(set) var pending: Submission?
    private(set) var runs: [Run] = []
    private(set) var loaded = false
    private(set) var refreshing = false
    private(set) var working = false
    private(set) var actionNotice: String?
    private(set) var refreshNotice: String?

    let allowsContext: Bool
    let generation: UInt64
    private let owner: EmailAccountService.Identity
    private let account: EmailAccountService
    private let client: TravelerHarnessClient
    private let authorization = AccountBrowserAuthorization()
    private let conversation: UUID
    private var revision: UInt64 = 0
    private var visible = false
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var manualRefresh: Task<Void, Never>?

    init(owner: EmailAccountService.Identity, generation: UInt64, allowsContext: Bool,
         account: EmailAccountService, client: TravelerHarnessClient) {
        self.owner = owner
        self.generation = generation
        self.allowsContext = allowsContext
        self.account = account
        self.client = client
        self.conversation = Self.conversationID(for: owner.userID)
    }

    var isCurrentAccount: Bool { account.identityGeneration == generation && account.identity == owner }
    var needsFrequentUpdates: Bool { pending != nil || runs.contains { $0.status == .queued || $0.status == .running } }
    private var canApply: Bool { visible && isCurrentAccount && !Task.isCancelled }
    private var normalizedQuestion: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }
    var questionTooLong: Bool { normalizedQuestion.unicodeScalars.count > Self.maximumQuestionLength }
    var canSend: Bool { allowsContext && !working && pending == nil && !normalizedQuestion.isEmpty && !questionTooLong }

    func open() {
        guard isCurrentAccount, !visible else { return }
        visible = true
        guard let raw = KeychainStore.read(account: storageKey),
              let submission = try? JSONDecoder().decode(Submission.self, from: Data(raw.utf8)) else { return }
        if submission.expiresAt > .now {
            pending = submission
        } else {
            discardPending()
        }
    }

    func close() {
        visible = false
        revision &+= 1
        operation?.cancel()
        manualRefresh?.cancel()
    }

    func poll() async {
        while canApply {
            await refresh()
            do { try await Task.sleep(for: .seconds(needsFrequentUpdates ? 2 : 15)) }
            catch { return }
        }
    }

    func refreshNow() {
        guard canApply, !working, !refreshing else { return }
        manualRefresh = Task {
            await refresh()
            manualRefresh = nil
        }
    }

    func send() {
        guard canApply, canSend else { return }
        let submission = Submission(id: UUID(), message: normalizedQuestion, createdAt: .now)
        guard let data = try? JSONEncoder().encode(submission),
              KeychainStore.write(account: storageKey, value: String(decoding: data, as: UTF8.self)) else {
            actionNotice = accountText("account.chatRuns.storageFailed")
            return
        }
        pending = submission
        question = ""
        retrySubmission()
    }

    func retrySubmission() {
        guard canApply, !working, let pending, allowsContext else { return }
        guard pending.expiresAt > .now else {
            question = pending.message
            discardPending()
            actionNotice = accountText("account.chatRuns.retryExpired")
            return
        }
        perform {
            let run = try await self.client.startChatRun(in: self.conversation, id: pending.id, message: pending.message)
            self.apply(run)
        }
    }

    func cancel(_ run: Run) {
        guard run.status.canCancel else { return }
        perform {
            let updated = try await self.client.cancelChatRun(in: self.conversation, id: run.id)
            self.apply(updated)
        }
    }

    func reconnect(_ run: Run) {
        guard run.status == .waiting, run.error == "reauthorization_required" else { return }
        perform {
            let result = try await self.client.reconnectChatRun(in: self.conversation, id: run.id)
            guard self.canApply else { return }
            try await self.authorization.authorize(result.authorization_url)
            guard self.canApply else { return }
            let updated = try await self.client.chatRun(in: self.conversation, id: run.id)
            self.apply(updated)
        }
    }

    private func refresh() async {
        guard canApply, !working, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let version = revision
        do {
            let history = try await client.chatRuns(in: conversation)
            guard canApply, revision == version else { return }
            runs = Array(history.reversed())
            loaded = true
            refreshNotice = nil
            if let pending, history.contains(where: { $0.id == pending.id && $0.message == pending.message }) {
                discardPending()
                actionNotice = nil
            }
        } catch {
            guard canApply, revision == version else { return }
            refreshNotice = accountText("account.chatRuns.refreshFailed")
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard canApply, !working else { return }
        working = true
        revision &+= 1
        actionNotice = nil
        operation = Task {
            defer { working = false; operation = nil }
            guard canApply else { return }
            do {
                try await action()
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                if canApply { actionNotice = accountText("account.google.cancelled") }
            } catch {
                guard canApply else { return }
                actionNotice = (error as? LocalizedError)?.errorDescription ?? accountText("harness.error.unavailable")
            }
        }
    }

    private func apply(_ run: Run) {
        guard canApply else { return }
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            runs[index] = run
        } else {
            runs.append(run)
        }
        if run.id == pending?.id { discardPending() }
    }

    private func discardPending() {
        KeychainStore.delete(account: storageKey)
        pending = nil
    }

    static func clearPending(for owner: EmailAccountService.Identity) {
        KeychainStore.delete(account: storageKey(for: conversationID(for: owner.userID)))
    }

    private var storageKey: String { Self.storageKey(for: conversation) }

    private static func storageKey(for conversation: UUID) -> String {
        "sc.harness.chat.pending.\(conversation.uuidString.lowercased())"
    }

    static func conversationID(for userID: String) -> UUID {
        // Derive the same conversation on every installation without putting a raw account ID in the URL.
        var bytes = Array(SHA256.hash(data: Data("roamorrow:account-source-chat:\(userID.lowercased())".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
