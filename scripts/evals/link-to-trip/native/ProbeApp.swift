import SwiftUI

@main @MainActor struct TravelEvalApp: App {
    let service: TravelResearchService
    let reference: TravelResearchReference
    init() {
        do {
            let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("eval-only.sealed")
            if ProcessInfo.processInfo.arguments.contains("-reset-travel-eval"), FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            let workspace = try TravelResearchWorkspace(url: url, scope: .init(owner: "device", generation: 0), key: Data(repeating: 9, count: 32))
            let input = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            if workspace.task(input) == nil {
                let task = try workspace.start(messageID: input, url: "https://example.com/eval", context: .init(message: "EVAL draft controls"))
                try workspace.cacheSource(try .parse(#"{"contractVersion":1,"status":"blocked","data":{"id":"fixture","title":"EVAL blocked source","displayURL":"https://example.com","accessStatus":"blocked","contentBlocks":[],"children":[]},"coverage":{"kind":"metadata_only","missing":["body"]}}"#),taskID: task.id)
                _ = try workspace.saveResearch(try .parse(#"{"sourceRefs":["fixture"],"claims":[],"candidates":[{"clientRef":"c1","title":"EVAL activity","action":"visit","claimRefs":[],"reason":"Unverified native test fixture"},{"clientRef":"c2","title":"EVAL unresolved candidate","action":"visit","claimRefs":[],"reason":"Location intentionally unknown"}],"decisionNotes":[],"openQuestions":[]}"#),taskID: task.id)
                _ = try workspace.saveDraft(try .parse(#"{"title":"EVAL editable draft","dateScope":{"kind":"dated","startDate":"2026-11-07","endDate":"2026-11-07","timezone":"Asia/Tokyo"},"days":[{"clientDayRef":"day1","date":"2026-11-07","label":"EVAL day","stops":[{"clientStopRef":"stop-a","candidateRef":"c1","time":{"kind":"fixed","instant":"2026-11-07T00:00:00Z","timezone":"Asia/Tokyo"},"durationMinutes":60,"claimRefs":[]},{"clientStopRef":"stop-b","candidateRef":"c2","time":{"kind":"unscheduled"},"claimRefs":[]}]}],"constraintRefs":[],"assumptions":["EVAL fixture: no venue, source or availability is verified"]}"#),taskID: task.id)
                try workspace.update(task.id) { $0.state = "completed"; $0.answer = "EVAL · Native component test fixture" }
            }
            service = TravelResearchService(workspace: workspace)
            reference = .init(taskID: input, scopeRef: workspace.scope.reference)
        } catch { fatalError("Isolated eval fixture setup failed") }
    }
    var body: some Scene {
        WindowGroup {
            TravelResearchDetail(reference: reference, service: service)
                .dynamicTypeSize(ProcessInfo.processInfo.arguments.contains("-eval-large-text") ? .accessibility3 : .large)
        }
    }
}
