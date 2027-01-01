#if DEBUG
import Foundation
import UIKit

/// Debug-only QA harness: exports the synthetic day fixture (stage and route)
/// on the physical device using the same product planner, renderer and exporter
/// as the UI, then writes metrics to Documents/QAExports for evidence collection.
/// It never runs unless the app is launched with `-uiTestFootprintFilmQAExport`.
@MainActor
enum FootprintFilmQAExport {
    static func runIfRequested() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-uiTestFootprintFilmQAExport") else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: Date())
        let entries = FootprintRoutePreviewFixture.filmEntries(today: day)
        let map = FootprintMapDay(entries: entries.filter { calendar.isDate($0.date, inSameDayAs: day) })
        let interval = calendar.dateInterval(of: .day, for: day) ?? DateInterval(start: day, duration: 86_400)
        let privacy = FootprintPostcardPrivacy(places: [])
        let story = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true,
                                      venues: [], memory: nil, privacy: privacy)
        let copy = FootprintFilmCopy.localized(language: .zhHans)
        let manager = FileManager.default
        let base = manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QAExports", isDirectory: true)
        try? manager.removeItem(at: base)
        try? manager.createDirectory(at: base, withIntermediateDirectories: true)
        guard let source = FootprintFilmDaySource.build(date: day, calendar: calendar, day: map,
                                                        story: story, privacy: privacy, copy: copy) else {
            try? Data("source unavailable".utf8).write(to: base.appendingPathComponent("qa-export-error.txt"))
            return
        }
        var routeDraft = FootprintFilmDraftState()
        routeDraft.includesRoute = true
        let plans: [(String, FootprintFilmPlan?)] = [
            ("stage", FootprintFilmPlanner.build(source: source, draft: FootprintFilmDraftState(),
                                                 requestedRoute: false)?.plan),
            ("route", FootprintFilmPlanner.build(source: source, draft: routeDraft,
                                                 requestedRoute: true)?.plan)
        ]
        var reports: [[String: Any]] = []
        for (name, plan) in plans {
            guard let plan else {
                reports.append(["mode": name, "error": "no plan"])
                continue
            }
            let directory = base.appendingPathComponent(name, isDirectory: true)
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let result = try await FootprintFilmExporter.export(plan: plan, outputDirectory: directory) { _ in }
                reports.append([
                    "mode": name,
                    "file": result.url.path,
                    "frames": result.frameCount,
                    "width": result.width,
                    "height": result.height,
                    "fps": result.fps,
                    "duration": result.duration,
                    "fileSize": result.fileSize,
                    "firstFrameSeconds": result.firstFrameSeconds,
                    "totalSeconds": result.totalSeconds,
                    "peakFootprintBytes": result.peakFootprintBytes,
                    "thermalState": result.thermalState,
                    "seed": plan.seed,
                    "summary": plan.summary.text,
                    "summarySeconds": plan.summary.totalSeconds ?? 0
                ])
            } catch {
                reports.append(["mode": name, "error": String(describing: error)])
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: reports, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: base.appendingPathComponent("qa-export.json"))
        }
    }
}
#endif
