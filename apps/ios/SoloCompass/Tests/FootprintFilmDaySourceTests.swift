import CoreLocation
import XCTest
@testable import SoloCompass

final class FootprintFilmDaySourceTests: XCTestCase {
    private let copy = FootprintFilmCopy(language: .zhHans, strings: [:])
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func utcDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private let baseTimestamp: Int64 = FootprintEntry.timestamp(ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!)

    private func ms(_ minutes: Double) -> Int64 { baseTimestamp + Int64(minutes * 60_000) }

    private func point(_ minutes: Double, lat: Double, lon: Double, segment: UUID,
                       id: UUID = UUID(), accuracy: Double = 5) -> FootprintEntry {
        FootprintEntry(id: id, kind: .point, at: ms(minutes), latitude: lat, longitude: lon,
                       accuracy: accuracy, segment: segment)
    }

    private func visit(_ minutes: Double, endMinutes: Double?, lat: Double, lon: Double,
                       stopIcon: FootprintStopIcon? = nil, suggested: FootprintStopIcon? = nil,
                       id: UUID = UUID()) -> FootprintEntry {
        FootprintEntry(id: id, kind: .visit, at: ms(minutes),
                       end: endMinutes.map { ms($0) }, latitude: lat, longitude: lon,
                       accuracy: 15, stopIcon: stopIcon, suggestedStopIcon: suggested)
    }

    private func coordinate(offsetX: Double, offsetY: Double, lat: Double = 31.23, lon: Double = 121.47) -> (Double, Double) {
        let earth = 6_371_008.8
        let dLat = offsetY / earth * 180 / .pi
        let dLon = offsetX / (earth * cos(lat * .pi / 180)) * 180 / .pi
        return (lat + dLat, lon + dLon)
    }

    private func buildSource(date: Date, entries: [FootprintEntry], allowed: Set<UUID>? = nil,
                             corrections: [String: FootprintActivity] = [:],
                             privacy: FootprintPostcardPrivacy? = FootprintPostcardPrivacy(places: []),
                             allowGaps: Bool = true) -> (FootprintFilmSource?, FootprintMapDay, FootprintDayStory) {
        let interval = calendar.dateInterval(of: .day, for: date)!
        let map = FootprintMapDay(entries: entries, allowedEntryIDs: allowed)
        let story = FootprintDayStory(day: map, interval: interval, corrections: corrections,
                                      allowGaps: allowGaps, venues: [], memory: nil, privacy: privacy)
        let source = FootprintFilmDaySource.build(date: date, calendar: calendar, day: map, story: story,
                                                  privacy: privacy, copy: copy)
        return (source, map, story)
    }

