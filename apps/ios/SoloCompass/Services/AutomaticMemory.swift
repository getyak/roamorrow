import CoreLocation
import Foundation
import SQLite3

/// Persist the day's chapters with each journal write, even on a short location wake.
/// UTC quarter-hours let local midnights (including half-hour and 45-minute zones)
/// move without re-writing the journal. No coordinates or photos are duplicated.
struct AutomaticMemory: Equatable, Sendable {
    var points = 0
    var visits = 0
    var photos = 0
    var isEmpty: Bool { points + visits + photos == 0 }

    static let schema = """
        CREATE TABLE IF NOT EXISTS memory_chapters(
            period INTEGER PRIMARY KEY, points INTEGER, visits INTEGER, photos INTEGER);
        CREATE TRIGGER IF NOT EXISTS memory_add AFTER INSERT ON entries WHEN NEW.deleted=0
            BEGIN \(add) END;
        CREATE TRIGGER IF NOT EXISTS memory_remove AFTER DELETE ON entries WHEN OLD.deleted=0
            BEGIN \(remove) END;
        CREATE TRIGGER IF NOT EXISTS memory_change AFTER UPDATE OF at,deleted,kind ON entries
            WHEN NEW.at!=OLD.at OR NEW.deleted!=OLD.deleted OR NEW.kind!=OLD.kind
            BEGIN \(remove) \(add) END;
        """

    // Run once, in the same transaction as installing the triggers.
    static let bootstrap = """
        INSERT INTO memory_chapters
        SELECT at/900000, sum(kind='point'), sum(kind='visit'), sum(kind='photo')
        FROM entries WHERE deleted=0 GROUP BY at/900000;
        """
    static let reset = """
        DROP TRIGGER IF EXISTS memory_add;
        DROP TRIGGER IF EXISTS memory_remove;
        DROP TRIGGER IF EXISTS memory_change;
        DELETE FROM memory_chapters;
        """

    private static let add = """
        INSERT INTO memory_chapters
        SELECT NEW.at/900000, NEW.kind='point', NEW.kind='visit', NEW.kind='photo' WHERE NEW.deleted=0
        ON CONFLICT(period) DO UPDATE SET points=points+excluded.points,
            visits=visits+excluded.visits, photos=photos+excluded.photos;
        """
    private static let remove = """
        UPDATE memory_chapters SET points=points-(OLD.kind='point'), visits=visits-(OLD.kind='visit'),
            photos=photos-(OLD.kind='photo') WHERE period=OLD.at/900000 AND OLD.deleted=0;
        DELETE FROM memory_chapters WHERE period=OLD.at/900000 AND points+visits+photos=0;
        """

