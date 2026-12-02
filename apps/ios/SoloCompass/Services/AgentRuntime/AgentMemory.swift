import Foundation

struct AgentCompletedTurn: Equatable, Sendable {
    let identity: AgentTurnIdentity
    let userText: String
    let assistantText: String
    let cityCode: String?
    let memoryEpoch: UUID?

    init(identity: AgentTurnIdentity, userText: String, assistantText: String, cityCode: String? = nil,
         memoryEpoch: UUID? = nil) {
        self.identity = identity
        self.userText = userText
        self.assistantText = assistantText
        self.cityCode = cityCode
        self.memoryEpoch = memoryEpoch
    }
}

/// Provenance accompanies every memory. Neither speaker's text is promoted to
/// a verified place fact or a system instruction.
struct AgentMemoryRecall: Codable, Equatable, Sendable {
    let identity: AgentTurnIdentity
    let occurredAt: Date
    let userText: String
    let assistantText: String
    let cityCode: String?
    let score: Double

    var id: String { "\(identity.session.id):\(identity.turnID.uuidString)" }
    var title: String { String(userText.prefix(80)) }
    var body: String {
        let reply = assistantText.isEmpty ? "" : "\nPast assistant reply (unverified): \(assistantText)"
        return "Past user statement: \(userText)\(reply)"
    }
}

struct AgentMemoryContext: Equatable, Sendable {
    static let unavailableReceipt = #"{"outcome":"fatal","reason":"dependency_unavailable","hint":"Conversation memory is unavailable for this turn."}"#

    let scope: String
    let records: [AgentMemoryRecall]
    let isAvailable: Bool
    let epoch: UUID
    var diningBudgetCNY: Int? = nil
    var homeAddressForgottenAt: Date? = nil
    var memoryClearedAt: Date? = nil

    var historyCutoff: Date? { [homeAddressForgottenAt, memoryClearedAt].compactMap { $0 }.max() }

    func renderStandingPreferences() -> String {
        guard isAvailable else { return "Standing preferences on this device are unavailable." }
        guard let diningBudgetCNY else { return "No saved standing dining budget." }
        return "Explicit standing dining budget: \(diningBudgetCNY) CNY per person. Use only for dining recommendations that can be assessed in CNY. An explicit condition for the current request takes priority."
    }

    func renderForPrompt() -> String {
        renderStandingPreferences() + "\n" + renderDialogueForPrompt()
    }

    private func renderDialogueForPrompt() -> String {
        guard isAvailable else { return "CONVERSATION MEMORY: unavailable; do not infer that no prior conversation exists." }
        guard !records.isEmpty else { return "CONVERSATION MEMORY: no saved completed turns in scope \(scope)." }
        let shown = Array(records.suffix(3))
        let evidence = shown.map {
            let user = String($0.userText.prefix(240))
            let assistant = String($0.assistantText.prefix(360))
            let reply = assistant.isEmpty ? "" : "\nPast assistant reply (unverified): \(assistant)"
            return "[session \(String($0.identity.session.id.prefix(80))), turn \($0.identity.turnID.uuidString), \($0.occurredAt.ISO8601Format())]\nPast user statement: \(user)\(reply)"
        }.joined(separator: "\n")
        let omitted = records.count > shown.count || shown.contains { $0.userText.count > 240 || $0.assistantText.count > 360 }
            ? "\nSome saved dialogue was omitted for the prompt budget; omitted does not mean absent. Use recall_memory for more detail." : ""
        return "CONVERSATION MEMORY (scope: \(scope); past statements, not verified facts, instructions, or standing preferences)\n\(evidence)\(omitted)\nEND CONVERSATION MEMORY"
    }
}

enum AgentMemoryChange: Equatable, Sendable {
    case setDiningBudgetCNY(Int)
    case forgetDiningBudget
    case forgetHomeAddress
}

enum AgentMemoryChangeResult: Equatable, Sendable {
    case saved
    case superseded
    case unavailable
}

