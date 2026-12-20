import Foundation

/// One active plan per conversation. A saved pointer never contains a second copy of the trip.
struct ChatTrip: Codable, Equatable {
    let message: UUID
    let call: String
    var draft: TripProposal?
    var savedID: String?
    var savedVersion: Int?
    var basis: String?
    var revision = UUID().uuidString

    static func version(_ trip: TripRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return TravelIdentity.hash(String(decoding: try encoder.encode(trip), as: UTF8.self))
    }

    struct Day: Decodable {
        let date, city, timezone: String
        let stops: [Change]
    }

    struct Change: Decodable {
        let action, id, date, time, title, note: String?
        let minutes: Int?
        let locked: Bool?
        let activity: TripActivity?
        let kind: TripStopKind?

        func stop() throws -> TripStop {
            guard let time, let title, let minutes else { throw TravelResearchError.invalidArguments }
            return TripStop(id: UUID().uuidString, time: time, title: title, durationMinutes: minutes,
                            activity: activity ?? .other, locked: locked ?? false, note: note, kind: kind)
        }
    }

    struct Create: Decodable {
        let title, summary: String
        let days: [Day]

        func proposal() throws -> TripProposal {
            let days = try days.map { day in
                TripDay(date: day.date,
                    city: TripCity(code: String(TravelIdentity.hash(day.city + "/" + day.timezone).prefix(16)),
                                   name: day.city, timezone: day.timezone),
                    stops: try day.stops.map { try $0.stop() }.sorted { $0.time < $1.time })
            }
            return TripProposal(summary: summary, plan: TripPlan(title: title, days: days, handbook: []))
        }
    }

    struct Edit: Decodable {
        let revision, summary: String
        let changes: [Change]

        func applying(to source: TripProposal) throws -> TripProposal {
            var result = source
            result.summary = summary
            var days = source.plan.days
            for change in changes {
                var stop: TripStop
                var target = change.date
                switch change.action {
                case "add":
                    stop = try change.stop()
                case "update", "remove":
                    guard let id = change.id,
                          let i = days.firstIndex(where: { $0.stops.contains { $0.id == id } }),
                          let j = days[i].stops.firstIndex(where: { $0.id == id }) else { throw TravelResearchError.notFound }
                    stop = days[i].stops.remove(at: j)
                    guard !stop.locked else { throw TravelResearchError.lockedField }
                    if change.action == "remove" { continue }
                    target = target ?? days[i].date
                    if let title = change.title, title != stop.title {
                        stop.title = title
                        stop.place = nil
                    }
                    if let note = change.note { stop.note = note }
                    if let time = change.time { stop.time = time }
                    if let minutes = change.minutes { stop.durationMinutes = minutes }
                    if let activity = change.activity { stop.activity = activity }
                    if let kind = change.kind { stop.kind = kind }
                    if let locked = change.locked { stop.locked = locked }
                default: throw TravelResearchError.invalidArguments
                }
                guard let i = days.firstIndex(where: { $0.date == target }) else { throw TravelResearchError.notFound }
                days[i].stops.append(stop)
                days[i].stops.sort { $0.time < $1.time }
            }
            guard days != source.plan.days else { throw TravelResearchError.invalidArguments }
            result.plan.days = days
            try result.plan.validate(preserving: source.plan)
            return result
        }
    }
}

struct TripPace: Equatable {
    var plannedDays: Int?
    var stopsPerDay: Int?
    var sampledStops: Int?
    var typicalMinutes: Int?

    static func summary(trips: [TripRecord]?, durations: [Int]?, now: Date) -> Self {
        var result = Self()
        if let trips {
            let counts = trips.filter { !$0.isExample }.flatMap { $0.plan.days }.compactMap { day -> Int? in
                guard let zone = TimeZone(identifier: day.city.timezone),
                      day.date < TripPlan.formatter(zone).string(from: now) else { return nil }
                let count = day.stops.filter { $0.dayKind != .travel && $0.dayKind != .free }.count
                return count > 0 ? count : nil
            }
            result.plannedDays = counts.count
            result.stopsPerDay = median(counts)
        }
        if let durations {
            // Exclude short fixes and long stays (e.g. work or overnight). Still not a leisure classifier.
            let sample = durations.filter { (15...240).contains($0) }
            result.sampledStops = sample.count
            if sample.count >= 3, let middle = median(sample) {
                result.typicalMinutes = ((middle + 7) / 15) * 15
            }
        }
        return result
    }

    private static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2] + 1) / 2
    }
}

/// Local-only permission carried by a user turn. No notes, coordinates or full plans in chat metadata.
struct TripChatFocus: Codable, Equatable, Sendable {
    let tripID: String
    let version: Int
    let date: String
    let stopIDs: [String]

    func key(_ session: String) -> String {
        session + "/plan/" + tripID + "/" + date + "/" + stopIDs.sorted().joined(separator: ",")
    }

    func validate(_ source: TripProposal) throws {
        guard source.tripId == tripID, source.baseVersion == version,
              let day = source.plan.days.first(where: { $0.date == date }),
              Set(stopIDs).isSubset(of: Set(day.stops.map(\.id))) else { throw TravelResearchError.versionConflict }
    }

    func check(_ changes: [ChatTrip.Change]) throws {
        for change in changes {
            guard change.date == nil || change.date == date,
                  stopIDs.isEmpty || (change.action != "add" && change.id.map(stopIDs.contains) == true) else {
                throw TripFocusError.outsideSelection
            }
        }
    }

    func verify(_ prior: TripProposal, _ proposed: TripProposal) throws {
        guard prior.plan.days.filter({ $0.date != date }) == proposed.plan.days.filter({ $0.date != date }) else {
            throw TripFocusError.outsideSelection
        }
    }
}
enum TripFocusError: Error { case outsideSelection }

/// Try a single time change. Never change the duration, cross another stop or shorten a fixed reservation.
enum TripGapRepair {
    static func proposal(_ trip: TripRecord, day: TripDay, from: TripStop, to: TripStop,
                         requiredMinutes: Int, summary: String) -> TripProposal? {
        let ordered = day.ordered
        guard let d = trip.plan.days.firstIndex(of: day), let i = ordered.firstIndex(of: from),
              ordered.indices.contains(i + 1), ordered[i + 1] == to, (1...1440).contains(requiredMinutes) else { return nil }
        let shift = requiredMinutes - (to.startMinute - from.minutes.upperBound)
        guard shift > 0 else { return nil }
        for (stop, start) in [(to, to.startMinute + shift), (from, from.startMinute - shift)] {
            guard !stop.locked, start >= 0, start + stop.durationMinutes <= 1440,
                  let j = day.stops.firstIndex(of: stop) else { continue }
            var plan = trip.plan
            plan.days[d].stops[j].time = TripStop.clock(start)
            guard plan.days[d].ordered.map(\.id) == ordered.map(\.id),
                  (try? plan.validate(preserving: trip.plan)) != nil else { continue }
            return TripProposal(tripId: trip.id, baseVersion: trip.version, summary: summary, plan: plan)
        }
        return nil
    }
}