    func testAdapterMapsTravelVisitSampleAndOmitsPossibleStops() throws {
        let date = utcDate(2026, 12, 31)
        let dayStart = calendar.startOfDay(for: date)
        func minutes(_ hour: Int, _ minute: Int) -> Double {
            date.timeIntervalSince(dayStart) / 60 + Double(hour * 60 + minute)
        }
        let walkSegment = UUID()
        let walkStart = minutes(8, 0)
        var entries: [FootprintEntry] = []
        let lat0 = 31.23, lon0 = 121.47
        for i in 0..<21 {
            let (lat, lon) = coordinate(offsetX: Double(i) * 40, offsetY: 0, lat: lat0, lon: lon0)
            entries.append(point(walkStart + Double(i), lat: lat, lon: lon, segment: walkSegment))
        }
        let cafe = visit(minutes(9, 0), endMinutes: minutes(9, 40), lat: lat0, lon: lon0, stopIcon: .coffee)
        let suggestedVisit = visit(minutes(10, 0), endMinutes: minutes(10, 30), lat: lat0 + 0.002, lon: lon0,
                                   suggested: .coffee)
        let genericVisit = visit(minutes(11, 0), endMinutes: minutes(11, 20), lat: lat0 - 0.003, lon: lon0)
        let isolated = point(minutes(12, 0), lat: lat0 + 0.01, lon: lon0 + 0.01, segment: UUID())
        let nearby1 = point(minutes(12, 30), lat: lat0 + 0.02, lon: lon0, segment: UUID())
        let nearby2 = point(minutes(12, 31), lat: lat0 + 0.02003, lon: lon0 + 0.00003, segment: UUID())
        entries += [cafe, suggestedVisit, genericVisit, isolated, nearby1, nearby2]
        let (source, _, story) = buildSource(date: date, entries: entries)
        let sourceEvents = try XCTUnwrap(source).events
        XCTAssertEqual(sourceEvents.map(\.action), [.walk, .cafePause, .pause, .pause, .still])
        XCTAssertEqual(sourceEvents[0].knownDuration ?? 0, 1200, accuracy: 0.01)
        XCTAssertEqual(sourceEvents[0].evidence, .unknown)
        XCTAssertEqual(sourceEvents[1].knownDuration ?? 0, 2400, accuracy: 0.01)
        XCTAssertTrue(sourceEvents[1].canConfirmSip)
        XCTAssertTrue(sourceEvents[1].isCafeVisit)
        XCTAssertFalse(sourceEvents[2].canConfirmSip, "a nearby café suggestion is not a confirmed café visit")
        XCTAssertEqual(sourceEvents[2].knownDuration ?? 0, 1800, accuracy: 0.01)
        XCTAssertEqual(sourceEvents[3].knownDuration ?? 0, 1200, accuracy: 0.01)
        XCTAssertNil(sourceEvents[4].knownDuration)
        // Visits merged with nearby evidence keep their own duration; the possible stop is omitted.
        XCTAssertFalse(story.markers.filter { $0.kind == .nearby }.isEmpty)
        XCTAssertFalse(sourceEvents.contains { $0.action == .sip })
    }

