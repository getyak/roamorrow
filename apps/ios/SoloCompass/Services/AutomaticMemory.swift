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
        return Self(points: Int(sqlite3_column_int64(statement, 0)), visits: Int(sqlite3_column_int64(statement, 1)),
                    photos: Int(sqlite3_column_int64(statement, 2)))
    }
}

/// A passive recording never owns a timer. Visits and significant changes remain
/// registered in the quiet state. Explicit journeys retain the higher sampling rate.
struct PassiveSampling {
    private(set) var resting = false
    private var anchor: CLLocation?
    private var latest: Date?

    mutating func observe(_ fix: CLLocation) {
        guard (0...100).contains(fix.horizontalAccuracy), CLLocationCoordinate2DIsValid(fix.coordinate),
              fix.timestamp > (latest ?? .distantPast) else { return }
        latest = fix.timestamp
        guard let anchor else { self.anchor = fix; return }
        let moving = (fix.speed >= 1 && fix.speedAccuracy >= 0 && fix.speedAccuracy < fix.speed)
        let displacement = fix.distance(from: anchor)
        if moving || displacement > max(32, fix.horizontalAccuracy + anchor.horizontalAccuracy) {
            resting = false
            self.anchor = fix
        } else if fix.timestamp.timeIntervalSince(anchor.timestamp) >= 150 {
            resting = true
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