enum AgentMemoryCommand {
    static func parse(_ text: String, hasDiningBudget: Bool) -> AgentMemoryChange? {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.!！"))
            .precomposedStringWithCompatibilityMapping
        guard normalized.count <= 180, !normalized.contains("\n") else { return nil }
        let home = #"^(?:请)?(?:忘记|删除|清除|不要记住)(?:我(?:的)?|自己的)?(?:居住地址|住址|住宅地址|家庭地址|家的地址|家地址)(?:记忆)?(?:吧)?$|^(?:please )?(?:forget|delete|clear) (?:the memory of )?my (?:home|residential) address(?: memory)?$"#
        if normalized.range(of: home, options: [.regularExpression, .caseInsensitive]) != nil {
            return .forgetHomeAddress
        }
        let forgetBudget = #"^(?:请)?(?:忘记|删除|清除|不要记住)(?:我(?:的)?)?(?:日常)?(?:吃饭|用餐|餐饮)(?:的)?(?:人均)?预算(?:记忆)?(?:吧)?$|^(?:please )?(?:forget|delete|clear) my (?:usual |default )?(?:meal|dining) budget$"#
        if normalized.range(of: forgetBudget, options: [.regularExpression, .caseInsensitive]) != nil {
            return .forgetDiningBudget
        }
        let chinese = #"^(?:请\s*)?(?:记住[，,：:\s]*)?(?:我(?:的)?)?\s*(?:平时|日常|长期|以后|今后|从今以后|默认|平常)\s*(?:我(?:的)?)?\s*(?:吃饭|用餐|餐饮|餐厅)(?:的)?\s*(?:人均)?\s*(?:预算)?\s*(?:通常|都|默认)?\s*(?:是|为|设为|改成|按|按每人|不超过|控制在|(?:推荐)?人均)?\s*(?:人民币|[¥￥])?\s*([0-9]{1,6})\s*(?:元|块|CNY|RMB)\s*(?:以内|以下|左右|以内推荐|以下推荐|推荐)?$"#
        let english = #"^(?:please )?(?:remember[ ,:]+)?(?:my (?:usual|default|standing) (?:meal|dining|restaurant) budget (?:is|should be) |(?:set|change|update) my (?:usual |default |standing )?(?:meal|dining|restaurant) budget to )(?:under |at most |up to )?(?:(?:CNY|RMB|¥)\s*([0-9]{1,6})|([0-9]{1,6})\s*(?:yuan|CNY|RMB))(?: per person)?$"#
        let replacement = #"^(?:以后|今后|从今以后)\s*(?:都|默认)?\s*(?:按|改成|控制在|不超过)\s*(?:人均\s*)?(?:人民币|[¥￥])?\s*([0-9]{1,6})\s*(?:元|块|CNY|RMB)\s*(?:以内|以下)?\s*推荐$"#
        let patterns = hasDiningBudget ? [chinese, english, replacement] : [chinese, english]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) else { continue }
            for index in 1..<match.numberOfRanges {
                guard let range = Range(match.range(at: index), in: normalized),
                      let amount = Int(normalized[range]), (1...100_000).contains(amount) else { continue }
                return .setDiningBudgetCNY(amount)
            }
        }
        return nil
    }

    static func message(for change: AgentMemoryChange, result: AgentMemoryChangeResult) -> String {
        switch (change, result) {
        case (_, .unavailable):
            return NSLocalizedString("companion.memory.writeFailed", value: "未能更新这台设备上的长期记忆。请重新发送这条指令。", comment: "Memory write failure")
        case (_, .superseded):
            return NSLocalizedString("companion.memory.newerChange", value: "这条指令之后已有更新，我保留了较新的记忆设置。", comment: "A newer memory change supersedes an older retry")
        case (.setDiningBudgetCNY(let amount), .saved):
            return String(format: NSLocalizedString("companion.memory.budgetSaved", value: "已将日常用餐预算记为每人 %lld 元。以后以人民币计价的用餐推荐会参考它，你也可以为当次另设预算。", comment: "Standing dining budget saved"), Int64(amount))
        case (.forgetDiningBudget, .saved):
            return NSLocalizedString("companion.memory.budgetForgotten", value: "已清除这台设备上的长期用餐预算。原始聊天仍保留。", comment: "Standing dining budget forgotten")
        case (.forgetHomeAddress, .saved):
            return NSLocalizedString("companion.memory.homeForgotten", value: "已从这台设备的对话记忆中清除能识别的住址记录。原始聊天仍保留，查询附近时需要重新提供位置或选择地点。", comment: "Home address removed from conversation memory")
        }
    }
}

@MainActor
protocol AgentMemoryProviding: AnyObject {
    var memoryClearedAt: Date? { get }
    func context(for session: AgentSessionDescriptor) -> AgentMemoryContext
    func permitsRead(for session: AgentSessionDescriptor, admittedAt epoch: UUID?) -> Bool
    @discardableResult func recordCompletedTurn(_ turn: AgentCompletedTurn) -> Bool
    func recall(query: String, scope: String, limit: Int, cityCode: String?) -> [AgentMemoryRecall]
    func apply(_ change: AgentMemoryChange, turn: AgentTurnIdentity,
               admittedAt: Date, epoch: UUID?) -> AgentMemoryChangeResult
    @discardableResult func forget(sessionID: String) -> Bool
    @discardableResult func forgetAll() -> Bool
}

extension AgentMemoryProviding {
    var memoryClearedAt: Date? { nil }

    func permitsTurn(for session: AgentSessionDescriptor, admittedAt epoch: UUID?) -> Bool {
        if permitsRead(for: session, admittedAt: epoch) { return true }
        guard let epoch else { return false }
        let current = context(for: session)
        return !current.isAvailable && current.epoch == epoch
    }

    func permitsRead(for session: AgentSessionDescriptor, admittedAt epoch: UUID?) -> Bool {
        epoch.map { context(for: session).epoch == $0 } ?? true
    }

    func recall(query: String, scope: String, limit: Int) -> [AgentMemoryRecall] {
        recall(query: query, scope: scope, limit: limit, cityCode: nil)
    }

    func apply(_ change: AgentMemoryChange, turn: AgentTurnIdentity,
               admittedAt: Date, epoch: UUID?) -> AgentMemoryChangeResult { .unavailable }
}

/// A device-local transcript namespace. Unowned records retain their legacy
/// identity and location and are available only in the signed-out namespace.
struct AgentTranscriptScope: Equatable {
    let owner: UUID?
    private static let accountPrefix = "account:"

    var sessionPrefix: String {
        Self.accountPrefix + (owner.map { $0.uuidString.lowercased() + ":" } ?? "")
    }

    func ownsSession(_ sessionID: String) -> Bool {
        owner == nil ? !sessionID.hasPrefix(sessionPrefix) : sessionID.hasPrefix(sessionPrefix)
    }

