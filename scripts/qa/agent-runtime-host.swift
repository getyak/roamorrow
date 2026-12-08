import Foundation

private enum Failure: Error { case expected, assertion(String) }
@MainActor private var assertionCount = 0

@MainActor
private func check(_ value: Bool, _ message: String) throws {
    assertionCount += 1
    if !value { throw Failure.assertion(message) }
}

@main
struct AgentRuntimeHost {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let turn = AgentTurnIdentity(session: .init(id: "session", scope: "global"), turnID: UUID())
        let executor = AgentToolExecutor()
        let call = AgentToolCheckpoint(id: "save", name: "save_to_favorites", argumentsJSON: #"{"place_id":"p"}"#)
        let batch = AgentToolBatch(calls: [call])
        var policy = AgentTurnToolPolicy()
        try check(policy.permitsPlanning, "a fresh turn can plan tools")
        policy.finishPlanning()
        try check(!policy.permitsPlanning, "finishing planning allows a text-only response")
        try check(!AgentTurnToolPolicy(resumingInterruptedTurn: true).permitsPlanning,
                  "an interrupted turn cannot introduce a new tool plan")
        var started = call
        started.state = .started
        try check(!AgentTurnToolPolicy(restoring: [.init(calls: [started])], needsConfirmation: { _ in false }).permitsPlanning,
                  "a started checkpoint turns a resumed response into final-only")
        try check(AgentTurnToolPolicy(restoring: [batch], needsConfirmation: { _ in false }).permitsPlanning,
                  "an admitted existing plan can continue")
        try check(!AgentTurnToolPolicy(restoring: [batch], needsConfirmation: { _ in true }).permitsPlanning,
                  "adapter confirmation is preserved by the shared policy")
        var dispatched = 0
        func result(_ call: AgentToolCheckpoint) -> AgentToolCheckpoint {
            var receipt = call
            receipt.resultJSON = #"{"success":true}"#
            return receipt
        }
        // A side effect can succeed while its receipt write fails. Reopen must not repeat it.
        var writes = 0
        let failedURL = root.appendingPathComponent("failed-result.json")
        let failingJournal = FileAgentExecutionJournal(url: failedURL) { data, url in
            writes += 1
            if writes == 3 { throw Failure.expected }
            try data.write(to: url, options: .atomic)
        }
        do {
            _ = try await executor.execute(batch, for: turn, journal: failingJournal,
                allowedTools: [call.name], isCurrent: { true }) { call in
                dispatched += 1
                return result(call)
            }
            throw Failure.assertion("result failure must throw")
        } catch AgentRuntimeError.persistenceFailed { }
        try check(dispatched == 1, "first side effect executed once")
        let reopened = FileAgentExecutionJournal(url: failedURL)
        let recovered = try await executor.execute(batch, for: turn, journal: reopened,
            allowedTools: [call.name], isCurrent: { true }) { call in
            dispatched += 1
            return result(call)
        }
        try check(dispatched == 1 && recovered.first?.state == .uncertain,
                  "started mutation must become durable uncertainty")
        try check(FileAgentExecutionJournal(url: failedURL).toolBatches(for: turn).first?.calls.first?.state == .uncertain,
                  "uncertain result survives reopen")

        // Both pre-dispatch persistence boundaries must fail closed.
        for failedWrite in [1, 2] {
            var count = 0
            let journal = FileAgentExecutionJournal(url: root.appendingPathComponent("fail-\(failedWrite).json")) { data, url in
                count += 1
                if count == failedWrite { throw Failure.expected }
                try data.write(to: url, options: .atomic)
            }
            do {
                _ = try await executor.execute(batch, for: turn, journal: journal,
                    allowedTools: [call.name], isCurrent: { true }) { call in
                    dispatched += 1
                    return result(call)
                }
                throw Failure.assertion("plan/start failure must throw")
            } catch AgentRuntimeError.persistenceFailed { }
            try check(dispatched == 1, "failed durable boundary cannot dispatch")
        }

        let identityJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("identity.json"))
        let read = AgentToolCheckpoint(id: "read", name: "web_search", argumentsJSON: #"{"query":"a","nested":{"x":1,"y":2}}"#)
        let readBatch = AgentToolBatch(calls: [read])
        _ = try await executor.execute(readBatch, for: turn, journal: identityJournal,
            allowedTools: [read.name], isCurrent: { true }) { call in
            dispatched += 1
            return result(call)
        }
        var reordered = read
        reordered.argumentsJSON = #"{ "nested": {"y":2,"x":1}, "query":"a" }"#
        let replay = try await executor.execute(AgentToolBatch(calls: [reordered]), for: turn,
            journal: identityJournal, allowedTools: [read.name], isCurrent: { true }) { call in
            dispatched += 1
            return result(call)
        }
        try check(dispatched == 2 && replay.first?.cardID == read.cardID, "canonical replay reuses receipt and card")
        var conflict = read
        conflict.argumentsJSON = #"{"query":"different"}"#
        do {
            _ = try await executor.execute(AgentToolBatch(calls: [conflict]), for: turn,
                journal: identityJournal, allowedTools: [read.name], isCurrent: { true }, perform: { result($0) })
            throw Failure.assertion("changed call identity must conflict")
        } catch AgentRuntimeError.identityConflict { }

        let budgetJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("budget.json"))
        for index in 0..<5 {
            let item = AgentToolCheckpoint(id: "b\(index)", name: read.name, argumentsJSON: "{}")
            _ = try await executor.execute(.init(calls: [item]), for: turn, journal: budgetJournal,
                allowedTools: [read.name], isCurrent: { true }, perform: { result($0) })
        }
        do {
            _ = try await executor.execute(.init(calls: [.init(id: "six", name: read.name, argumentsJSON: "{}")]),
                for: turn, journal: FileAgentExecutionJournal(url: root.appendingPathComponent("budget.json")),
                allowedTools: [read.name], isCurrent: { true }, perform: { result($0) })
            throw Failure.assertion("sixth call must fail across batches and reopen")
        } catch AgentRuntimeError.budgetExceeded { }