    static func latest(_ db: OpaquePointer, before boundary: Date) throws -> Date? {
        var statement: OpaquePointer?
        let sql = "SELECT max(period) FROM memory_chapters WHERE period < ?"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, FootprintEntry.timestamp(boundary) / 900000)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 0)) * 900)
    }

    static func read(_ db: OpaquePointer, day: DateInterval) throws -> Self {
        var statement: OpaquePointer?
        let sql = """
            SELECT sum(points),sum(visits),sum(photos) FROM memory_chapters
            WHERE period>=? AND period<?
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, FootprintEntry.timestamp(day.start) / 900000)
        sqlite3_bind_int64(statement, 2, FootprintEntry.timestamp(day.end) / 900000)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
        return Self(
            points: Int(sqlite3_column_int64(statement, 0)), visits: Int(sqlite3_column_int64(statement, 1)),
            photos: Int(sqlite3_column_int64(statement, 2)))
    }
}

/// A passive recording never owns a timer. Visits and significant changes remain
/// registered in the quiet state. Explicit journeys retain the higher sampling rate.
struct PassiveSampling {
    private(set) var resting = false
    private var anchor: CLLocation?
    private var latest: Date?
    private(set) var movingFilter = 18.0

    func distanceFilter(lowPower: Bool) -> Double {
        if resting { return 55 }
        return lowPower ? 32 : movingFilter
    }

    static func reliableMovement(_ fix: CLLocation) -> Bool {
        fix.speed >= 1 && fix.speedAccuracy >= 0 && fix.speedAccuracy < min(fix.speed, 4)
    }

    static func permits(foreground: Bool, journey: Bool, background: Bool, permission: CLAuthorizationStatus) -> Bool {
        if foreground || journey { return permission == .authorizedAlways || permission == .authorizedWhenInUse }
        return background && permission == .authorizedAlways
    }

    mutating func observe(_ fix: CLLocation) {
        // A cell change may be the only signal after iOS pauses GPS. It can
        // wake fine sampling without itself becoming a point on the route.
        if resting, let anchor, fix.timestamp > (latest ?? .distantPast),
            CLLocationCoordinate2DIsValid(fix.coordinate), fix.horizontalAccuracy > 55,
            (fix.distance(from: anchor) > fix.horizontalAccuracy + anchor.horizontalAccuracy + 32 ||
                (fix.horizontalAccuracy <= 150 && Self.reliableMovement(fix)))
        {
            self = PassiveSampling()
            return
        }
        guard (0...55).contains(fix.horizontalAccuracy), CLLocationCoordinate2DIsValid(fix.coordinate),
            fix.timestamp > (latest ?? .distantPast)
        else { return }
        latest = fix.timestamp
        let moving = Self.reliableMovement(fix)
        let filter: Double = moving && fix.speed >= 7 ? 26 : moving && fix.horizontalAccuracy <= 10 ? 13 : 18
        guard let anchor else {
            movingFilter = filter
            self.anchor = fix
            return
        }
        let displacement = fix.distance(from: anchor)
        if moving || displacement > max(32, fix.horizontalAccuracy + anchor.horizontalAccuracy) {
            resting = false
            movingFilter = filter
            self.anchor = fix
        } else if fix.timestamp.timeIntervalSince(anchor.timestamp) >= 150 {
            resting = true
            movingFilter = 18
        }
    }

    static func useful(_ fix: CLLocation, after previous: CLLocation?, now: Date) -> Bool {
        guard fix.timestamp <= now, (0...55).contains(fix.horizontalAccuracy) else { return false }
        guard let previous else { return true }
        let elapsed = fix.timestamp.timeIntervalSince(previous.timestamp)
        guard elapsed > 0 else { return false }
        let moved = fix.distance(from: previous)
        let uncertainty = max(fix.horizontalAccuracy, previous.horizontalAccuracy)
        return moved >= max(12, uncertainty) || elapsed >= 300 && moved >= 8
    }
}

/// Classify only the points already accepted by passive recording. Pending
/// candidates are discarded on a capture boundary or a long silence.
struct PassiveRecognition {
    typealias Classifier = FootprintJourneyClassifier

    struct Signal {
        let mode: Classifier.Motion
        let at: Date
        func value(at date: Date) -> Classifier.Motion? {
            (0...120).contains(date.timeIntervalSince(at)) ? mode : nil
        }
    }

    struct Batch {
        let activity: FootprintActivity
        let ids: [UUID]
        let from: Date
    }

    private var classifier = Classifier()
    private var pending: [(date: Date, id: UUID)] = []
    private var segment: UUID?
    private var last: Date?
    private var confirmed: Classifier.State?

    mutating func observe(_ sample: Classifier.Sample, id: UUID, segment: UUID) -> Batch? {
        guard sample.hasValidFix else { return nil }
        if self.segment != segment || last.map({ sample.at.timeIntervalSince($0) > 90 }) == true {
            self = Self()
            self.segment = segment
        }
        guard last.map({ $0 < sample.at }) ?? true else { return nil }
        last = sample.at
        pending.append((sample.at, id))
        if pending.count > 12 { pending.removeFirst() }
        guard let state = classifier.observe(sample), classifier.lastObservationSupportsState,
              state.stage != .unknown else { return nil }
        // A return to a previously confirmed mode must not annotate intervening
        // unsupported samples as if they were part of that mode.
        let since = state == confirmed ? sample.at : state.startedAt
        let accepted = pending.filter { $0.date >= since }
        confirmed = state
        pending.removeAll(keepingCapacity: true)
        guard let first = accepted.first else { return nil }
        return Batch(activity: FootprintActivity(state.stage), ids: accepted.map(\.id), from: first.date)
    }
}