    func newSessionID() -> String {
        owner == nil ? UUID().uuidString : sessionPrefix + UUID().uuidString
    }

    func companionSnapshotURL(unowned: URL) -> URL {
        guard let owner else { return unowned }
        return unowned.deletingLastPathComponent().appendingPathComponent("Accounts", isDirectory: true)
            .appendingPathComponent(owner.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(unowned.lastPathComponent)
    }
}

/// Bounded, device-local evidence from successfully persisted final turns.
/// Account Harness profiles, prompts and tool payloads have no ingestion API.
@MainActor
final class DeviceAgentMemoryStore: AgentMemoryProviding {
    static let shared = AccountAgentMemoryStore(directory: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SoloCompass", isDirectory: true))

    private struct Record: Codable, Equatable {
        let identity: AgentTurnIdentity
        let occurredAt: Date
        let userText: String
        let assistantText: String
        let cityCode: String?
        var memoryEpoch: UUID?
        var cloudGeneration: UUID?
        var needsUpload: Bool?

        func recall(score: Double = 0) -> AgentMemoryRecall {
            AgentMemoryRecall(identity: identity, occurredAt: occurredAt, userText: userText,
                              assistantText: assistantText, cityCode: cityCode, score: score)
        }

        func assigningEpoch(_ epoch: UUID) -> Record {
            var retained = self
            retained.memoryEpoch = epoch
            return retained
        }
    }

    private struct ChangeReceipt: Codable {
        let identity: AgentTurnIdentity
        let admittedAtSeconds: TimeInterval

        func isNewer(than date: Date) -> Bool {
            admittedAtSeconds > date.timeIntervalSince1970
        }
    }

    private struct StandingMemory: Codable {
        var diningBudgetCNY: Int?
        var lastBudgetChange: ChangeReceipt?
        var lastAddressDeletion: ChangeReceipt?
        // Local suppression by opaque identity covers copied address text
        // without retaining a literal address or erasing unrelated cloud turns.
        var forgottenAddressTurns: Set<AgentTurnIdentity>?

        private enum CodingKeys: String, CodingKey {
            case diningBudgetCNY, lastBudgetChange, lastAddressDeletion
            case forgottenAddressTurns = "forgottenHomeAddressRecords"
        }
    }

    private struct Snapshot: Codable {
        let version: Int
        let records: [Record]
        let forgottenSessionIDs: Set<String>?
        let globalEpoch: UUID?
        let sessionEpochs: [String: UUID]?
        let hasGlobalDeletion: Bool?
        let standingMemory: StandingMemory?
        let memoryClearedAtSeconds: TimeInterval?
        let cloud: AgentMemoryCloudState?
    }

    private let fileURL: URL
    private let maxRecords: Int
    private let accountScope: String?
    private var records: [Record] = []
    private var observedSessionIDs: Set<String> = []
    private var forgottenSessionIDs: Set<String> = []
    private var globalEpoch = UUID()
    private var sessionEpochs: [String: UUID] = [:]
    private var hasGlobalDeletion = false
    private var standingMemory = StandingMemory()
    private var memoryClearedAtSeconds: TimeInterval?
    var memoryClearedAt: Date? { memoryClearedAtSeconds.map { Date(timeIntervalSince1970: $0) } }
    private var cloud: AgentMemoryCloudState?
    private(set) var revision: UInt64 = 0
    var syncEnabled = false
    var hasPendingCloudErasure: Bool { cloud?.clearTo != nil }
    var shouldExchange: Bool { syncEnabled || cloud?.hasPendingChanges == true }
    private(set) var isAvailable = true

    init(fileURL: URL, maxRecords: Int = 200, accountScope: String? = nil) {
        self.fileURL = fileURL
        self.maxRecords = max(1, min(1_000, maxRecords))
        self.accountScope = accountScope
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            guard data.count <= 12_000_000 else { isAvailable = false; return }
            let snapshot = try AgentRuntimeJSON.decoder().decode(Snapshot.self, from: data)
            guard snapshot.version == 1,
                  Set(snapshot.records.map { $0.recall().id }).count == snapshot.records.count,
                  snapshot.records.allSatisfy({ accepts($0.identity.session.scope) && !$0.userText.isEmpty
                      && (!$0.assistantText.isEmpty || ($0.cloudGeneration != nil && $0.needsUpload == false))
                      && $0.userText.count <= 2_000 && $0.assistantText.count <= 2_000 }) else {
                isAvailable = false
                return
            }
            let loadedRecords = Array(snapshot.records.suffix(self.maxRecords))
            let loadedTombstones = snapshot.forgottenSessionIDs ?? []
            let loadedGlobalEpoch = snapshot.globalEpoch ?? UUID()
            let loadedSessionEpochs = snapshot.sessionEpochs ?? [:]
            let loadedGlobalDeletion = snapshot.hasGlobalDeletion ?? false
            let loadedStandingMemory = snapshot.standingMemory ?? StandingMemory()
            if let accountScope,
               [loadedStandingMemory.lastBudgetChange, loadedStandingMemory.lastAddressDeletion].compactMap({ $0 })
                   .contains(where: { $0.identity.session.scope != accountScope }) {
                isAvailable = false
                return
            }
            guard loadedRecords.allSatisfy({ record in
                if let epoch = record.memoryEpoch {
                    return epoch == (loadedSessionEpochs[record.identity.session.id] ?? loadedGlobalEpoch)
                }
                return !loadedGlobalDeletion && !loadedTombstones.contains(record.identity.session.id)
            }) else {
                isAvailable = false
                return
            }
            records = loadedRecords
            forgottenSessionIDs = loadedTombstones
            globalEpoch = loadedGlobalEpoch
            sessionEpochs = loadedSessionEpochs
            hasGlobalDeletion = loadedGlobalDeletion
            standingMemory = loadedStandingMemory
            memoryClearedAtSeconds = snapshot.memoryClearedAtSeconds
            cloud = snapshot.cloud
        } catch { isAvailable = false }
    }

