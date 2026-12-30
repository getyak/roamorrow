import Foundation
import Observation

@main struct CompanionChatHostChecks {
    @MainActor static var failures = 0
    @MainActor static var checks = 0
    @MainActor static func require(_ value: @autoclosure () -> Bool, _ label: String) {
        checks += 1
        if !value() { failures += 1; print("FAIL: \(label)") }
    }

    struct Fixture: Codable {
        var version = 1
        var entries: [CompanionHomeEntry]
        var composerDraft = ""
        var people: [CompanionHomePerson] = []
        var selectedPeopleIDs: Set<String> = []
        var invites: [CompanionHomeInvite] = []
    }

    final class ObservationProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var marked = false
        func mark() { lock.lock(); marked = true; lock.unlock() }
        var wasMarked: Bool { lock.lock(); defer { lock.unlock() }; return marked }
    }

    final class EncodingGate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var used = false
        func waitOnce() {
            lock.lock()
            let shouldWait = !used
            used = true
            lock.unlock()
            if shouldWait { entered.signal(); release.wait() }
        }
        func waitForStart() async -> Bool {
            await Task.detached { self.waitForStartSynchronously() }.value
        }
        private func waitForStartSynchronously() -> Bool { entered.wait(timeout: .now() + 5) == .success }
    }

    @MainActor final class Agent: CompanionHomeResponding {
        var calls = 0
        var heardAudio: String?
        var observedEntries: [CompanionHomeEntry] = []
        var onResponse: (() -> Void)?
        var beforeResponse: (() async -> Void)?
        var response = CompanionHomeAgentResult(text: "A controlled reply")
        var lastInput: CompanionHomeEntry?
        func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
            calls += 1
            observedEntries = entries
            lastInput = entries.last
            heardAudio = lastInput?.attachments?.first?.extractedText
            onResponse?()
            await beforeResponse?()
            return response
        }
    }

    @MainActor final class ResearchAgent: CompanionHomeResponding {
        var calls = 0
        var onResponse: (() async -> Void)?
        func respond(to entries: [CompanionHomeEntry]) async throws -> CompanionHomeAgentResult {
            calls += 1
            await onResponse?()
            throw URLError(.notConnectedToInternet)
        }
    }

    @MainActor static func accountScopeChecks(root: URL) async throws {
        let file = root.appendingPathComponent("companion-account/legacy.json")
        let ownerA = TravelScope(owner: UUID().uuidString, generation: 1)
        let ownerB = TravelScope(owner: UUID().uuidString, generation: 2)
        var active = TravelScope(owner: "device", generation: 0)
        let device = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        device.composerDraft = "legacy device draft"

        active = ownerA
        let storeA = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        require(storeA.composerDraft.isEmpty, "verified account starts without unknown device data")
        let agentA = Agent()
        agentA.response = .init(text: "private A prior reply")
        storeA.configure(agent: agentA)
        await storeA.send(text: "private A prior request")
        guard let aInput = storeA.entries.first(where: { $0.role == .user }) else {
            require(false, "A's original request was stored")
            return
        }
        require(storeA.savedDialogue(id: aInput.id)?.assistantText == "private A prior reply", "A's memory belongs to A")
        let scopedMemoryURL = root.appendingPathComponent("scoped-standing-memory.json")
        let scopedMemory = DeviceAgentMemoryStore(fileURL: scopedMemoryURL, accountScope: "global")
        let sessionA = storeA.agentSession
        let epoch = scopedMemory.context(for: sessionA).epoch
        let now = Date()
        require(scopedMemory.apply(.setDiningBudgetCNY(100), turn: .init(session: sessionA, turnID: UUID()),
            admittedAt: now, epoch: epoch) == .saved, "A can set a standing budget while signed in")
        require(scopedMemory.apply(.setDiningBudgetCNY(50), turn: .init(session: sessionA, turnID: UUID()),
            admittedAt: now.addingTimeInterval(1), epoch: epoch) == .saved, "A can replace the signed-in budget")
        require(scopedMemory.context(for: sessionA).diningBudgetCNY == 50, "A's standing budget replaces the older value")
        let wrong = AgentSessionDescriptor(id: "other", scope: ownerB.reference)
        let denied = scopedMemory.context(for: wrong)
        require(!denied.isAvailable && denied.diningBudgetCNY == nil && denied.records.isEmpty, "a different account cannot read A's standing preference")
        require(scopedMemory.apply(.setDiningBudgetCNY(5), turn: .init(session: wrong, turnID: UUID()),
            admittedAt: Date(), epoch: denied.epoch) == .unavailable, "a different account cannot replace A's preference")
        require(scopedMemory.recordCompletedTurn(.init(identity: .init(session: sessionA, turnID: UUID()),
            userText: "我住在朝霞路 12 号", assistantText: "已收到。", memoryEpoch: epoch)), "A's address was saved before deletion")
        require(scopedMemory.apply(.forgetHomeAddress, turn: .init(session: sessionA, turnID: UUID()),
            admittedAt: now.addingTimeInterval(2), epoch: epoch) == .saved, "A can forget the address in signed-in memory")
        let afterForget = DeviceAgentMemoryStore(fileURL: scopedMemoryURL, accountScope: "global")
        require(afterForget.context(for: storeA.agentSession).homeAddressForgottenAt != nil, "A's address deletion reached durable memory")
        require(afterForget.context(for: storeA.agentSession).records.allSatisfy { !$0.userText.contains("朝霞路") }, "A's deleted address is absent from reopened memory")
        require(afterForget.forgetAll(), "A can clear all account memory")
        let afterReset = DeviceAgentMemoryStore(fileURL: scopedMemoryURL, accountScope: "global").context(for: sessionA)
        require(afterReset.historyCutoff != nil && afterReset.diningBudgetCNY == nil && afterReset.records.isEmpty,
                "the account reset retains a prompt boundary after reopening")
        let resetStore = CompanionHomeStore(url: root.appendingPathComponent("companion-reset/test.json"),
            memory: afterForget, transcriptScope: .init(owner: UUID(uuidString: ownerA.owner)), isCurrentAccount: { active == ownerA })
        let resetAgent = Agent()
        resetAgent.response = .init(text: "late reply after memory was erased")
        var entered = false
        let (waitForRelease, releaseReset) = AsyncStream<Void>.makeStream()
        resetAgent.beforeResponse = {
            entered = true
            for await _ in waitForRelease {}
        }
        resetStore.configure(agent: resetAgent)
        let pausedForReset = Task { await resetStore.send(text: "question before memory reset") }
        for _ in 0..<200 where !entered { try await Task.sleep(for: .milliseconds(10)) }
        require(entered, "the turn paused before model delivery")
        let researchInput = resetStore.entries.last?.id
        let oldAdmission = researchInput.flatMap { resetStore.researchAdmission(for: $0) }
        require(afterForget.forgetAll(), "owner clears memory while a turn is waiting")
        if let researchInput, let oldAdmission {
            let retained = await resetStore.retainResearchCard(.init(taskID: UUID(), scopeRef: ownerA.reference),
                replyTo: researchInput, admission: oldAdmission)
            require(!retained, "a research card cannot attach using a pre-reset admission")
        } else { require(false, "the held turn had a research admission before the reset") }
        releaseReset.finish()
        await pausedForReset.value
        require(!resetStore.isWorking && !resetStore.entries.contains { $0.role == .companion },
                "a response admitted before memory reset cannot appear in the preserved transcript")
        storeA.composerDraft = "private A draft"
        var release: CheckedContinuation<Void, Never>?
        agentA.beforeResponse = { await withCheckedContinuation { release = $0 } }
        agentA.response = .init(text: "late private A reply")
        let inFlight = Task { await storeA.send(text: "private A in-flight request") }
        for _ in 0..<200 where release == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let continuation = release else {
            require(false, "A's agent reached a deliberate suspension")
            inFlight.cancel()
            return
        }

        active = ownerB
        let storeB = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        require(storeB.entries.isEmpty && storeB.composerDraft.isEmpty, "B never inherits A's messages or draft")
        require(storeA.savedDialogue(id: aInput.id) == nil && storeB.savedDialogue(id: aInput.id) == nil, "A-owned evidence cannot open under B")
        require((try? storeA.exportedSnapshotData()) == nil && !storeA.clearLocalData(), "stale A actions cannot export or delete records")
        continuation.resume()
        await inFlight.value
        require(!storeA.entries.contains(where: { $0.text == "late private A reply" }), "A's late result cannot enter presentation")
        let agentB = Agent()
        storeB.configure(agent: agentB)
        await storeB.send(text: "B's next question")
        require(agentB.observedEntries.map(\.text) == ["B's next question"], "B's next model context is account-scoped")
        let exportB = try storeB.exportedSnapshotData()
        require(!String(decoding: exportB, as: UTF8.self).contains("private A"), "B's export excludes A")

        active = .init(owner: ownerA.owner, generation: 3)
        let returned = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        require(returned.composerDraft == "private A draft" && returned.savedDialogue(id: aInput.id) != nil,
                "A's stable account path restores its draft and memory in a new session")
        require(!returned.entries.contains(where: { $0.text == "late private A reply" }), "reopening A never restores discarded results")
        require(!storeA.isTranscriptAccountCurrent, "same owner with a new login does not reactivate the old store")

        let encoderGate = EncodingGate()
        let staleWriter = CompanionHomeStore(url: file, snapshotWriter: .init(beforeAsyncEncoding: { encoderGate.waitOnce() }),
                                             transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        staleWriter.composerDraft = "old snapshot"
        let pendingWrite = Task { await staleWriter.savePresentationAsynchronously() }
        let encodingStarted = await encoderGate.waitForStart()
        require(encodingStarted, "A's asynchronous save reached the encoder")
        active = .init(owner: ownerB.owner, generation: 4)
        active = .init(owner: ownerA.owner, generation: 5)
        let latestA = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        latestA.composerDraft = "new session snapshot"
        require(latestA.savePresentation(), "new A session commits its snapshot")
        encoderGate.release.signal()
        let staleWrite = await pendingWrite.value
        require(!staleWrite, "old generation cannot replace a newly reopened account file")
        let restoredA = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        require(restoredA.composerDraft == "new session snapshot", "new generation retains its committed draft")
        active = .init(owner: "device", generation: 6)
        let signedOut = CompanionHomeStore(url: file, transcriptScope: .init(owner: UUID(uuidString: active.owner)), isCurrentAccount: { [expected = active] in active == expected })
        require(signedOut.composerDraft == "legacy device draft" && signedOut.entries.isEmpty, "sign-out restores the original device path")
    }

    @MainActor static func transcriptAccountChecks(root: URL) async {
        let legacy = root.appendingPathComponent("transcript-scope/v1.json")
        let firstOwner = UUID(), secondOwner = UUID()
        var activeOwner: UUID?
        var generation = 0
        func openStore() -> CompanionHomeStore {
            let admitted = generation
            return CompanionHomeStore(url: legacy, transcriptScope: .init(owner: activeOwner),
                                      isCurrentAccount: { generation == admitted })
        }

        let guest = openStore()
        let guestAgent = Agent()
        guest.configure(agent: guestAgent)
        await guest.send(text: "unowned history must stay unowned")

        activeOwner = firstOwner
        generation += 1
        let first = openStore()
        require(first.entries.isEmpty, "a signed-in account does not inherit unowned history")
        let firstAgent = Agent()
        let remotePreference = "A's cloud-only preference is the violet observatory"
        firstAgent.response = .init(text: remotePreference)
        first.configure(agent: firstAgent)
        await first.send(text: "What do you remember?")
        require(first.entries.contains { $0.text == remotePreference }, "account A records its memory-derived reply")
        firstAgent.response = .init(text: "A late reply from the old session")
        firstAgent.onResponse = {
            let inputID = first.entries.last?.id ?? UUID()
            require(first.researchAdmission(for: inputID) != nil, "the current account can execute a research admission")
            activeOwner = secondOwner
            generation += 1
            require(first.researchAdmission(for: inputID) == nil, "an old research admission is revoked immediately on account switch")
        }
        await first.send(text: "This response is still in flight when I switch accounts")

        let second = openStore()
        require(second.entries.isEmpty, "account B does not display A's saved reply")
        let secondAgent = Agent()
        second.configure(agent: secondAgent)
        await second.send(text: "Make a new recommendation")
        require(!secondAgent.observedEntries.contains { $0.text.contains(remotePreference) },
                "account B's provider request does not replay A's cloud-derived final reply")

        activeOwner = firstOwner
        generation += 1
        let reopened = openStore()
        require(reopened.entries.contains { $0.text == remotePreference }, "switching back restores A's legitimate saved history")
        require(!reopened.entries.contains { $0.text == firstAgent.response.text }, "an in-flight result cannot commit after an account switch")
        require(!reopened.entries.contains { $0.text == "Make a new recommendation" }, "account A does not inherit B's new turn")

        activeOwner = nil
        generation += 1
        require(openStore().entries.map(\.text).contains("unowned history must stay unowned"),
                "the prior unowned conversation remains readable when signed out")
        require(activeOwner == nil && generation == 4, "all account boundaries are exercised")
    }

    @MainActor static func legacyTranscriptPathChecks(root: URL) async throws {
        let unowned = root.appendingPathComponent("legacy-account/v1.json")
        let owner = UUID()
        let scope = AgentTranscriptScope(owner: owner)
        let legacyReference = TravelScope(owner: owner.uuidString, generation: 1).reference
        let canonicalDirectory = scope.companionSnapshotURL(unowned: unowned).deletingLastPathComponent()
        let legacyDirectory = unowned.deletingLastPathComponent().appendingPathComponent("accounts").appendingPathComponent(legacyReference)
        let initial = CompanionHomeStore(url: unowned, transcriptScope: scope)
        initial.configure(agent: Agent())
        await initial.send(text: "previously stored account conversation")
        initial.composerDraft = "previously stored account draft"
        try FileManager.default.createDirectory(at: legacyDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: canonicalDirectory, to: legacyDirectory)

        let recovered = CompanionHomeStore(url: unowned, transcriptScope: scope, legacyOwnerReference: legacyReference)
        require(recovered.entries.contains { $0.text == "previously stored account conversation" }, "reuse the owner-hash path for existing history")
        require(recovered.composerDraft == "previously stored account draft", "reuse the owner-hash path for existing drafts")

        let canonical = CompanionHomeStore(url: unowned, transcriptScope: scope)
        canonical.composerDraft = "canonical account draft"
        let reopened = CompanionHomeStore(url: unowned, transcriptScope: scope, legacyOwnerReference: legacyReference)
        require(reopened.composerDraft == "canonical account draft", "the UUID path takes precedence when it exists")
    }

    @MainActor static func privateFootprintChecks(root: URL) async throws {
        let file = root.appendingPathComponent("private-footprint.json")
        let store = CompanionHomeStore(url: file)
        let agent = Agent()
        let privateStop = "Sensitive garden at 17:43"
        agent.response = .init(text: privateStop, containsPrivateFootprints: true)
        store.configure(agent: agent)
        await store.send(text: "Where did I go today?")

        require(store.entries.last?.text == privateStop, "an authorized footprint reply is visible for the live turn")
        let persisted = try Data(contentsOf: file)
        require(!String(decoding: persisted, as: UTF8.self).contains(privateStop), "the durable transcript omits the private stop")
        let restored = CompanionHomeStore(url: file)
        require(restored.entries.last?.containsPrivateFootprints == true && restored.entries.last?.text != privateStop,
                "restored history retains a private marker without the private stop")
        let exported = try store.exportedSnapshotData()
        require(!String(decoding: exported, as: UTF8.self).contains(privateStop), "the chat export omits the private stop")

        let legacyFile = root.appendingPathComponent("legacy-private-footprint.json")
        let legacyReply = CompanionHomeEntry(role: .companion, text: privateStop, status: .delivered,
                                             containsPrivateFootprints: true)
        let publicReply = CompanionHomeEntry(role: .companion, text: "Public trip notes", status: .delivered)
        var legacy = Fixture(entries: [publicReply, legacyReply])
        legacy.composerDraft = "Unsent trip question"
        try JSONEncoder().encode(legacy).write(to: legacyFile)
        let migrated = CompanionHomeStore(url: legacyFile)
        require(migrated.entries.first?.text == publicReply.text && migrated.composerDraft == legacy.composerDraft,
                "migrating preview history preserves ordinary messages and drafts")
        require(migrated.entries.last?.id == legacyReply.id && migrated.entries.last?.text != privateStop,
                "legacy private text is redacted before the history is restored")
        let migratedBytes = try Data(contentsOf: legacyFile)
        require(!String(decoding: migratedBytes, as: UTF8.self).contains(privateStop),
                "legacy private text is removed from the on-disk transcript")

        let revokedStop = "Revoked dock at 18:51"
        agent.response = .init(text: revokedStop, containsPrivateFootprints: true,
                               privateFootprintAccessIsCurrent: { false })
        await store.send(text: "Where did I go yesterday?")
        require(store.entries.last?.status == .failed && !store.entries.contains { $0.text == revokedStop },
                "access revoked before publication leaves the input retryable and suppresses the reply")
    }

    @MainActor static func persistenceChecks(root: URL) async throws {
        let privateReplyURL = root.appendingPathComponent("private-footprint-reply.json")
        let privateReplyStore = CompanionHomeStore(url: privateReplyURL)
        let privateReplyAgent = Agent()
        let detail = "Private sample stop at 09:47"
        privateReplyAgent.response = .init(text: detail, containsPrivateFootprints: true)
        privateReplyStore.configure(agent: privateReplyAgent)
        await privateReplyStore.send(text: "Where did I go today?")
        require(privateReplyStore.entries.last?.text == detail, "private reply is visible on the device")
        let privateReplyBytes = try Data(contentsOf: privateReplyURL)
        require(!String(decoding: privateReplyBytes, as: UTF8.self).contains(detail),
                "backup-eligible chat snapshot does not contain private visit details")
        let restoredPrivateReply = CompanionHomeStore(url: privateReplyURL).entries.last
        require(restoredPrivateReply?.containsPrivateFootprints == true && restoredPrivateReply?.text != detail,
                "reopened chat retains a private reply placeholder")
        let revokedDetail = "Revoked sample stop at 11:32"
        privateReplyAgent.response = .init(text: revokedDetail, containsPrivateFootprints: true,
                                           privateFootprintAccessIsCurrent: { false })
        await privateReplyStore.send(text: "Where did I go yesterday?")
        require(privateReplyStore.entries.last?.status == .failed,
                "reply whose footprint access was revoked can be retried")
        require(!privateReplyStore.entries.contains { $0.text == revokedDetail },
                "reply whose footprint access was revoked never enters presentation")

        let writer = CompanionSnapshotWriter()
        let old = writer.reserve()
        let newer = writer.reserve()
        let file = root.appendingPathComponent("writer.json")
        let committed = try writer.write(Data("new receipt".utf8), to: file, ticket: newer)
        require(committed == .written, "new receipt commits")
        let superseded = try writer.write(Data("old snapshot".utf8), to: file, ticket: old)
        require(superseded == .superseded, "older snapshot cannot overwrite newer receipt")
        writer.invalidate()
        let invalidated = try writer.write(Data("late data".utf8), to: file, ticket: newer)
        require(invalidated == .invalidated, "invalidated writes cannot revive cleared data")
        let bytes = try Data(contentsOf: file)
        require(String(decoding: bytes, as: UTF8.self) == "new receipt", "durable newer bytes retained")

        let gate = EncodingGate()
        let store = CompanionHomeStore(url: root.appendingPathComponent("admission.json"),
            snapshotWriter: CompanionSnapshotWriter(beforeAsyncEncoding: { gate.waitOnce() }))
        let agent = Agent()
        store.configure(agent: agent)
        store.composerDraft = "original send"
        let send = Task { await store.send() }
        let entered = await gate.waitForStart()
        require(entered, "initial save reaches background encoder")
        require(store.entries.first?.text == "original send" && store.isWorking, "original appears while durable acceptance is pending")
        require(agent.calls == 0, "no model call before durable acceptance")
        store.composerDraft = "new draft while saving"
        require(CompanionHomeStore(url: root.appendingPathComponent("admission.json")).entries.first?.text == "original send",
                "restart during slow acceptance retains original even after a newer draft is typed")
        await store.send()
        require(store.entries.count == 1, "rapid second send does not duplicate a pending message")
        gate.release.signal()
        await send.value
        require(agent.calls == 1 && store.entries.count == 2, "accepted turn calls model once and stores one reply")
        require(CompanionHomeStore(url: root.appendingPathComponent("admission.json")).composerDraft == "new draft while saving", "new draft survives older async writes")

        let nearbyURL = root.appendingPathComponent("nearby-continuation.json")
        let nearby = CompanionHomeStore(url: nearbyURL)
        let nearbyAgent = Agent()
        nearbyAgent.response = .init(text: "", nearbyRequestState: .consent)
        nearby.configure(agent: nearbyAgent)
        let dinner = "附近有什么适合一个人吃饭的地方？人均 80 元以内。"
        await nearby.send(text: dinner)
        if let originalID = nearby.entries.first?.id {
            require(nearby.entries.count == 1 && nearby.nearbyRequest(for: originalID)?.state == .consent,
                    "location request waits without inserting an answer")
            let restored = CompanionHomeStore(url: nearbyURL)
            restored.configure(agent: nearbyAgent)
            require(restored.entries.first?.text == dinner && restored.nearbyRequest(for: originalID)?.state == .consent,
                    "relaunch preserves the waiting request and original question")
            let turn = AgentTurnIdentity(session: restored.agentSession, turnID: originalID)
            let dinnerCall = AgentToolCheckpoint(id: "restaurant-search", name: "search_places",
                argumentsJSON: #"{"query":"restaurants"}"#)
            let dinnerPlan = AgentToolBatch(calls: [dinnerCall])
            require(restored.savePlan(dinnerPlan, for: turn) && restored.saveStarted(callID: dinnerCall.id, for: turn),
                    "previous nearby query has a durable started checkpoint")
            restored.chooseNearbyManualArea(turnID: originalID)
            let reopened = CompanionHomeStore(url: nearbyURL)
            require(nearbyAgent.calls == 1 && reopened.nearbyRequest(for: originalID)?.state == .manual,
                    "manual selection is durable without starting a location-dependent search")
            nearbyAgent.response = .init(text: "", nearbyRequestState: .manual)
            await restored.submitNearbyManualArea("静安区", turnID: originalID)
            require(nearbyAgent.calls == 2 && restored.nearbyRequest(for: originalID)?.manualArea == "静安区",
                    "an unresolved manual area remains editable on the original turn")
            let cafeCall = AgentToolCheckpoint(id: "cafe-search", name: "search_places",
                argumentsJSON: #"{"query":"cafes"}"#)
            require(restored.savePlan(.init(calls: [cafeCall]), for: turn), "revised query can checkpoint without an old result")
            var late = dinnerCall
            late.resultJSON = #"{"ok":true}"#
            require(!restored.saveResult(late, for: turn), "late results cannot restore the previous search")
            nearbyAgent.response = .init(text: "Search centered on Jing'an Temple", placeIDs: ["cafe"])
            await restored.submitNearbyManualArea("静安寺", turnID: originalID)
            require(nearbyAgent.calls == 3 && nearbyAgent.lastInput?.nearbyRequest?.manualArea == "静安寺",
                    "a typed landmark restarts the existing turn with the requested public area")
            require(restored.entries.count == 2 && restored.entries.last?.replyToID == originalID
                    && restored.entries.last?.mapPlaceIDs == ["cafe"] && restored.nearbyRequest(for: originalID)?.state == .completed,
                    "manual result attaches to the original turn once")
        } else { require(false, "location request retains its original turn") }

        let reminderURL = root.appendingPathComponent("singapore-reminder.json")
        let reminders = CompanionHomeStore(url: reminderURL)
        let start = Date(timeIntervalSince1970: 2_157_012_000)
        let initial = try CompanionHomeFollowUpRequest(argumentsJSON:
            #"{"action":"create","title":"看方案","dueAt":"2038-05-10T08:00:00+08:00"}"#)
        let created = reminders.manageFollowUp(initial, originEntryID: UUID(),
            reminderInstruction: "明天早上 8 点提醒我看方案", now: start)
        if let original = created.commitment, let oldDue = original.dueAt {
            let reopened = CompanionHomeStore(url: reminderURL)
            let request = try CompanionHomeFollowUpRequest(argumentsJSON:
                #"{"action":"update","id":"\#(original.id)","dueAt":"2038-05-11T09:00:00-07:00"}"#)
            let updated = reopened.manageFollowUp(request, originEntryID: UUID(), reminderInstruction: "改成 9 点", now: start)
            require(original.reminderOffsetSeconds == 28_800 && updated.commitment?.id == original.id,
                    "the explicit reminder retains its identity and original Singapore offset")
            require(updated.commitment?.dueAt == oldDue.addingTimeInterval(3_600),
                    "a clock-only change keeps the original date and offset regardless of the model's replacement timezone")
            require(CompanionHomeStore(url: reminderURL).activeCommitments == reopened.activeCommitments,
                    "the revised reminder survives app relaunch")

            let cancel = try CompanionHomeFollowUpRequest(argumentsJSON: #"{"action":"cancel","id":"\#(original.id)"}"#)
            let prior = reopened.commitments
            let unrelatedCancels = ["取消搜索", "Cancel the search", "改成 9 点", "Complete the reminder"]
            for text in unrelatedCancels {
                let result = reopened.manageFollowUp(cancel, originEntryID: UUID(), reminderInstruction: text, now: start)
                require(!result.success && reopened.commitments == prior, "unrelated cancellation preserves the reminder")
            }
            let unrelatedEdits = ["改成找咖啡馆", "把行程时间改到 9 点", "Change the trip", "Move the meeting to 9 am"]
            for text in unrelatedEdits {
                let result = reopened.manageFollowUp(request, originEntryID: UUID(), reminderInstruction: text, now: start)
                require(!result.success && reopened.commitments == prior, "unrelated edits preserve the reminder")
            }

            let second = try CompanionHomeFollowUpRequest(argumentsJSON:
                #"{"action":"create","title":"检查行程","dueAt":"2038-05-10T10:00:00+08:00"}"#)
            let other = reopened.manageFollowUp(second, originEntryID: UUID(),
                reminderInstruction: "明天早上 10 点提醒我检查行程", now: start)
            if let otherID = other.commitment?.id {
                let before = reopened.commitments
                let clock = reopened.manageFollowUp(request, originEntryID: UUID(), reminderInstruction: "改成 9 点", now: start)
                require(!clock.success, "bare clock edit cannot select among two reminders")
                let generic = reopened.manageFollowUp(cancel, originEntryID: UUID(), reminderInstruction: "Cancel the reminder", now: start)
                require(!generic.success, "generic cancellation cannot select among two reminders")
                let named = "请取消「检查行程」的提醒。"
                let wrong = reopened.manageFollowUp(cancel, originEntryID: UUID(), reminderInstruction: named, now: start)
                require(!wrong.success && reopened.commitments == before, "named cancellation cannot use an unrelated model-selected ID")

                let timeEdit = "把「检查行程」的提醒时间改到 11 点"
                let timePlan = try CompanionHomeFollowUpRequest(argumentsJSON:
                    #"{"action":"update","id":"\#(otherID)","dueAt":"2038-05-10T11:00:00+08:00","title":"incorrect title","note":"incorrect note"}"#)
                let revised = reopened.manageFollowUp(timePlan, originEntryID: UUID(), reminderInstruction: timeEdit, now: start)
                require(revised.success && revised.commitment?.dueAt == other.commitment?.dueAt?.addingTimeInterval(3_600),
                        "explicit time edit applies to the named reminder's due instant")
                require(revised.commitment?.title == other.commitment?.title && revised.commitment?.note == other.commitment?.note,
                        "a time edit does not apply proposed title or note changes")
                let detailPlan = try CompanionHomeFollowUpRequest(argumentsJSON:
                    #"{"action":"update","id":"\#(otherID)","note":"新的备注"}"#)
                let missingTime = reopened.manageFollowUp(detailPlan, originEntryID: UUID(), reminderInstruction: timeEdit, now: start)
                require(!missingTime.success, "a time edit needs a due field in the proposed update")
                let clearTime = try CompanionHomeFollowUpRequest(argumentsJSON:
                    #"{"action":"update","id":"\#(otherID)","dueAt":null}"#)
                let clearedTime = reopened.manageFollowUp(clearTime, originEntryID: UUID(), reminderInstruction: timeEdit, now: start)
                require(!clearedTime.success && reopened.commitments.first { $0.id == otherID }?.dueAt == revised.commitment?.dueAt,
                        "a model cannot remove the existing schedule while changing its time")
                let detailed = reopened.manageFollowUp(detailPlan, originEntryID: UUID(),
                    reminderInstruction: "把「检查行程」的提醒备注改成新的备注", now: start)
                require(detailed.success && detailed.commitment?.note == "新的备注" &&
                        detailed.commitment?.dueAt == revised.commitment?.dueAt, "an explicit note edit remains available")
                let cancelOther = try CompanionHomeFollowUpRequest(argumentsJSON: #"{"action":"cancel","id":"\#(otherID)"}"#)
                let cancelled = reopened.manageFollowUp(cancelOther, originEntryID: UUID(), reminderInstruction: named, now: start)
                require(cancelled.success && cancelled.commitment?.status == .cancelled, "named cancellation applies to its exact reminder")
                require(CompanionHomeStore(url: reminderURL).activeCommitments == [updated.commitment].compactMap { $0 },
                        "cancelling the named reminder persists the other reminder untouched")
            } else { require(false, "second reminder was saved for the ambiguity checks") }
        } else { require(false, "explicit future reminder was saved") }

        let clearGate = EncodingGate()
        let clearEncoder = CompanionHistoryEncoder()
        let clearStore = CompanionHomeStore(url: root.appendingPathComponent("clear.json"),
            snapshotWriter: CompanionSnapshotWriter(beforeAsyncEncoding: { clearGate.waitOnce() }), historyEncoder: clearEncoder)
        let clearAgent = Agent()
        clearStore.configure(agent: clearAgent)
        clearStore.composerDraft = "must disappear"
        let pending = Task { await clearStore.send() }
        let clearEntered = await clearGate.waitForStart()
        require(clearEntered, "clear race reaches background encoder")
        require(clearStore.clearLocalData(), "clear succeeds while old encoding is suspended")
        clearGate.release.signal()
        await pending.value
        require(clearEncoder.cachedEntryCount == 0, "late encoder cannot retain forgotten messages after explicit clear")
        let afterClear = CompanionHomeStore(url: root.appendingPathComponent("clear.json"))
        require(afterClear.entries.isEmpty && afterClear.composerDraft.isEmpty && clearAgent.calls == 0, "clear rejects late snapshot, original draft and model start")

        let cancelGate = EncodingGate()
        let cancelStore = CompanionHomeStore(url: root.appendingPathComponent("cancel.json"),
            snapshotWriter: CompanionSnapshotWriter(beforeAsyncEncoding: { cancelGate.waitOnce() }))
        let cancelAgent = Agent()
        cancelStore.configure(agent: cancelAgent)
        let cancelled = Task { await cancelStore.send(text: "cancel before model") }
        let cancelEntered = await cancelGate.waitForStart()
        require(cancelEntered, "cancel race reaches background encoder")
        cancelStore.cancel()
        cancelGate.release.signal()
        await cancelled.value
        require(cancelAgent.calls == 0 && cancelStore.entries.first?.status == .failed, "cancel during admission never starts model and keeps retryable original")

        let failureGate = EncodingGate()
        let failingURL = root.appendingPathComponent("blocked/v1.json")
        let failing = CompanionHomeStore(url: failingURL,
            snapshotWriter: CompanionSnapshotWriter(beforeAsyncEncoding: { failureGate.waitOnce() }))
        let failureAgent = Agent()
        failing.configure(agent: failureAgent)
        failing.composerDraft = "original preserved on failed write"
        let failureSend = Task { await failing.send() }
        let failureEntered = await failureGate.waitForStart()
        require(failureEntered, "failure race reaches background encoder")
        failing.composerDraft = "keep newer draft"
        let directory = failingURL.deletingLastPathComponent()
        let backup = directory.appendingPathExtension("saved")
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("blocked".utf8).write(to: directory)
        failureGate.release.signal()
        await failureSend.value
        require(failing.entries.first?.text == "original preserved on failed write" && failing.entries.first?.status == .failed,
                "failed acceptance retains retryable original when a new draft exists")
        require(failing.composerDraft == "keep newer draft" && failureAgent.calls == 0, "failed acceptance cannot replace new draft or call model")
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
        if let id = failing.entries.first?.id { await failing.retry(id: id) }
        require(failing.entries.count == 2 && failureAgent.calls == 1, "storage recovery retries the exact original once")
        require(CompanionHomeStore(url: failingURL).composerDraft == "keep newer draft", "new draft survives failed acceptance and later retry")

        let mediaGate = EncodingGate()
        let mediaURL = root.appendingPathComponent("media.json")
        let mediaStore = CompanionHomeStore(url: mediaURL,
            snapshotWriter: CompanionSnapshotWriter(beforeAsyncEncoding: { mediaGate.waitOnce() }))
        let media = CompanionMediaAttachment(kind: .file, name: "owned-fixture.txt", mimeType: "text/plain",
            data: Data(repeating: 42, count: 1_024 * 1_024))
        require(mediaStore.stageAttachment(media), "media bytes durably stage before acceptance")
        mediaStore.composerDraft = "original with media"
        let mediaSend = Task { await mediaStore.send() }
        let mediaEntered = await mediaGate.waitForStart()
        require(mediaEntered, "media acceptance is gated before full save")
        let mediaOutbox = try Data(contentsOf: mediaURL.appendingPathExtension("outbox.json"))
        require(mediaOutbox.count < 4_096,
            "acceptance references durable media without base64-encoding it on main")
        let restoredMedia = CompanionHomeStore(url: mediaURL)
        require(restoredMedia.entries.first?.attachments?.first?.data == media.data,
            "restart reconstructs accepted original media bytes")
        require(restoredMedia.draftAttachments.isEmpty && restoredMedia.composerDraft.isEmpty,
            "restart consumes only the original draft and media, without a duplicate")
        mediaGate.release.signal()
        await mediaSend.value

        let unknownURL = root.appendingPathComponent("unknown.json")
        let knownStore = CompanionHomeStore(url: unknownURL)
        knownStore.composerDraft = "known draft"
        let unknownOutbox = unknownURL.appendingPathExtension("outbox.json")
        let unknownBytes = Data(#"{"version":999,"future":"preserve accepted original"}"#.utf8)
        try unknownBytes.write(to: unknownOutbox)
        let protected = CompanionHomeStore(url: unknownURL)
        let protectedAgent = Agent()
        protected.configure(agent: protectedAgent)
        await protected.send()
        let stillUnknown = try Data(contentsOf: unknownOutbox)
        require(stillUnknown == unknownBytes && protectedAgent.calls == 0 && protected.composerDraft == "known draft",
            "unknown acceptance bytes are preserved and cannot be overwritten by a new send")
        require(protected.clearLocalData(), "explicit clear resets unknown acceptance namespace")
        require(CompanionHomeStore(url: unknownURL).entries.isEmpty, "unknown original cannot revive after explicit clear")
    }

    @MainActor static func scrollChecks(entries: [CompanionHomeEntry]) {
        let projection = CompanionTimeline.Projection(entries: entries, invites: [])
        require(projection.events.count == 5_000 && projection.eventIDs.count == 5_000, "long projection preserves every identity")
        let outgoing = CompanionHomeEntry(role: .user, text: "fast outgoing", createdAt: .distantFuture)
        let inserted = CompanionTimeline.Projection(entries: entries + [outgoing], invites: [], previous: projection, revision: 1)
        var changed = outgoing
        changed.status = .working
        let repainted = CompanionTimeline.Projection(entries: entries + [changed], invites: [], previous: inserted, revision: 2)
        require(repainted.change.userActionRevision > projection.change.userActionRevision,
                "coalesced status updates retain an unseen outgoing event")
        require(repainted.rowIDs == repainted.events.map(\.id), "cached lazy-row IDs match stable event identities")
        require(repainted.rowIDs.compactMap { repainted.event(forID: $0) } == repainted.events,
                "light row IDs resolve to the same frozen events in display order")
        require(projection.rowIDs.count == Set(projection.rowIDs).count,
                "long history has one stable lightweight ID per event")
        require(projection.event(forID: outgoing.id.uuidString) == nil
                && projection.event(forID: "message:\(outgoing.id)") == nil,
                "old projection cannot resolve an event inserted into a newer snapshot")
        require(inserted.event(forID: "message:\(outgoing.id)") == .message(outgoing)
                && repainted.event(forID: "message:\(outgoing.id)") == .message(changed),
                "status repaint cannot mutate an older projection's event lookup")
        var intent = CompanionScrollIntent(reading: .init())
        intent.interactionChanged(active: true)
        require(!intent.contentArrived(isUserAction: false) && intent.hasUnread, "incoming during finger/inertia never pulls reader")
        intent.visibilityChanged(nearLatest: true)
        require(!intent.followsLatest, "visible bottom cannot override active interaction")
        intent.interactionChanged(active: false)
        require(intent.followsLatest && !intent.hasUnread, "stopping at bottom restores following")
        intent.interactionChanged(active: true)
        intent.visibilityChanged(nearLatest: false)
        intent.interactionChanged(active: false)
        require(!intent.contentArrived(isUserAction: false), "reading history retains anchor on incoming")
        require(intent.contentArrived(isUserAction: true) && intent.followsLatest, "explicit user send returns to latest immediately")
        var restored = CompanionScrollIntent(reading: .init(anchorID: "source", followsLatest: false))
        require(restored.anchorForSaving(visible: "layout-row", saved: "source") == "source",
            "layout binding changes cannot replace a restored history anchor")
        restored.interactionChanged(active: true)
        require(!restored.permitsScroll(.restoration), "queued history restoration respects a newly started gesture")
        require(restored.permitsScroll(.explicit), "explicit send/latest action can still override history interaction")
        require(restored.anchorForSaving(visible: "user-row", saved: "source") == "user-row",
            "native user scrolling can move the reading anchor")
        restored.interactionChanged(active: false)
        require(restored.permitsScroll(.restoration), "idle history restoration may replay its stable target")
        require(restored.anchorForSaving(visible: "keyboard-row", saved: "user-row") == "user-row",
            "keyboard geometry after deceleration preserves the chosen history anchor")

        let layout = CompanionScrollState(reading: .init())
        let sizingObserver = ObservationProbe()
        withObservationTracking { _ = layout.pinsLatestDuringLayout } onChange: { sizingObserver.mark() }
        require(layout.pinsLatestDuringLayout, "idle latest retains a native sizing anchor")
        layout.setNearLatest(false)
        require(layout.pinsLatestDuringLayout, "temporary keyboard geometry does not cancel latest sizing intent")
        require(!sizingObserver.wasMarked, "geometry-only visibility does not publish sizing ownership")
        layout.setNearLatest(true)
        let controlObserver = ObservationProbe()
        withObservationTracking { _ = layout.presentation } onChange: { controlObserver.mark() }
        layout.setInteraction(true)
        require(!layout.pinsLatestDuringLayout && !layout.presentation.showsLatest,
            "tracking releases the sizing anchor even before the latest control changes")
        require(sizingObserver.wasMarked && !controlObserver.wasMarked,
            "sizing and latest-control projections notify their own observers independently")
        layout.setNearLatest(false); layout.setInteraction(false)
        _ = layout.contentArrived(isUserAction: false)
        require(!layout.pinsLatestDuringLayout, "incoming history content never reanchors a reader")
        layout.revealLatest()
        require(!layout.pinsLatestDuringLayout, "an explicit jump precedes the sizing anchor while the tail is offscreen")
        layout.setNearLatest(true)
        require(layout.pinsLatestDuringLayout, "the sizing anchor follows once the tail is visible")
        layout.restore(reading: .init(anchorID: "source", followsLatest: false))
        layout.setNearLatest(true)
        require(!layout.pinsLatestDuringLayout, "history visibility readback cannot acquire latest sizing ownership")
        layout.setInteraction(true)
        _ = layout.contentArrived(isUserAction: true)
        require(!layout.pinsLatestDuringLayout, "an explicit send still waits for native interaction to end before sizing pins")
        layout.setInteraction(false)
        require(layout.pinsLatestDuringLayout, "the explicit send pins layout once native interaction ends")

        let native = CompanionScrollState(reading: .init())
        native.enqueue(kind: .explicit)
        let semanticRequest = native.request
        native.updateViewport(CGRect(x: 0, y: 80, width: 390, height: 500), nativeSizing: true)
        native.updateViewport(CGRect(x: 0, y: 80, width: 390, height: 300), nativeSizing: true)
        require(native.request == semanticRequest, "SwiftUI frame caching leaves a modern explicit command unchanged")
        require(native.viewport.height == 300, "native sizing still records the real viewport cache")
        require(native.intent.keyboardRestorationTarget(reading: .init(), nativeSizing: true) == nil,
            "native sizing owns latest keyboard layout without another ID command")
        require(native.intent.keyboardRestorationTarget(reading: .init()) == "stream-bottom",
            "legacy keyboard layout retains the queued latest fallback")
        native.setNearLatest(false)
        require(native.intent.keyboardRestorationTarget(reading: .init(), nativeSizing: true) == "stream-bottom",
            "keyboard completion repairs latest when native layout has not retained the tail")
        let physical = CompanionScrollState(reading: .init())
        let physicalObserver = ObservationProbe()
        withObservationTracking { _ = physical.pinsLatestDuringLayout; _ = physical.presentation } onChange: { physicalObserver.mark() }
        physical.updateNativeViewport(CGSize(width: 390, height: 607))
        require(physical.request.revision == 0, "initial native container measurement does not dispatch")
        physical.updateNativeViewport(CGSize(width: 390, height: 550))
        require(physical.request.revision == 0, "native sizing keeps an already visible latest tail without another command")
        physical.enqueue(kind: .explicit)
        let physicalExplicit = physical.request
        physical.setNearLatest(false)
        physical.updateNativeViewport(CGSize(width: 390, height: 361))
        require(physical.request.revision > physicalExplicit.revision && physical.request.kind == .explicit,
            "native keyboard resize coalesces without downgrading a pending explicit send")
        physical.consume(revision: physical.request.revision)
        physical.updateNativeViewport(CGSize(width: 390, height: 333))
        require(physical.request.kind == .following && physical.request.target == "stream-bottom",
            "real native container shrink follows latest even when the SwiftUI frame cache never changed")
        require(!physicalObserver.wasMarked, "native size recovery does not publish control or sizing ownership")
        physical.consume(revision: physical.request.revision)
        let unchangedNative = physical.request
        physical.updateNativeViewport(CGSize(width: 390, height: 333))
        physical.updateNativeViewport(CGSize(width: 390, height: 300), isActive: false)
        require(physical.request == unchangedNative, "same size and hidden native resize never dispatch")
        physical.setInteraction(true)
        physical.updateNativeViewport(CGSize(width: 390, height: 280))
        require(physical.request == unchangedNative, "native resizing cannot override a user gesture")
        physical.setNearLatest(false); physical.setInteraction(false)
        physical.updateNativeViewport(CGSize(width: 390, height: 250))
        require(physical.request == unchangedNative, "native resizing preserves manual history after deceleration")
        physical.revealLatest()
        physical.updateNativeViewport(CGSize(width: CGFloat.infinity, height: 250))
        physical.updateNativeViewport(CGSize(width: 390, height: 230))
        require(physical.request == unchangedNative, "invalid native bounds reset measurement without dispatching recovery")
        var nativeHistory = CompanionScrollIntent(reading: .init(anchorID: "source", followsLatest: false))
        require(nativeHistory.keyboardRestorationTarget(reading: .init(anchorID: "source", followsLatest: false), nativeSizing: true) == "source",
            "native sizing does not disable explicit saved history restoration")
        nativeHistory.interactionChanged(active: true); nativeHistory.interactionChanged(active: false)
        require(nativeHistory.keyboardRestorationTarget(reading: .init(anchorID: "source", followsLatest: false), nativeSizing: true) == nil,
            "manual history keeps native ownership of its position inside a tall row")

        let visibilityCases: [(String, CGFloat, CGRect, Bool)] = [
            ("normal tail", 1_000, CGRect(x: 0, y: 640, width: 390, height: 361), true),
            ("history", 1_000, CGRect(x: 0, y: 200, width: 390, height: 361), false),
            ("past EOF", 1_000, CGRect(x: 0, y: 1_200, width: 390, height: 361), false),
            ("exact EOF", 1_000, CGRect(x: 0, y: 1_000, width: 390, height: 361), false),
            ("bottom bounce intersects content", 1_000, CGRect(x: 0, y: 700, width: 390, height: 400), true),
            ("short content", 10, CGRect(x: 0, y: 0, width: 390, height: 361), true),
            ("short content entirely below viewport", 10, CGRect(x: 0, y: -110, width: 390, height: 100), false),
            ("zero height", 1_000, CGRect(x: 0, y: 990, width: 390, height: 0), false),
            ("zero width", 1_000, CGRect(x: 0, y: 640, width: 0, height: 361), false),
            ("empty content", 0, CGRect(x: 0, y: 0, width: 390, height: 361), false),
            ("infinite viewport", 1_000, .infinite, false),
            ("unknown height", .nan, CGRect(x: 0, y: 0, width: 390, height: 361), false)
        ]
        for (name, height, rect, expected) in visibilityCases {
            require(CompanionScrollVisibility.isNearLatest(contentHeight: height, visibleRect: rect) == expected,
                "native visibility: \(name)")
        }
    }

    @MainActor static func main() async throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("companion-chat-host-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let accountURL = root.appendingPathComponent("account.json")
        var signedIn = true
        let source = CompanionHomeStore(url: accountURL, isCurrentAccount: { signedIn })
        let home = UUID(), input = UUID(), reply = UUID(), first = source.conversationID
        source.composerDraft = "local draft"
        let page = CompanionAccountPage(home: home, cursor: 2, more: false, messages: [
            .init(id: input, role: "user", text: "Trip?", createdAt: .distantPast, conversation: home, replyTo: nil),
            .init(id: reply, role: "assistant", text: "Tomorrow", createdAt: .distantPast, conversation: home, replyTo: input)
        ], active: 0)
        do {
            let url = root.appendingPathComponent("parked.json")
            let parked = CompanionHomeEntry(role: .user, text: "Interrupted", status: .failed)
            try JSONEncoder().encode(Fixture(entries: [parked])).write(to: url)
            let old = CompanionHomeStore(url: url)
            let original = old.conversationID
            let run = UUID()
            CompanionRunIdentityStore.shared.pending[parked.id] = run
            defer { CompanionRunIdentityStore.shared.pending.removeValue(forKey: parked.id) }
            require(old.applyAccountPage(page, after: 0, expectedConversation: original),
                    "parked run does not block recovery")
            let restored = CompanionHomeStore(url: url)
            require(restored.entries.count == 3 && restored.backendConversation(for: nil) == home &&
                    restored.backendConversation(for: parked.id) == UUID(uuidString: original) &&
                    CompanionRunIdentityStore.shared.existingRunID(for: parked.id) == run,
                    "keep original run and conversation across restart")
        }
        require(source.applyAccountPage(page, after: 0, expectedConversation: first), "recover account timeline")
        require(!source.applyAccountPage(page, after: 0, expectedConversation: first), "reject stale page")
        let reopened = CompanionHomeStore(url: accountURL)
        require(reopened.conversationID == home.uuidString && reopened.accountCursor == 2 &&
                reopened.entries.map(\.id) == [input, reply] && reopened.composerDraft == "local draft",
                "home, delivery cursor and local draft survive restart")
        let next = CompanionAccountPage(home: home, cursor: 3, more: false, messages: [
            .init(id: UUID(), role: "assistant", text: "Tomorrow", createdAt: .now, conversation: home, replyTo: input)
        ], active: 1)
        require(reopened.applyAccountPage(next, after: 2, expectedConversation: home.uuidString) &&
                reopened.entries.count == 2 && reopened.remoteActive == 1, "no duplicate answer on replay")
        signedIn = false
        require(!source.applyAccountPage(next, after: 2, expectedConversation: home.uuidString), "reject late account response")
        require(reopened.clearLocalData(), "clear local timeline")
        let cleared = CompanionHomeStore(url: accountURL)
        let replay = CompanionAccountPage(home: home, cursor: 6, more: false, messages: page.messages, active: 0)
        require(cleared.applyAccountPage(replay, after: 3, expectedConversation: cleared.conversationID) &&
                cleared.entries.isEmpty, "do not restore locally cleared rows")
        let url = root.appendingPathComponent("v1.json")
        let entries = (0..<5_000).map { index in
            CompanionHomeEntry(role: index.isMultiple(of: 2) ? .user : .companion,
                text: "\(index) " + String(repeating: "消息与公共旅行资料。", count: 20),
                createdAt: Date(timeIntervalSince1970: Double(index)), status: .delivered)
        }
        try JSONEncoder().encode(Fixture(entries: entries)).write(to: url)
        let store = CompanionHomeStore(url: url)
        require(store.entries.count == 5_000, "real Store loads 5,000 fixture messages")
        // Exercise the lookup the native transcript makes once per outgoing
        // row. A missing card must not require a scan of all 5,000 entries.
        let turnIDs = store.entries.filter { $0.role == .user }.map(\.id)
        let lookupStart = ContinuousClock.now
        let resolvedCount = turnIDs.reduce(0) { count, id in count + (store.nearbyCard(for: id) == nil ? 0 : 1) }
        let lookupDuration = lookupStart.duration(to: .now).components
        require(turnIDs.count == 2_500 && resolvedCount == 0, "ordinary turns have no nearby cards")
        let before = try Data(contentsOf: url)
        var durations: [Double] = []
        for index in 0..<20 {
            let start = ContinuousClock.now
            store.composerDraft = "下一条消息 \(index)"
            let elapsed = start.duration(to: .now).components
            durations.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
        }
        var metrics: [String: Any] = [
            "scope": "optimized macOS host; real Store, synthetic 5000-message history, controlled transport; not native frame rate",
            "messages": store.entries.count,
            "route_card_lookups": turnIDs.count,
            "route_card_lookup_total_ms": Double(lookupDuration.seconds) * 1_000 + Double(lookupDuration.attoseconds) / 1e15,
            "snapshot_bytes": before.count,
            "typing_ms_median": durations.sorted()[durations.count / 2],
            "typing_ms_max": durations.max() ?? 0
        ]
        let data = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("metrics.json"))
        print(String(decoding: data, as: UTF8.self))
        let after = try Data(contentsOf: url)
        require(after == before, "typing must not rewrite or re-encode the complete history snapshot")
        require(CompanionHomeStore(url: url).composerDraft == store.composerDraft, "latest lightweight draft restores immediately")
        var checkpointDurations: [Double] = []
        let checkpointAgent = Agent()
        checkpointAgent.onResponse = {
            guard let id = store.entries.last(where: { $0.role == .user })?.id else { return }
            let calls = (0..<4).map { index in
                CompanionHomeToolCheckpoint(id: "host-work-budget-\(index)", name: "web_search",
                    argumentsJSON: "{\"query\":\"public fixture \(index)\"}")
            }
            let turn = AgentTurnIdentity(session: store.agentSession, turnID: id)
            require(store.savePlan(CompanionHomeToolBatch(calls: calls), for: turn), "active turn saves a distinct tool plan")
            for call in calls {
                let start = ContinuousClock.now
                let saved = store.saveStarted(callID: call.id, for: turn)
                let elapsed = start.duration(to: .now).components
                require(saved, "active turn saves a new started checkpoint")
                checkpointDurations.append(Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
                var result = call
                result.resultJSON = "{\"ok\":true}"
                require(store.saveResult(result, for: turn), "active turn saves a distinct observed result")
            }
        }
        store.configure(agent: checkpointAgent)
        await store.send(text: "[host fixture] persistence work budget")
        let journalMedian = checkpointDurations.sorted()[checkpointDurations.count / 2]
        print("Synchronous journal save median ms: \(journalMedian)")
        metrics["journal_save_ms_median"] = journalMedian
        try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("metrics.json"))
        let recovered = CompanionHomeStore(url: url)
        let restoredTurn = recovered.entries.last(where: { $0.role == .user })!
        require(recovered.toolJournal(for: restoredTurn.id).flatMap(\.calls).allSatisfy { $0.state == .completed },
            "cached snapshots round-trip every durable observed result")
        let sourceID = entries[1].id
        store.noteReadingPosition(anchorID: "message:\(restoredTurn.id)", followsLatest: false, hasUnread: false)
        require(store.captureMapSource(messageID: sourceID, experienceIDs: []), "source capture accepts an existing historical message")
        require(store.mapSource?.readingAnchorID == "message:\(sourceID)", "map source pins its own ID instead of a neighboring visible row")
        require(store.restoreMapSource() && store.readingState.anchorID == "message:\(sourceID)",
            "map return restores the actual source while keeping history intention")
        try await messageActionChecks(root: root)
        try voiceTranscriptChecks(root: root)
        try await privateFootprintChecks(root: root)
        try await persistenceChecks(root: root)
        try await accountScopeChecks(root: root)
        await transcriptAccountChecks(root: root)
        try await legacyTranscriptPathChecks(root: root)
        try await researchCardChecks(root: root)
        scrollChecks(entries: entries)
        print("Companion chat host: \(checks) checks, \(failures) failures")
        if failures > 0 { exit(1) }
    }

    @MainActor static func researchCardChecks(root: URL) async throws {
        let url = root.appendingPathComponent("research-card.json")
        let store = CompanionHomeStore(url: url)
        let reference = TravelResearchReference(taskID: UUID(), scopeRef: "account-scope")
        require(store.setNextTurnResearch(reference), "explicit research continuation is durable")
        require(CompanionHomeStore(url: url).nextTurnResearchReference == reference, "research continuation restores with the composer")
        let agent = ResearchAgent()
        agent.onResponse = {
            guard let input = store.entries.last(where: { $0.role == .user }), let admission = store.researchAdmission(for: input.id) else {
                require(false, "research input must have an active admission"); return
            }
            require(input.researchReference == reference, "accepted input freezes its explicit research reference")
            let retained = await store.retainResearchCard(reference, replyTo: input.id, admission: admission)
            require(retained, "progress card persists before the final model response")
            require(CompanionHomeStore(url: url).entries.contains { $0.role == .companion && $0.researchReference == reference }, "restart during research restores its retained card")
        }
        store.configure(agent: agent)
        await store.send(text: "continue the retained research")
        let restored = CompanionHomeStore(url: url)
        require(restored.nextTurnResearchReference == nil, "continuation reference applies to one accepted input")
        require(restored.entries.first?.researchReference == reference, "accepted continuation remains recoverable")
        require(restored.entries.contains { $0.role == .companion && $0.researchReference == reference }, "failed final response preserves partial research")
        let inputID = restored.entries.first!.id
        require(agent.calls == 1, "original research input was admitted once")
        await store.retry(id: inputID)
        require(agent.calls == 2, "retry resumes research instead of treating its progress card as a final answer")
        let rejected = await store.retainResearchCard(reference, replyTo: inputID, admission: UUID())
        require(!rejected, "late progress cannot attach to a completed or replaced input")
        require(store.clearLocalData(), "Forget Me clears research continuation")
        require(CompanionHomeStore(url: url).entries.isEmpty, "old research cards do not return after Forget Me")
    }

    @MainActor static func voiceTranscriptChecks(root: URL) throws {
        let url = root.appendingPathComponent("voice-transcript.json")
        let store = CompanionHomeStore(url: url)
        let voice = CompanionMediaAttachment(kind: .audio, name: "Voice.m4a", mimeType: "audio/mp4", data: Data([1, 2, 3]), duration: 2)
        let other = CompanionMediaAttachment(kind: .file, name: "Plan.txt", mimeType: "text/plain", data: Data("plan".utf8))
        store.composerDraft = "Existing draft"
        require(store.stageAttachment(voice) && store.stageAttachment(other), "voice conversion stages genuine originals")
        require(!store.useVoiceTranscript(id: voice.id, text: " \n "), "empty speech keeps audio and draft")
        require(store.draftAttachments.count == 2 && store.composerDraft == "Existing draft", "empty speech is non-destructive")
        require(store.useVoiceTranscript(id: voice.id, text: "  去喝杯咖啡。  "), "pause converts the selected recording")
        require(store.composerDraft == "Existing draft\n去喝杯咖啡。", "voice text appends to existing draft")
        require(store.draftAttachments == [other], "conversion removes only its audio")
        let restored = CompanionHomeStore(url: url)
        require(restored.composerDraft == store.composerDraft && restored.draftAttachments == [other], "text conversion survives restart")
        require(!store.useVoiceTranscript(id: voice.id, text: "duplicate"), "late duplicate transcription is rejected")
        require(!store.useVoiceTranscript(id: other.id, text: "wrong kind"), "transcription cannot replace a non-audio attachment")

        let folder = root.appendingPathComponent("voice-write-failure")
        let failed = CompanionHomeStore(url: folder.appendingPathComponent("v1.json"))
        failed.composerDraft = "Keep this"
        require(failed.stageAttachment(voice), "failure case starts with a durable original")
        try FileManager.default.moveItem(at: folder, to: folder.appendingPathExtension("preserved"))
        try Data().write(to: folder)
        require(!failed.useVoiceTranscript(id: voice.id, text: "Cannot save yet"), "failed conversion reports persistence failure")
        require(failed.composerDraft == "Keep this" && failed.draftAttachments == [voice], "failed conversion restores draft and original")
    }
    @MainActor static func messageActionChecks(root: URL) async throws {
        let url = root.appendingPathComponent("message-actions.json")
        let parent = CompanionHomeEntry(role: .companion, text: "First bubble\n\nSecond bubble", status: .delivered, reaction: "heart")
        try JSONEncoder().encode(Fixture(entries: [parent])).write(to: url)
        let store = CompanionHomeStore(url: url)
        store.toggleReaction(entryID: parent.id, partIndex: 1, emoji: "👍")
        require(store.entries[0].reactions(forPart: 0) == ["❤️"], "legacy heart stays on its original bubble")
        require(store.entries[0].reactions(forPart: 1) == ["👍"], "emoji belongs only to selected bubble")
        let restored = CompanionHomeStore(url: url)
        require(restored.entries[0].reactions(forPart: 1) == ["👍"], "per-bubble reaction survives restart")
        store.toggleReaction(entryID: parent.id, partIndex: 1, emoji: "👍")
        require(store.entries[0].reactions(forPart: 1).isEmpty, "second tap removes the reaction")
        store.toggleReaction(entryID: parent.id, partIndex: -1, emoji: "👍")
        store.toggleReaction(entryID: parent.id, partIndex: 1, emoji: "not emoji")
        require(store.entries[0].reactions(forPart: 1).isEmpty, "invalid reaction cannot reach history")
        store.setDraftQuote(.init(entryID: parent.id, role: .companion, text: "Second bubble", partIndex: 1))
        require(CompanionHomeStore(url: url).draftQuote?.partIndex == 1, "quote preserves exact displayed bubble identity")
        require(store.draftQuote?.text == "Second bubble", "quote contains only selected text")
        let voice = CompanionMediaAttachment(kind: .audio, name: "Voice.m4a", mimeType: "audio/mp4", data: Data([1,2,3]), duration: 2)
        require(store.stageAttachment(voice), "stage actual audio")
        await store.send()
        let input = store.entries.last(where: { $0.role == .user })!
        store.composerDraft = "New draft must survive"
        require(store.setMessageTranscript(entryID: input.id, attachmentID: voice.id, text: "  Coffee please  "), "save sent transcription")
        let saved = CompanionHomeStore(url: url)
        require(saved.entries.last?.attachments?.first?.data == voice.data, "sent transcript keeps original audio bytes")
        require(saved.entries.last?.attachments?.first?.extractedText == "Coffee please", "sent transcript is visible after restart")
        require(store.composerDraft == "New draft must survive", "sent transcript never edits a newer draft")
        require(!store.setMessageTranscript(entryID: input.id, attachmentID: voice.id, text: "late overwrite"), "late duplicate cannot replace a saved transcript")
        require(!CompanionRecognition.isUsable("A short fragment", seconds: 32), "reject implausibly sparse speech")
        require(CompanionRecognition.isUsable("周末去杭州", seconds: 3), "accept clear short Mandarin")
        require(store.setMessageTranscript(entryID: input.id, attachmentID: voice.id, text: "请推荐一家咖啡店", source: "doubao/", replacing: "Coffee please"), "explicit retry can correct a sent recording")
        require(!store.setMessageTranscript(entryID: input.id, attachmentID: voice.id, text: "late", replacing: "Coffee please"), "stale retry cannot overwrite correction")
        require(!store.setMessageTranscript(entryID: input.id, attachmentID: voice.id, text: nil, replacing: "请推荐一家咖啡店"), "retry failure keeps previous text")
        let corrected = CompanionHomeStore(url: url)
        let media = corrected.entries.last?.attachments?.first
        require(media?.transcriptionSource == "doubao/" && media?.extractedText == "请推荐一家咖啡店" && media?.data == voice.data, "retry survives restart with original audio")
        require(corrected.entries.count == saved.entries.count && store.composerDraft == "New draft must survive", "retry cannot submit a message or modify draft")
        let failureFolder = root.appendingPathComponent("sent-voice-write-failure")
        try FileManager.default.createDirectory(at: failureFolder, withIntermediateDirectories: true)
        let failureURL = failureFolder.appendingPathComponent("v1.json")
        try JSONEncoder().encode(Fixture(entries: [.init(role: .user, text: "", attachments: [voice])])).write(to: failureURL)
        let failed = CompanionHomeStore(url: failureURL)
        let failureID = failed.entries[0].id
        try FileManager.default.moveItem(at: failureFolder, to: failureFolder.appendingPathExtension("preserved"))
        try Data().write(to: failureFolder)
        require(!failed.setMessageTranscript(entryID: failureID, attachmentID: voice.id, text: "unsaved"), "sent transcript reports disk failure")
        require(failed.entries[0].attachments == [voice], "failed transcript write rolls back without losing original")
        failed.toggleReaction(entryID: failureID, partIndex: 0, emoji: "👍")
        require(failed.entries[0].reactions(forPart: 0).isEmpty, "failed emoji write rolls back")

        let speaking = CompanionHomeStore(url: root.appendingPathComponent("heard-voice.json"))
        let agent = Agent(); speaking.configure(agent: agent)
        speaking.configureAudioTranscription { _ in "Real recognized words" }
        require(speaking.stageAttachment(voice), "stage voice before automatic recognition")
        await speaking.send()
        require(agent.heardAudio == "Real recognized words", "AI receives recognized words before generating its reply")
        require(speaking.entries[0].attachments?.first?.data == voice.data, "AI admission retains original audio")

        let unavailable = CompanionHomeStore(url: root.appendingPathComponent("unavailable-voice.json"))
        let fallbackAgent = Agent(); unavailable.configure(agent: fallbackAgent)
        unavailable.configureAudioTranscription { _ in throw URLError(.notConnectedToInternet) }
        require(unavailable.stageAttachment(voice), "stage unsupported voice")
        await unavailable.send()
        require(unavailable.entries[0].attachments?.first?.transcriptionFailed == true, "recognition failure persists a retry affordance")
        require(unavailable.entries[0].attachments?.first?.data == voice.data && fallbackAgent.heardAudio == nil, "unsupported speech never invents words or drops audio")
        require(fallbackAgent.calls == 0, "failed recognition never sends unreadable audio to the model")

        let admissionGate = EncodingGate()
        let admission = CompanionHomeStore(url: root.appendingPathComponent("voice-admission-cancel.json"), snapshotWriter: CompanionSnapshotWriter(beforeAsyncEncoding: { admissionGate.waitOnce() }))
        let admissionAgent = Agent(); admission.configure(agent: admissionAgent)
        var admissionSpeechCalls = 0
        admission.configureAudioTranscription { _ in admissionSpeechCalls += 1; return "too late" }
        require(admission.stageAttachment(voice), "stage voice admission cancellation")
        let admitted = Task { await admission.send() }
        let admissionStarted = await admissionGate.waitForStart()
        require(admissionStarted, "voice admission reaches async save")
        admission.cancelVoiceTranscription()
        admissionGate.release.signal()
        await admitted.value
        require(admissionSpeechCalls == 0 && admissionAgent.calls == 0, "leaving during async admission prevents both speech and model")
        require(admission.entries[0].attachments?.first?.data == voice.data, "admission cancellation keeps original audio")

        let cancelling = CompanionHomeStore(url: root.appendingPathComponent("cancelled-voice.json"))
        let cancellationAgent = Agent(); cancelling.configure(agent: cancellationAgent)
        var entered = false
        cancelling.configureAudioTranscription { _ in
            entered = true
            try await Task.sleep(for: .seconds(60))
            return "must never arrive"
        }
        require(cancelling.stageAttachment(voice), "stage cancellation voice")
        let sending = Task { await cancelling.send() }
        for _ in 0..<100 where !entered { try await Task.sleep(for: .milliseconds(10)) }
        require(entered && !cancelling.entries.isEmpty, "audio is visible and saved before recognition finishes")
        cancelling.cancelVoiceTranscription()
        await sending.value
        require(cancellationAgent.calls == 0, "cancelled recognition never starts a model request")
        require(cancelling.entries[0].attachments?.first?.data == voice.data, "cancelled recognition keeps audio")
        require(cancelling.entries[0].attachments?.first?.transcriptionFailed == true, "cancelled voice waits for explicit retry")
        let stale = CompanionHomeStore(url: root.appendingPathComponent("stale-speech.json"))
        let staleAgent = Agent(); stale.configure(agent: staleAgent)
        var speechContinuation: CheckedContinuation<String, Never>?
        var speechCalls = 0
        stale.configureAudioTranscription { _ in
            speechCalls += 1
            if speechCalls == 1 { return await withCheckedContinuation { speechContinuation = $0 } }
            return "new attempt words"
        }
        require(stale.stageAttachment(voice), "stage uncooperative speech")
        let oldSend = Task { await stale.send() }
        for _ in 0..<100 where speechContinuation == nil { try await Task.sleep(for: .milliseconds(10)) }
        require(speechContinuation != nil, "old recognition is suspended")
        let staleID = stale.entries[0].id
        stale.cancelVoiceTranscription()
        await stale.retry(id: staleID)
        speechContinuation?.resume(returning: "obsolete words"); speechContinuation = nil
        await oldSend.value
        require(staleAgent.calls == 1 && staleAgent.heardAudio == "new attempt words", "late old recognition cannot overwrite or answer a newer retry")
        require(stale.entries[0].attachments?.first?.extractedText == "new attempt words", "only newest recognized words persist")

        let deduped = CompanionHomeStore(url: root.appendingPathComponent("deduped-speech.json"))
        let dedupedAgent = Agent(); deduped.configure(agent: dedupedAgent)
        deduped.configureAudioTranscription { _ in await withCheckedContinuation { speechContinuation = $0 } }
        require(deduped.stageAttachment(voice), "stage concurrent transcript case")
        let dedupedSend = Task { await deduped.send() }
        for _ in 0..<100 where speechContinuation == nil { try await Task.sleep(for: .milliseconds(10)) }
        require(speechContinuation != nil, "recognition waits while another valid transcript is saved")
        require(deduped.setMessageTranscript(entryID: deduped.entries[0].id, attachmentID: voice.id, text: "first saved words"), "first recognition result is durable")
        speechContinuation?.resume(returning: "late alternative"); speechContinuation = nil
        await dedupedSend.value
        require(dedupedAgent.calls == 1 && dedupedAgent.heardAudio == "first saved words", "duplicate completion uses saved transcript without failing or answering twice")

        let forgotten = CompanionHomeStore(url: root.appendingPathComponent("forgotten-speech.json"))
        let forgottenAgent = Agent(); forgotten.configure(agent: forgottenAgent)
        forgotten.configureAudioTranscription { _ in await withCheckedContinuation { speechContinuation = $0 } }
        require(forgotten.stageAttachment(voice), "stage forgotten speech")
        let forgettingSend = Task { await forgotten.send() }
        for _ in 0..<100 where speechContinuation == nil { try await Task.sleep(for: .milliseconds(10)) }
        require(speechContinuation != nil, "recognition starts before clear")
        require(forgotten.clearLocalData(), "clear during actual pending speech")
        speechContinuation?.resume(returning: "forgotten words"); speechContinuation = nil
        await forgettingSend.value
        require(forgotten.entries.isEmpty && forgottenAgent.calls == 0, "late uncooperative speech cannot revive forgotten records or call model")
        require(store.clearLocalData(), "clear messages")
        require(!store.setMessageTranscript(entryID: input.id, attachmentID: voice.id, text: "late"), "late speech cannot resurrect cleared history")
    }

}
