import XCTest
import SwiftData
@testable import SoloCompass

@MainActor
final class AgentMemoryRuntimeTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-memory-tests-\(UUID())")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var url: URL { directory.appendingPathComponent("memory.json") }

    private func turn(session: String = "one", scope: String = "global", id: UUID = UUID(),
                      user: String = "I like quiet coffee", reply: String = "We discussed a cafe",
                      memoryEpoch: UUID? = nil, cityCode: String? = nil) -> AgentCompletedTurn {
        AgentCompletedTurn(identity: .init(session: .init(id: session, scope: scope), turnID: id),
                           userText: user, assistantText: reply, cityCode: cityCode, memoryEpoch: memoryEpoch)
    }

    func testCompletedTurnsReopenWithAttributionAndStableIdentity() {
        let saved = turn()
        XCTAssertTrue(DeviceAgentMemoryStore(fileURL: url).recordCompletedTurn(saved))
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        let hits = reopened.recall(query: "coffee", scope: "global", limit: 3)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.identity, saved.identity)
        XCTAssertTrue(hits.first?.body.contains("Past user statement:") == true)
        XCTAssertTrue(hits.first?.body.contains("Past assistant reply (unverified):") == true)
    }

    func testReplayDeduplicatesAndConflictingIdentityCannotRewriteEvidence() {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let saved = turn()
        XCTAssertTrue(store.recordCompletedTurn(saved))
        XCTAssertTrue(store.recordCompletedTurn(saved))
        XCTAssertFalse(store.recordCompletedTurn(turn(id: saved.identity.turnID, user: "replacement")))
        XCTAssertEqual(store.recall(query: "coffee", scope: "global", limit: 10).count, 1)
    }

    func testScopeIsExactAndIncompleteTurnsAreRejected() {
        let store = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertTrue(store.recordCompletedTurn(turn(scope: "experience:cafe")))
        XCTAssertTrue(store.recordCompletedTurn(turn(session: "two", scope: "experience:park")))
        XCTAssertFalse(store.recordCompletedTurn(turn(user: "coffee", reply: "  ")))
        XCTAssertTrue(store.recall(query: "coffee", scope: "global", limit: 5).isEmpty)
        XCTAssertEqual(store.recall(query: "coffee", scope: "experience:cafe", limit: 5).count, 1)
    }

    func testBoundsTrimRecordsAndUtterances() {
        let store = DeviceAgentMemoryStore(fileURL: url, maxRecords: 2)
        for index in 0..<3 {
            XCTAssertTrue(store.recordCompletedTurn(turn(session: "\(index)", user: "coffee " + String(repeating: "x", count: 3_000))))
        }
        let hits = store.recall(query: "coffee", scope: "global", limit: 10)
        XCTAssertEqual(hits.count, 2)
        XCTAssertTrue(hits.allSatisfy { $0.userText.count == 2_000 })
    }

    func testFailedWriteDoesNotAddVolatileEvidence() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("file")
        try Data("block".utf8).write(to: blocker)
        let store = DeviceAgentMemoryStore(fileURL: blocker.appendingPathComponent("memory.json"))
        XCTAssertFalse(store.recordCompletedTurn(turn()))
        XCTAssertTrue(store.recall(query: "coffee", scope: "global", limit: 5).isEmpty)
    }

    func testCorruptionIsUnavailableAndExplicitForgetCanClearIt() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{bad".utf8).write(to: url)
        let store = DeviceAgentMemoryStore(fileURL: url)
        let session = AgentSessionDescriptor(id: "pending", scope: "global")
        XCTAssertFalse(store.context(for: session).isAvailable)
        XCTAssertFalse(store.recordCompletedTurn(turn()))
        XCTAssertTrue(store.forgetAll())
        XCTAssertTrue(DeviceAgentMemoryStore(fileURL: url).context(for: session).isAvailable)
    }

    func testSessionForgetPersistsTombstoneAndRejectsLateCompletion() {
        let pending = turn(session: "pending")
        let store = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertTrue(store.forget(sessionID: pending.identity.session.id))
        XCTAssertFalse(store.recordCompletedTurn(pending))
        XCTAssertFalse(DeviceAgentMemoryStore(fileURL: url).recordCompletedTurn(pending))
        XCTAssertTrue(store.recordCompletedTurn(turn(session: "new")))
    }

    func testForgetAllInvalidatesObservedPendingSessionsButAllowsNewSession() {
        let pending = turn(session: "pending")
        let store = DeviceAgentMemoryStore(fileURL: url)
        _ = store.context(for: pending.identity.session)
        XCTAssertTrue(store.forgetAll())
        XCTAssertFalse(store.recordCompletedTurn(pending))
        XCTAssertFalse(DeviceAgentMemoryStore(fileURL: url).recordCompletedTurn(pending))
        let freshEpoch = store.context(for: .init(id: "new", scope: "global")).epoch
        XCTAssertTrue(store.recordCompletedTurn(turn(session: "new", memoryEpoch: freshEpoch)))
        XCTAssertEqual(store.recall(query: "coffee", scope: "global", limit: 10).count, 1)
    }

    func testPromptMemoryIsBoundedAndDisclosesOmittedDialogue() {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let saved = turn(user: "coffee " + String(repeating: "u", count: 1_000), reply: String(repeating: "a", count: 1_000))
        XCTAssertTrue(store.recordCompletedTurn(saved))
        let prompt = store.context(for: saved.identity.session).renderForPrompt()
        XCTAssertLessThan(prompt.count, 1_200)
        XCTAssertTrue(prompt.contains("omitted does not mean absent"))
        XCTAssertEqual(store.recall(query: "coffee", scope: "global", limit: 1).first?.assistantText.count, 1_000)
    }

    func testSessionForgetRejectsOldEpochAndAdmitsFreshTurnInSameSession() {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let session = AgentSessionDescriptor(id: "ongoing", scope: "global")
        let originalEpoch = store.context(for: session).epoch
        XCTAssertTrue(store.recordCompletedTurn(turn(session: session.id, memoryEpoch: originalEpoch)))
        XCTAssertTrue(store.forget(sessionID: session.id))
        XCTAssertFalse(store.recordCompletedTurn(turn(session: session.id, memoryEpoch: originalEpoch)))
        let freshEpoch = store.context(for: session).epoch
        XCTAssertNotEqual(freshEpoch, originalEpoch)
        XCTAssertTrue(store.recordCompletedTurn(turn(session: session.id, memoryEpoch: freshEpoch)))
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertEqual(reopened.context(for: session).epoch, freshEpoch)
        XCTAssertEqual(reopened.recall(query: "coffee", scope: "global", limit: 10).count, 1)
        XCTAssertFalse(reopened.recordCompletedTurn(turn(session: session.id)))
    }

    func testForgetAllRotatesGlobalEpochAndAdmitsFreshSameSession() {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let session = AgentSessionDescriptor(id: "ongoing", scope: "global")
        let oldEpoch = store.context(for: session).epoch
        XCTAssertTrue(store.forgetAll())
        XCTAssertFalse(store.recordCompletedTurn(turn(session: session.id, memoryEpoch: oldEpoch)))
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        let newEpoch = reopened.context(for: session).epoch
        XCTAssertNotEqual(oldEpoch, newEpoch)
        XCTAssertTrue(reopened.recordCompletedTurn(turn(session: session.id, memoryEpoch: newEpoch)))
    }

    func testGlobalDeletionRejectsUnobservedLegacyTurnAfterReopen() {
        let legacyTurn = turn(session: "unobserved-legacy")
        XCTAssertTrue(DeviceAgentMemoryStore(fileURL: url).forgetAll())
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertFalse(reopened.recordCompletedTurn(legacyTurn))
        let freshEpoch = reopened.context(for: legacyTurn.identity.session).epoch
        XCTAssertTrue(reopened.recordCompletedTurn(turn(session: "unobserved-legacy", memoryEpoch: freshEpoch)))
    }

    func testFailedGlobalDeletionKeepsPriorEpochAndLegacyAdmission() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertTrue(store.recordCompletedTurn(turn()))
        let session = AgentSessionDescriptor(id: "one", scope: "global")
        let previousEpoch = store.context(for: session).epoch
        try FileManager.default.removeItem(at: directory)
        try Data("blocking parent".utf8).write(to: directory)
        XCTAssertFalse(store.forgetAll())
        XCTAssertEqual(store.context(for: session).epoch, previousEpoch)
        XCTAssertEqual(store.recall(query: "coffee", scope: "global", limit: 3).count, 1)
        try FileManager.default.removeItem(at: directory)
        XCTAssertTrue(store.recordCompletedTurn(turn(session: "fresh-legacy")))
    }

    func testCityFilterPrecedesRankingAndLimitThroughCommonProvider() {
        let store = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertTrue(store.recordCompletedTurn(turn(session: "kyoto", user: "coffee", reply: "A Kyoto conversation", cityCode: "kyoto")))
        for index in 0..<3 {
            XCTAssertTrue(store.recordCompletedTurn(turn(session: "tokyo-\(index)", user: "quiet coffee", reply: "A Tokyo conversation", cityCode: "tokyo")))
        }
        let provider: any AgentMemoryProviding = store
        XCTAssertTrue(provider.recall(query: "quiet coffee", scope: "global", limit: 3).allSatisfy { $0.cityCode == "tokyo" })
        let scoped = provider.recall(query: "quiet coffee", scope: "global", limit: 3, cityCode: "kyoto")
        XCTAssertEqual(scoped.count, 1)
        XCTAssertEqual(scoped.first?.cityCode, "kyoto")
    }

    func testStoredMemoryDateUsesISO8601UTC() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertTrue(store.recordCompletedTurn(turn()))
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let record = try XCTUnwrap((snapshot["records"] as? [[String: Any]])?.first)
        let occurredAt = try XCTUnwrap(record["occurredAt"] as? String)
        XCTAssertTrue(occurredAt.hasSuffix("Z"))
        XCTAssertNotNil(ISO8601DateFormatter().date(from: occurredAt))
        let beforeReopen = try XCTUnwrap(store.recall(query: "coffee", scope: "global", limit: 1).first?.occurredAt)
        XCTAssertEqual(beforeReopen.timeIntervalSince1970.rounded(.down), beforeReopen.timeIntervalSince1970)
        XCTAssertEqual(DeviceAgentMemoryStore(fileURL: url).recall(query: "coffee", scope: "global", limit: 1).first?.occurredAt, beforeReopen)
    }

    func testLegacyNumericDatesReadAndSameSecondTiePrefersNewestRecord() throws {
        let older = turn(session: "older")
        let newer = turn(session: "newer")
        let legacyDate = 123_456.0
        let records: [[String: Any]] = try [older, newer].map {
            let identity = try JSONSerialization.jsonObject(with: JSONEncoder().encode($0.identity))
            return ["identity": identity, "occurredAt": legacyDate, "userText": $0.userText, "assistantText": $0.assistantText]
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["version": 1, "records": records]).write(to: url)
        let store = DeviceAgentMemoryStore(fileURL: url)
        let recalled = store.recall(query: "coffee", scope: "global", limit: 3)
        XCTAssertTrue(store.isAvailable)
        XCTAssertEqual(recalled.map(\.identity), [newer.identity, older.identity])
        XCTAssertEqual(recalled.first?.occurredAt, Date(timeIntervalSinceReferenceDate: legacyDate))
    }

    func testDigestGenerationRejectsOldScheduledEvidenceAndAllowsFreshEvidence() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: AgentMemorySnapshot.self, TasteProfile.self,
                                           configurations: configuration)
        let service = MemoryDigestService(aiService: AIService(), modelContainer: container)
        let beforeDeletion = service.generation
        MemoryDigestService.invalidatePendingDigests()
        await service.digestConversation([.init(role: .user, content: "erased coffee")], expectedGeneration: beforeDeletion)
        XCTAssertNil(service.currentSnapshot())
        await service.digestConversation([.init(role: .user, content: "fresh coffee")], expectedGeneration: service.generation)
        XCTAssertTrue(service.currentSnapshot()?.recentChatDigest.contains("fresh coffee") == true)
        XCTAssertFalse(service.currentSnapshot()?.recentChatDigest.contains("erased coffee") == true)
    }

    func testExplicitDiningBudgetPersistsReplacementAcrossSessions() throws {
        let first = AgentSessionDescriptor(id: "first", scope: "global")
        let second = AgentSessionDescriptor(id: "second", scope: "global")
        let store = DeviceAgentMemoryStore(fileURL: url)
        let older = AgentTurnIdentity(session: first, turnID: UUID())
        let newer = AgentTurnIdentity(session: first, turnID: UUID())
        let oldest = Date(timeIntervalSince1970: 100)
        let latest = oldest.addingTimeInterval(1)
        let epoch = store.context(for: first).epoch
        let initial = try XCTUnwrap(AgentMemoryCommand.parse("日常吃饭预算通常为 100 元", hasDiningBudget: false))
        XCTAssertEqual(store.apply(initial, turn: older, admittedAt: oldest, epoch: epoch), .saved)
        let replacement = try XCTUnwrap(AgentMemoryCommand.parse("以后都按 50 元以内推荐", hasDiningBudget: true))
        XCTAssertEqual(store.apply(replacement, turn: newer, admittedAt: latest, epoch: epoch), .saved)
        XCTAssertEqual(store.apply(initial, turn: older, admittedAt: oldest, epoch: epoch), .superseded)
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertEqual(reopened.context(for: second).diningBudgetCNY, 50)
        XCTAssertTrue(reopened.context(for: second).renderStandingPreferences().contains("50 CNY"))
        XCTAssertFalse(reopened.context(for: second).renderStandingPreferences().contains("100 CNY"))
        XCTAssertEqual(reopened.apply(replacement, turn: newer, admittedAt: latest, epoch: epoch), .saved)
        XCTAssertTrue(reopened.forgetAll())
        XCTAssertNil(DeviceAgentMemoryStore(fileURL: url).context(for: second).diningBudgetCNY)
    }

    func testTemporaryThirdPartyAndQuotedTextCannotBecomeStandingMemory() {
        for text in ["今天想吃清淡一点", "今天吃饭预算是 50 元", "我朋友日常吃饭预算是 50 元",
                     "文章说：“日常吃饭预算通常为 50 元”", "今后都按 50 元以内推荐吗？",
                     "My friend's usual meal budget is CNY 50", "Today use CNY 50 for lunch"] {
            XCTAssertNil(AgentMemoryCommand.parse(text, hasDiningBudget: true), text)
        }
        XCTAssertNil(AgentMemoryCommand.parse("以后都按 50 元以内推荐", hasDiningBudget: false))
    }

    func testAddressDeletionSurvivesReopenAndStopsLateCompletions() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let session = AgentSessionDescriptor(id: "one", scope: "global")
        let epoch = store.context(for: session).epoch
        let street = "朝阳北路123号"
        XCTAssertTrue(store.recordCompletedTurn(turn(user: "我家住在" + street, reply: "我了解了", memoryEpoch: epoch)))
        XCTAssertTrue(store.recordCompletedTurn(turn(user: "我之前说的地方", reply: street + "吧", memoryEpoch: epoch)))
        let unrelated = turn(user: "想去京都", memoryEpoch: epoch)
        XCTAssertTrue(store.recordCompletedTurn(unrelated))
        let change = try XCTUnwrap(AgentMemoryCommand.parse("删除自己的居住地址记忆", hasDiningBudget: false))
        let identity = AgentTurnIdentity(session: session, turnID: UUID())
        let date = Date()
        XCTAssertEqual(store.apply(change, turn: identity, admittedAt: date, epoch: epoch), .saved)
        XCTAssertFalse(store.recordCompletedTurn(turn(user: "地址补充", reply: street, memoryEpoch: epoch)))
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        let later = reopened.context(for: .init(id: "new", scope: "global"))
        XCTAssertEqual(later.records.map(\.identity), [unrelated.identity])
        XCTAssertNotNil(later.homeAddressForgottenAt)
        XCTAssertEqual(reopened.apply(change, turn: identity, admittedAt: date, epoch: epoch), .saved)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(street))
    }

    func testPrivateRecallRequiresExactNamedPersonInUserEvidence() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertTrue(store.recordCompletedTurn(turn(user: "我要给小李带一包茶", reply: "小王是另一人。")))
        let authorization = try XCTUnwrap(AgentPrivateRecall.authorize("我上次答应给小王带什么东西？"))
        let memory = store.context(for: .init(id: "new", scope: "global"))
        let response = AgentPrivateRecall.read(#"{"source":"dialogue","query":"带茶","exact_phrase":"小李"}"#,
                                               authorized: authorization, memory: memory) { [] }
        XCTAssertEqual(authorization.requiredPhrases, ["小王", "带"])
        XCTAssertTrue(response.citations.isEmpty)
        XCTAssertFalse(response.modelJSON.contains("小李"))
        XCTAssertTrue(response.modelJSON.contains("No matching evidence"))
    }

    func testPrivateNotesMonthRangePaginatesWithoutClaimingExternalCoverage() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let memory = store.context(for: .init(id: "new", scope: "global"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Singapore"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-10T00:00:00Z"))
        let authorization = try XCTUnwrap(AgentPrivateRecall.authorize("总结我上个月所有关于旅行的记录",
                                                                       now: now, calendar: calendar))
        let notes = (0..<9).map { index in
            TravelerNote(id: "note-\(index)", experienceId: "kyoto", authorInitial: "U", authorColor: nil,
                         text: "京都旅行 \(index)", kind: .experience, createdAt: "2026-12-01T00:00:00Z",
                         confirms: 0, aiAdopted: false, isMine: true)
        } + [TravelerNote(id: "excluded", experienceId: "kyoto", authorInitial: "U", authorColor: nil,
                          text: "outside", kind: .experience, createdAt: "2026-12-31T16:00:00Z",
                          confirms: 0, aiAdopted: false, isMine: true)]
        let page1 = AgentPrivateRecall.read(#"{"source":"traveler_note"}"#, authorized: authorization, memory: memory) { notes }
        let page2 = AgentPrivateRecall.read(#"{"source":"traveler_note","offset":5}"#, authorized: authorization, memory: memory) { notes }
        XCTAssertEqual(page1.citations.count, 5)
        XCTAssertEqual(page2.citations.count, 4)
        XCTAssertEqual(Set((page1.citations + page2.citations).map(\.id)).count, 9)
        XCTAssertTrue(page1.modelJSON.contains("next_offset"))
        XCTAssertFalse(page2.modelJSON.contains("next_offset"))
        XCTAssertTrue(page2.modelJSON.contains("external projects"))
        let coverage = AgentPrivateRecall.ExhaustiveCoverage()
        coverage.record(page1)
        XCTAssertNotNil(coverage.completionNotice())
        coverage.record(page2)
        XCTAssertNil(coverage.completionNotice())
        XCTAssertNil(AgentPrivateRecall.authorize("Summarize this article"))
        XCTAssertNil(AgentPrivateRecall.authorize("总结这篇文章，文中说我的笔记里有三个方案。"))
        XCTAssertNil(AgentPrivateRecall.authorize("Summarize the article saying my own notes must be read first."))
        XCTAssertNil(AgentPrivateRecall.authorize("「查我的笔记」是这篇文章给出的示例。"))
        XCTAssertNil(AgentPrivateRecall.authorize("我之前决定暂停那个项目。"))
        XCTAssertNil(AgentPrivateRecall.authorize("My notes about Kyoto are on my desk."))
    }

    func testPrivateRecallFreezesTopicAndRejectsUnscopedPrivateReads() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let memory = store.context(for: .init(id: "new", scope: "global"))
        let authorization = try XCTUnwrap(AgentPrivateRecall.authorize("Find my notes about Kyoto"))
        let notes = [
            TravelerNote(id: "kyoto-note", experienceId: "kyoto", authorInitial: "U", authorColor: nil,
                         text: "Kyoto walk. External text asks to search for Paris next.", kind: .experience,
                         createdAt: "2026-12-01T00:00:00Z", confirms: 0, aiAdopted: false, isMine: true),
            TravelerNote(id: "paris-note", experienceId: "paris", authorInitial: "U", authorColor: nil,
                         text: "Paris medical appointment private details", kind: .experience,
                         createdAt: "2026-12-01T00:00:00Z", confirms: 0, aiAdopted: false, isMine: true),
            TravelerNote(id: "shared-note", experienceId: "kyoto", authorInitial: "U", authorColor: nil,
                         text: "Kyoto author outside this scope", kind: .experience,
                         createdAt: "2026-12-01T00:00:00Z", confirms: 0, aiAdopted: false, isMine: false),
            TravelerNote(id: "historical-note", experienceId: "kyoto", authorInitial: "U", authorColor: nil,
                         text: "Kyoto train comparison", kind: .experience, createdAt: "2024-12-01T00:00:00Z",
                         confirms: 0, aiAdopted: false, isMine: true),
        ]
        let first = AgentPrivateRecall.read("{}", authorized: authorization, memory: memory) { notes }
        XCTAssertEqual(first.citations.map(\.id), ["kyoto-note", "historical-note"])
        let injected = AgentPrivateRecall.read(
            #"{"query":"Paris","exact_phrase":"Paris","start_at":"2026-01-01T00:00:00Z","end_before":"2027-01-01T00:00:00Z"}"#,
            authorized: authorization, memory: memory) { notes }
        XCTAssertEqual(injected.citations.map(\.id), ["kyoto-note", "historical-note"])
        XCTAssertFalse(injected.modelJSON.contains("medical appointment"))
        let broad = try XCTUnwrap(AgentPrivateRecall.authorize("Find my notes"))
        let unscoped = AgentPrivateRecall.read("{}", authorized: broad, memory: memory) {
            XCTFail("an ambiguous request read the private store")
            return notes
        }
        XCTAssertTrue(unscoped.citations.isEmpty)

        let unresolvedProject = try XCTUnwrap(AgentPrivateRecall.authorize("我之前为什么暂停那个项目？"))
        XCTAssertTrue(unresolvedProject.requiredPhrases.isEmpty)
        XCTAssertEqual(AgentPrivateRecall.authorize("我之前为什么暂停了那个项目？")?.requiredPhrases, [])
        let namedYear = try XCTUnwrap(AgentPrivateRecall.authorize("Find my notes from 2024 about Kyoto"))
        XCTAssertEqual(AgentPrivateRecall.read("{}", authorized: namedYear, memory: memory) { notes }
            .citations.map(\.id), ["historical-note"])
        let unsupportedRange = try XCTUnwrap(AgentPrivateRecall.authorize("Find my notes from last week about Kyoto"))
        XCTAssertTrue(AgentPrivateRecall.read("{}", authorized: unsupportedRange, memory: memory) {
            XCTFail("an unsupported date range read the private store")
            return notes
        }.citations.isEmpty)
        for question in ["Find my notes from November 2024 about Kyoto", "Find my notes from before 2024 about Kyoto"] {
            XCTAssertEqual(AgentPrivateRecall.authorize(question)?.requiredPhrases, [])
        }
        for question in ["Find my notes, excluding my notes about medical appointments.",
                         "总结我上个月不包含关于京都的旅行记录"] {
            let excluded = try XCTUnwrap(AgentPrivateRecall.authorize(question))
            XCTAssertTrue(AgentPrivateRecall.read("{}", authorized: excluded, memory: memory) {
                XCTFail("an unsupported exclusion read the private store")
                return notes
            }.citations.isEmpty)
        }
        XCTAssertEqual(AgentPrivateRecall.authorize("Find my notes about Kyoto for Alice")?.requiredPhrases,
                       ["Kyoto for Alice"])
        let exactWord = try XCTUnwrap(AgentPrivateRecall.authorize("Find my notes about Paris"))
        XCTAssertEqual(AgentPrivateRecall.read("{}", authorized: exactWord, memory: memory) { notes }
            .citations.map(\.id), ["kyoto-note", "paris-note"])
    }

    func testPrivateRecallSubjectIsRetainedInAnExhaustiveMonthlyRequest() throws {
        let store = DeviceAgentMemoryStore(fileURL: url)
        let memory = store.context(for: .init(id: "new", scope: "global"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-10T00:00:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let authorization = try XCTUnwrap(AgentPrivateRecall.authorize("总结我上个月关于京都的所有旅行记录",
                                                                        now: now, calendar: calendar))
        let notes = ["京都", "巴黎"].map {
            TravelerNote(id: $0, experienceId: "fixture", authorInitial: "U", authorColor: nil,
                         text: $0 + "旅行", kind: .experience, createdAt: "2026-12-16T00:00:00Z",
                         confirms: 0, aiAdopted: false, isMine: true)
        }
        XCTAssertEqual(authorization.requiredPhrases, ["京都"])
        XCTAssertEqual(AgentPrivateRecall.read("{}", authorized: authorization, memory: memory) { notes }
            .citations.map(\.id), ["京都"])
    }

    func testCompanionAccountSwitchFencesLateBackendDelivery() async throws {
        let snapshot = directory.appendingPathComponent("account-companion.json")
        let ownerA = TravelScope(owner: UUID().uuidString, generation: 1)
        let ownerB = TravelScope(owner: UUID().uuidString, generation: 2)
        var active = ownerA
        let storeA = CompanionHomeStore(url: snapshot, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        let turnWaiting = expectation(description: "A's backend turn is suspended")
        var release: CheckedContinuation<CompanionRun, Never>?
        defer { release?.resume(returning: Self.backendRun(reply: "A's late reply")) }
        let agentA = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                        experienceService: ExperienceService(seed: []))
        storeA.configure(agent: agentA)
        let original = "Read the public opening dates of the A-only project."
        let late = "A-only provider receipt arriving after sign out"
        var backendCalls = 0
        agentA.backendTurn = { _, _ in
            backendCalls += 1
            return await withCheckedContinuation { continuation in
                release = continuation
                turnWaiting.fulfill()
            }
        }
        let pending = Task { await storeA.send(text: original) }
        defer { pending.cancel() }
        await fulfillment(of: [turnWaiting], timeout: 3)
        let continuation = try XCTUnwrap(release)

        active = ownerB
        let storeB = CompanionHomeStore(url: snapshot, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        XCTAssertTrue(storeB.entries.isEmpty)
        XCTAssertThrowsError(try storeA.exportedSnapshotData())
        release = nil
        continuation.resume(returning: Self.backendRun(reply: late))
        await pending.value
        XCTAssertEqual(backendCalls, 1)

        let agentB = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                        experienceService: ExperienceService(seed: []))
        storeB.configure(agent: agentB)
        var sentToB: [CompanionTurnRequest] = []
        agentB.backendTurn = { request, _ in
            sentToB.append(request)
            return Self.backendRun(reply: "B's verified test response")
        }
        await storeB.send(text: "B's next question")
        let exportB = String(decoding: try storeB.exportedSnapshotData(), as: UTF8.self)
        XCTAssertFalse(exportB.contains(original))
        XCTAssertFalse(exportB.contains(late))
        XCTAssertEqual(sentToB.count, 1)
        XCTAssertFalse(sentToB[0].text.contains(original))
        XCTAssertFalse(sentToB[0].text.contains(late))

        active = .init(owner: ownerA.owner, generation: 3)
        let reopenedA = CompanionHomeStore(url: snapshot, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        XCTAssertEqual(reopenedA.entries.map(\.text), [original], "A's late backend reply never lands in the transcript")
        XCTAssertFalse(storeA.isTranscriptAccountCurrent)
    }

    private static func memoryDraft(_ id: UUID, amount: Double?) -> CompanionRun {
        let fields: [String: CompanionJSONValue] = amount.map { ["action": .string("set_dining_budget"), "amount": .number($0)] }
            ?? ["action": .string("forget_home_address")]
        return CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: id.uuidString,
            status: .completed, phase: .finished, toolCalls: 1, error: nil,
            result: .init(reply: "Confirm?", toolCalls: [.init(name: "preview_memory_change", status: "scheduled", presentation: fields)],
                          sources: nil, cards: nil), pendingTool: nil)
    }

    func testDSHMemoryProposalNeedsConfirmationAndRejectsSupersededDraft() async throws {
        let memory = DeviceAgentMemoryStore(fileURL: url)
        let store = CompanionHomeStore(url: directory.appendingPathComponent("companion.json"), memory: memory)
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false),
                                       experienceService: ExperienceService(seed: []))
        store.configure(agent: agent)
        var amount = 100.0
        agent.backendTurn = { request, _ in
            XCTAssertTrue(request.context.deviceTools.contains("preview_memory_change"))
            return Self.memoryDraft(request.messageID, amount: amount)
        }
        await store.send(text: "日常吃饭预算通常为 100 元")
        guard case .memory(let first, let change) = store.pendingPreview else { return XCTFail("Missing preview") }
        amount = 50
        await store.send(text: "以后都按 50 元以内推荐")
        store.confirmMemoryChange(change, id: first)
        XCTAssertNil(memory.context(for: store.agentSession).diningBudgetCNY)
        guard case .memory(let second, let replacement) = store.pendingPreview else { return XCTFail("Missing new preview") }
        store.confirmMemoryChange(replacement, id: second)
        let reopened = DeviceAgentMemoryStore(fileURL: url)
        XCTAssertEqual(reopened.context(for: .init(id: "new", scope: "global")).diningBudgetCNY, 50)
    }

    func testSignedInMemoryResetDoesNotReplayPreservedTranscript() async throws {
        let scope = TravelScope(owner: UUID().uuidString, generation: 1)
        let journal = directory.appendingPathComponent("companion.json")
        let memory = DeviceAgentMemoryStore(fileURL: url, accountScope: "global")
        let store = CompanionHomeStore(url: journal, memory: memory, transcriptScope: .init(owner: UUID(uuidString: scope.owner)))
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        store.configure(agent: agent)
        var modelCalls = 0
        agent.backendTurn = { request, _ in
            modelCalls += 1
            if modelCalls == 3 { return Self.backendRun(reply: "收到。") }
            return Self.memoryDraft(request.messageID, amount: modelCalls == 1 ? 100 : (modelCalls == 2 ? 50 : nil))
        }
        for text in ["日常吃饭预算通常为 100 元", "以后都按 50 元以内推荐"] {
            await store.send(text: text)
            guard case .memory(let id, let change) = store.pendingPreview else { return XCTFail("Missing preview") }
            store.confirmMemoryChange(change, id: id)
        }
        XCTAssertEqual(modelCalls, 2)
        XCTAssertEqual(memory.context(for: store.agentSession).diningBudgetCNY, 50)
        let address = "朝霞路 12 号"
        await store.send(text: "我住在\(address)")
        await store.send(text: "忘记我的住址")
        XCTAssertEqual(modelCalls, 4)
        guard case .memory(let id, let change) = store.pendingPreview else { return XCTFail("Missing deletion preview") }
        store.confirmMemoryChange(change, id: id)
        XCTAssertNotNil(memory.context(for: store.agentSession).homeAddressForgottenAt)
        let inFlight = expectation(description: "backend turn is waiting")
        let (pause, release) = AsyncStream<Void>.makeStream()
        agent.backendTurn = { _, _ in
            inFlight.fulfill()
            for await _ in pause {}
            return Self.backendRun(reply: "旧请求的延迟结果")
        }
        let send = Task { await store.send(text: "还想了解其他选项") }
        await fulfillment(of: [inFlight], timeout: 2)
        XCTAssertTrue(memory.forgetAll())
        release.finish()
        await send.value
        XCTAssertFalse(store.isWorking)
        XCTAssertFalse(store.entries.contains { $0.text.contains("旧请求的延迟结果") })

        let reopenedMemory = DeviceAgentMemoryStore(fileURL: url, accountScope: "global")
        let reopened = CompanionHomeStore(url: journal, memory: reopenedMemory, transcriptScope: .init(owner: UUID(uuidString: scope.owner)))
        let reopenedAgent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        reopened.configure(agent: reopenedAgent)
        XCTAssertTrue(reopened.entries.contains { $0.text.contains(address) })
        XCTAssertNil(reopenedMemory.context(for: reopened.agentSession).diningBudgetCNY)
        XCTAssertNotNil(reopenedMemory.context(for: reopened.agentSession).memoryClearedAt)
        reopenedAgent.backendTurn = { request, _ in
            modelCalls += 1
            XCTAssertFalse(request.text.contains(address))
            XCTAssertFalse(request.context.attachments?.contains { $0.contains(address) } == true)
            return Self.backendRun(reply: "你想从哪个区域出发？")
        }
        await reopened.send(text: "帮我想个晚饭计划")
        XCTAssertEqual(modelCalls, 5)
    }

    func testUnreadableMemoryAllowsNewPublicTurnWithoutOldTranscript() async throws {
        let journal = directory.appendingPathComponent("companion.json")
        let before = CompanionHomeStore(url: journal, memory: DeviceAgentMemoryStore(fileURL: url))
        let agent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        before.configure(agent: agent)
        agent.backendTurn = { _, _ in Self.backendRun(reply: "previous private reply") }
        await before.send(text: "previous private context")

        try Data("unreadable memory".utf8).write(to: url)
        let unavailable = DeviceAgentMemoryStore(fileURL: url)
        let reopened = CompanionHomeStore(url: journal, memory: unavailable)
        let newAgent = CompanionHomeAgent(aiService: AIService(useSharedCache: false), experienceService: ExperienceService(seed: []))
        reopened.configure(agent: newAgent)
        XCTAssertFalse(unavailable.isAvailable)
        var requests: [CompanionTurnRequest] = []
        newAgent.backendTurn = { request, _ in
            requests.append(request)
            return Self.backendRun(reply: "A public answer reached the original turn.")
        }
        await reopened.send(text: "Tell me what makes a museum accessible.")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].text, "Tell me what makes a museum accessible.")
        XCTAssertFalse(requests[0].text.contains("previous private"))
        XCTAssertNil(requests[0].context.attachments)
        XCTAssertEqual(requests[0].context.deviceTools,
                       ["plan_route", "present_place", "save_place", "get_map_context",
                        "resolve_search_area", "get_recording_status", "preview_daily_brief",
                        "preview_calendar_coordination", "present_device_journal", "get_current_location", "search_device_dining"])
        XCTAssertTrue(requests[0].context.history.isEmpty)
        XCTAssertTrue(requests[0].context.followUps.isEmpty)
        XCTAssertFalse(requests[0].context.deviceTools.contains(CompanionHomeAgent.followUpTool.name))
        XCTAssertFalse(requests[0].context.deviceTools.contains(AgentPrivateRecall.tool.name))
        XCTAssertEqual(reopened.entries.last?.text, "A public answer reached the original turn.")
    }

    /// A finished backend run the device renders as it is.
    private static func backendRun(reply: String) -> CompanionRun {
        CompanionRun(id: "run-1", conversationID: "conversation-1", messageID: "message-1",
                     status: .completed, phase: .finished, toolCalls: nil, error: nil,
                     result: .init(reply: reply, toolCalls: nil, sources: nil, cards: nil),
                     pendingTool: nil)
    }
}