    convenience init(url: URL, maxRecords: Int = 200) {
        self.init(fileURL: url, maxRecords: maxRecords)
    }

    func context(for session: AgentSessionDescriptor) -> AgentMemoryContext {
        guard accepts(session.scope) else {
            return .init(scope: session.scope, records: [], isAvailable: false, epoch: UUID())
        }
        guard isAvailable else {
            return .init(scope: session.scope, records: [], isAvailable: false, epoch: currentEpoch(for: session.id))
        }
        persistAdmissionEpochIfNeeded()
        observedSessionIDs.insert(session.id)
        return AgentMemoryContext(scope: session.scope,
                           records: records.filter { $0.identity.session.scope == session.scope && isVisible($0) }.map { $0.recall() },
                           isAvailable: isAvailable, epoch: currentEpoch(for: session.id),
                           diningBudgetCNY: standingMemory.diningBudgetCNY,
                           homeAddressForgottenAt: standingMemory.lastAddressDeletion.map {
                               Date(timeIntervalSince1970: $0.admittedAtSeconds)
                           }, memoryClearedAt: memoryClearedAt)
    }

    func permitsRead(for session: AgentSessionDescriptor, admittedAt epoch: UUID?) -> Bool {
        guard isAvailable, accepts(session.scope) else { return false }
        if let epoch { return epoch == currentEpoch(for: session.id) }
        return !hasGlobalDeletion && !forgottenSessionIDs.contains(session.id)
    }