    func testAdapterClipsMidnightVisitAndDSTDayBoundaries() throws {
        let date = utcDate(2026, 12, 31)
        let dayStart = calendar.startOfDay(for: date)
        let lateArrival = dayStart.addingTimeInterval(23 * 3600 + 50 * 60)
        let afterMidnight = dayStart.addingTimeInterval(24 * 3600 + 20 * 60)
        let visitEntry = FootprintEntry(kind: .visit, at: FootprintEntry.timestamp(lateArrival),
                                        end: FootprintEntry.timestamp(afterMidnight),
                                        latitude: 31.23, longitude: 121.47, accuracy: 15)
        let (source, _, _) = buildSource(date: date, entries: [visitEntry])
        let events = try XCTUnwrap(source).events
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].knownDuration ?? 0, 600, accuracy: 0.01, "only the part inside the local day counts")
        let plan = try XCTUnwrap(FootprintFilmPlanner.build(source: try XCTUnwrap(source),
                                                           draft: FootprintFilmDraftState(), requestedRoute: false))
        XCTAssertEqual(plan.plan.summary.totalSeconds ?? 0, 600, accuracy: 0.01)
        XCTAssertEqual(plan.plan.summary.text, "1 个片段 · 10 分钟")

        // DST fall-back day has 25 hours in America/Los_Angeles.
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let dstDate = pacific.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let interval = try XCTUnwrap(pacific.dateInterval(of: .day, for: dstDate))
        XCTAssertEqual(interval.duration, 25 * 3600, accuracy: 0.5)
        let pointTime = dstDate.addingTimeInterval(30 * 60)
        let segment = UUID()
        func localEntry(_ offset: TimeInterval, index: Int) -> FootprintEntry {
            FootprintEntry(kind: .point, at: FootprintEntry.timestamp(pointTime.addingTimeInterval(offset)),
                           latitude: 37.77 + Double(index) * 0.0001, longitude: -122.42, accuracy: 5,
                           segment: segment)
        }
        let entries = (0..<11).map { localEntry(Double($0) * 60, index: $0) }
        let map = FootprintMapDay(entries: entries)
        let story = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true,
                                      venues: [], memory: nil, privacy: FootprintPostcardPrivacy(places: []))
        let dstSource = try XCTUnwrap(FootprintFilmDaySource.build(date: dstDate, calendar: pacific, day: map,
                                                                   story: story, privacy: FootprintPostcardPrivacy(places: []),
                                                                   copy: copy))
        XCTAssertEqual(dstSource.events.count, 1)
        XCTAssertEqual(dstSource.events[0].knownDuration ?? 0, 600, accuracy: 0.01)
    }

    func testAdapterRespectsPrivacyExclusionsAndCutsRouteAroundPrivatePlace() throws {
        let date = utcDate(2026, 12, 31)
        let dayStart = calendar.startOfDay(for: date)
        let baseMinutes = date.timeIntervalSince(dayStart) / 60 + 8 * 60
        let segment = UUID()
        let lat0 = 31.23, lon0 = 121.47
        var entries: [FootprintEntry] = []
        for i in 0..<81 {
            let offsetX = Double(i - 40) * 20 // -800m ... +800m
            let (lat, lon) = coordinate(offsetX: offsetX, offsetY: 0, lat: lat0, lon: lon0)
            entries.append(point(baseMinutes + Double(i) * 0.25, lat: lat, lon: lon, segment: segment))
        }
        let privateVisit = visit(baseMinutes + 30, endMinutes: baseMinutes + 50, lat: lat0, lon: lon0,
                                 stopIcon: .coffee)
        let ordinaryVisit = visit(baseMinutes + 60, endMinutes: baseMinutes + 70,
                                  lat: lat0 + 0.02, lon: lon0)
        entries += [privateVisit, ordinaryVisit]
        let privacy = FootprintPostcardPrivacy(places: [
            .init(id: privateVisit.id, coordinate: CLLocationCoordinate2D(latitude: lat0, longitude: lon0))!
        ])
        let (sourceOptional, _, _) = buildSource(date: date, entries: entries, privacy: privacy)
        let source = try XCTUnwrap(sourceOptional)
        XCTAssertFalse(source.events.contains { $0.token.contains(privateVisit.id.uuidString) })
        XCTAssertTrue(source.events.contains { $0.token.contains(ordinaryVisit.id.uuidString) })
        XCTAssertEqual(source.events.filter { $0.isVisit }.count, 1)
        let geometry = try XCTUnwrap(source.routeSource.geometry(hiddenVisits: [], hiddenIntervals: []))
        // The route is split around the private place (no edge may enter the 180m circle).
        XCTAssertGreaterThanOrEqual(geometry.runs.count, 2)
        for run in geometry.runs {
            for (a, b) in zip(run.points, run.points.dropFirst()) {
                let dx = b.x - a.x, dy = b.y - a.y
                let len = dx * dx + dy * dy
                let t = len > 0 ? min(1, max(0, ((0 - a.x) * dx + (0 - a.y) * dy) / len)) : 0
                let distance = hypot(0 - (a.x + t * dx), 0 - (a.y + t * dy))
                XCTAssertGreaterThan(distance, 179.9)
            }
        }
        // Route endpoints are trimmed too.
        let first = geometry.runs.first!.points.first!
        let last = geometry.runs.last!.points.last!
        XCTAssertGreaterThan(abs(first.x), 179)
        XCTAssertGreaterThan(abs(last.x), 179)
    }

    func testLimitedScopeNeverRestoresUnselectedHalf() throws {
        let date = utcDate(2026, 12, 31)
        let dayStart = calendar.startOfDay(for: date)
        let baseMinutes = date.timeIntervalSince(dayStart) / 60 + 8 * 60
        let lat0 = 31.23, lon0 = 121.47
        let firstHalf = UUID(), secondHalf = UUID()
        var all: [FootprintEntry] = []
        var selected = Set<UUID>()
        for i in 0..<11 {
            let (lat, lon) = coordinate(offsetX: Double(i) * 20, offsetY: 0, lat: lat0, lon: lon0)
            let entry = point(baseMinutes + Double(i), lat: lat, lon: lon, segment: firstHalf)
            all.append(entry)
        }
        for i in 0..<11 {
            let (lat, lon) = coordinate(offsetX: 500 + Double(i) * 60, offsetY: 0, lat: lat0, lon: lon0)
            let entry = point(baseMinutes + 30 + Double(i), lat: lat, lon: lon, segment: secondHalf)
            all.append(entry)
            selected.insert(entry.id)
        }
        let secondOnly = Set(selected)
        let (scopedSource, scopedMap, scopedStory) = buildSource(date: date, entries: all, allowed: secondOnly)
        let (fullSource, _, _) = buildSource(date: date, entries: all)
        XCTAssertNotEqual(try XCTUnwrap(scopedSource).events.first?.token, try XCTUnwrap(fullSource).events.first?.token)
        let scopedEvents = try XCTUnwrap(scopedSource).events
        XCTAssertEqual(scopedEvents.count, 1)
        XCTAssertEqual(scopedEvents[0].knownDuration ?? 0, 600, accuracy: 0.01)
        let scopedGeometry = try XCTUnwrap(scopedSource?.routeSource.geometry(hiddenVisits: [], hiddenIntervals: []))
        let latestScopedAt = scopedGeometry.runs.flatMap { run in
            [run.points.first?.x ?? 0, run.points.last?.x ?? 0]
        }.max() ?? 0
        XCTAssertGreaterThan(latestScopedAt, 300, "only the second half's route survives")
        XCTAssertEqual(scopedMap.entries.filter { $0.kind == .point }.count, 11)
        XCTAssertTrue(scopedStory.moments.allSatisfy { moment in
            if case .travel = moment.kind {
                return moment.start >= all[11].date.addingTimeInterval(-1)
            }
            return true
        })
        // Endpoint redaction covers the raw scope endpoints without reviving the first half.
        XCTAssertFalse(scopedSource?.routeSource.privacyReady == false)
    }

    func testTwoCityGapIsCutAndNeverConnected() throws {
        let date = utcDate(2026, 12, 31)
        let dayStart = calendar.startOfDay(for: date)
        let baseMinutes = date.timeIntervalSince(dayStart) / 60
        func makeSegment(cityLat: Double, cityLon: Double, startMinute: Double, segment: UUID) -> [FootprintEntry] {
            (0..<11).map { i in
                let (lat, lon) = coordinate(offsetX: Double(i) * 60, offsetY: 0, lat: cityLat, lon: cityLon)
                return point(baseMinutes + startMinute + Double(i), lat: lat, lon: lon, segment: segment)
            }
        }
        let first = makeSegment(cityLat: 31.23, cityLon: 121.47, startMinute: 8 * 60, segment: UUID())
        let second = makeSegment(cityLat: 35.68, cityLon: 139.75, startMinute: 12 * 60, segment: UUID())
        let (sourceOptional, _, story) = buildSource(date: date, entries: first + second)
        let source = try XCTUnwrap(sourceOptional)
        XCTAssertEqual(source.events.count, 2)
        XCTAssertTrue(source.events[1].precededByGap)
        XCTAssertEqual(source.events.map(\.action), [.walk, .walk])
        XCTAssertEqual(source.events[0].knownDuration ?? 0, 600, accuracy: 0.01)
        XCTAssertEqual(source.events[1].knownDuration ?? 0, 600, accuracy: 0.01)
        let plan = try XCTUnwrap(FootprintFilmPlanner.build(source: source, draft: {
            var d = FootprintFilmDraftState(); d.includesRoute = true; return d
        }(), requestedRoute: true))
        XCTAssertEqual(plan.plan.mode, .route)
        let runs = try XCTUnwrap(plan.plan.route).runs
        XCTAssertEqual(runs.count, 2, "a capture gap between cities must stay two separate runs")
        XCTAssertEqual(plan.plan.summary.totalSeconds ?? 0, 1200, accuracy: 0.01)
        XCTAssertEqual(plan.plan.summary.text, "2 个片段 · 20 分钟")
    }

    func testPrivacyChangesBetweenTwoDaysDoNotAlterVisibleFacts() throws {
        let date = utcDate(2026, 12, 31)
        let dayStart = calendar.startOfDay(for: date)
        let baseMinutes = date.timeIntervalSince(dayStart) / 60 + 8 * 60
        let lat0 = 31.23, lon0 = 121.47
        let segment = UUID()
        var entries: [FootprintEntry] = []
        for i in 0..<21 {
            let (lat, lon) = coordinate(offsetX: Double(i) * 40, offsetY: 0, lat: lat0, lon: lon0)
            entries.append(point(baseMinutes + Double(i), lat: lat, lon: lon, segment: segment))
        }
        let visibleVisit = visit(baseMinutes + 40, endMinutes: baseMinutes + 60, lat: lat0, lon: lon0)
        let hiddenVisit = visit(baseMinutes + 70, endMinutes: baseMinutes + 90, lat: lat0 + 0.02, lon: lon0)
        let empty = FootprintPostcardPrivacy(places: [])
        let hidden = FootprintPostcardPrivacy(places: [
            .init(id: hiddenVisit.id, coordinate: CLLocationCoordinate2D(latitude: lat0 + 0.02, longitude: lon0))!
        ])
        let sourceA = try XCTUnwrap(buildSource(date: date, entries: entries + [visibleVisit], privacy: empty).0)
        let sourceB = try XCTUnwrap(buildSource(date: date, entries: entries + [visibleVisit, hiddenVisit], privacy: hidden).0)
        let planA = try XCTUnwrap(FootprintFilmPlanner.build(source: sourceA, draft: FootprintFilmDraftState(), requestedRoute: false))
        let planB = try XCTUnwrap(FootprintFilmPlanner.build(source: sourceB, draft: FootprintFilmDraftState(), requestedRoute: false))
        XCTAssertEqual(sourceA.events.map(\.action), [.walk, .pause])
        XCTAssertEqual(sourceB.events.map(\.action), [.walk, .pause])
        XCTAssertEqual(planA.plan, planB.plan)
        XCTAssertEqual(planA.plan.summary.totalSeconds ?? 0, 2400, accuracy: 0.01)
    }

    func testResolveTravelEvidenceRules() {
        let walk = FootprintFilmDaySource.resolveTravel(activity: .walking, observed: false, corrected: false)
        XCTAssertEqual(walk?.action, .walk)
        XCTAssertEqual(walk?.evidence, .unknown)
        let slow = FootprintFilmDaySource.resolveTravel(activity: .stroll, observed: false, corrected: false)
        XCTAssertEqual(slow?.action, .walk, "slow movement alone cannot claim a stroll")
        let fast = FootprintFilmDaySource.resolveTravel(activity: .transit, observed: false, corrected: false)
        XCTAssertEqual(fast?.action, .trace, "speed alone cannot claim a vehicle")
        let run = FootprintFilmDaySource.resolveTravel(activity: .running, observed: true, corrected: false)
        XCTAssertEqual(run?.action, .run)
        XCTAssertEqual(run?.evidence, .observed)
        let stroll = FootprintFilmDaySource.resolveTravel(activity: .stroll, observed: false, corrected: true)
        XCTAssertEqual(stroll?.action, .stroll)
        XCTAssertEqual(stroll?.evidence, .confirmed)
        XCTAssertEqual(FootprintFilmDaySource.resolveTravel(activity: .cycling, observed: true, corrected: false)?.action, .cycle)
        XCTAssertEqual(FootprintFilmDaySource.resolveTravel(activity: .hiking, observed: true, corrected: false)?.action, .hike)
        XCTAssertEqual(FootprintFilmDaySource.resolveTravel(activity: .movement, observed: false, corrected: false)?.action, .trace)
    }

    func testMissingPrivacyReturnsNilAndEmptyDayHasNoPlan() throws {
        let date = utcDate(2026, 12, 31)
        let map = FootprintMapDay(entries: [])
        let interval = calendar.dateInterval(of: .day, for: date)!
        let story = FootprintDayStory(day: map, interval: interval, corrections: [:], allowGaps: true,
                                      venues: [], memory: nil, privacy: nil)
        XCTAssertNil(FootprintFilmDaySource.build(date: date, calendar: calendar, day: map, story: story,
                                                  privacy: nil, copy: copy))
        let source = try XCTUnwrap(FootprintFilmDaySource.build(date: date, calendar: calendar, day: map,
                                                                story: story, privacy: FootprintPostcardPrivacy(places: []),
                                                                copy: copy))
        XCTAssertTrue(source.events.isEmpty)
        XCTAssertNil(FootprintFilmPlanner.build(source: source, draft: FootprintFilmDraftState(), requestedRoute: false))
    }
}
