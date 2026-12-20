import Foundation
import Observation

@MainActor @Observable
final class TripHistoryRequest: Identifiable {
    enum Choice { case both, trips, visits, skip }
    static let shared = TripHistoryRequest()
    private(set) var pending: UUID?
    @ObservationIgnored private var continuation: CheckedContinuation<Choice, Never>?

    func ask(_ message: UUID) async -> Choice {
        guard pending == nil, !Task.isCancelled else { return .skip }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                continuation = reply
                pending = message
            }
        } onCancel: {
            Task { @MainActor in self.answer(.skip, message: message) }
        }
    }

    func answer(_ choice: Choice, message: UUID) {
        guard pending == message else { return }
        let reply = continuation
        pending = nil
        continuation = nil
        reply?.resume(returning: choice)
    }
}

@MainActor
enum CompanionTripTools {
    typealias Receipt = [String: CompanionJSONValue]
    static let names = ["draft_chat_trip", "read_chat_trip", "edit_chat_trip", "review_travel_pace"]

    static func history(workspace: TripWorkspace, message: UUID, current: @MainActor () -> Bool) async -> Receipt {
        let denied: Receipt = ["status": .string("denied")]
        let choice = await TripHistoryRequest.shared.ask(message)
        guard current(), choice != .skip else { return denied }
        let now = Date()
        var sample: [Int]?
        let recorder = FootprintRecorder.shared
        if choice != .trips, let scope = recorder.companionVisitEvidenceScope {
            let window = DateInterval(start: now.addingTimeInterval(-90 * 86400), end: now)
            let entries = try? await recorder.companionVisitHistory(on: window)
            guard current(), recorder.companionVisitEvidenceScope == scope else { return denied }
            sample = entries?.compactMap { visit in
                guard visit.kind == .visit, visit.deleted != true, let end = visit.end,
                      visit.at >= FootprintEntry.timestamp(window.start),
                      end <= FootprintEntry.timestamp(now), end > visit.at else { return nil }
                return Int((end - visit.at) / 60000)
            }
        }
        guard current() else { return denied }
        let pace = TripPace.summary(trips: choice == .visits ? nil : workspace.trips, durations: sample, now: now)
        var receipt: Receipt = ["status": .string("partial"), "coverage": .string("past planned non-transit stops; everyday stays 15-240 min in last 90 days, not necessarily leisure. No inference from missing or sparse data.")]
        if let days = pace.plannedDays { receipt["planned_days"] = .number(Double(days)) }
        if let stops = pace.stopsPerDay { receipt["median_planned_stops"] = .number(Double(stops)) }
        if let visits = pace.sampledStops { receipt["sampled_stays"] = .number(Double(visits)) }
        else if choice != .trips { receipt["stays"] = .string("unavailable") }
        if let minutes = pace.typicalMinutes { receipt["approx_median_minutes"] = .number(Double(minutes)) }
        return receipt
    }

    static func execute(_ pending: CompanionRun.PendingTool, workspace: TripWorkspace,
                        session base: String, message: UUID, focus: TripChatFocus? = nil) -> Receipt {
        let session = focus?.key(base) ?? base
        do {
            let input = try JSONEncoder().encode(pending.fields)
            let decoder = JSONDecoder()
            if pending.name == "read_chat_trip" {
                let (source, revision) = try workspace.chatSource(session, selection: focus)
                let offset = pending.fields["offset"]?.numberValue ?? 0
                guard let start = Int(exactly: offset), start >= 0 else { throw TravelResearchError.invalidArguments }
                return page(source, revision: revision, draft: workspace.chatTrip(session)?.revision == revision, start: start, focus: focus)
            }
            let preview: Receipt = ["status": .string("ok"), "state": .string("awaiting_user_review_not_saved")]
            if let previous = workspace.chatTrip(session), previous.message == message, previous.call == pending.callID {
                return previous.draft == nil ? ["status": .string("error"), "error": .string("read_current_version")] : preview
            }
            let proposal: TripProposal
            switch pending.name {
            case "draft_chat_trip":
                guard focus == nil else { throw TripFocusError.outsideSelection }
                let draft = try decoder.decode(ChatTrip.Create.self, from: input)
                proposal = try draft.proposal()
            case "edit_chat_trip":
                let edit = try decoder.decode(ChatTrip.Edit.self, from: input)
                let (source, revision) = try workspace.chatSource(session, selection: focus)
                guard edit.revision == revision else { throw TravelResearchError.versionConflict }
                try focus?.check(edit.changes)
                proposal = try edit.applying(to: source)
                try focus?.verify(source, proposal)
            default: throw TravelResearchError.invalidArguments
            }
            try workspace.stageChat(proposal, session: session, message: message, call: pending.callID)
            return preview
        } catch {
            let reason: String
            switch error {
            case TripFocusError.outsideSelection: reason = "outside_selection_only_edit_selected_rows_never_recreate"
            case TravelResearchError.lockedField: reason = "locked_stop_preserve_or_ask"
            case TravelResearchError.versionConflict: reason = "stale_revision_read_again"
            case TravelResearchError.notFound: reason = "chat_trip_day_or_stop_not_found"
            case TravelResearchError.persistence: reason = "device_storage_unavailable"
            default: reason = "check_fields_dates_timezone_overlap_time_HH:mm_duration_5_to_720"
            }
            return ["status": .string("error"), "error": .string(reason)]
        }
    }

    // Exclude private notes and coordinates, including edits made outside chat.
    private static func page(_ source: TripProposal, revision: String, draft: Bool, start: Int, focus: TripChatFocus?) -> Receipt {
        let rows = source.plan.days.flatMap { day -> [CompanionJSONValue] in
            if let focus, focus.date != day.date { return [] }
            let header: Receipt = ["date": .string(day.date), "city": .string(day.city.name), "timezone": .string(day.city.timezone)]
            if day.stops.isEmpty { return [.object(header)] }
            return day.stops.map { stop in
                var row = header
                row["id"] = .string(stop.id)
                row["title"] = .string(stop.title)
                row["time"] = .string(stop.time)
                row["minutes"] = .number(Double(stop.durationMinutes))
                row["kind"] = .string(stop.dayKind.rawValue)
                row["locked"] = .bool(stop.locked)
                if let focus {
                    row["editable"] = .bool(!stop.locked && (focus.stopIDs.isEmpty || focus.stopIDs.contains(stop.id)))
                    row["selected"] = .bool(focus.stopIDs.contains(stop.id))
                }
                return .object(row)
            }
        }
        var result: Receipt = ["status": .string("ok"), "revision": .string(revision),
                               "state": .string(draft ? "draft" : "saved"), "title": .string(source.plan.title)]
        var entries: [CompanionJSONValue] = []
        for row in rows.dropFirst(start) {
            result["stops"] = .array(entries + [row])
            if ((try? JSONEncoder().encode(result).count) ?? Int.max) > 7900 {
                result["next_offset"] = .number(Double(start + entries.count))
                break
            }
            entries.append(row)
        }
        result["stops"] = .array(entries)
        return result
    }
}