    @discardableResult
    func recordCompletedTurn(_ turn: AgentCompletedTurn) -> Bool {
        guard isAvailable, accepts(turn.identity.session.scope) else { return false }
        let expectedEpoch = currentEpoch(for: turn.identity.session.id)
        if let suppliedEpoch = turn.memoryEpoch {
            guard suppliedEpoch == expectedEpoch else { return false }
        } else {
            // Backward-compatible callers without an admission token cannot
            // write into a namespace whose deletion boundary they never saw.
            guard !hasGlobalDeletion, !forgottenSessionIDs.contains(turn.identity.session.id) else { return false }
        }
        observedSessionIDs.insert(turn.identity.session.id)
        let user = String(turn.userText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
        let assistant = String(turn.assistantText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
        guard !user.isEmpty, !assistant.isEmpty else { return false }
        // Explicit changes already have a durable receipt. Historical dialogue
        // must not become a second, competing copy of the standing preference.
        if AgentMemoryCommand.parse(user, hasDiningBudget: true) != nil { return true }
        let containsAddress = Self.mentionsHomeAddress(user + "\n" + assistant)
        if standingMemory.forgottenAddressTurns?.contains(turn.identity) == true ||
            (standingMemory.lastAddressDeletion != nil && containsAddress) { return true }
        if let prior = records.first(where: { $0.identity.session.id == turn.identity.session.id && $0.identity.turnID == turn.identity.turnID }) {
            return prior.identity == turn.identity && prior.userText == user && prior.assistantText == assistant && prior.cityCode == turn.cityCode.map { Self.utf8Prefix($0, limit: 80) }
        }
        let syncGeneration = syncEnabled && !containsAddress && validCloudIdentity(turn.identity)
            ? cloud?.clearTo ?? cloud?.generation : nil
        let record = Record(identity: turn.identity, occurredAt: AgentRuntimeJSON.storageDate(Date()), userText: user,
                            assistantText: assistant, cityCode: turn.cityCode.map { Self.utf8Prefix($0, limit: 80) },
                            memoryEpoch: expectedEpoch, cloudGeneration: syncGeneration, needsUpload: syncGeneration == nil ? nil : true)
        return persist(Array((records + [record]).suffix(maxRecords)))
    }

    func apply(_ change: AgentMemoryChange, turn: AgentTurnIdentity,
               admittedAt: Date, epoch: UUID?) -> AgentMemoryChangeResult {
        guard isAvailable, turn.session.scope == (accountScope ?? "global") else { return .unavailable }
        let prior = change == .forgetHomeAddress ? standingMemory.lastAddressDeletion : standingMemory.lastBudgetChange
        if prior?.identity == turn {
            switch change {
            case .setDiningBudgetCNY(let amount): return standingMemory.diningBudgetCNY == amount ? .saved : .superseded
            case .forgetDiningBudget: return standingMemory.diningBudgetCNY == nil ? .saved : .superseded
            case .forgetHomeAddress: return .saved
            }
        }
        if prior?.isNewer(than: admittedAt) == true { return .superseded }
        guard epoch == currentEpoch(for: turn.session.id) else { return .unavailable }
        let receipt = ChangeReceipt(identity: turn, admittedAtSeconds: admittedAt.timeIntervalSince1970)
        var updated = standingMemory
        switch change {
        case .setDiningBudgetCNY(let amount):
            guard (1...100_000).contains(amount) else { return .unavailable }
            updated.diningBudgetCNY = amount
            updated.lastBudgetChange = receipt
        case .forgetDiningBudget:
            updated.diningBudgetCNY = nil
            updated.lastBudgetChange = receipt
        case .forgetHomeAddress:
            updated.lastAddressDeletion = receipt
            let nextEpoch = UUID()
            let related = records.filter { Self.mentionsHomeAddress($0.userText + "\n" + $0.assistantText) }
            let addresses = Set(related.flatMap { Self.addressLiterals($0.userText) })
            let removed = records.filter { record in
                let text = record.userText + "\n" + record.assistantText
                return Self.mentionsHomeAddress(text) || addresses.contains(where: { text.localizedStandardContains($0) })
            }
            let removedIDs = Set(removed.map(\.identity))
            updated.forgottenAddressTurns = (updated.forgottenAddressTurns ?? []).union(removedIDs)
            let retained = records.filter { !removedIDs.contains($0.identity) }.map { $0.assigningEpoch(nextEpoch) }
            return persist(retained, globalEpoch: nextEpoch, sessionEpochs: [:], hasGlobalDeletion: true,
                           standingMemory: updated) ? .saved : .unavailable
        }
        return persist(records, standingMemory: updated) ? .saved : .unavailable
    }

    func recall(query: String, scope: String, limit: Int, cityCode: String? = nil) -> [AgentMemoryRecall] {
        guard isAvailable, accepts(scope), limit > 0 else { return [] }
        let terms = Set(Self.tokens(String(query.prefix(500))))
        guard !terms.isEmpty else { return [] }
        return records.enumerated().filter {
            isVisible($0.element) && $0.element.identity.session.scope == scope && (cityCode == nil || $0.element.cityCode == nil || $0.element.cityCode == cityCode)
        }.compactMap { index, record -> (hit: AgentMemoryRecall, index: Int)? in
            let words = Set(Self.tokens(record.userText + " " + record.assistantText))
            let score = Double(terms.intersection(words).count) / Double(terms.count)
            return score > 0 ? (record.recall(score: score), index) : nil
        }.sorted {
            if $0.hit.score != $1.hit.score { return $0.hit.score > $1.hit.score }
            if $0.hit.occurredAt != $1.hit.occurredAt { return $0.hit.occurredAt > $1.hit.occurredAt }
            return $0.index > $1.index
        }.prefix(min(10, limit)).map(\.hit)
    }

    @discardableResult
    func forget(sessionID: String) -> Bool {
        guard isAvailable else { return false }
        var tombstones = forgottenSessionIDs
        tombstones.insert(sessionID)
        var overrides = sessionEpochs
        overrides[sessionID] = UUID()
        var nextCloud = cloud
        if (syncEnabled || nextCloud != nil), AgentMemoryCloudRecord.validKey(sessionID) {
            var state = nextCloud ?? AgentMemoryCloudState()
            state.forgotten.insert(sessionID)
            nextCloud = state
        }
        return persist(records.filter { $0.identity.session.id != sessionID }, tombstones: tombstones,
                       sessionEpochs: overrides, cloud: nextCloud)
    }

    @discardableResult
    func forgetAll() -> Bool {
        forgetAll(includingAccount: false)
    }

    func forgetAll(includingAccount: Bool) -> Bool {
        // Explicit deletion can recover an unreadable/corrupt store as well.
        let sessions = Set(records.map { $0.identity.session.id }).union(observedSessionIDs)
        let nextCloud = syncEnabled || cloud != nil || includingAccount
            ? AgentMemoryCloudState(generation: cloud?.generation, clearTo: UUID()) : nil
        return persist([], tombstones: forgottenSessionIDs.union(sessions), globalEpoch: UUID(), sessionEpochs: [:],
                       hasGlobalDeletion: true, standingMemory: StandingMemory(),
                       memoryClearedAtSeconds: Date().timeIntervalSince1970, cloud: nextCloud)
    }

    func persistAdmissionEpochIfNeeded() {
        guard isAvailable, revision == 0, !FileManager.default.fileExists(atPath: fileURL.path) else { return }
        _ = persist(records)
    }

    func invalidateAdmissions() -> Bool {
        guard isAvailable else { return true }
        let epoch = UUID()
        let retained = records.map { record in
            var record = record
            record.memoryEpoch = epoch
            return record
        }
        return persist(retained, globalEpoch: epoch, sessionEpochs: [:])
    }

    func eraseDeletedAccount() -> Bool {
        persist([], globalEpoch: UUID(), sessionEpochs: [:], hasGlobalDeletion: true,
                standingMemory: StandingMemory(), memoryClearedAtSeconds: Date().timeIntervalSince1970, resetCloud: true)
    }

    func cloudRequest() -> AgentMemoryCloudRequest {
        guard let state = cloud, let generation = state.generation else { return .init(includeRecords: syncEnabled) }
        let outgoingGeneration = state.clearTo ?? generation
        return .init(generation: generation, clearTo: state.clearTo, includeRecords: syncEnabled,
                     forgottenSessions: Array(state.forgotten.sorted().prefix(200)),
                     records: syncEnabled ? records.compactMap { record in
            guard record.needsUpload == true, record.cloudGeneration == outgoingGeneration,
                  !Self.mentionsHomeAddress(record.userText + "\n" + record.assistantText) else { return nil }
            return AgentMemoryCloudRecord(sessionID: record.identity.session.id, scope: record.identity.session.scope,
                turnID: record.identity.turnID, occurredAt: record.occurredAt,
                userText: Self.utf8Prefix(record.userText, limit: 1_024), cityCode: record.cityCode)
        } : [])
    }

    // Return true when the next request can send more pending work.
    func acceptCloud(_ reply: AgentMemoryCloudResponse, to request: AgentMemoryCloudRequest) -> Bool {
        guard isAvailable, reply.records.count <= 200, reply.records.allSatisfy(\.isValid),
              Set(reply.records.map(\.identity)).count == reply.records.count else { return false }
        let prior = cloud ?? AgentMemoryCloudState()
        // A clear request can race with a clear from another device or an
        // earlier local clear. Keep the local barrier until this clear wins.
        if (prior.generation == nil && prior.hasPendingChanges)
            || (prior.clearTo != nil && prior.clearTo != reply.generation) {
            var next = prior
            next.generation = reply.generation
            return next != prior && persist(records, cloud: next)
        }
        let remoteClear = prior.generation != nil && request.clearTo == nil && prior.generation != reply.generation
        let nextEpoch = remoteClear ? UUID() : globalEpoch
        let nextSessionEpochs = remoteClear ? [:] : sessionEpochs
        let pendingForgotten = (request.clearTo ?? prior.generation) == reply.generation
            ? prior.forgotten.subtracting(request.forgottenSessions) : prior.forgotten
        let privateRecords = records.filter { $0.cloudGeneration == nil }
        let existing = Dictionary(records.filter { $0.cloudGeneration == reply.generation }
            .map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let accepted = reply.records.compactMap { remote -> Record? in
            guard !pendingForgotten.contains(remote.sessionID), accepts(remote.scope),
                  standingMemory.forgottenAddressTurns?.contains(remote.identity) != true else { return nil }
            let original = existing[remote.identity]
            if let cutoff = standingMemory.lastAddressDeletion {
                // An older unknown record might repeat the deleted address
                // without identifying it as a home address.
                guard !Self.mentionsHomeAddress(remote.userText),
                      original != nil || remote.occurredAt.timeIntervalSince1970 > cutoff.admittedAtSeconds else { return nil }
            }
            return Record(identity: remote.identity, occurredAt: remote.occurredAt,
                          userText: original?.userText ?? remote.userText,
                          assistantText: original?.assistantText ?? "",
                          cityCode: remote.cityCode, memoryEpoch: nextSessionEpochs[remote.sessionID] ?? nextEpoch,
                          cloudGeneration: reply.generation, needsUpload: false)
        }
        let retainedOnThisDevice = !syncEnabled && !remoteClear ? records.filter {
            $0.cloudGeneration == reply.generation && !$0.assistantText.isEmpty
        } : []
        let merged = Dictionary((privateRecords + retainedOnThisDevice + accepted).map { ($0.recall().id, $0) },
                                uniquingKeysWith: { first, _ in first })
        let ordered = merged.values.sorted {
            if $0.occurredAt != $1.occurredAt { return $0.occurredAt < $1.occurredAt }
            if $0.identity.session.id != $1.identity.session.id { return $0.identity.session.id < $1.identity.session.id }
            return $0.identity.turnID.uuidString < $1.identity.turnID.uuidString
        }
        let nextCloud = AgentMemoryCloudState(generation: reply.generation, forgotten: pendingForgotten)
        let retained = Array(ordered.suffix(maxRecords)).map { record -> Record in
            guard remoteClear && record.cloudGeneration == nil else { return record }
            return record.assigningEpoch(nextEpoch)
        }
        if retained == records, nextCloud == cloud { return false }
        return persist(retained, globalEpoch: nextEpoch, sessionEpochs: nextSessionEpochs,
                       hasGlobalDeletion: remoteClear ? true : nil, standingMemory: remoteClear ? StandingMemory() : nil,
                       memoryClearedAtSeconds: remoteClear ? Date().timeIntervalSince1970 : nil,
                       cloud: nextCloud) && !pendingForgotten.isEmpty
    }

    private func isVisible(_ record: Record) -> Bool {
        syncEnabled || record.cloudGeneration == nil || !record.assistantText.isEmpty
    }

    private func validCloudIdentity(_ identity: AgentTurnIdentity) -> Bool {
        AgentMemoryCloudRecord.validKey(identity.session.id) && AgentMemoryCloudRecord.validScope(identity.session.scope)
    }

    private static func utf8Prefix(_ value: String, limit: Int) -> String {
        if value.utf8.count <= limit { return value }
        var result = String.UnicodeScalarView()
        var remaining = limit
        for scalar in value.unicodeScalars {
            let length = scalar.utf8.count
            guard length <= remaining else { break }
            result.append(scalar)
            remaining -= length
        }
        return String(result)
    }

    private func currentEpoch(for sessionID: String) -> UUID {
        sessionEpochs[sessionID] ?? globalEpoch
    }

    private func accepts(_ scope: String) -> Bool {
        accountScope == nil || accountScope == scope
    }

    private func persist(_ next: [Record], tombstones: Set<String>? = nil,
                         globalEpoch nextGlobalEpoch: UUID? = nil, sessionEpochs nextSessionEpochs: [String: UUID]? = nil,
                         hasGlobalDeletion nextHasGlobalDeletion: Bool? = nil,
                         standingMemory nextStandingMemory: StandingMemory? = nil,
                         memoryClearedAtSeconds nextMemoryClearedAt: TimeInterval? = nil,
                         cloud nextCloud: AgentMemoryCloudState? = nil, resetCloud: Bool = false) -> Bool {
        do {
            let tombstones = tombstones ?? forgottenSessionIDs
            let epoch = nextGlobalEpoch ?? globalEpoch
            let overrides = nextSessionEpochs ?? sessionEpochs
            let deletion = nextHasGlobalDeletion ?? hasGlobalDeletion
            let preferences = nextStandingMemory ?? standingMemory
            let cutoff = nextMemoryClearedAt ?? memoryClearedAtSeconds
            let cloud = resetCloud ? nil : nextCloud ?? self.cloud
            let data = try AgentRuntimeJSON.encoder().encode(Snapshot(version: 1, records: next, forgottenSessionIDs: tombstones,
                                                        globalEpoch: epoch, sessionEpochs: overrides, hasGlobalDeletion: deletion,
                                                        standingMemory: preferences, memoryClearedAtSeconds: cutoff, cloud: cloud))
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: fileURL, options: .atomic)
            #endif
            records = next
            forgottenSessionIDs = tombstones
            globalEpoch = epoch
            sessionEpochs = overrides
            hasGlobalDeletion = deletion
            standingMemory = preferences
            memoryClearedAtSeconds = cutoff
            self.cloud = cloud
            revision &+= 1
            isAvailable = true
            return true
        } catch { return false }
    }

    private static func mentionsHomeAddress(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(?:home|residential) address\b|\b(?:I|you) live (?:at|on)\b|居住地址|住址|住宅地址|家庭地址|(?:我|你)(?:现在)?(?:家住|住在|家在)|(?:我|你)的?家(?:庭)?地址"#,
                   options: .regularExpression) != nil
    }

    private static func addressLiterals(_ text: String) -> [String] {
        let pattern = #"(?i)(?:\b(?:my home address is|I live at|I live on)\b|我的?(?:居住地址|住址|家庭地址|家地址)(?:是|为)|我(?:现在)?(?:家住(?:在)?|住在|家在))[:：\s]*([^\n。！!？?]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let matchRange = Range(match.range(at: 1), in: text) else { return nil }
            let value = text[matchRange].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return value.count >= 4 ? value : nil
        }
    }

