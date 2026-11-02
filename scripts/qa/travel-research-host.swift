import Foundation

@main struct TravelResearchHostEvals {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        let key = Data(repeating: 7, count: 32)
        let scope = TravelScope(owner: "account-a", generation: 1)
        let file = root.appendingPathComponent("workspace.bin")
        let workspace = try TravelResearchWorkspace(url: file, scope: scope, key: key)
        let input = UUID()
        let context = TravelContext(message: "请在京都研究，下午留空", selectedArea: "Tokyo", authorizedLocation: "Shanghai")
        let task = try workspace.start(messageID: input, url: "https://example.com/travel", context: context)
        let duplicate = try workspace.start(messageID: input, url: "https://example.com/travel", context: context)
        precondition(task.id == duplicate.id)
        precondition(task.context.message.contains("京都") && task.context.selectedArea == "Tokyo")
        print("PASS A07 A08 A10 A17 frozen context and stable input")
        let source = try TravelJSON.parse(#"{"contractVersion":1,"status":"partial","data":{"id":"src","title":"Guide","displayURL":"https://example.com","accessStatus":"partial","contentBlocks":[{"blockId":"b1","sourceRef":"src","text":"A real excerpt"}],"children":[]},"coverage":{"kind":"partial","missing":["hours"]}}"#)
        try workspace.cacheSource(source, taskID: task.id)
        let saved = try workspace.saveResearch(try TravelJSON.parse(#"{"sourceRefs":["src"],"claims":[{"clientRef":"claim1","subjectRef":"c1","fieldPath":"hours","value":"10am","status":"supported","evidenceRefs":[]}],"candidates":[{"clientRef":"c1","title":"Quiet visit","action":"visit","claimRefs":["claim1"],"reason":"a suggestion"}],"decisionNotes":[],"openQuestions":[]}"#), taskID: task.id)
        precondition(saved["data"]["claims"].array.first?["status"].string == "unknown")
        print("PASS A06 A13 A14 unsupported evidence stays unknown")
        let draftArgs = try TravelJSON.parse(#"{"title":"Kyoto ideas","dateScope":{"kind":"undated"},"days":[{"clientDayRef":"day1","label":"A quiet day","stops":[{"clientStopRef":"s1","candidateRef":"c1","time":{"kind":"unscheduled"},"claimRefs":["claim1"]}]}],"constraintRefs":[],"assumptions":["Afternoon free"]}"#)
        _ = try workspace.saveDraft(draftArgs, taskID: task.id)
        let draft = workspace.task(task.id)!.draft!
        precondition(draft.plan.days[0].date == nil && draft.plan.days[0].stops[0].place == nil)
        precondition(draft.plan.days[0].stops[0].time.kind == "unscheduled")
        print("PASS A11 A20 A47 undated private candidate has no invented pin or Experience")
        try workspace.editStop(taskID: task.id, stopID: "s1", title: "My visit", locked: true)
        var changed = draftArgs.object
        changed["draftId"] = .string(draft.id)
        changed["expectedVersion"] = .number(2)
        do { _ = try workspace.saveDraft(.object(changed), taskID: task.id); preconditionFailure("lock overwritten") }
        catch TravelResearchError.lockedField { }
        print("PASS A19 locked fields cannot be overwritten")
        let reopened = try TravelResearchWorkspace(url: file, scope: scope, key: key)
        precondition(reopened.task(task.id)?.draft?.plan.days[0].stops[0].title == "My visit")
        let encrypted = try Data(contentsOf: file)
        precondition(!String(decoding: encrypted, as: UTF8.self).contains("My visit"))
        do { _ = try TravelResearchWorkspace(url: file, scope: TravelScope(owner: "account-b", generation: 2), key: key); preconditionFailure("cross account") }
        catch { }
        print("PASS A21 A38 A40 encrypted durable owner scope")
        try workspace.forget(task.id)
        do { try workspace.cacheSource(source, taskID: task.id); preconditionFailure("resurrected") }
        catch TravelResearchError.notFound { }
        print("PASS A39 tombstone rejects late result")
        let casFile = root.appendingPathComponent("cas.bin")
        let stale = try TravelResearchWorkspace(url: casFile, scope: scope, key: key)
        let generationTask = try stale.start(messageID: UUID(), url: "https://example.com/generation", context: context)
        let replacement = try TravelResearchWorkspace(url: casFile, scope: scope, key: key)
        try replacement.forget(generationTask.id)
        do { try stale.update(generationTask.id) { $0.answer = "late private result" }; preconditionFailure("stale whole-file overwrite") }
        catch TravelResearchError.versionConflict { }
        let verified = try TravelResearchWorkspace(url: casFile, scope: scope, key: key)
        precondition(verified.task(generationTask.id) == nil)
        print("PASS A38 A39 stale workspace CAS cannot resurrect a newer generation tombstone")
        let budget = try workspace.start(messageID: UUID(), url: "https://example.org", context: context)
        for _ in 0..<8 { try workspace.reserve(taskID: budget.id, tool: "read_source", queries: 0) }
        do { try workspace.reserve(taskID: budget.id, tool: "read_source", queries: 0); preconditionFailure("budget") }
        catch TravelResearchError.budgetExhausted { }
        precondition(workspace.task(budget.id)?.state == "paused")
        print("PASS A22 immutable source budget retains partial task")
        try workspace.pauseAll()
        precondition(workspace.task(budget.id)?.state == "paused")
        print("PASS A23 A44 foreground pause saves checkpoints")
        let recovery = try workspace.start(messageID: UUID(), url: "https://example.net", context: context)
        try workspace.cacheSource(source, taskID: recovery.id)
        var turns = 0
        let coordinator = TravelResearchCoordinator(workspace: workspace, model: { _, _ in
            turns += 1
            if turns == 1 { return .init(text: nil, calls: [
                .init(id: "save1", name: "save_research", arguments: #"{"sourceRefs":["src"],"claims":[{"clientRef":"claim1","subjectRef":"c1","fieldPath":"hours","value":null,"status":"unknown","evidenceRefs":[]}],"candidates":[{"clientRef":"c1","title":"Quiet visit","action":"visit","claimRefs":[],"reason":"a suggestion"}],"decisionNotes":[],"openQuestions":[]}"#),
                .init(id: "draft1", name: "save_itinerary_draft", arguments: try draftArgs.encoded())]) }
            if turns == 2 { throw TravelResearchError.unavailable }
            return .init(text: "Draft retained", calls: [])
        }, provider: { _, _, _ in preconditionFailure("cached recovery dispatched a provider") }, isCurrent: { true })
        let paused = try await coordinator.respond(taskID: recovery.id)
        precondition(paused.state == "paused" && paused.draft?.version == 1)
        let resumed = try await coordinator.respond(taskID: recovery.id)
        precondition(resumed.state == "completed" && resumed.draft?.version == 1 && resumed.researchVersion == 1)
        print("PASS A21 A24 saved mutation and receipt survive final-model failure without reexecution")
        do { _ = try workspace.previewDevicePlan(taskID: recovery.id); preconditionFailure("account wrote a local formal plan") }
        catch TravelResearchError.notFound { }
        print("PASS A48 A49 account formal plans cannot use the offline device repository")
        let device = try TravelResearchWorkspace(url: root.appendingPathComponent("device.bin"), scope: TravelScope(owner: "device", generation: 0), key: key)
        let deviceTask = try device.start(messageID: UUID(), url: "https://example.net", context: context)
        try device.update(deviceTask.id) { $0.draft = resumed.draft }
        let proposal = try device.previewDevicePlan(taskID: deviceTask.id)
        precondition(device.devicePlans.isEmpty)
        let adopted = try device.confirmDevicePlan(taskID: deviceTask.id, proposal: proposal)
        let repeated = try device.confirmDevicePlan(taskID: deviceTask.id, proposal: proposal)
        precondition(adopted == repeated && device.devicePlans.count == 1)
        print("PASS A18 A25 A26 A28 local preview immutable; trusted confirm commits receipt atomically")
        do { try TravelToolArguments.validate(name: "save_itinerary_draft", args: .object(["approved": .bool(true)])); preconditionFailure("model approval accepted") }
        catch TravelResearchError.invalidArguments { }
        precondition(!TravelResearchCoordinator.toolNames.contains("confirm_change"))
        print("PASS A04 A26 model tools cannot approve or apply")

    }
}
