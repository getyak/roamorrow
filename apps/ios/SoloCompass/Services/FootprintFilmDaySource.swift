import CoreLocation
import Foundation

/// Builds the film source strictly from the already-scoped day snapshot and
/// the privacy snapshot. It never touches the recorder or a full-day cache.
enum FootprintFilmDaySource {
    static let exclusionRadius: Double = 180

    static func build(date: Date, calendar: Calendar = .current, day: FootprintMapDay,
                      story: FootprintDayStory, privacy: FootprintPostcardPrivacy?,
                      copy: FootprintFilmCopy) -> FootprintFilmSource? {
        guard let privacy, let interval = calendar.dateInterval(of: .day, for: date) else { return nil }
        let moments = story.moments.sorted { $0.start < $1.start }
        var events: [FootprintFilmRawEvent] = []
        var precededByGap = false
        for (index, moment) in moments.enumerated() {
            switch moment.kind {
            case .gap:
                precededByGap = true
                continue
            case .nearby:
                // A possible stop inferred from nearby fixes never becomes a visit.
                continue
            case .sample:
                let start = max(moment.start, interval.start)
                guard start < interval.end else { continue }
                let coordinate = FootprintFilmCoordinate(latitude: moment.location.latitude,
                                                         longitude: moment.location.longitude)
                events.append(FootprintFilmRawEvent(
                    token: token(index: index, anchor: moment.anchor), action: .still,
                    evidence: .unknown, knownDuration: nil, interval: nil,
                    coordinate: coordinate.isValid ? coordinate : nil,
                    isVisit: false, isCafeVisit: false, precededByGap: precededByGap))
                precededByGap = false
            case .visit:
                guard let visit = moment.visit, !moment.uncertain else { continue }
                guard let coordinate = visit.coordinate else { continue }
                guard !privacy.shareableEntries([visit]).isEmpty else { continue }
                let isCafe = visit.stopIcon == .coffee
                let duration: TimeInterval?
                let eventInterval: DateInterval?
                if visit.end != nil, let end = moment.end, end > moment.start {
                    duration = end.timeIntervalSince(moment.start)
                    eventInterval = DateInterval(start: moment.start, end: end)
                } else {
                    duration = nil
                    eventInterval = nil
                }
                let facts = FootprintFilmEvidenceFacts(kind: "visit", category: isCafe ? "cafe" : nil)
                guard case .action(let action) = FootprintFilmEvidenceResolver.resolve(facts) else { continue }
                events.append(FootprintFilmRawEvent(
                    token: token(index: index, anchor: moment.anchor), action: action,
                    canConfirmSip: isCafe, evidence: .observed, knownDuration: duration,
                    interval: eventInterval,
                    coordinate: FootprintFilmCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude),
                    isVisit: true, isCafeVisit: isCafe, precededByGap: precededByGap))
                precededByGap = false
            case .travel(let activity):
                guard let end = moment.end, end > moment.start else { continue }
                let start = max(moment.start, interval.start)
                let finish = min(end, interval.end)
                guard finish > start else { continue }
                let resolved = resolveTravel(activity: activity, observed: moment.observed, corrected: moment.corrected)
                guard let resolved else { continue }
                events.append(FootprintFilmRawEvent(
                    token: token(index: index, anchor: moment.anchor), action: resolved.action,
                    canConfirmSip: false, evidence: resolved.evidence,
                    knownDuration: finish.timeIntervalSince(start),
                    interval: DateInterval(start: start, end: finish),
                    coordinate: nil, isVisit: false, isCafeVisit: false,
                    precededByGap: precededByGap))
                precededByGap = false
            }
        }
        let route = routeSource(day: day, story: story, privacy: privacy) ?? .unavailable
        return FootprintFilmSource(events: events, routeSource: route, copy: copy)
    }

    private static func token(index: Int, anchor: UUID) -> String {
        "moment-\(index)-\(anchor.uuidString)"
    }

    /// Observed or user-corrected activities keep their meaning. A speed-only
    /// estimate may suggest walking but never a purpose or a specific vehicle.
    static func resolveTravel(activity: FootprintActivity, observed: Bool, corrected: Bool)
        -> (action: FootprintFilmAction, evidence: FootprintFilmEvidence)? {
        if corrected || observed {
            let action: FootprintFilmAction
            switch activity {
            case .walking: action = .walk
            case .stroll, .park: action = .stroll
            case .running: action = .run
            case .hiking: action = .hike
            case .cycling: action = .cycle
            case .transit: action = .transit
            case .boat: action = .boat
            case .flight: action = .flight
            case .movement: action = .trace
            case .cafe: action = .cafePause
            case .stop: action = .pause
            }
            return (action, corrected ? .confirmed : .observed)
        }
        switch activity {
        case .walking, .stroll, .park:
            return (.walk, .unknown)
        default:
            return (.trace, .unknown)
        }
    }

    static func routeSource(day: FootprintMapDay, story: FootprintDayStory,
                            privacy: FootprintPostcardPrivacy) -> FootprintFilmRouteSource? {
        let origin: FootprintFilmCoordinate? = day.entries.compactMap { entry -> FootprintFilmCoordinate? in
            guard entry.kind == .point, let coordinate = entry.coordinate else { return nil }
            let value = FootprintFilmCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
            return value.isValid ? value : nil
        }.first ?? day.stops.compactMap { stop -> FootprintFilmCoordinate? in
            guard let coordinate = stop.coordinate else { return nil }
            let value = FootprintFilmCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
            return value.isValid ? value : nil
        }.first
        guard let origin, let projection = FootprintFilmLocalProjection.make(origin: origin) else {
            // No usable local projection (or polar latitudes): keep facts, offer
            // no route rather than risking a distorted shape.
            return FootprintFilmRouteSource(projection: nil, segments: [], baseExclusions: [], privacyReady: true)
        }
        func local(_ coordinate: CLLocationCoordinate2D) -> FootprintFilmPoint? {
            projection.point(FootprintFilmCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude))
        }
        var segments: [FootprintFilmRouteSegment] = []
        for segment in day.recordedSegments where segment.count > 1 {
            var samples: [FootprintFilmRouteSample] = []
            for entry in segment {
                guard entry.kind == .point, let coordinate = entry.coordinate,
                      let point = local(coordinate) else {
                    if samples.count > 1 { segments.append(FootprintFilmRouteSegment(samples: samples)) }
                    samples = []
                    continue
                }
                samples.append(FootprintFilmRouteSample(x: point.x, y: point.y, at: entry.at))
            }
            if samples.count > 1 { segments.append(FootprintFilmRouteSegment(samples: samples)) }
        }
        var exclusions: [FootprintFilmRouteExclusion] = []
        var privacyReady = true
        func addExclusion(_ coordinate: CLLocationCoordinate2D) {
            guard let point = local(coordinate) else {
                privacyReady = false
                return
            }
            exclusions.append(FootprintFilmRouteExclusion(x: point.x, y: point.y, radius: exclusionRadius))
        }
        for place in privacy.places { addExclusion(place.coordinate) }
        for coordinate in day.postcardRedactions { addExclusion(coordinate) }
        // Stops hidden by privacy (or near a private place) also cut the route.
        let hiddenStops = day.stops.filter { privacy.shareableEntries([$0]).isEmpty }
        for stop in hiddenStops {
            if let coordinate = stop.coordinate { addExclusion(coordinate) }
        }
        // Any story visit omitted by privacy adds the same protection.
        for moment in story.moments where moment.kind == .visit {
            guard let visit = moment.visit, let coordinate = visit.coordinate else { continue }
            if privacy.shareableEntries([visit]).isEmpty { addExclusion(coordinate) }
        }
        return FootprintFilmRouteSource(projection: projection, segments: segments,
                                        baseExclusions: exclusions, privacyReady: privacyReady)
    }
}