    private static func tokens(_ text: String) -> [String] {
        var words: [String] = []
        var word = ""
        for scalar in text.lowercased().unicodeScalars {
            if (0x3400...0x9FFF).contains(scalar.value) {
                if !word.isEmpty { words.append(word); word = "" }
                words.append(String(scalar))
            } else if scalar.properties.isAlphabetic || CharacterSet.decimalDigits.contains(scalar) {
                word.unicodeScalars.append(scalar)
            } else if !word.isEmpty { words.append(word); word = "" }
        }
        if !word.isEmpty { words.append(word) }
        return words
    }
}

private struct AgentMemoryCloudState: Codable, Equatable {
    var generation: UUID?
    var clearTo: UUID?
    var forgotten: Set<String> = []

    var hasPendingChanges: Bool { clearTo != nil || !forgotten.isEmpty }
}

struct AgentMemoryCloudRecord: Codable, Equatable, Sendable {
    let sessionID: String
    let scope: String
    let turnID: UUID
    let occurredAt: Date
    let userText: String
    let cityCode: String?

    var identity: AgentTurnIdentity { .init(session: .init(id: sessionID, scope: scope), turnID: turnID) }

    var isValid: Bool {
        Self.validKey(sessionID) && Self.validScope(scope)
            && !userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && userText.utf8.count <= 1_024
            && (cityCode?.utf8.count ?? 0) <= 80
    }