        // Cancellation after an observed result cannot erase its durable receipt or dispatch next call.
        let cancelJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("cancel.json"))
        var active = true
        var cancelledDispatches = 0
        let second = AgentToolCheckpoint(id: "second", name: read.name, argumentsJSON: "{}")
        do {
            _ = try await executor.execute(.init(calls: [read, second]), for: turn, journal: cancelJournal,
                allowedTools: [read.name], isCurrent: { active }) { call in
                cancelledDispatches += 1
                active = false
                return result(call)
            }
            throw Failure.assertion("stale execution must throw cancellation")
        } catch is CancellationError { }
        try check(cancelledDispatches == 1, "stale invocation stops before next dispatch")
        let cancelReload = FileAgentExecutionJournal(url: root.appendingPathComponent("cancel.json"))
        try check(cancelReload.toolBatches(for: turn).first?.calls.first?.state == .completed,
                  "observed result survives stale invocation")

        let plannedJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("planned.json"))
        try check(plannedJournal.savePlan(readBatch, for: turn), "planned batch durable")
        try check(plannedJournal.saveStarted(callID: read.id, for: turn), "read started durable")
        var readRetries = 0
        _ = try await executor.execute(readBatch, for: turn, journal: plannedJournal,
            allowedTools: [read.name], isCurrent: { true }) { call in
            readRetries += 1
            return result(call)
        }
        try check(readRetries == 0, "interrupted reads require a fresh turn without an atomic retry claim")

        let claimJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("claim.json"))
        try check(claimJournal.savePlan(batch, for: turn), "claim plan durable")
        try check(claimJournal.saveStarted(callID: call.id, for: turn), "first claimant owns dispatch")
        try check(!FileAgentExecutionJournal(url: root.appendingPathComponent("claim.json"))
            .saveStarted(callID: call.id, for: turn), "second claimant cannot claim started action")

        let actionJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("action.json"))
        var effects = 0
        let saved = try await executor.execute(batch, for: turn, journal: actionJournal,
            allowedTools: [call.name], isCurrent: { true }) { call in
            effects += 1
            return result(call)
        }
        var alias = call
        alias.id = "new-call-id-same-action"
        alias.argumentsJSON = #"{ "place_id" : "p" }"#
        let aliased = try await executor.execute(.init(calls: [alias]), for: turn, journal: actionJournal,
            allowedTools: [call.name], isCurrent: { true }) { call in
            effects += 1
            return result(call)
        }
        try check(effects == 1 && aliased.first?.id == alias.id && aliased.first?.cardID == saved.first?.cardID,
                  "new call ID cannot repeat the same resolved side effect")

        let aliasReplay = try await executor.execute(.init(calls: [alias]), for: turn, journal: actionJournal,
            allowedTools: [call.name], isCurrent: { true }) { call in
            effects += 1
            return result(call)
        }
        try check(effects == 1 && aliasReplay.first?.cardID == saved.first?.cardID,
                  "replaying an aliased completed call remains read-only")

        let deletionJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("deleted.json"))
        try check(deletionJournal.savePlan(batch, for: turn), "deletion fixture planned")
        try check(deletionJournal.saveStarted(callID: call.id, for: turn), "deletion fixture started")
        try check(deletionJournal.forget(sessionID: turn.session.id), "forget writes tombstone")
        var late = result(call)
        late.state = .completed
        try check(!deletionJournal.saveResult(late, for: turn), "late result cannot resurrect deleted conversation")
        let deletedReload = FileAgentExecutionJournal(url: root.appendingPathComponent("deleted.json"))
        try check(deletedReload.isForgotten(sessionID: turn.session.id) && !deletedReload.savePlan(batch, for: turn),
                  "deletion tombstone survives reopen")

        let badScope = AgentToolBatch(calls: [read], context: .init(capturedAt: Date(), scope: "experience:other", facts: "x"))
        do {
            _ = try await executor.execute(badScope, for: turn, journal: identityJournal,
                allowedTools: [read.name], isCurrent: { true }, perform: { result($0) })
            throw Failure.assertion("cross-scope context must reject")
        } catch AgentRuntimeError.identityConflict { }

        let allURL = root.appendingPathComponent("forget-all.json")
        let allJournal = FileAgentExecutionJournal(url: allURL)
        try check(allJournal.savePlan(batch, for: turn), "forget-all fixture planned")
        try check(allJournal.saveStarted(callID: call.id, for: turn), "forget-all fixture started")
        try check(allJournal.forgetAll(), "forget-all tombstones existing sessions")
        try check(!allJournal.saveResult(late, for: turn) && FileAgentExecutionJournal(url: allURL)
            .isForgotten(sessionID: turn.session.id), "forget-all rejects late results after reopen")
        let freshTurn = AgentTurnIdentity(session: .init(id: UUID().uuidString, scope: "global"), turnID: UUID())
        try check(allJournal.savePlan(batch, for: freshTurn), "fresh session can start after forget-all")

        let taskURL = root.appendingPathComponent("task-cancel.json")
        let taskJournal = FileAgentExecutionJournal(url: taskURL)
        let cancelledTask = Task { @MainActor in
            try await AgentToolExecutor().execute(batch, for: turn, journal: taskJournal,
                allowedTools: [call.name], isCurrent: { true }) { call in
                withUnsafeCurrentTask { $0?.cancel() }
                return result(call)
            }
        }
        do {
            _ = try await cancelledTask.value
            throw Failure.assertion("cancelled Task cannot return active UI results")
        } catch is CancellationError { }
        try check(FileAgentExecutionJournal(url: taskURL).toolBatches(for: turn).first?.calls.first?.state == .completed,
                  "Task cancellation still records observed receipt")

        let concurrentURL = root.appendingPathComponent("concurrent.json")
        let concurrentJournal = FileAgentExecutionJournal(url: concurrentURL)
        var release: CheckedContinuation<Void, Never>?
        var concurrentEffects = 0
        let runningTask = Task { @MainActor in
            try await AgentToolExecutor().execute(batch, for: turn, journal: concurrentJournal,
                allowedTools: [call.name], isCurrent: { true }) { call in
                concurrentEffects += 1
                await withCheckedContinuation { release = $0 }
                return result(call)
            }
        }
        while release == nil { await Task.yield() }
        let concurrentAliasURL = root.appendingPathComponent("concurrent-alias.json")
        try FileManager.default.createSymbolicLink(at: concurrentAliasURL, withDestinationURL: concurrentURL)
        do {
            _ = try await AgentToolExecutor().execute(batch, for: turn,
                journal: FileAgentExecutionJournal(url: concurrentAliasURL), allowedTools: [call.name],
                isCurrent: { true }) { call in
                concurrentEffects += 1
                return result(call)
            }
            throw Failure.assertion("concurrent claimant cannot dispatch")
        } catch AgentRuntimeError.executionInProgress { }
        release?.resume()
        _ = try await runningTask.value
        try check(concurrentEffects == 1, "independent executors cannot dispatch same active action twice")
        try check(FileAgentExecutionJournal(url: concurrentURL).toolBatches(for: turn).first?.calls.first?.state == .completed,
                  "second claimant cannot overwrite first observed result")

        let resolvedJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("resolved.json"))
        var resolvedFirst = call
        resolvedFirst.resolvedArgumentsJSON = #"{"place_id":"resolved"}"#
        _ = try await executor.execute(.init(calls: [resolvedFirst]), for: turn, journal: resolvedJournal,
            allowedTools: [call.name], isCurrent: { true }) { call in
            try check(resolvedJournal.toolBatches(for: turn).first?.calls.first?.resolvedArgumentsJSON == #"{"place_id":"resolved"}"#,
                      "resolved arguments are durable before dispatch")
            return result(call)
        }
        var resolvedAlias = resolvedFirst
        resolvedAlias.id = "different-resolved-call-id"
        resolvedAlias.argumentsJSON = #"{"place_id":"other-original"}"#
        var resolvedEffects = 0
        _ = try await executor.execute(.init(calls: [resolvedAlias]), for: turn, journal: resolvedJournal,
            allowedTools: [call.name], isCurrent: { true }) { call in
            resolvedEffects += 1
            return result(call)
        }
        try check(resolvedEffects == 0, "side-effect alias compares resolved rather than model arguments")

        let fractionalContext = AgentTurnContext(capturedAt: Date(timeIntervalSince1970: 1_700_000_000.987),
            scope: "global", facts: "Fractional input")
        try check(fractionalContext.capturedAt.timeIntervalSince1970 == 1_700_000_000,
                  "context time normalizes to whole UTC seconds")
        let fractionalData = try AgentRuntimeJSON.encoder().encode(fractionalContext)
        let fractionalRoundTrip = try AgentRuntimeJSON.decoder().decode(AgentTurnContext.self, from: fractionalData)
        try check(fractionalRoundTrip == fractionalContext, "normalized context survives ISO8601 roundtrip")
        let encodedTime = try JSONSerialization.jsonObject(with: fractionalData) as? [String: Any]
        try check((encodedTime?["capturedAt"] as? String)?.hasSuffix("Z") == true,
                  "stored capturedAt uses UTC ISO8601 string")
        let numericContextData = Data(#"{"capturedAt":721692800.987,"scope":"global","facts":"Fractional input"}"#.utf8)
        let numericContext = try AgentRuntimeJSON.decoder().decode(AgentTurnContext.self, from: numericContextData)
        try check(numericContext == fractionalContext, "legacy reference-date numeric context remains readable")

        let contextURL = root.appendingPathComponent("context.json")
        let contextJournal = FileAgentExecutionJournal(url: contextURL)
        let frozenContext = AgentTurnContext(capturedAt: Date(timeIntervalSince1970: 123), scope: "global",
            facts: "Original facts", memoryEpoch: UUID())
        try check(contextJournal.saveContext(frozenContext, for: turn), "text-only context persists before model")
        let storedEnvelope = try JSONSerialization.jsonObject(with: Data(contentsOf: contextURL)) as? [String: Any]
        let storedRecords = storedEnvelope?["records"] as? [[String: Any]]
        let storedContext = storedRecords?.first?["context"] as? [String: Any]
        try check((storedContext?["capturedAt"] as? String)?.hasSuffix("Z") == true,
                  "file journal persists context as ISO8601 UTC")
        var legacyEnvelope = storedEnvelope ?? [:]
        var legacyRecords = storedRecords ?? []
        var legacyStoredContext = storedContext ?? [:]
        legacyStoredContext["capturedAt"] = frozenContext.capturedAt.timeIntervalSinceReferenceDate
        legacyRecords[0]["context"] = legacyStoredContext
        legacyEnvelope["records"] = legacyRecords
        let legacyContextURL = root.appendingPathComponent("legacy-numeric-context.json")
        try JSONSerialization.data(withJSONObject: legacyEnvelope).write(to: legacyContextURL)
        try check(FileAgentExecutionJournal(url: legacyContextURL).context(for: turn) == frozenContext,
                  "file journal reopens legacy numeric context metadata")
        let contextReload = FileAgentExecutionJournal(url: contextURL)
        try check(contextReload.context(for: turn) == frozenContext && contextReload.toolBatches(for: turn).isEmpty,
                  "text-only context and memory epoch survive reopen without tool batches")
        var changedContext = frozenContext
        changedContext.memoryEpoch = UUID()
        try check(!contextReload.saveContext(changedContext, for: turn)
            && contextReload.context(for: turn) == frozenContext, "context first write stays frozen")
        var wrongContext = frozenContext
        wrongContext.scope = "experience:other"
        try check(!contextReload.saveContext(wrongContext, for: turn), "cross-scope context cannot persist")
        let failedContextURL = root.appendingPathComponent("context-failed.json")
        let failedContext = FileAgentExecutionJournal(url: failedContextURL) { _, _ in throw Failure.expected }
        try check(!failedContext.saveContext(frozenContext, for: turn) && failedContext.context(for: turn) == nil,
                  "context write failure never advances memory or disk")
        try check(contextReload.forget(sessionID: turn.session.id)
            && contextReload.context(for: turn) == nil && !contextReload.saveContext(frozenContext, for: turn),
                  "context tombstone blocks late model context")

        let importURL = root.appendingPathComponent("import.json")
        var failImport = true
        let importJournal = FileAgentExecutionJournal(url: importURL) { data, url in
            if failImport { throw Failure.expected }
            try data.write(to: url, options: .atomic)
        }
        var oldObserved = read
        oldObserved.resultJSON = "{}"
        oldObserved.state = .completed
        let oldPending = AgentToolCheckpoint(id: "old-missing", name: call.name, argumentsJSON: "{}")
        let oldBatch = AgentToolBatch(calls: [oldObserved, oldPending])
        try check(!importJournal.importObservedBatch(oldBatch, for: turn)
            && importJournal.toolBatches(for: turn).isEmpty, "failed legacy import cannot leave dispatchable partial plan")
        failImport = false
        try check(importJournal.importObservedBatch(oldBatch, for: turn), "legacy import commits atomically")
        let imported = FileAgentExecutionJournal(url: importURL).toolBatches(for: turn).first?.calls
        try check(imported?.first?.state == .completed && imported?.last?.state == .started,
                  "legacy import preserves observed result and makes missing result conservative")
        var importedDispatches = 0
        let importedResults = try await executor.execute(oldBatch, for: turn, journal: importJournal,
            allowedTools: [read.name, call.name], isCurrent: { true }) { call in
            importedDispatches += 1
            return result(call)
        }
        try check(importedDispatches == 0 && importedResults.last?.state == .uncertain,
                  "legacy recovery never dispatches historical missing side effect")

        let origin = AgentToolOriginSnapshot(source: "selected_city", latitude: 31.2, longitude: 121.4,
                                             selectedCity: "Shanghai", interactionRevision: 7)
        var originCall = call
        originCall.id = "origin-call"
        originCall.resolvedOrigin = origin
        let oldOrigin = try JSONDecoder().decode(AgentToolOriginSnapshot.self,
            from: Data(#"{"source":"map_viewport","latitude":31.2,"longitude":121.4}"#.utf8))
        try check(oldOrigin.interactionRevision == nil, "legacy origin defaults missing interaction revision")
        let originRoundTrip = try JSONDecoder().decode(AgentToolCheckpoint.self,
            from: JSONEncoder().encode(originCall))
        try check(originRoundTrip.resolvedOrigin == origin, "frozen origin provenance survives checkpoint roundtrip")
        let originJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("origin.json"))
        try check(originJournal.savePlan(.init(calls: [originCall]), for: turn), "origin plan durable")
        try check(originJournal.saveStarted(callID: originCall.id, for: turn), "origin action claimed")
        var mismatchedOrigin = result(originCall)
        mismatchedOrigin.state = .completed
        mismatchedOrigin.resolvedOrigin = .init(source: "current_location", latitude: 30, longitude: 120)
        try check(!originJournal.saveResult(mismatchedOrigin, for: turn),
                  "receipt cannot rewrite frozen origin provenance")
        let originExecutorJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("origin-executor.json"))
        do {
            _ = try await executor.execute(.init(calls: [originCall]), for: turn, journal: originExecutorJournal,
                allowedTools: [originCall.name], isCurrent: { true }) { _ in mismatchedOrigin }
            throw Failure.assertion("executor must reject changed result origin")
        } catch AgentRuntimeError.identityConflict { }

        let originAliasJournal = FileAgentExecutionJournal(url: root.appendingPathComponent("origin-alias.json"))
        _ = try await executor.execute(.init(calls: [originCall]), for: turn, journal: originAliasJournal,
            allowedTools: [originCall.name], isCurrent: { true }, perform: { result($0) })
        var changedOriginAlias = originCall
        changedOriginAlias.id = "origin-alias"
        changedOriginAlias.resolvedOrigin = .init(source: "current_location", latitude: 31.2, longitude: 121.4)
        let originAliasResults = try await executor.execute(.init(calls: [changedOriginAlias]), for: turn,
            journal: originAliasJournal, allowedTools: [originCall.name], isCurrent: { true }) { _ in
            throw Failure.assertion("origin alias must never redispatch the action")
        }
        try check(originAliasResults.first?.resolvedOrigin == origin
            && originAliasJournal.toolBatches(for: turn).last?.calls.first?.resolvedOrigin == origin,
                  "action alias preserves durable original receipt provenance")

        let legacy = Data(#"{"id":"legacy","name":"web_search","argumentsJSON":"{}","resultJSON":"{\"ok\":true}"}"#.utf8)
        let decoded = try JSONDecoder().decode(AgentToolCheckpoint.self, from: legacy)
        try check(decoded.state == .completed && decoded.sourceTitles.isEmpty && decoded.placeIDs.isEmpty && decoded.resolvedOrigin == nil,
                  "legacy completed result remains readable")
        let pending = try JSONDecoder().decode(AgentToolCheckpoint.self,
            from: Data(#"{"id":"pending","name":"web_search","argumentsJSON":"{}"}"#.utf8))
        try check(pending.state == .planned, "legacy unfinished call remains planned")

        let corruptURL = root.appendingPathComponent("corrupt.json")
        try Data("broken json".utf8).write(to: corruptURL)
        let corrupt = FileAgentExecutionJournal(url: corruptURL)
        try check(!corrupt.savePlan(batch, for: turn), "corruption cannot be overwritten")
        do {
            _ = try await executor.execute(batch, for: turn, journal: corrupt,
                allowedTools: [call.name], isCurrent: { true }, perform: { result($0) })
            throw Failure.assertion("corrupt journal must fail closed")
        } catch AgentRuntimeError.unsupportedVersion { }
        var newer = read
        newer.implementationVersion = 999
        do {
            _ = try await executor.execute(.init(calls: [newer]), for: turn, journal: identityJournal,
                allowedTools: [read.name], isCurrent: { true }, perform: { result($0) })
            throw Failure.assertion("unknown checkpoint version must fail closed")
        } catch AgentRuntimeError.unsupportedVersion { }
        do {
            _ = try await executor.execute(.init(calls: [.init(id: "unknown", name: "not_registered", argumentsJSON: "{}")]),
                for: turn, journal: identityJournal, allowedTools: ["not_registered"],
                isCurrent: { true }, perform: { result($0) })
            throw Failure.assertion("unknown policy must reject even if caller allows it")
        } catch AgentRuntimeError.toolNotAllowed { }
        let futureURL = root.appendingPathComponent("future.json")
        try Data(#"{"version":999,"records":[]}"#.utf8).write(to: futureURL)
        try check(!FileAgentExecutionJournal(url: futureURL).savePlan(batch, for: turn),
                  "future journal envelope cannot be overwritten")
        try checkMemorySync(at: root)
        try await checkAccountExchange(at: root)
        print("Agent runtime host regressions passed (\(assertionCount) assertions)")
    }

    @MainActor
    private static func checkAccountExchange(at root: URL) async throws {
        let phone = AccountAgentMemoryStore(directory: root.appendingPathComponent("phone"))
        let mac = AccountAgentMemoryStore(directory: root.appendingPathComponent("mac"))
        let owner = UUID()
        var generation = UUID()
        var records: [AgentMemoryCloudRecord] = []
        var exchanges = 0
        func exchange(_ requester: UUID, _ request: AgentMemoryCloudRequest) async throws -> AgentMemoryCloudResponse {
            try check(requester == owner, "each device only exchanges under the selected owner")
            exchanges += 1
            if request.generation == generation {
                if let clear = request.clearTo {
                    generation = clear
                    records.removeAll()
                }
                records.append(contentsOf: request.records)
            }
            return .init(generation: generation, records: request.includeRecords ? records : [])
        }
        func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
            for _ in 0..<100 where !predicate() { try await Task.sleep(for: .milliseconds(10)) }
            guard predicate() else { throw Failure.assertion("account exchange did not finish") }
        }

        phone.configure(owner: { owner }, isEnabled: { _ in true }, exchange: exchange)
        mac.configure(owner: { owner }, isEnabled: { _ in true }, exchange: exchange)
        phone.refresh()
        try await waitUntil { exchanges == 1 }
        let session = AgentSessionDescriptor(id: "new-phone-chat", scope: "global")
        let turn = AgentCompletedTurn(identity: .init(session: session, turnID: UUID()),
                                      userText: "I like small museums", assistantText: "Acknowledged",
                                      memoryEpoch: phone.context(for: session).epoch)
        try check(phone.recordCompletedTurn(turn), "completing a turn schedules upload")
        try await waitUntil { records.count == 1 }
        mac.refresh()
        try await waitUntil { mac.recall(query: "museums", scope: "global", limit: 3, cityCode: nil).count == 1 }
        try check(mac.forgetAll(), "a second device can queue global erasure")
        try await waitUntil { !mac.hasPendingCloudErasure }
        phone.refresh()
        try await waitUntil { phone.recall(query: "museums", scope: "global", limit: 3, cityCode: nil).isEmpty }
    }

    @MainActor
    private static func checkMemorySync(at root: URL) throws {
        let accountDirectory = root.appendingPathComponent("accounts")
        let accounts = AccountAgentMemoryStore(directory: accountDirectory)
        let firstOwner = UUID()
        var owner: UUID?
        var syncEnabled = false
        accounts.configure(owner: { owner }, isEnabled: { _ in syncEnabled }) { _, _ in throw Failure.expected }
        let session = AgentSessionDescriptor(id: "first", scope: "global")
        let localURL = root.appendingPathComponent("local-admission.json")
        let localAdmission = DeviceAgentMemoryStore(fileURL: localURL).context(for: session).epoch
        try check(DeviceAgentMemoryStore(fileURL: localURL).permitsRead(for: session, admittedAt: localAdmission),
                  "a guest checkpoint admitted before the first memory record survives a relaunch")
        try Data("unreadable memory".utf8).write(to: localURL)
        let inaccessible = DeviceAgentMemoryStore(fileURL: localURL)
        let independent = inaccessible.context(for: session)
        try check(!independent.isAvailable && independent.records.isEmpty, "unreadable memory exposes no private context")
        try check(inaccessible.permitsTurn(for: session, admittedAt: independent.epoch), "a new independent request can proceed without memory")
        try check(!inaccessible.permitsRead(for: session, admittedAt: independent.epoch), "independent work grants no memory access")
        try check(!inaccessible.permitsTurn(for: session, admittedAt: localAdmission), "an older frozen prompt cannot replay while memory is unreadable")
        func turn(epoch: UUID, text: String) -> AgentCompletedTurn {
            .init(identity: .init(session: session, turnID: UUID()), userText: text,
                  assistantText: "A remembered preference", memoryEpoch: epoch)
        }

        let invalidURL = root.appendingPathComponent("invalid-memory-epoch.json")
        let seeded = DeviceAgentMemoryStore(fileURL: invalidURL)
        let priorEpoch = seeded.context(for: session).epoch
        try check(seeded.recordCompletedTurn(turn(epoch: priorEpoch, text: "private invalid checkpoint")),
                  "the incompatible-snapshot fixture contains a prior admission")
        guard var invalidSnapshot = try JSONSerialization.jsonObject(with: Data(contentsOf: invalidURL)) as? [String: Any],
              var invalidRecords = invalidSnapshot["records"] as? [[String: Any]], !invalidRecords.isEmpty else {
            throw Failure.assertion("expected a saved snapshot with one record")
        }
        invalidRecords[0]["memoryEpoch"] = UUID().uuidString
        invalidSnapshot["records"] = invalidRecords
        try JSONSerialization.data(withJSONObject: invalidSnapshot).write(to: invalidURL)
        let rejected = DeviceAgentMemoryStore(fileURL: invalidURL)
        let freshAdmission = rejected.context(for: session)
        try check(!freshAdmission.isAvailable && freshAdmission.records.isEmpty &&
                    !rejected.permitsTurn(for: session, admittedAt: priorEpoch) &&
                    rejected.permitsTurn(for: session, admittedAt: freshAdmission.epoch),
                  "late snapshot validation cannot re-admit an earlier private checkpoint")

        let guestTurn = turn(epoch: accounts.context(for: session).epoch, text: "guest-only coffee")
        try check(accounts.recordCompletedTurn(guestTurn), "guest memory is still saved locally")
        owner = firstOwner
        try check(accounts.context(for: session).records.isEmpty, "unowned old memory is isolated from signed-in accounts")
        try check(!accounts.recordCompletedTurn(guestTurn), "a guest turn in flight cannot write under the new account")
        try check(!accounts.permitsRead(for: session, admittedAt: guestTurn.memoryEpoch),
                  "a guest turn in flight cannot read the new account")
        try check(!accounts.permitsRead(for: session, admittedAt: nil),
                  "an historical retry without an admission token cannot read signed-in memory")
        let firstEpoch = accounts.context(for: session).epoch
        let resumedAccounts = AccountAgentMemoryStore(directory: accountDirectory)
        resumedAccounts.configure(owner: { owner }, isEnabled: { _ in false }) { _, _ in throw Failure.expected }
        try check(resumedAccounts.permitsRead(for: session, admittedAt: firstEpoch),
                  "the first turn's admission survives relaunch before any memory is written")
        let accountTurn = turn(epoch: firstEpoch, text: "first account coffee")
        try check(accounts.recordCompletedTurn(accountTurn), "signed-in memory works without sync")
        owner = UUID()
        try check(accounts.recall(query: "coffee", scope: "global", limit: 5, cityCode: nil).isEmpty,
                  "a different account cannot recall the first account's local memory")
        owner = firstOwner
        try check(accounts.context(for: session).records.map(\.identity) == [accountTurn.identity],
                  "returning to the first account restores only its memory")
        syncEnabled = true
        let admittedWhileSyncing = accounts.context(for: session).epoch
        try check(accounts.setSyncEnabled(false, for: firstOwner, writePreference: { enabled, _ in syncEnabled = enabled }),
                  "switching sync off succeeds once the admission boundary is written")
        try check(!accounts.permitsRead(for: session, admittedAt: admittedWhileSyncing),
                  "switching sync off rejects recalled results admitted before opt-out")
        let reopenedAfterOptOut = AccountAgentMemoryStore(directory: accountDirectory)
        reopenedAfterOptOut.configure(owner: { owner }, isEnabled: { _ in syncEnabled }) { _, _ in throw Failure.expected }
        try check(!reopenedAfterOptOut.permitsRead(for: session, admittedAt: admittedWhileSyncing),
                  "the pre-opt-out admission is denied after relaunch")
        try check(accounts.context(for: session).records.map(\.identity) == [accountTurn.identity],
                  "switching sync off preserves the account's locally recorded memory")

        let deviceAURL = root.appendingPathComponent("device-a.json")
        let deviceBURL = root.appendingPathComponent("device-b.json")
        let deviceA = DeviceAgentMemoryStore(fileURL: deviceAURL)
        let deviceB = DeviceAgentMemoryStore(fileURL: deviceBURL)
        deviceA.syncEnabled = true
        deviceB.syncEnabled = true
        let firstRequest = deviceA.cloudRequest()
        try check(firstRequest.generation == nil && firstRequest.records.isEmpty, "initial contact only establishes the cloud generation")
        let generation = UUID()
        _ = deviceA.acceptCloud(.init(generation: generation, records: []), to: firstRequest)
        let sharedTurn = turn(epoch: deviceA.context(for: session).epoch, text: "我喜欢小博物馆")
        try check(deviceA.recordCompletedTurn(sharedTurn), "a completed turn is saved on the first device")
        let upload = deviceA.cloudRequest()
        try check(upload.generation == generation && upload.records.map(\.identity) == [sharedTurn.identity],
                  "sync sends only admitted account memory")
        let server = AgentMemoryCloudResponse(generation: generation, records: upload.records)
        _ = deviceA.acceptCloud(server, to: upload)
        try check(deviceA.cloudRequest().records.isEmpty, "acknowledged records aren't uploaded again")
        _ = deviceB.acceptCloud(server, to: deviceB.cloudRequest())
        let sharedHits = deviceB.recall(query: "博物馆", scope: "global", limit: 3)
        try check(sharedHits.map(\.identity) == [sharedTurn.identity] && sharedHits.first?.assistantText == "",
                  "another device recalls the user's words without any assistant reply")
        let reopenedB = DeviceAgentMemoryStore(fileURL: deviceBURL)
        reopenedB.syncEnabled = true
        try check(reopenedB.recall(query: "博物馆", scope: "global", limit: 3).count == 1,
                  "downloaded excerpts without assistant replies survive app relaunch")
        let address = AgentMemoryCloudRecord(sessionID: session.id, scope: session.scope, turnID: UUID(),
                                            occurredAt: Date(), userText: "My home address is 1 Synthetic Road.", cityCode: nil)
        let copiedAddress = AgentMemoryCloudRecord(sessionID: session.id, scope: session.scope, turnID: UUID(),
            occurredAt: Date().addingTimeInterval(3600), userText: "Start the walk at 1 Synthetic Road.", cityCode: nil)
        let withAddress = AgentMemoryCloudResponse(generation: generation, records: upload.records + [address, copiedAddress])
        _ = deviceB.acceptCloud(withAddress, to: deviceB.cloudRequest())
        try check(deviceB.context(for: session).records.contains { $0.identity == address.identity },
                  "the opted-in account sees its downloaded address before deletion")
        let deleteAddress = AgentTurnIdentity(session: session, turnID: UUID())
        let addressEpoch = deviceB.context(for: session).epoch
        try check(deviceB.apply(.forgetHomeAddress, turn: deleteAddress, admittedAt: Date(), epoch: addressEpoch) == .saved,
                  "forgetting a home address invalidates old admissions and retains unrelated excerpts")
        _ = deviceB.acceptCloud(withAddress, to: deviceB.cloudRequest())
        try check(deviceB.context(for: session).records.map(\.identity) == [sharedTurn.identity],
                  "a repeated cloud response cannot rehydrate the locally forgotten address")
        let legacyAddressURL = root.appendingPathComponent("legacy-address-suppression.json")
        guard var legacySnapshot = try JSONSerialization.jsonObject(with: Data(contentsOf: deviceBURL)) as? [String: Any],
              var legacyStandingMemory = legacySnapshot["standingMemory"] as? [String: Any] else {
            throw Failure.assertion("expected a saved snapshot with standing memory")
        }
        legacyStandingMemory["forgottenHomeAddressRecords"] = legacyStandingMemory.removeValue(forKey: "forgottenAddressTurns")
            ?? legacyStandingMemory["forgottenHomeAddressRecords"]
        legacySnapshot["standingMemory"] = legacyStandingMemory
        try JSONSerialization.data(withJSONObject: legacySnapshot).write(to: legacyAddressURL)
        let legacyAddressStore = DeviceAgentMemoryStore(fileURL: legacyAddressURL)
        legacyAddressStore.syncEnabled = true
        _ = legacyAddressStore.acceptCloud(withAddress, to: legacyAddressStore.cloudRequest())
        try check(legacyAddressStore.context(for: session).records.map(\.identity) == [sharedTurn.identity],
                  "the old suppression key keeps a copied address deleted even with a later device clock")
        deviceB.syncEnabled = false
        try check(deviceB.context(for: session).records.isEmpty, "disabling sync hides the cloud memory on this device")
        deviceB.syncEnabled = true
        deviceA.syncEnabled = false
        try check(deviceA.context(for: session).records.map(\.identity) == [sharedTurn.identity],
                  "disabling cloud sync preserves the device's own local turn")
        deviceA.syncEnabled = true

        let inFlight = turn(epoch: deviceA.context(for: session).epoch, text: "old in-flight turn")
        try check(deviceA.forgetAll(), "forget-me can be queued offline")
        let reopened = DeviceAgentMemoryStore(fileURL: deviceAURL)
        reopened.syncEnabled = true
        let delete = reopened.cloudRequest()
        try check(delete.generation == generation && delete.clearTo != nil && delete.records.isEmpty,
                  "offline global erase survives relaunch")
        try check(!reopened.recordCompletedTurn(inFlight), "a reply admitted before forget-me cannot repopulate memory")
        guard let newGeneration = delete.clearTo else { throw Failure.assertion("expected a pending erasure generation") }
        let anotherDeviceCleared = UUID()
        _ = reopened.acceptCloud(.init(generation: anotherDeviceCleared, records: upload.records), to: delete)
        try check(reopened.hasPendingCloudErasure && reopened.context(for: session).records.isEmpty,
                  "an intervening remote clear cannot acknowledge a pending local clear or restore remote memory")
        let rebased = reopened.cloudRequest()
        try check(rebased.generation == anotherDeviceCleared && rebased.clearTo == newGeneration,
                  "an explicit erase is retried against the current generation")
        _ = reopened.acceptCloud(.init(generation: newGeneration, records: []), to: rebased)
        try check(!reopened.hasPendingCloudErasure, "only the matching erase generation acknowledges Forget Me")
        let oldDeviceTurn = turn(epoch: deviceB.context(for: session).epoch, text: "offline before remote erasure")
        _ = deviceB.acceptCloud(.init(generation: newGeneration, records: []), to: deviceB.cloudRequest())
        try check(deviceB.context(for: session).records.isEmpty && !deviceB.recordCompletedTurn(oldDeviceTurn),
                  "a remote erase clears the cache and invalidates the other device's in-flight turns")
    }
}