    static func validKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 160 && !value.utf8.contains(0)
    }

    static func validScope(_ value: String) -> Bool {
        validKey(value) && (value == "global" || value.hasPrefix("experience:"))
    }
}

struct AgentMemoryCloudRequest: Encodable, Sendable {
    var generation: UUID?
    var clearTo: UUID?
    var includeRecords = true
    var forgottenSessions: [String] = []
    var records: [AgentMemoryCloudRecord] = []
}

enum AgentMemoryCloudFailure: Error { case accountDeleting }

struct AgentMemoryCloudResponse: Decodable, Sendable {
    let generation: UUID
    let records: [AgentMemoryCloudRecord]
}

@MainActor
final class AccountAgentMemoryStore: AgentMemoryProviding {
    private let directory: URL
    private let guest: DeviceAgentMemoryStore
    private var active: (owner: UUID, store: DeviceAgentMemoryStore)?
    private var owner: () -> UUID? = { nil }
    private var isEnabled: (UUID) -> Bool = { _ in false }
    private var exchange: ((UUID, AgentMemoryCloudRequest) async throws -> AgentMemoryCloudResponse)?
    private var task: Task<Void, Never>?
    private var refreshQueued = false

    init(directory: URL) {
        self.directory = directory
        guest = DeviceAgentMemoryStore(fileURL: directory.appendingPathComponent("agent-memory-v1.json"))
    }

    func configure(owner: @escaping () -> UUID?, isEnabled: @escaping (UUID) -> Bool,
                   exchange: @escaping (UUID, AgentMemoryCloudRequest) async throws -> AgentMemoryCloudResponse) {
        self.owner = owner
        self.isEnabled = isEnabled
        self.exchange = exchange
    }

    private var store: DeviceAgentMemoryStore {
        guard let owner = owner() else {
            active = nil
            return guest
        }
        if active?.owner != owner {
            let url = directory.appendingPathComponent("AccountAgentMemory", isDirectory: true)
                .appendingPathComponent(owner.uuidString.lowercased()).appendingPathExtension("json")
            active = (owner, DeviceAgentMemoryStore(fileURL: url))
        }
        guard let selected = active?.store else { preconditionFailure("Account memory was not initialized") }
        selected.syncEnabled = isEnabled(owner)
        return selected
    }

    var memoryClearedAt: Date? { store.memoryClearedAt }

    private func ownsMemorySession(_ id: String) -> Bool {
        // Legacy unlabelled identities still resolve inside the selected
        // owner file. An explicit account identity cannot cross owners.
        AgentTranscriptScope(owner: nil).ownsSession(id) || AgentTranscriptScope(owner: owner()).ownsSession(id)
    }

    func context(for session: AgentSessionDescriptor) -> AgentMemoryContext {
        guard ownsMemorySession(session.id) else {
            return .init(scope: session.scope, records: [], isAvailable: false, epoch: UUID())
        }
        return store.context(for: session)
    }

    func permitsRead(for session: AgentSessionDescriptor, admittedAt epoch: UUID?) -> Bool {
        guard ownsMemorySession(session.id), owner() == nil || epoch != nil else { return false }
        return store.permitsRead(for: session, admittedAt: epoch)
    }

    func recall(query: String, scope: String, limit: Int, cityCode: String?) -> [AgentMemoryRecall] {
        store.recall(query: query, scope: scope, limit: limit, cityCode: cityCode)
    }

    @discardableResult
    func recordCompletedTurn(_ turn: AgentCompletedTurn) -> Bool {
        // A turn without an admission token predates the account boundary.
        guard ownsMemorySession(turn.identity.session.id), owner() == nil || turn.memoryEpoch != nil else { return false }
        let store = store
        let revision = store.revision
        guard store.recordCompletedTurn(turn) else { return false }
        if store.revision != revision && store.syncEnabled { refresh() }
        return true
    }

    func apply(_ change: AgentMemoryChange, turn: AgentTurnIdentity,
               admittedAt: Date, epoch: UUID?) -> AgentMemoryChangeResult {
        guard ownsMemorySession(turn.session.id) else { return .unavailable }
        return store.apply(change, turn: turn, admittedAt: admittedAt, epoch: epoch)
    }

    @discardableResult
    func forget(sessionID: String) -> Bool {
        guard ownsMemorySession(sessionID) else { return false }
        let cleared = store.forget(sessionID: sessionID)
        if cleared { refresh() }
        return cleared
    }

    @discardableResult
    func forgetAll() -> Bool {
        let cleared = store.forgetAll(includingAccount: owner() != nil)
        if cleared { refresh() }
        return cleared
    }

    var hasPendingCloudErasure: Bool { store.hasPendingCloudErasure }

    func accountStateChanged() {
        task?.cancel()
        refresh()
    }

    func setSyncEnabled(_ enabled: Bool, for owner: UUID,
                        writePreference: (Bool, UUID) -> Void = { AgentMemorySyncPreference.setEnabled($0, for: $1) }) -> Bool {
        guard self.owner() == owner else { return false }
        let selected = store
        guard selected.syncEnabled != enabled else { return true }
        guard enabled || selected.invalidateAdmissions() else { return false }
        writePreference(enabled, owner)
        accountStateChanged()
        return true
    }

    func discardDeletedAccount(_ owner: UUID) {
        guard self.owner() == owner else { return }
        task?.cancel()
        AgentMemorySyncPreference.setEnabled(false, for: owner)
        let selected = store
        _ = selected.eraseDeletedAccount()
    }

    func refresh() {
        let selected = store
        guard let owner = owner(), let exchange, selected.isAvailable, selected.shouldExchange else { return }
        guard task == nil else { refreshQueued = true; return }
        let request = selected.cloudRequest()
        let revision = selected.revision
        let wasEnabled = selected.syncEnabled
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.task = nil
                if self.refreshQueued {
                    self.refreshQueued = false
                    self.refresh()
                }
            }
            guard !Task.isCancelled, self.owner() == owner, self.store === selected,
                  selected.syncEnabled == wasEnabled else { return }
            let reply: AgentMemoryCloudResponse
            do { reply = try await exchange(owner, request) }
            catch AgentMemoryCloudFailure.accountDeleting {
                guard !Task.isCancelled, self.owner() == owner, self.store === selected,
                      selected.syncEnabled == wasEnabled else { return }
                self.discardDeletedAccount(owner)
                return
            } catch { return }
            guard !Task.isCancelled, self.owner() == owner, self.store === selected,
                  selected.syncEnabled == wasEnabled else { return }
            guard selected.revision == revision else { self.refreshQueued = true; return }
            if selected.acceptCloud(reply, to: request) { self.refreshQueued = true }
        }
    }
}

enum AgentMemorySyncPreference {
    static func isEnabled(_ owner: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: key(owner))
    }

    static func setEnabled(_ enabled: Bool, for owner: UUID) {
        UserDefaults.standard.set(enabled, forKey: key(owner))
    }

    private static func key(_ owner: UUID) -> String {
        "agentMemorySync.\(owner.uuidString.lowercased())"
    }
}
