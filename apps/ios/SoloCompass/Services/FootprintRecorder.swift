import CoreFoundation
import CoreLocation
import CoreMotion
import CryptoKit
import Observation
import Photos
import SQLite3
import UIKit

private struct FootprintVisitObservation: Sendable {
    var coordinate: CLLocationCoordinate2D
    var arrivalDate: Date
    var departureDate: Date
    var horizontalAccuracy: Double
}

struct FootprintCaptureScope {
    let id = UUID()
    let since: Date

    func accepts(_ source: UUID, at timestamp: Date) -> Bool {
        id == source && timestamp >= since
    }

    static func trackWindowStart(background: Bool, previousAlwaysStart: Date?, now: Date) -> Date {
        background ? previousAlwaysStart ?? now : now
    }

    func acceptsTrack(_ source: UUID, sample: CLLocation, since activation: Date, now: Date) -> Bool {
        accepts(source, at: sample.timestamp)
            && sample.timestamp >= activation
            && sample.timestamp.timeIntervalSince(now) < 10 * 60
            && (0...100).contains(sample.horizontalAccuracy)
            && CLLocationCoordinate2DIsValid(sample.coordinate)
    }
}

private final class FootprintLocationCallbacks: NSObject, CLLocationManagerDelegate {
    let authorizationChanged: () -> Void
    let updatesPaused: (Date) -> Void
    let locationsReceived: ([CLLocation]) -> Void
    let visitReceived: (FootprintVisitObservation) -> Void

    init(authorizationChanged: @escaping () -> Void, updatesPaused: @escaping (Date) -> Void,
         locationsReceived: @escaping ([CLLocation]) -> Void, visitReceived: @escaping (FootprintVisitObservation) -> Void) {
        self.authorizationChanged = authorizationChanged
        self.updatesPaused = updatesPaused
        self.locationsReceived = locationsReceived
        self.visitReceived = visitReceived
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationChanged()
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        updatesPaused(Date())
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        locationsReceived(locations)
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        visitReceived(FootprintVisitObservation(coordinate: visit.coordinate, arrivalDate: visit.arrivalDate,
                                               departureDate: visit.departureDate,
                                               horizontalAccuracy: visit.horizontalAccuracy))
    }
}

struct FootprintEntry: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var kind: Kind
    var at: Int64
    var end: Int64?
    var latitude: Double?
    var longitude: Double?
    var accuracy: Double?
    var label: String?
    var segment: UUID?
    var preview: Data?
    var deleted: Bool?
    /// Explicit removal survives photo-library rescans on every device.
    /// Older and automatic tombstones omit this and remain reversible.
    var manualRemoval: Bool?
    var version: Int64 = FootprintEntry.timestamp(Date())
    var city: String?
    var district: String?
    var confirmedPurpose: VisitPurpose?
    /// Device-only activity estimate. Never included in the synced entry.
    var journeyActivity: FootprintActivity? = nil
    var stopIcon: FootprintStopIcon? = nil
    var suggestedStopIcon: FootprintStopIcon? = nil
    // Render-only, excluded from CodingKeys and all synced entries.
    var nightStay: FootprintNightStay? = nil
    var localPlaceID: UUID? = nil

    private enum CodingKeys: String, CodingKey {
        case id, kind, at, end, latitude, longitude, accuracy, label, segment, preview, deleted, manualRemoval, version, city, district, confirmedPurpose
    }

    enum Kind: String, Codable { case point, visit, photo }

    static func timestamp(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    static func startsNewSegment(elapsed: TimeInterval, distance: CLLocationDistance) -> Bool {
        elapsed > 10 * 60 || (elapsed > 0 && distance / elapsed > 175)
    }
    func distance(to other: FootprintEntry) -> CLLocationDistance? {
        guard let start = coordinate, let finish = other.coordinate else { return nil }
        let from = CLLocation(latitude: start.latitude, longitude: start.longitude)
        let to = CLLocation(latitude: finish.latitude, longitude: finish.longitude)
        return from.distance(from: to)
    }

    /// A long wait alone need not mean travel. Require displacement beyond both error circles.
    func hasObservationGap(from previous: FootprintEntry, distance: CLLocationDistance) -> Bool {
        date.timeIntervalSince(previous.date) > 180 &&
            distance > max(120, 2 * ((previous.accuracy ?? 55) + (accuracy ?? 55)))
    }

    func breaksRoute(from previous: FootprintEntry) -> Bool {
        guard deleted != true, previous.deleted != true, segment == previous.segment, let distance = distance(to: previous) else { return true }
        let elapsed = date.timeIntervalSince(previous.date)
        if journeyActivity == .flight, previous.journeyActivity == .flight,
           (1...180).contains(elapsed), distance / elapsed <= 350 { return false }
        return elapsed < 0 || (elapsed == 0 && distance > 0) ||
            hasObservationGap(from: previous, distance: distance) ||
            Self.startsNewSegment(elapsed: elapsed, distance: distance)
    }

    var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }
    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite else { return nil }
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
    }
    var displayedMinutes: Int? {
        guard let end else { return nil }
        let (duration, overflow) = end.subtractingReportingOverflow(at)
        guard !overflow, duration >= 600_000 else { return nil }
        return Int(duration / 60_000)
    }

    mutating func removePhoto() {
        latitude = nil
        longitude = nil
        preview = nil
        deleted = true
        version = max(version + 1, Self.timestamp(Date()))
    }
}

struct FootprintReceiptDay: Equatable {
    let date: String
    let timeZone: String
    let window: Range<Int64>

    static func yesterday(now: Date, timeZone: TimeZone) -> Self? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let today = calendar.startOfDay(for: now)
        guard let previous = calendar.date(byAdding: .day, value: -1, to: today),
              let interval = calendar.dateInterval(of: .day, for: previous), interval.end == today else { return nil }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return Self(date: formatter.string(from: interval.start), timeZone: timeZone.identifier,
                    window: FootprintEntry.timestamp(interval.start)..<FootprintEntry.timestamp(interval.end))
    }
}

struct FootprintPlaceCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let address: String?
    let distance: CLLocationDistance
    var isCafe = false
    var latitude: Double?
    var longitude: Double?
    var icon: FootprintStopIcon? = nil

    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return .init(latitude: latitude, longitude: longitude)
    }
}

extension FootprintEntry {
    var placeSearchRadius: CLLocationDistance? {
        guard kind == .visit, displayedMinutes != nil, coordinate != nil,
              let accuracy, accuracy > 0, accuracy <= 100 else { return nil }
        return min(150, max(60, accuracy + 40))
    }

    func placeCandidates(from experiences: [Experience], previouslyNamed: [FootprintEntry]) -> [FootprintPlaceCandidate] {
        guard let radius = placeSearchRadius, let coordinate, let minutes = displayedMinutes else { return [] }
        let center = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let namedPlaces = previouslyNamed.compactMap { visit -> (String, CLLocation)? in
            guard visit.kind == .visit, visit.id != id, visit.at < at, let label = visit.label,
                  let coordinate = visit.coordinate, let accuracy = visit.accuracy,
                  accuracy > 0, accuracy <= 100 else { return nil }
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            return center.distance(from: location) <= radius ? (label, location) : nil
        }
        let ranked = experiences.compactMap { experience -> (FootprintPlaceCandidate, Double)? in
            let name = experience.shortName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard experience.status != .retired, !name.isEmpty, let coordinate = experience.coordinate,
                  CLLocationCoordinate2DIsValid(coordinate) else { return nil }
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let distance = center.distance(from: location)
            guard distance <= radius else { return nil }
            let duration = experience.durationMinutes
            let durationGap = max(0, Double(duration.min) - Double(minutes), Double(minutes) - Double(duration.max))
            let dwellPenalty = duration.min > 0 && duration.max >= duration.min ? min(1, durationGap / 60) * 0.2 : 0
            let seen = namedPlaces.contains { label, previous in
                label.localizedCaseInsensitiveCompare(name) == .orderedSame && previous.distance(from: location) <= 35
            }
            let candidate = FootprintPlaceCandidate(id: experience.id, name: name,
                                                    address: experience.location.addressHint, distance: distance,
                                                    isCafe: experience.category == .coffee, latitude: coordinate.latitude,
                                                    longitude: coordinate.longitude,
                                                    icon: FootprintStopIcon.forCategory(experience.category))
            return (candidate, distance / radius + dwellPenalty - (seen ? 0.3 : 0))
        }
        let sorted = ranked.sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0.id < rhs.0.id : lhs.1 < rhs.1
        }
        return sorted.prefix(3).map { $0.0 }
    }

    static func refinementWindow(arrival: Int64, departure: Int64) -> Range<Int64>? {
        let (duration, overflow) = departure.subtractingReportingOverflow(arrival)
        guard !overflow, duration >= 600_000 else { return nil }
        let middle = arrival + duration / 2
        let radius = min(450_000, duration / 2 - 120_000)
        return (middle - radius)..<(middle + radius)
    }

    /// A completed visit can use a tightly clustered set of existing track points.
    /// Keep the operating system's arrival and departure and prefer its fix when
    /// the track does not establish a more precise center.
    static func refineVisit(at coordinate: CLLocationCoordinate2D, accuracy: CLLocationAccuracy,
                            arrival: Int64, departure: Int64, points: [FootprintEntry])
        -> (coordinate: CLLocationCoordinate2D, accuracy: CLLocationAccuracy)? {
        guard accuracy > 0, accuracy <= 250,
              let window = refinementWindow(arrival: arrival, departure: departure) else { return nil }
        let center = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let nearby = points.compactMap { point -> (at: Int64, location: CLLocation, accuracy: Double)? in
            guard point.kind == .point, window.contains(point.at),
                  let accuracy = point.accuracy, accuracy > 0, accuracy <= 35,
                  let coordinate = point.coordinate else { return nil }
            return (point.at, CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), accuracy)
        }
        guard nearby.count >= 3, let first = nearby.map({ $0.at }).min(), let last = nearby.map({ $0.at }).max(),
              last - first >= 120_000,
              nearby.allSatisfy({ $0.location.distance(from: center) <= min(125, max(35, accuracy)) }) else { return nil }

        var weightSum = 0.0
        var latitudeSum = 0.0
        var longitudeDeltaSum = 0.0
        for sample in nearby {
            let accuracy = max(8, sample.accuracy)
            let weight = 1 / (accuracy * accuracy)
            weightSum += weight
            latitudeSum += sample.location.coordinate.latitude * weight
            let delta = (sample.location.coordinate.longitude - coordinate.longitude).remainder(dividingBy: 360)
            longitudeDeltaSum += delta * weight
        }
        let latitude = latitudeSum / weightSum
        let longitude = (coordinate.longitude + longitudeDeltaSum / weightSum).remainder(dividingBy: 360)
        let refined = CLLocation(latitude: latitude, longitude: longitude)
        let spread = nearby.map { $0.location.distance(from: refined) }
        guard let furthest = spread.max(), furthest <= 25 else { return nil }
        let envelope = max(15, zip(nearby, spread).map { sample, distance in sample.accuracy + distance }.max() ?? accuracy)
        guard envelope < accuracy else { return nil }
        return (refined.coordinate, envelope)
    }
}

// Each handle stays with its caller. Background import opens independent handles
// and SQLite WAL coordinates their transactions with the active device journal.
final class FootprintDisk {
    private let db: OpaquePointer
    let url: URL
    private static let routeClearanceKey = "routes_cleared_through_ms"

    private static let entriesSchema = """
        CREATE TABLE IF NOT EXISTS entries(id TEXT PRIMARY KEY, kind TEXT, at INTEGER,
            version INTEGER, pending INTEGER, deleted INTEGER, body BLOB);
        CREATE INDEX IF NOT EXISTS entries_date ON entries(at);
        CREATE INDEX IF NOT EXISTS entries_pending ON entries(pending, at);
        CREATE INDEX IF NOT EXISTS entries_kind ON entries(kind, deleted);
        CREATE INDEX IF NOT EXISTS entries_upload_order ON entries((kind='photo'), at, id) WHERE pending=1;
        CREATE TRIGGER IF NOT EXISTS journey_cleanup_after_delete AFTER DELETE ON entries
            BEGIN
                DELETE FROM journey_observations WHERE point_id=OLD.id;
                DELETE FROM activity_corrections WHERE anchor_id=OLD.id AND sealed=0;
            END;
        """

    private static let uploadRejected = """
        EXISTS(SELECT 1 FROM rejected_uploads r WHERE r.id=entries.id AND r.version=entries.version)
        """
    private static let rejectedPendingUploads = """
        FROM rejected_uploads r CROSS JOIN entries
        ON entries.id=r.id AND entries.version=r.version AND entries.pending=1
        """

    init(scope: String, directory: URL? = nil) throws {
        var root = try directory ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                            appropriateFor: nil, create: true).appendingPathComponent("Footprints")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var backupValues = URLResourceValues()
        backupValues.isExcludedFromBackup = true
        try root.setResourceValues(backupValues)
        var path = root.appendingPathComponent(scope + ".sqlite")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: path.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try path.setResourceValues(values)
            guard sqlite3_exec(handle, """
                PRAGMA journal_mode=WAL;
                PRAGMA busy_timeout=1000;
                CREATE TABLE IF NOT EXISTS journal_meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS remote_entries(id TEXT PRIMARY KEY);
                CREATE TABLE IF NOT EXISTS photo_import_sources(id TEXT PRIMARY KEY,source TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS photo_import_exclusions(id TEXT PRIMARY KEY);
                CREATE TABLE IF NOT EXISTS rejected_uploads(id TEXT PRIMARY KEY,version INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS postcard_private_stops(
                    id TEXT NOT NULL, latitude REAL NOT NULL, longitude REAL NOT NULL,
                    sealed INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(id,sealed));
                CREATE TABLE IF NOT EXISTS activity_corrections(
                    event_id TEXT NOT NULL, anchor_id TEXT NOT NULL, activity TEXT NOT NULL,
                    sealed INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(event_id,sealed));
                CREATE TABLE IF NOT EXISTS journey_observations(point_id TEXT PRIMARY KEY, activity TEXT NOT NULL);
                \(Self.entriesSchema)
                """, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            sqlite3_close(handle)
            throw error
        }
        db = handle
        url = path
        if try metadata("chapter_schema") == nil {
            try transaction {
                guard try metadata("chapter_schema") == nil else { return }
                try exec(AutomaticMemory.schema)
                try exec(AutomaticMemory.bootstrap)
                try setMetadata("chapter_schema", value: "1")
            }
        }
    }

    // The handle owns no references to actor-isolated Swift values.
    deinit { sqlite3_close(db) }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
            throw CocoaError(.fileReadUnknown)
        }
        return query
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    @discardableResult
    func save(_ entry: FootprintEntry, pending: Bool = true) throws -> Bool {
        let written = try write(entry, pending: pending)
        if written, entry.kind == .photo {
            let query = try prepare("DELETE FROM remote_entries WHERE id=?")
            defer { sqlite3_finalize(query) }
            sqlite3_bind_text(query, 1, entry.id.uuidString, -1, transient)
            guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
        return written
    }

    @discardableResult
    private func write(_ entry: FootprintEntry, pending: Bool) throws -> Bool {
        let data = try JSONEncoder().encode(entry)
        let q = try prepare("""
            INSERT INTO entries(id,kind,at,version,pending,deleted,body)
            SELECT ?1,?2,?3,?4,CASE WHEN ?2='photo' AND EXISTS (
                SELECT 1 FROM photo_import_sources WHERE id=?1
            ) THEN 0 ELSE ?5 END,?6,?7 WHERE (?2<>'point' OR NOT EXISTS (
                SELECT 1 FROM journal_meta WHERE key='\(Self.routeClearanceKey)' AND CAST(value AS INTEGER)>=?3
            )) AND (?2<>'photo' OR ?8=1 OR NOT EXISTS (SELECT 1 FROM photo_import_exclusions WHERE id=?1))
            ON CONFLICT(id) DO UPDATE SET at=excluded.at, version=excluded.version, pending=excluded.pending,
                deleted=excluded.deleted, body=excluded.body
            WHERE entries.kind=excluded.kind AND excluded.version>=entries.version
                AND (entries.deleted=0 OR excluded.deleted=1 OR entries.kind='photo')
            """)
        defer { sqlite3_finalize(q) }
        sqlite3_bind_text(q, 1, entry.id.uuidString, -1, transient)
        sqlite3_bind_text(q, 2, entry.kind.rawValue, -1, transient)
        sqlite3_bind_int64(q, 3, entry.at)
        sqlite3_bind_int64(q, 4, entry.version)
        sqlite3_bind_int(q, 5, pending ? 1 : 0)
        sqlite3_bind_int(q, 6, entry.deleted == true ? 1 : 0)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(q, 7, $0.baseAddress, Int32($0.count), transient) }
        sqlite3_bind_int(q, 8, entry.deleted == true && entry.manualRemoval == true ? 1 : 0)
        guard sqlite3_step(q) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        return sqlite3_changes(db) != 0
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    func savePhotos(_ entries: [FootprintEntry], pending: Bool = true, source: String = "") throws {
        try transaction {
            // Only Favorites is covered by cloud and Agent consent. Keep the original
            // source for shared assets, even when a different album is selected.
            let trackSource = try prepare("INSERT OR IGNORE INTO photo_import_sources(id,source) VALUES(?,?)")
            defer { sqlite3_finalize(trackSource) }
            for entry in entries {
                guard try save(entry, pending: pending && source.isEmpty), entry.deleted != true, !source.isEmpty else { continue }
                sqlite3_reset(trackSource)
                sqlite3_bind_text(trackSource, 1, entry.id.uuidString, -1, transient)
                sqlite3_bind_text(trackSource, 2, source, -1, transient)
                guard sqlite3_step(trackSource) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    private func excludePhotoFromImport(_ id: UUID) throws {
        let block = try prepare("INSERT OR IGNORE INTO photo_import_exclusions(id) VALUES(?)")
        defer { sqlite3_finalize(block) }
        sqlite3_bind_text(block, 1, id.uuidString, -1, transient)
        guard sqlite3_step(block) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    func removeEntries(_ ids: [UUID], kind: FootprintEntry.Kind, pending: Bool) throws -> Int {
        var removed = 0
        try transaction {
            for id in ids {
                let entry = try read("SELECT body FROM entries WHERE id=? AND kind=? AND deleted=0") { q in
                    sqlite3_bind_text(q, 1, id.uuidString, -1, transient)
                    sqlite3_bind_text(q, 2, kind.rawValue, -1, transient)
                }.first
                guard let entry else { continue }
                let nextVersion = entry.version == .max ? entry.version : entry.version + 1
                let tombstone = FootprintEntry(id: id, kind: kind, at: entry.at,
                    segment: entry.segment, deleted: true, manualRemoval: kind == .photo ? true : nil,
                    version: max(nextVersion, FootprintEntry.timestamp(Date())))
                if kind == .photo { try excludePhotoFromImport(id) }
                if try write(tombstone, pending: pending) { removed += 1 }
            }
        }
        return removed
    }

    func metadata(_ key: String) throws -> String? {
        let query = try prepare("SELECT value FROM journal_meta WHERE key=?")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, key, -1, transient)
        switch sqlite3_step(query) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            guard let value = sqlite3_column_text(query, 0) else { throw CocoaError(.fileReadCorruptFile) }
            return String(cString: value)
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    private func setMetadata(_ key: String, value: String) throws {
        let query = try prepare("INSERT OR REPLACE INTO journal_meta(key,value) VALUES(?,?)")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, key, -1, transient)
        sqlite3_bind_text(query, 2, value, -1, transient)
        guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    func activityCorrections() throws -> [String: FootprintActivity] {
        try Self.readCorrections(db)
    }

    static func activityCorrections(at url: URL) throws -> [String: FootprintActivity] {
        try reading(at: url) { try readCorrections($0) }
    }

    private static func readCorrections(_ db: OpaquePointer) throws -> [String: FootprintActivity] {
        var statement: OpaquePointer?
        let sql = "SELECT event_id, activity FROM activity_corrections WHERE sealed=0"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let query = statement else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(query) }
        var corrections: [String: FootprintActivity] = [:]
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE: return corrections
            case SQLITE_ROW:
                guard let id = sqlite3_column_text(query, 0), let value = sqlite3_column_text(query, 1) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let activity = FootprintActivity(rawValue: String(cString: value)) {
                    corrections[String(cString: id)] = activity
                }
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    func setActivityCorrection(_ activity: FootprintActivity?, eventID: String) throws {
        let anchor = eventID.hasPrefix("stop-") ? String(eventID.dropFirst(5).prefix(36)) : eventID
        guard let id = UUID(uuidString: anchor), eventID.utf8.count <= 64 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let query: OpaquePointer
        if let activity {
            query = try prepare("""
                INSERT INTO activity_corrections(event_id,anchor_id,activity)
                VALUES(?,?,?) ON CONFLICT(event_id,sealed) DO UPDATE SET activity=excluded.activity
                """)
            sqlite3_bind_text(query, 2, id.uuidString, -1, transient)
            sqlite3_bind_text(query, 3, activity.rawValue, -1, transient)
        } else {
            query = try prepare("DELETE FROM activity_corrections WHERE event_id=? AND sealed=0")
        }
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, eventID, -1, transient)
        guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    @discardableResult
    func saveJourneyEvidence(_ activity: FootprintActivity, from start: Date, through end: Date) throws -> Bool {
        let query = try prepare("""
            INSERT INTO journey_observations(point_id,activity)
            SELECT id,?1 FROM entries WHERE kind='point' AND deleted=0 AND at BETWEEN ?2 AND ?3
            AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id)
            ON CONFLICT(point_id) DO UPDATE SET activity=excluded.activity WHERE activity<>excluded.activity
            """)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, activity.rawValue, -1, transient)
        sqlite3_bind_int64(query, 2, FootprintEntry.timestamp(start))
        sqlite3_bind_int64(query, 3, FootprintEntry.timestamp(end))
        guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        return sqlite3_changes(db) > 0
    }

    /// Only annotate fixes accepted in this capture. Delayed imports, manual
    /// journey evidence and user corrections always retain their identity.
    func savePassiveEvidence(_ activity: FootprintActivity, ids: [UUID]) throws -> Bool {
        guard !ids.isEmpty, ids.count <= 12 else { return false }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let statement = try prepare("""
            INSERT OR IGNORE INTO journey_observations(point_id,activity)
            SELECT id,? FROM entries WHERE kind='point' AND deleted=0 AND id IN (\(placeholders))
            AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id)
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, activity.rawValue, -1, transient)
        for (index, id) in ids.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 2), id.uuidString, -1, transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        return sqlite3_changes(db) > 0
    }

    func streets() throws -> [FriendStreet] {
        guard let raw = try metadata("friend_streets_v1") else { return [] }
        return try JSONDecoder().decode([FriendStreet].self, from: Data(raw.utf8))
    }

    func setStreets(_ streets: [FriendStreet]) throws {
        try setMetadata("friend_streets_v1", value: String(decoding: JSONEncoder().encode(streets), as: UTF8.self))
    }

    func stopMemory() throws -> FootprintStopMemory {
        guard let raw = try metadata("stop_recognition"), !raw.isEmpty else { return .init() }
        return try JSONDecoder().decode(FootprintStopMemory.self, from: Data(raw.utf8))
    }

    func setStopMemory(_ memory: FootprintStopMemory) throws {
        try setMetadata("stop_recognition", value: String(decoding: JSONEncoder().encode(memory), as: UTF8.self))
    }

    func saveStopMemory(_ memory: FootprintStopMemory, visit: FootprintEntry?,
                        otherVisits: [FootprintEntry] = [], pending: Bool) throws {
        try transaction {
            try setStopMemory(memory)
            for entry in [visit].compactMap({ $0 }) + otherVisits {
                guard try save(entry, pending: pending) else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    func activeWalk() throws -> FootprintWalkSession? {
        guard let raw = try metadata("active_walk"), !raw.isEmpty else { return nil }
        return try JSONDecoder().decode(FootprintWalkSession.self, from: Data(raw.utf8))
    }

    func setActiveWalk(_ walk: FootprintWalkSession?) throws {
        let value = try walk.map { try String(decoding: JSONEncoder().encode($0), as: UTF8.self) } ?? ""
        try setMetadata("active_walk", value: value)
    }

    // Privacy settings live alongside the device journal, outside entries and its upload queue.
    func setPostcardProtection(_ protected: Bool, for id: UUID) throws {
        try transaction {
            if protected {
                guard let coordinate = try visit(id: id)?.coordinate else { throw CocoaError(.fileReadUnknown) }
                try insertPostcardProtection(id: id, coordinate: coordinate)
            } else {
                let query = try prepare("DELETE FROM postcard_private_stops WHERE id=? AND sealed=0")
                defer { sqlite3_finalize(query) }
                sqlite3_bind_text(query, 1, id.uuidString, -1, transient)
                guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    private func insertPostcardProtection(id: UUID, coordinate: CLLocationCoordinate2D) throws {
        let query = try prepare("INSERT OR IGNORE INTO postcard_private_stops(id,latitude,longitude) VALUES(?,?,?)")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, id.uuidString, -1, transient)
        sqlite3_bind_double(query, 2, coordinate.latitude)
        sqlite3_bind_double(query, 3, coordinate.longitude)
        guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    func postcardPrivacy() throws -> FootprintPostcardPrivacy {
        let query = try prepare("""
            SELECT protection.id, protection.latitude, protection.longitude, entries.body
            FROM postcard_private_stops AS protection
            LEFT JOIN entries ON entries.id=protection.id AND entries.kind='visit' AND entries.deleted=0
            WHERE protection.sealed=0 ORDER BY protection.id
            """)
        defer { sqlite3_finalize(query) }
        let decoder = JSONDecoder()
        var places = try stopMemory().anchors.compactMap { anchor -> FootprintPostcardPrivacy.Place? in
            guard anchor.privatePlace != nil else { return nil }
            return FootprintPostcardPrivacy.Place(id: anchor.sourceVisit, coordinate: anchor.coordinate)
        }
        while true {
            switch sqlite3_step(query) {
            case SQLITE_DONE: return FootprintPostcardPrivacy(places: places)
            case SQLITE_ROW:
                guard let rawID = sqlite3_column_text(query, 0), let id = UUID(uuidString: String(cString: rawID)),
                      sqlite3_column_type(query, 1) == SQLITE_FLOAT,
                      sqlite3_column_type(query, 2) == SQLITE_FLOAT else { throw CocoaError(.fileReadCorruptFile) }
                let stored = CLLocationCoordinate2D(latitude: sqlite3_column_double(query, 1),
                                                    longitude: sqlite3_column_double(query, 2))
                guard let place = FootprintPostcardPrivacy.Place(id: id, coordinate: stored) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                places.append(place)
                if let bytes = sqlite3_column_blob(query, 3) {
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 3)))
                    let entry = try decoder.decode(FootprintEntry.self, from: data)
                    guard entry.id == id, entry.kind == .visit else { throw CocoaError(.fileReadCorruptFile) }
                    if let current = entry.coordinate,
                       let updated = FootprintPostcardPrivacy.Place(id: id, coordinate: current), updated != place {
                        // Keep the original area even if the visit's coordinate was refined.
                        places.append(updated)
                    }
                } else if sqlite3_column_type(query, 3) != SQLITE_NULL {
                    throw CocoaError(.fileReadCorruptFile)
                }
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    func hasEntries() throws -> Bool {
        let query = try prepare("SELECT 1 FROM entries WHERE deleted=0 LIMIT 1")
        defer { sqlite3_finalize(query) }
        switch sqlite3_step(query) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    var hasPriorAccountJournal: Bool {
        guard let siblings = try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) else {
            return true
        }
        return siblings.contains { name in
            name != url.lastPathComponent && name.range(of: #"^[0-9a-f]{64}\.sqlite$"#,
                options: .regularExpression) != nil
        }
    }

    /// The guest database seals membership before the account database is opened.
    /// New guest entries created after sign-out cannot join this snapshot.
    func sealGuestJournal(for scope: String, mayClaim: Bool) throws -> Bool {
        var isOwner = false
        try transaction {
            if let owner = try metadata("guest_owner") {
                isOwner = owner == scope
                return
            }
            try setMetadata("guest_owner", value: mayClaim ? scope : "")
            guard mayClaim else { return }
            if let streets = try metadata("friend_streets_v1") {
                try setMetadata("sealed_friend_streets_v1", value: streets)
                try setStreets([])
            }
            if let memory = try metadata("stop_recognition") {
                try setMetadata("sealed_stop_recognition", value: memory)
                try setStopMemory(.init())
            }
            try exec("""
                DROP TRIGGER IF EXISTS journey_cleanup_after_delete;
                \(AutomaticMemory.reset)
                ALTER TABLE entries RENAME TO guest_archive;
                UPDATE postcard_private_stops SET sealed=1;
                UPDATE activity_corrections SET sealed=1;
                DROP INDEX entries_date;
                DROP INDEX entries_pending;
                DROP INDEX entries_kind;
                DROP INDEX entries_upload_order;
                \(Self.entriesSchema)
                \(AutomaticMemory.schema)
                """)
            isOwner = true
        }
        return isOwner
    }

    /// Destination import and its receipt commit together. A crash after that
    /// commit can safely retry source cleanup, without marking old rows pending.
    func importGuestJournal(_ guest: FootprintDisk, scope: String) throws {
        guard try guest.metadata("guest_owner") == scope else { throw CocoaError(.fileReadNoPermission) }
        if try metadata("guest_imported") == nil {
            try attachGuest(at: guest.url)
            do {
                try transaction {
                    try exec("""
                        INSERT INTO entries(id,kind,at,version,pending,deleted,body)
                        SELECT id,kind,at,version,CASE WHEN archived.kind='photo' AND EXISTS (
                            SELECT 1 FROM guest_journal.photo_import_sources WHERE id=archived.id
                        ) THEN 0 ELSE 1 END,deleted,body FROM guest_journal.guest_archive AS archived
                        WHERE (archived.kind<>'point' OR NOT EXISTS (
                            SELECT 1 FROM journal_meta WHERE key='\(Self.routeClearanceKey)' AND CAST(value AS INTEGER)>=archived.at
                        )) AND (archived.kind<>'photo' OR NOT EXISTS (
                            SELECT 1 FROM photo_import_exclusions WHERE id=archived.id
                        ))
                        ON CONFLICT(id) DO UPDATE SET at=excluded.at,version=excluded.version,pending=excluded.pending,
                            deleted=excluded.deleted,body=excluded.body
                        WHERE entries.kind=excluded.kind AND excluded.version>entries.version
                            AND (entries.deleted=0 OR excluded.deleted=1 OR entries.kind='photo');
                        INSERT OR IGNORE INTO photo_import_sources(id,source)
                        SELECT p.id,p.source FROM guest_journal.photo_import_sources p
                        JOIN guest_journal.guest_archive archived ON archived.id=p.id;
                        INSERT OR IGNORE INTO photo_import_exclusions(id)
                        SELECT p.id FROM guest_journal.photo_import_exclusions p
                        JOIN guest_journal.guest_archive archived ON archived.id=p.id;
                        INSERT OR IGNORE INTO postcard_private_stops(id,latitude,longitude)
                        SELECT id,latitude,longitude FROM guest_journal.postcard_private_stops WHERE sealed=1;
                        INSERT OR IGNORE INTO journey_observations(point_id,activity)
                        SELECT observation.point_id,observation.activity
                        FROM guest_journal.journey_observations AS observation
                        JOIN guest_journal.guest_archive AS archived ON archived.id=observation.point_id
                        JOIN entries ON entries.id=archived.id WHERE entries.deleted=0;
                        INSERT OR IGNORE INTO activity_corrections(event_id,anchor_id,activity)
                        SELECT edits.event_id,edits.anchor_id,edits.activity
                        FROM guest_journal.activity_corrections AS edits
                        JOIN entries ON entries.id=edits.anchor_id WHERE edits.sealed=1;
                        """)
                    if let raw = try guest.metadata("sealed_stop_recognition"), !raw.isEmpty {
                        let archived = try JSONDecoder().decode(FootprintStopMemory.self, from: Data(raw.utf8))
                        var destination = try stopMemory()
                        for anchor in archived.anchors {
                            if let role = anchor.privatePlace,
                               destination.anchors.contains(where: { $0.privatePlace == role }) {
                                try insertPostcardProtection(id: anchor.sourceVisit, coordinate: anchor.coordinate)
                            } else {
                                destination.remember(anchor)
                            }
                        }
                        for id in archived.skipped { destination.skip(id) }
                        if let archivedIcons = archived.icons {
                            destination.icons = (destination.icons ?? [:]).merging(archivedIcons) { current, _ in current }
                        }
                        try setStopMemory(destination)
                    }
                    if let raw = try guest.metadata("sealed_friend_streets_v1") {
                        let archived = try JSONDecoder().decode([FriendStreet].self, from: Data(raw.utf8))
                        let current = try streets()
                        let known = Set(current.map(\.id))
                        try setStreets(current + archived.filter { !known.contains($0.id) })
                    }
                    try setMetadata("guest_imported", value: "1")
                }
                try exec("DETACH DATABASE guest_journal")
            } catch {
                try? exec("DETACH DATABASE guest_journal")
                throw error
            }
        }
        try guest.transaction {
            try guest.exec("DELETE FROM journal_meta WHERE key IN ('sealed_stop_recognition','sealed_friend_streets_v1')")
            try guest.exec("""
                DROP TABLE IF EXISTS guest_archive;
                DELETE FROM journey_observations WHERE point_id NOT IN (SELECT id FROM entries);
                DELETE FROM photo_import_sources WHERE id NOT IN (SELECT id FROM entries);
                DELETE FROM photo_import_exclusions WHERE id NOT IN (SELECT id FROM entries);
                DELETE FROM postcard_private_stops WHERE sealed=1;
                DELETE FROM activity_corrections WHERE sealed=1;
                """)
        }
    }

    private func attachGuest(at url: URL) throws {
        let query = try prepare("ATTACH DATABASE ? AS guest_journal")
        defer { sqlite3_finalize(query) }
        sqlite3_bind_text(query, 1, url.path, -1, transient)
        guard sqlite3_step(query) == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
    }

    /// Clear only acknowledged copies imported from the current cloud journal.
    /// Pending edits and locally recorded entries retain their versions and outbox state.
    func clearDownloadedCopies() throws -> Int {
        var removed = 0
        try transaction {
            try exec("""
                DELETE FROM entries WHERE pending=0 AND id IN (SELECT id FROM remote_entries)
                """)
            removed = Int(sqlite3_changes(db))
            guard removed > 0 else { return }
            try exec("""
                DELETE FROM remote_entries WHERE NOT EXISTS (SELECT 1 FROM entries WHERE entries.id=remote_entries.id);
                DELETE FROM journal_meta WHERE key='cloud_cursor';
                """)
        }
        return removed
    }

    func cloudCursor() throws -> String {
        try metadata("cloud_cursor") ?? "0"
    }

    @discardableResult
    func clearRoutes(through cutoff: Int64) throws -> Bool {
        var advanced = false
        try transaction { advanced = try applyRouteClearance(through: cutoff) }
        return advanced
    }

    private func applyRouteClearance(through cutoff: Int64) throws -> Bool {
        guard cutoff > 0 else { throw CocoaError(.fileReadCorruptFile) }
        if let value = try metadata(Self.routeClearanceKey) {
            guard let previous = Int64(value) else { throw CocoaError(.fileReadCorruptFile) }
            if cutoff <= previous { return false }
        }
        let points = "SELECT id FROM entries WHERE kind='point' AND at<=\(cutoff)"
        try exec("""
            DELETE FROM rejected_uploads WHERE id IN (\(points));
            DELETE FROM remote_entries WHERE id IN (\(points));
            DELETE FROM entries WHERE kind='point' AND at<=\(cutoff);
            """)
        try setMetadata(Self.routeClearanceKey, value: String(cutoff))
        return true
    }

    @discardableResult
    func mergeCloud(_ entries: [FootprintEntry], cursor: String, routesClearedThrough: Int64? = nil) throws -> Bool {
        var advanced = false
        try transaction {
            if let routesClearedThrough { advanced = try applyRouteClearance(through: routesClearedThrough) }
            let existing = try prepare("SELECT version,deleted FROM entries WHERE id=?")
            defer { sqlite3_finalize(existing) }
            let remote = try prepare("INSERT OR IGNORE INTO remote_entries(id) VALUES(?)")
            defer { sqlite3_finalize(remote) }
            for var entry in entries {
                let id = entry.id.uuidString
                sqlite3_reset(existing)
                sqlite3_bind_text(existing, 1, id, -1, transient)
                let result = sqlite3_step(existing)
                let existed = result == SQLITE_ROW
                guard existed || result == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
                let version = existed ? sqlite3_column_int64(existing, 0) : 0
                let explicitlyRemoved = entry.kind == .photo && entry.deleted == true && entry.manualRemoval == true
                let deletesMovement = entry.kind != .photo && entry.deleted == true
                    && existed && sqlite3_column_int(existing, 1) == 0
                let isNewer = !existed || version < entry.version || deletesMovement || explicitlyRemoved
                sqlite3_reset(existing)
                guard isNewer else { continue }
                if deletesMovement || explicitlyRemoved { entry.version = max(entry.version, version) }
                guard try write(entry, pending: false) else { continue }
                if explicitlyRemoved { try excludePhotoFromImport(entry.id) }
                if !existed {
                    sqlite3_reset(remote)
                    sqlite3_bind_text(remote, 1, id, -1, transient)
                    guard sqlite3_step(remote) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
                }
            }
            try setMetadata("cloud_cursor", value: cursor)
        }
        return advanced
    }

    private nonisolated static func reading<Value>(at url: URL, _ body: (OpaquePointer) throws -> Value) throws -> Value {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1_000)
        return try body(handle)
    }

    nonisolated static func sampleCount(at url: URL, in window: DateInterval) throws -> Int {
        try reading(at: url) { handle in
            var statement: OpaquePointer?
            let sql = "SELECT count(*) FROM entries WHERE deleted=0 AND kind='point' AND at>=?1 AND at<?2"
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, FootprintEntry.timestamp(window.start))
            sqlite3_bind_int64(statement, 2, FootprintEntry.timestamp(window.end))
            guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    nonisolated static func localSummary(at url: URL) throws -> FootprintLocalSummary {
        try reading(at: url) { handle in
            var statement: OpaquePointer?
            let sql = """
                SELECT (SELECT count(*) FROM entries WHERE deleted=0 AND kind='point'),
                       (SELECT count(*) FROM entries WHERE deleted=0 AND kind='visit'),
                       (SELECT count(*) FROM entries WHERE pending=1),
                       (SELECT count(*) \(rejectedPendingUploads))
                """
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            return FootprintLocalSummary(trackPoints: Int(sqlite3_column_int64(statement, 0)),
                                         visits: Int(sqlite3_column_int64(statement, 1)),
                                         pending: Int(sqlite3_column_int64(statement, 2)),
                                         rejected: Int(sqlite3_column_int64(statement, 3)))
        }
    }

    nonisolated static func latestMemory(at url: URL, before boundary: Date) throws -> Date? {
        try reading(at: url) { try AutomaticMemory.latest($0, before: boundary) }
    }

    nonisolated static func memory(at url: URL, day: DateInterval) throws -> AutomaticMemory {
        try reading(at: url) { try AutomaticMemory.read($0, day: day) }
    }

    nonisolated static func history(at url: URL, includePhotos: Bool,
                                    range: Range<Int64>? = nil) throws -> [FootprintEntry] {
        let projection = includePhotos
            ? "CASE WHEN kind = 'photo' THEN json_remove(CAST(body AS TEXT), '$.preview') ELSE body END"
            : "body"
        let kinds = includePhotos ? "" : " AND kind IN ('point', 'visit')"
        let dateIndex = range == nil ? "" : " INDEXED BY entries_date"
        let entries = """
            SELECT \(projection), at, id,
                (SELECT activity FROM journey_observations WHERE point_id=entries.id)
            FROM entries\(dateIndex) WHERE (deleted=0 OR kind='point')\(kinds)
            """
        let query: String
        if range != nil {
            query = """
                \(entries) AND at >= ?1 AND at < ?2
                UNION ALL
                SELECT body, at, id, NULL FROM entries
                WHERE deleted=0 AND kind='visit' AND at < ?1
                    AND json_extract(CAST(body AS TEXT), '$.end') > ?1
                ORDER BY at, id
                """
        } else {
            query = entries + " ORDER BY at, id"
        }
        return try reading(at: url) { handle in
            try read(handle, query) { statement in
                if let range {
                    sqlite3_bind_int64(statement, 1, range.lowerBound)
                    sqlite3_bind_int64(statement, 2, range.upperBound)
                }
            }
        }
    }

    nonisolated static func hasPhotos(at url: URL, in range: Range<Int64>) throws -> Bool {
        try reading(at: url) { db in
            var query: OpaquePointer?
            let sql = """
                SELECT 1 FROM entries INDEXED BY entries_date
                WHERE at>=?1 AND at<?2 AND deleted=0 AND kind='photo' LIMIT 1
                """
            guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_finalize(query) }
            sqlite3_bind_int64(query, 1, range.lowerBound)
            sqlite3_bind_int64(query, 2, range.upperBound)
            switch sqlite3_step(query) {
            case SQLITE_DONE: return false
            case SQLITE_ROW: return true
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    /// Keep the anchor and its points (or multiple changed days) on the
    /// same WAL snapshot. Map windows never include previous-day visits.
    nonisolated static func mapEntries(at url: URL, calendar: Calendar,
                                      days: Set<Date>? = nil) throws -> [FootprintEntry] {
        try reading(at: url) { db in
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
            let dates: [Date]
            if let days {
                dates = days.sorted()
            } else {
                var query: OpaquePointer?
                let sql = """
                    SELECT at FROM entries INDEXED BY entries_date
                    WHERE deleted=0 AND kind IN ('point','visit') ORDER BY at DESC LIMIT 1
                    """
                guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
                    throw CocoaError(.fileReadUnknown)
                }
                defer { sqlite3_finalize(query) }
                switch sqlite3_step(query) {
                case SQLITE_DONE: return []
                case SQLITE_ROW: dates = [Date(timeIntervalSince1970: Double(sqlite3_column_int64(query, 0)) / 1000)]
                default: throw CocoaError(.fileReadUnknown)
                }
            }
            let preview = days == nil
            let projection = preview ? "body" : "CASE WHEN kind='photo' THEN json_remove(CAST(body AS TEXT), '$.preview') ELSE body END"
            let kinds = preview ? " AND kind IN ('point','visit')" : ""
            let order = preview ? "at DESC, id DESC LIMIT 2048" : "at, id"
            var entries: [FootprintEntry] = []
            for date in dates {
                guard let interval = calendar.dateInterval(of: .day, for: date) else { throw CocoaError(.fileReadUnknown) }
                let rows = try read(db, """
                    SELECT \(projection), at, id, (SELECT activity FROM journey_observations WHERE point_id=entries.id)
                    FROM entries INDEXED BY entries_date WHERE at >= ?1 AND at < ?2
                    AND (deleted=0 OR kind='point')\(kinds) ORDER BY \(order)
                    """) { statement in
                        sqlite3_bind_int64(statement, 1, FootprintEntry.timestamp(interval.start))
                        sqlite3_bind_int64(statement, 2, FootprintEntry.timestamp(interval.end))
                    }
                entries.append(contentsOf: rows)
            }
            if preview { entries.reverse() }
            return entries
        }
    }

    nonisolated static func reviewEntries(at url: URL, window: FootprintReview.Window) throws -> [FootprintEntry] {
        try reading(at: url) { handle in
            try read(handle, """
                SELECT body, at, id, (SELECT activity FROM journey_observations WHERE point_id=entries.id)
                FROM entries WHERE (deleted=0 OR kind='point') AND at<=? AND (
                    (kind='point' AND at>=?) OR
                    (kind='visit' AND (at>=? OR json_extract(CAST(body AS TEXT), '$.end')>?))
                ) ORDER BY at,id
                """) { statement in
                sqlite3_bind_int64(statement, 1, FootprintEntry.timestamp(window.now))
                let previousDay = window.calendar.date(byAdding: .day, value: -3, to: window.now) ?? window.dayBefore
                let pointStart = window.calendar.startOfDay(for: previousDay)
                sqlite3_bind_int64(statement, 2, FootprintEntry.timestamp(pointStart))
                sqlite3_bind_int64(statement, 3, FootprintEntry.timestamp(window.recentStart))
                sqlite3_bind_int64(statement, 4, FootprintEntry.timestamp(window.recentStart))
            }
        }
    }

    nonisolated static func companionVisits(at url: URL, in range: Range<Int64>,
                                           includeOpen: Bool = false) throws -> [FootprintEntry] {
        try reading(at: url) { handle in
            try read(handle, """
                SELECT body FROM entries WHERE kind='visit' AND deleted=0 AND at<?1
                AND (json_extract(CAST(body AS TEXT), '$.end')>MAX(at,?2)
                    OR (?3=1 AND at>=?2 AND json_extract(CAST(body AS TEXT), '$.end') IS NULL))
                ORDER BY at,id
                """) { statement in
                sqlite3_bind_int64(statement, 1, range.upperBound)
                sqlite3_bind_int64(statement, 2, range.lowerBound)
                sqlite3_bind_int(statement, 3, includeOpen ? 1 : 0)
            }
        }
    }


    nonisolated static func photos(at url: URL, source: String? = nil) throws -> [FootprintEntry] {
        try reading(at: url) { handle in
            try read(handle, """
                SELECT json_remove(CAST(body AS TEXT), '$.preview') FROM entries
                WHERE kind='photo' AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id)
                AND NOT EXISTS (SELECT 1 FROM photo_import_exclusions WHERE id=entries.id)
                AND (?1 IS NULL OR COALESCE((SELECT source FROM photo_import_sources WHERE id=entries.id),'')=?1)
                """) { statement in
                if let source {
                    sqlite3_bind_text(statement, 1, source, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            }
        }
    }

    nonisolated static func photoImportExclusions(at url: URL) throws -> Set<UUID> {
        try reading(at: url) { handle in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT id FROM photo_import_exclusions", -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_finalize(statement) }
            var ids: Set<UUID> = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return ids
                case SQLITE_ROW:
                    if let value = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: value)) {
                        ids.insert(id)
                    }
                default: throw CocoaError(.fileReadUnknown)
                }
            }
        }
    }

    nonisolated static func photoPreview(at url: URL, id: UUID, version: Int64) throws -> Data? {
        try reading(at: url) { handle in
            try read(handle, "SELECT body FROM entries WHERE id=? AND version=? AND kind='photo' AND deleted=0 LIMIT 1") {
                sqlite3_bind_text($0, 1, id.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                sqlite3_bind_int64($0, 2, version)
            }.first?.preview
        }
    }

    func visit(arriving at: Int64) throws -> FootprintEntry? {
        try read("""
            SELECT body FROM entries WHERE kind='visit' AND at=?
            AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id) LIMIT 1
            """) {
            sqlite3_bind_int64($0, 1, at)
        }.first
    }

    func openVisit() throws -> FootprintEntry? {
        try read("""
            SELECT body FROM entries WHERE kind='visit'
            AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id)
            ORDER BY at DESC LIMIT 1
            """) { _ in }.first
    }

    /// A location callback may arrive after a newer callback was persisted.
    /// Extend a recorded segment only when the adjacent evidence supports it.
    func trackPointForInsertion(_ entry: FootprintEntry, followingIsolated isolated: FootprintEntry? = nil,
                                suppressDrift: Bool = false) throws
        -> (entry: FootprintEntry, hasNewer: Bool, isIsolated: Bool)? {
        let previous = try adjacentLocalTrackPoint(at: entry.at, newer: false)
        guard previous?.at != entry.at else { return nil }
        guard let next = try adjacentLocalTrackPoint(at: entry.at, newer: true) else {
            if suppressDrift, let previous, previous.deleted != true,
               entry.date.timeIntervalSince(previous.date) < 300,
               (1...25).contains(previous.accuracy ?? 0), (1...25).contains(entry.accuracy ?? 0),
               Calendar.current.isDate(previous.date, inSameDayAs: entry.date),
               let distance = previous.distance(to: entry), distance < 8 { return nil }
            return (entry, false, false)
        }

        func canJoin(_ neighbor: FootprintEntry) -> Bool {
            guard let coordinate = entry.coordinate, let nearby = neighbor.coordinate else { return false }
            let elapsed = abs(entry.date.timeIntervalSince(neighbor.date))
            let distance = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                .distance(from: CLLocation(latitude: nearby.latitude, longitude: nearby.longitude))
            return elapsed > 0 && !FootprintEntry.startsNewSegment(elapsed: elapsed, distance: distance)
        }

        var delayed = entry
        if canJoin(next), let nextSegment = next.segment,
           previous == nil || (previous?.segment == nextSegment && previous.map(canJoin) == true) {
            delayed.segment = nextSegment
            return (delayed, true, false)
        }
        if let isolated, previous?.id == isolated.id, canJoin(isolated) {
            delayed.segment = isolated.segment
        } else {
            delayed.segment = UUID()
        }
        return (delayed, true, true)
    }

    private func adjacentLocalTrackPoint(at: Int64, newer: Bool) throws -> FootprintEntry? {
        let comparison = newer ? ">" : "<="
        let direction = newer ? "ASC" : "DESC"
        return try read("""
            SELECT body FROM entries INDEXED BY entries_date
            WHERE kind='point' AND (deleted=0 OR at=?1) AND at\(comparison)?1
            AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id)
            ORDER BY at \(direction) LIMIT 1
            """) {
            sqlite3_bind_int64($0, 1, at)
        }.first
    }

    func trackPoints(in range: Range<Int64>) throws -> [FootprintEntry] {
        try read("""
            SELECT body FROM entries INDEXED BY entries_date
            WHERE kind='point' AND deleted=0 AND at>=? AND at<?
            AND NOT EXISTS (SELECT 1 FROM remote_entries WHERE remote_entries.id=entries.id)
            ORDER BY at LIMIT 48
            """) {
            sqlite3_bind_int64($0, 1, range.lowerBound)
            sqlite3_bind_int64($0, 2, range.upperBound)
        }
    }

    nonisolated static func namedVisits(at url: URL, before: Int64) throws -> [FootprintEntry] {
        try reading(at: url) { db in
            try read(db, """
                SELECT body FROM entries WHERE kind='visit' AND deleted=0 AND at<?
                AND json_type(CAST(body AS TEXT), '$.label')='text' ORDER BY at DESC LIMIT 64
                """) { sqlite3_bind_int64($0, 1, before) }
        }
    }

    func visit(id: UUID) throws -> FootprintEntry? {
        try Self.visit(in: db, id: id)
    }

    nonisolated static func visit(at url: URL, id: UUID) throws -> FootprintEntry? {
        try reading(at: url) { try visit(in: $0, id: id) }
    }

    private nonisolated static func visit(in handle: OpaquePointer, id: UUID) throws -> FootprintEntry? {
        try read(handle, "SELECT body FROM entries WHERE id=? AND kind='visit' AND deleted=0") {
            sqlite3_bind_text($0, 1, id.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }.first
    }

    func outbox() throws -> [FootprintEntry] {
        let movement = try uploadBatch(photos: false)
        if !movement.isEmpty { return movement }
        return try uploadBatch(photos: true)
    }

    // Rejected uploads are still pending. An overlapping visit belongs to
    // the day even when it started before the reporting window.
    func hasPendingMovement(in window: Range<Int64>) throws -> Bool {
        let q = try prepare("""
            SELECT 1 FROM entries INDEXED BY entries_pending
            WHERE pending=1 AND deleted=0 AND kind IN ('point','visit') AND at<?
            AND (at>=? OR (kind='visit' AND json_extract(CAST(body AS TEXT), '$.end')>?))
            LIMIT 1
            """)
        defer { sqlite3_finalize(q) }
        sqlite3_bind_int64(q, 1, window.upperBound)
        sqlite3_bind_int64(q, 2, window.lowerBound)
        sqlite3_bind_int64(q, 3, window.lowerBound)
        switch sqlite3_step(q) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    private func uploadBatch(photos: Bool) throws -> [FootprintEntry] {
        try read("""
            SELECT body FROM entries INDEXED BY entries_upload_order
            WHERE pending=1 AND (kind='photo')=? AND NOT \(Self.uploadRejected)
                AND NOT EXISTS (SELECT 1 FROM photo_import_sources WHERE id=entries.id)
            ORDER BY at, id LIMIT 16
            """) { sqlite3_bind_int($0, 1, photos ? 1 : 0) }
    }

    func rejectUpload(_ entry: FootprintEntry) throws {
        let q = try prepare("""
            INSERT INTO rejected_uploads(id,version)
            SELECT id, version FROM entries WHERE id=? AND version=? AND pending=1
            ON CONFLICT(id) DO UPDATE SET version=excluded.version
            """)
        defer { sqlite3_finalize(q) }
        sqlite3_bind_text(q, 1, entry.id.uuidString, -1, transient)
        sqlite3_bind_int64(q, 2, entry.version)
        guard sqlite3_step(q) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    func hasRejectedUploads() throws -> Bool {
        let q = try prepare("SELECT 1 \(Self.rejectedPendingUploads) LIMIT 1")
        defer { sqlite3_finalize(q) }
        switch sqlite3_step(q) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw CocoaError(.fileReadUnknown)
        }
    }

    func retryRejectedUploads() throws {
        try exec("DELETE FROM rejected_uploads")
    }

    func acknowledge(_ entries: [FootprintEntry]) throws {
        let q = try prepare("UPDATE entries SET pending=0 WHERE id=? AND version=?")
        defer { sqlite3_finalize(q) }
        for entry in entries {
            sqlite3_reset(q)
            sqlite3_bind_text(q, 1, entry.id.uuidString, -1, transient)
            sqlite3_bind_int64(q, 2, entry.version)
            guard sqlite3_step(q) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func read(_ sql: String, bind: (OpaquePointer) -> Void) throws -> [FootprintEntry] {
        try Self.read(db, sql, bind: bind)
    }

    private nonisolated static func read(_ db: OpaquePointer, _ sql: String,
                                         bind: (OpaquePointer) -> Void) throws -> [FootprintEntry] {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let q = query else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(q) }
        bind(q)
        let decoder = JSONDecoder()
        var values: [FootprintEntry] = []
        while true {
            if Task.isCancelled { throw CancellationError() }
            switch sqlite3_step(q) {
            case SQLITE_DONE: return values
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(q, 0) else { throw CocoaError(.fileReadCorruptFile) }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, 0)))
                var entry = try decoder.decode(FootprintEntry.self, from: data)
                if sqlite3_column_count(q) == 4, let activity = sqlite3_column_text(q, 3) {
                    entry.journeyActivity = FootprintActivity(rawValue: String(cString: activity))
                }
                values.append(entry)
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }
}

enum FootprintSyncIndicator {
    case syncing, synced, readOnly, waitingForNetwork, retrying, paused, needsLogin, partial
}

struct FootprintJournalIdentity: Hashable, Sendable {
    let scope: String
    let generation: UInt64
}

struct FootprintJournalSnapshot: Hashable {
    let journal: FootprintJournalIdentity
    let accessRevision: UInt64
}

struct FootprintWalkSession: Codable, Equatable {
    let id: UUID
    let startedAt: Date
    var distance: Double = 0
    var activity: FootprintJourneyClassifier.State?
    var lastObservedAt: Date?
    var islandStartedAt: Date?
    var recordedStopID: UUID?

    var stage: FootprintWalkActivityStage { activity?.stage ?? .unknown }
    var stageStartedAt: Date { activity?.startedAt ?? startedAt }

    func isCurrent(at now: Date) -> Bool {
        startedAt <= now
    }
}

struct CompanionVisitEvidenceScope: Equatable, Sendable {
    let journal: FootprintJournalIdentity
    let accessRevision: UInt64
}

struct FootprintLocalSummary: Equatable, Sendable {
    let trackPoints: Int
    let visits: Int
    let pending: Int
    let rejected: Int
}

struct FootprintCloudStatus: Decodable {
    let trackPoints: Int
    let visits: Int
    let favoritePhotos: Int
    let latestReceivedAtMs: Int64?
    let agentAccess: Bool
    private let oauthAvailableValue: Bool?
    private let oauthConnectedValue: Bool?

    var oauthAvailable: Bool { oauthAvailableValue ?? false }
    var oauthConnected: Bool { oauthConnectedValue ?? false }

    private enum CodingKeys: String, CodingKey {
        case trackPoints, visits, favoritePhotos, latestReceivedAtMs, agentAccess
        case oauthAvailableValue = "oauthAvailable"
        case oauthConnectedValue = "oauthConnected"
    }

    var latestUpload: Date? {
        latestReceivedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }
}

/// Indicator preference affects only the optional blue system pill. With
/// When In Use access, iOS owns the indicator for a user-initiated journey.
struct FootprintBackgroundPolicy {
    let monitorsVisits: Bool
    let allowsUpdates: Bool
    let requestsIndicator: Bool

    // After an automatic pause the first departure fixes can be lost while
    // waiting for a visit or significant change to restart standard updates.
    // PassiveSampling already reduces accuracy and frequency during stops.
    var pausesAutomatically: Bool { !allowsUpdates }

    init(authorization: CLAuthorizationStatus, automatic: Bool, journey: Bool, showIndicator: Bool) {
        let always = authorization == .authorizedAlways
        monitorsVisits = automatic && always
        allowsUpdates = monitorsVisits || (journey && (always || authorization == .authorizedWhenInUse))
        requestsIndicator = always && allowsUpdates && showIndicator
    }
}

@MainActor @Observable
final class FootprintRecorder: NSObject {
    static let shared = FootprintRecorder()
    private(set) var isEnabled = false
    /// Whether the traveler lets Footprints keep sensing location after the app
    /// leaves the foreground. Off means only an explicit journey keeps running.
    private(set) var backgroundContinuousEnabled = true
    private(set) var showsSystemLocationIndicator = false
    private(set) var activityAssist = false
    private(set) var motionBlocked = false
    @ObservationIgnored private var passiveMotion: CMMotionActivityManager?
    @ObservationIgnored private var motionGeneration = UUID()
    @ObservationIgnored private var passiveSignal: PassiveRecognition.Signal?
    @ObservationIgnored private var recognition = PassiveRecognition()
    private(set) var atlasOnline = false
    func setAtlasOnline(_ enabled: Bool) {
        guard journalSnapshot != nil else { return }
        if !enabled { clearAtlasCache() }
        atlasOnline = enabled
        UserDefaults.standard.set(enabled, forKey: pref + ".atlas-online")
    }
    private(set) var hasStarted = false
    private(set) var favoritesEnabled = false
    private(set) var photoAlbumID: String?
    private(set) var cloudEnabled = false
    private(set) var automaticallyReadsCloud = false
    private var canReadCloud: Bool { cloudEnabled || automaticallyReadsCloud }
    private var cloudReadDue: Bool {
        foreground && (nextCloudRead.map { $0 <= Date() } ?? true)
    }
    private(set) var authorization = CLAuthorizationStatus.notDetermined
    private(set) var photosAuthorization = PHAuthorizationStatus.notDetermined
    private(set) var isSyncing = false
    private(set) var receivedThisSync = 0
    private(set) var isClearingRoutes = false
    private(set) var syncFailed = false
    private(set) var storageFailed = false
    private(set) var lastSync: Date?
    private(set) var lastUpload: Date?
    private(set) var grantRevision = 0
    private(set) var revision = 0
    @ObservationIgnored private var historyChanges = FootprintHistoryChanges()
    private(set) var scopeNeedsSetup = false
    private(set) var hasUnownedPendingFootprints = false
    private var hasUnclaimedHistory = false
    private var needsLogin = false
    private var confirmedCloudRoundTrip = false
    private var hasRejectedUploads = false
    private var lastDayReceipt: (day: FootprintReceiptDay, pending: Bool)?
    private var serverSupportsDayReceipts = true
    private var manager = CLLocationManager()
    private var callbacks: FootprintLocationCallbacks?
    private var captureScope = FootprintCaptureScope(since: .distantFuture)
    private let account = EmailAccountService.shared
    private let transport = AccountHTTP.transport()
    private var disk: FootprintDisk?
    private var postcardPrivacySnapshot: FootprintPostcardPrivacy?
    private var scope = ""
    private var photoIdentityScope: String?
    private var nextCloudRead: Date?
    private var preparedJournal = false
    private var guestImport: Task<Void, Never>?
    private var boundGeneration: UInt64?
    private var boundOwner: String?
    private var foreground = false
    private var companionVisitAccessRevision: UInt64 = 0
    private(set) var reviewAccessRevision: UInt64 = 0
    private(set) var photoAccessRevision: UInt64 = 0
    private(set) var walkSession: FootprintWalkSession?
    private var walkPoint: CLLocation?
    private var stopMemory: FootprintStopMemory?
    private(set) var activeStop: FootprintEntry?
    private(set) var activeStopSuggestion: FootprintStopSuggestion?
    private var activeStopLookup: Task<Void, Never>?
    @ObservationIgnored private var cachedStopSuggestions: [UUID: (version: Int64, at: Date, value: FootprintStopSuggestion)] = [:]
    private var lastWalkUpdate: Date?
    private var lastJourneySample: Date?
    private var journeyClassifier = FootprintJourneyClassifier()
    private var journeyMotion: CMMotionActivityManager?
    private var recentMotion: (mode: FootprintJourneyClassifier.Motion, at: Date)?
    private var journeyCatalog: [Experience] = []
    @ObservationIgnored private var venues: [FootprintLocalVenue] = []
    private var isRunning = false
    private var monitoringBackground = false
    private var retryAfter: Date?
    private var segment = UUID()
    @ObservationIgnored private var passive = PassiveSampling()
    @ObservationIgnored private var nextPassiveUpload = Date.distantPast
    private var lastPoint: CLLocation?
    private var trackSince = Date.distantFuture
    private var standardUpdatesPausedAt: Date?
    private var syncing: Task<Void, Never>?
    private var syncID: UUID?
    private var retryTask: Task<Void, Never>?
    private var scanning: Task<Void, Never>?
    private var observingPhotoChanges = false
    private var photoScanID: UUID?
    private var needsPhotoRescan = false
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private var pref: String { Self.preferencePrefix(for: scope) }
    private var backgroundTrackSinceKey: String { pref + ".background-track-since" }
    var accountID: String? { account.identity?.userID }
    var hasAccount: Bool { accountID != nil }
    var isAccountReady: Bool {
        hasAccount && accountID == boundOwner && boundGeneration == account.identityGeneration
    }
    var importingFavorites: Bool { scanning != nil }
    var lastSyncedAt: Date? { lastSync }
    var syncIndicator: FootprintSyncIndicator? {
        guard hasAccount, accountID == boundOwner else { return nil }
        if Secrets.usesLocalOnlyRuntime { return .paused }
        if needsLogin { return .needsLogin }
        if !canReadCloud { return .paused }
        if !NetworkMonitor.shared.isConnected { return .waitingForNetwork }
        if isSyncing || (!preparedJournal && guestImport != nil) { return .syncing }
        if storageFailed || (cloudEnabled && (hasUnclaimedHistory || hasRejectedUploads)) { return .partial }
        if syncFailed { return confirmedCloudRoundTrip ? .partial : .retrying }
        guard confirmedCloudRoundTrip else { return .syncing }
        return cloudEnabled ? .synced : .readOnly
    }
    var endpoint: URL? {
        Secrets.resolvedHarnessBaseURL().flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }?
            .appendingPathComponent("mcp/footprints")
    }

    override private init() { super.init() }

    private static func scopeKey(_ owner: String) -> String {
        SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func preferencePrefix(for scope: String) -> String { "footprints.v1." + scope }

    private static let guestScope = scopeKey("device")

    func preloadLocalSyncDisclosure() async {
        guard accountID == nil, !preparedJournal else { return }
        let generation = account.identityGeneration
        let guestScope = Self.guestScope
        let eligible = await Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            guard let root = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Footprints"),
                manager.fileExists(atPath: root.appendingPathComponent(guestScope + ".sqlite").path) else {
                return false
            }
            do {
                let guest = try FootprintDisk(scope: guestScope, directory: root)
                return try !guest.hasPriorAccountJournal && guest.metadata("guest_owner") == nil && guest.hasEntries()
            } catch { return true }
        }.value
        guard accountID == nil, generation == account.identityGeneration,
              !preparedJournal, !Task.isCancelled else { return }
        hasUnownedPendingFootprints = eligible
    }

    private func resetCaptureScope(for key: String) {
        let defaults = UserDefaults.standard
        let scopeKey = "footprints.v1.capture-scope"
        let sinceKey = "footprints.v1.capture-since"
        let since: Date
        if defaults.string(forKey: scopeKey) == key, let saved = defaults.object(forKey: sinceKey) as? Date {
            since = saved
        } else {
            since = Date()
            defaults.set(since, forKey: sinceKey)
            defaults.set(key, forKey: scopeKey)
        }
        captureScope = FootprintCaptureScope(since: since)
        let id = captureScope.id
        manager.delegate = nil
        manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 18
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = true

        let callbacks = FootprintLocationCallbacks(
            authorizationChanged: { [weak self] in
                Task { @MainActor in
                    guard let self, self.captureScope.id == id else { return }
                    self.refreshLocationAuthorization()
                    self.reconcileLocation()
                }
            },
            updatesPaused: { [weak self] at in
                Task { @MainActor in
                    guard let self, self.captureScope.id == id, self.isRunning, at >= self.trackSince else { return }
                    self.standardUpdatesPausedAt = at
                }
            },
            locationsReceived: { [weak self] locations in
                Task { @MainActor in self?.record(samples: locations, from: id) }
            },
            visitReceived: { [weak self] visit in
                Task { @MainActor in self?.record(visit: visit, from: id) }
            }
        )
        self.callbacks = callbacks
        manager.delegate = callbacks
    }

    func refresh(foreground: Bool) {
        let becameActive = foreground && !self.foreground
        if foreground != self.foreground { companionVisitAccessRevision &+= 1 }
        self.foreground = foreground
        let owner = accountID
        let key = owner.map(Self.scopeKey) ?? Self.guestScope
        let scopeChanged = key != scope
        if scopeChanged {
            clearAtlasCache()
            stop()
            cancelSync()
            cancelPhotoScan()
            scope = key
            atlasOnline = UserDefaults.standard.bool(forKey: pref + ".atlas-online")
            boundOwner = owner
            resetCaptureScope(for: key)
            hasStarted = false
            isEnabled = false
            favoritesEnabled = false
            photoAlbumID = nil
            hasUnownedPendingFootprints = false
            hasUnclaimedHistory = false
            scopeNeedsSetup = false
            lastSync = nil
            lastUpload = nil
            lastDayReceipt = nil
            hasRejectedUploads = false
            photoIdentityScope = nil
            preparedJournal = false
            nextCloudRead = nil
            disk = nil
            stopMemory = nil
            cachedStopSuggestions.removeAll()
            activeStop = nil
            activeStopSuggestion = nil
            activeStopLookup?.cancel()
            activeStopLookup = nil
            postcardPrivacySnapshot = nil
            storageFailed = false
            historyChanges = FootprintHistoryChanges()
            revision += 1
        }
        if scopeChanged || boundGeneration != account.identityGeneration {
            if !scopeChanged { endWalk() }
            cancelSync()
            boundGeneration = account.identityGeneration
            loadCloudPreference()
            loadBackgroundContinuousPreference()
            needsLogin = false
            confirmedCloudRoundTrip = false
            syncFailed = false
            retryAfter = nil
            nextCloudRead = nil
        }
        refreshLocationAuthorization()
        photosAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        openDiskIfNeeded()
        reconcileLocation()
        if becameActive || (scopeChanged && (foreground || authorization == .authorizedAlways)) {
            reconcileWalk()
            prepareActiveStopSuggestion()
        }
        if foreground {
            if becameActive {
                resumeStandardUpdatesIfPaused(at: Date())
                retryAfter = nil
                nextCloudRead = nil
            }
            scanFavorites()
            sync()
        } else {
            cancelPhotoScan()
            cancelRetry()
        }
    }

    func deferSetup() {
        UserDefaults.standard.set(true, forKey: pref + ".setup")
        scopeNeedsSetup = false
    }

    func enable(favorites: Bool) {
        guard accountID == boundOwner, !scope.isEmpty else { return }
        deferSetup()
        if !isEnabled { UserDefaults.standard.removeObject(forKey: backgroundTrackSinceKey) }
        isEnabled = true
        hasStarted = true
        UserDefaults.standard.set(true, forKey: pref + ".started")
        favoritesEnabled = favorites
        UserDefaults.standard.set(true, forKey: pref + ".enabled")
        UserDefaults.standard.set(favoritesEnabled, forKey: pref + ".favorites")
        openDiskIfNeeded()
        reconcileLocation()
        if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
        else if authorization == .authorizedWhenInUse, backgroundContinuousEnabled { manager.requestAlwaysAuthorization() }
        scanFavorites()
        sync()
    }

    func pause() {
        if isEnabled { companionVisitAccessRevision &+= 1 }
        isEnabled = false
        UserDefaults.standard.set(false, forKey: pref + ".enabled")
        UserDefaults.standard.removeObject(forKey: backgroundTrackSinceKey)
        stop()
        cancelPhotoScan()
    }

    // Reading the account journal does not grant permission to upload local recordings.
    private func loadBackgroundContinuousPreference() {
        let defaults = UserDefaults.standard
        showsSystemLocationIndicator = defaults.bool(forKey: pref + ".system-location-indicator")
        activityAssist = defaults.bool(forKey: pref + ".activity-assist")
        backgroundContinuousEnabled = (defaults.object(forKey: pref + ".background-continuous") as? Bool) ?? true
    }

    private var backgroundPolicy: FootprintBackgroundPolicy {
        FootprintBackgroundPolicy(authorization: authorization, automatic: isEnabled && backgroundContinuousEnabled,
                                  journey: walkSession != nil, showIndicator: showsSystemLocationIndicator)
    }

    /// Do not restart GPS, discard the previous fix or change an active walk
    /// when the traveler only changes the system indicator.
    func setSystemLocationIndicator(_ enabled: Bool) {
        guard accountID == boundOwner, !scope.isEmpty, authorization == .authorizedAlways else { return }
        UserDefaults.standard.set(enabled, forKey: pref + ".system-location-indicator")
        showsSystemLocationIndicator = enabled
        if isRunning { manager.showsBackgroundLocationIndicator = backgroundPolicy.requestsIndicator }
    }

    /// The traveler chooses whether Footprints keeps tracking in the background.
    /// Turning it on asks for Always access; turning it off keeps any explicit
    /// journey recording alive but stops ambient background sensing.
    func setBackgroundContinuous(_ enabled: Bool) {
        guard accountID == boundOwner, !scope.isEmpty else { return }
        UserDefaults.standard.set(enabled, forKey: pref + ".background-continuous")
        if !enabled || !backgroundContinuousEnabled {
            UserDefaults.standard.removeObject(forKey: backgroundTrackSinceKey)
        }
        backgroundContinuousEnabled = enabled
        if enabled, isEnabled {
            if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
            else if authorization == .authorizedWhenInUse { manager.requestAlwaysAuthorization() }
        }
        reconcileLocation()
    }

    private func loadCloudPreference() {
        let defaults = UserDefaults.standard
        // Starting a walk or importing history is never permission to upload.
        let preference = defaults.object(forKey: pref + ".cloud") as? Bool
        let readPreference = defaults.object(forKey: pref + ".cloudRead") as? Bool
        let mode = Self.journalSyncMode(
            connected: hasAccount && !Secrets.usesLocalOnlyRuntime, isMac: ProcessInfo.processInfo.isMac,
            sync: preference, read: readPreference
        )
        cloudEnabled = mode.sync
        automaticallyReadsCloud = mode.readOnly
    }

    nonisolated static func journalSyncMode(connected: Bool, isMac: Bool, sync: Bool?, read: Bool?) -> (sync: Bool, readOnly: Bool) {
        guard connected else { return (false, false) }
        let upload = sync == true
        return (upload, !upload && (read ?? true))
    }

    // A suggestion for the explicit Start action only. Refresh, login, replay,
    // guest import and background recording must never apply this default.
    nonisolated static func suggestRecordingSync(managedPhone: Bool, sync: Bool?, read: Bool?) -> Bool {
        sync ?? (managedPhone && read == nil)
    }

    var recordingSyncSuggestion: Bool {
        guard isAccountReady, !Secrets.usesLocalOnlyRuntime else { return false }
        let defaults = UserDefaults.standard
        return Self.suggestRecordingSync(
            managedPhone: !ProcessInfo.processInfo.isMac && EmailAccountService.sessionOrigin == nil,
            sync: defaults.object(forKey: pref + ".cloud") as? Bool,
            read: defaults.object(forKey: pref + ".cloudRead") as? Bool
        )
    }

    func setCloudReading(_ enabled: Bool) {
        guard !Secrets.usesLocalOnlyRuntime, isAccountReady, !cloudEnabled else { return }
        UserDefaults.standard.set(enabled, forKey: pref + ".cloudRead")
        PersonalSync.shared.changed()
        loadCloudPreference()
        if enabled {
            syncNow()
        } else {
            cancelSync()
        }
    }

    static func saveSignInCloudPreference(_ enabled: Bool, owner: String,
                                          applicationID: CFString = kCFPreferencesCurrentApplication) throws {
        let key = preferencePrefix(for: scopeKey(owner)) + ".cloud"
        CFPreferencesSetAppValue(key as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse, applicationID)
        guard CFPreferencesAppSynchronize(applicationID) else { throw EmailAccountService.Failure.storage }
    }

    func setCloud(_ enabled: Bool, keepReading: Bool = false) {
        guard !Secrets.usesLocalOnlyRuntime, accountID == boundOwner, !scope.isEmpty else { return }
        cloudEnabled = enabled && hasAccount
        automaticallyReadsCloud = !cloudEnabled && keepReading && hasAccount
        UserDefaults.standard.set(cloudEnabled, forKey: pref + ".cloud")
        PersonalSync.shared.changed()
        if !cloudEnabled { UserDefaults.standard.set(automaticallyReadsCloud, forKey: pref + ".cloudRead") }
        retryAfter = nil
        if !cloudEnabled { cancelSync() }
        if canReadCloud {
            syncNow()
        } else {
            syncFailed = false
        }
    }

    func requestAlways() { manager.requestAlwaysAuthorization() }

    func requestPhotos() async {
        guard isEnabled else { return }
        if !favoritesEnabled {
            favoritesEnabled = true
            UserDefaults.standard.set(true, forKey: pref + ".favorites")
        }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        photosAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        scanFavorites()
    }

    func setPhotoAlbum(_ id: String?) {
        guard journalIdentity != nil, id == nil || photosAuthorization == .authorized, photoAlbumID != id else { return }
        cancelPhotoScan()
        photoAlbumID = id
        UserDefaults.standard.set(id, forKey: pref + ".photoAlbum")
        scanFavorites()
    }

    func removeEntries(_ ids: [UUID], kind: FootprintEntry.Kind, for journal: FootprintJournalIdentity) async throws {
        guard journalIdentity == journal, let disk, !isClearingRoutes else { throw CancellationError() }
        let pending = !Secrets.usesLocalOnlyRuntime
        let removed: Int
        if hasAccount {
            let directory = disk.url.deletingLastPathComponent()
            removed = try await Task.detached(priority: .userInitiated) {
                try FootprintDisk(scope: journal.scope, directory: directory).removeEntries(ids, kind: kind, pending: pending)
            }.value
        } else {
            removed = try disk.removeEntries(ids, kind: kind, pending: pending)
        }
        guard journalIdentity == journal else { throw CancellationError() }
        guard removed > 0 else { return }
        clearAtlasCache()
        if kind == .point { resetTrackEvidence() }
        if kind == .photo { photoAccessRevision &+= 1 }
        if kind == .visit { postcardPrivacySnapshot = try? disk.postcardPrivacy() }
        if !hasAccount, hasUnownedPendingFootprints { hasUnownedPendingFootprints = (try? disk.hasEntries()) ?? true }
        companionVisitAccessRevision &+= 1
        reviewAccessRevision &+= 1
        revision += 1
        sync()
    }

    var historyScope: String { scope }

    var journalIdentity: FootprintJournalIdentity? {
        guard let boundGeneration, account.identityGeneration == boundGeneration,
              boundOwner == accountID, disk != nil else { return nil }
        return FootprintJournalIdentity(scope: scope, generation: boundGeneration)
    }

    var journalSnapshot: FootprintJournalSnapshot? {
        guard let journalIdentity, !isClearingRoutes else { return nil }
        return FootprintJournalSnapshot(journal: journalIdentity, accessRevision: reviewAccessRevision)
    }

    func postcardPrivacy(for journal: FootprintJournalIdentity) -> FootprintPostcardPrivacy? {
        guard journalIdentity == journal, !isClearingRoutes else { return nil }
        return postcardPrivacySnapshot
    }

    func reloadPostcardPrivacy(for journal: FootprintJournalIdentity) -> FootprintPostcardPrivacy? {
        guard journalIdentity == journal, !isClearingRoutes, let disk else { return nil }
        postcardPrivacySnapshot = try? disk.postcardPrivacy()
        return postcardPrivacySnapshot
    }

    func activityCorrections(for snapshot: FootprintJournalSnapshot) -> [String: FootprintActivity] {
        guard journalSnapshot == snapshot, let disk else { return [:] }
        return (try? disk.activityCorrections()) ?? [:]
    }

    func setActivityCorrection(_ activity: FootprintActivity?, eventID: String,
                               snapshot: FootprintJournalSnapshot) -> Bool {
        guard journalSnapshot == snapshot, let disk else { return false }
        guard (try? disk.setActivityCorrection(activity, eventID: eventID)) != nil else { return false }
        revision += 1
        return true
    }

    var canStartWalk: Bool {
        !ProcessInfo.processInfo.isMac && foreground && journalSnapshot != nil
            && (authorization == .authorizedWhenInUse || authorization == .authorizedAlways)
    }

    /// Live Core Location authorization, read straight from the manager. The
    /// cached `authorization` and the active walk only change once the delegate
    /// callback lands, so nothing may leave the device on that ordering alone
    /// when a permission is withdrawn mid-journey.
    var locationAuthorizationNow: CLAuthorizationStatus { manager.authorizationStatus }

    var canShareTravelEvidence: Bool {
        self === Self.shared && isAccountReady && isEnabled && isRunning &&
            (manager.authorizationStatus == .authorizedAlways ||
                (foreground && manager.authorizationStatus == .authorizedWhenInUse))
    }

    func permitsTravelEvidence(_ point: CLLocation) -> Bool {
        guard canShareTravelEvidence, point.horizontalAccuracy > 0, point.horizontalAccuracy <= 200,
              point.timestamp >= trackSince, captureScope.accepts(captureScope.id, at: point.timestamp) else { return false }
        let position = FootprintEntry(kind: .point, at: FootprintEntry.timestamp(point.timestamp),
                                      latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
                                      accuracy: point.horizontalAccuracy)
        return stopMemory?.protects(position) == false
    }

    func refreshTravelEvidence() {
        guard self === Self.shared, CompanionTravelSignals.shared.enabled,
              let point = [walkPoint, lastPoint].compactMap({ $0 }).max(by: { $0.timestamp < $1.timestamp }),
              permitsTravelEvidence(point) else { return }
        let walk = walkSession?.lastObservedAt == point.timestamp ? walkSession : nil
        CompanionTravelSignals.shared.receive(point, stage: walk?.stage.rawValue ?? "unknown",
            start: walk?.stageStartedAt, source: walk == nil ? "location" : "activity")
    }

    /// Only requested for a check with explicit nearby access. No coordinates or user entries leave the device.
    func checkSuggestions() -> [String] {
        let status = manager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse,
              isEnabled, isAccountReady, let walk = walkSession, let point = walkPoint,
              point.timestamp == walk.lastObservedAt, abs(point.timestamp.timeIntervalSinceNow) <= 120,
              let stopMemory else { return [] }
        let position = FootprintEntry(kind: .point, at: FootprintEntry.timestamp(point.timestamp),
                                      latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
                                      accuracy: point.horizontalAccuracy)
        guard !stopMemory.protects(position) else { return [] }
        let candidates = journeyCatalog.compactMap { entry -> (Double, String)? in
            guard !entry.isUserCreated, let coordinate = entry.coordinate else { return nil }
            let distance = point.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            guard distance.isFinite, distance <= 1000, distance > point.horizontalAccuracy else { return nil }
            return (distance, String(entry.shortName.prefix(80)))
        }
        return candidates.sorted { $0.0 < $1.0 }.prefix(8).map { $0.1 }
    }

    func useJourneyCatalog(_ experiences: [Experience]) {
        guard journeyCatalog != experiences else { return }
        journeyCatalog = experiences
        venues = FootprintLocalVenue.catalog(experiences)
    }

    func requestWalkLocationPermission() {
        guard foreground, authorization == .notDetermined else { return }
        manager.requestWhenInUseAuthorization()
    }

    @discardableResult
    func startWalk(now: Date = .now) -> Bool {
        guard canStartWalk, walkSession == nil, let disk else { return false }
        let walk = FootprintWalkSession(id: UUID(), startedAt: now)
        guard (try? disk.setActiveWalk(walk)) != nil else { return false }
        if !hasStarted {
            deferSetup()
            hasStarted = true
            UserDefaults.standard.set(true, forKey: pref + ".started")
        }
        walkSession = walk
        lastWalkUpdate = now
        lastJourneySample = nil
        journeyClassifier = FootprintJourneyClassifier()
        beginJourneyMotion(requestPermission: true)
        walkPoint = nil
        if isRunning, authorization == .authorizedWhenInUse {
            // Core Location must begin this user-initiated background session
            // while the app is in use. Reuse the recorder's existing manager.
            manager.stopUpdatingLocation()
            manager.allowsBackgroundLocationUpdates = true
            manager.startUpdatingLocation()
        }
        reconcileLocation()
        if LiveActivityService.shared.startFootprintWalk(id: walk.id, startedAt: now,
                                                          stage: walk.stage) {
            walkSession?.islandStartedAt = now
            try? disk.setActiveWalk(walkSession)
        }
        return true
    }

    func endWalk() {
        finishWalk()
        reconcileLocation()
    }

    private func finishWalk() {
        guard let walk = walkSession else { return }
        finishActiveStop()
        walkSession = nil
        walkPoint = nil
        lastWalkUpdate = nil
        lastJourneySample = nil
        journeyMotion?.stopActivityUpdates()
        journeyMotion = nil
        recentMotion = nil
        journeyClassifier = FootprintJourneyClassifier()
        try? disk?.setActiveWalk(nil)
        Task { await LiveActivityService.shared.endFootprintWalk(id: walk.id) }
    }

    private func reconcileWalk() {
        if let walk = walkSession, !walk.isCurrent(at: .now) { endWalk() }
        // A recorder restored after suspension may retain its activity. Old
        // sessions from another journal or an interrupted launch are closed.
        if walkSession == nil, journalSnapshot != nil, let disk, let saved = try? disk.activeWalk() {
            if saved.isCurrent(at: .now), !ProcessInfo.processInfo.isMac, hasJourneyLocationPermission {
                walkSession = saved
                // Sensors restart after a cold launch. A prior estimate is displayed
                // by ActivityKit until it goes stale, never reused as fresh evidence.
                journeyClassifier = FootprintJourneyClassifier()
                lastJourneySample = saved.lastObservedAt
                if authorization == .authorizedAlways || canStartWalk { beginJourneyMotion(requestPermission: false) }
                reconcileLocation()
            } else {
                try? disk.setActiveWalk(nil)
            }
        }
        // ActivityKit limits each projection to eight hours. On foreground
        // reentry renew a time-expired projection for the still active journey.
        // Before that limit a user's dismissal is respected.
        if var walk = walkSession, canStartWalk,
           let presented = walk.islandStartedAt, Date.now.timeIntervalSince(presented) >= 8 * 60 * 60,
           !LiveActivityService.shared.hasFootprintWalk(id: walk.id),
           LiveActivityService.shared.startFootprintWalk(id: walk.id, startedAt: walk.startedAt, stage: .unknown) {
            walk.islandStartedAt = .now
            walkSession = walk
            try? disk?.setActiveWalk(walk)
        }
        guard journalSnapshot != nil else { return }
        Task { @MainActor in
            await LiveActivityService.shared.removeOrphanedFootprintWalks(keeping: walkSession?.id)
        }
    }

    func setActivityAssist(_ enabled: Bool) {
        guard accountID == boundOwner, !scope.isEmpty, foreground, isEnabled, walkSession == nil else { return }
        activityAssist = enabled
        UserDefaults.standard.set(enabled, forKey: pref + ".activity-assist")
        reconcileMotion(request: enabled)
    }

    private var allowsPassiveMotion: Bool {
        activityAssist && isEnabled && isRunning && walkSession == nil && accountID == boundOwner &&
            PassiveSampling.permits(foreground: foreground, journey: false,
                                    background: backgroundContinuousEnabled, permission: manager.authorizationStatus)
    }

    private func stopPassiveMotion() {
        passiveMotion?.stopActivityUpdates()
        passiveMotion = nil
        passiveSignal = nil
        motionGeneration = UUID()
        recognition = PassiveRecognition()
    }

    private func reconcileMotion(request: Bool = false) {
        let status = CMMotionActivityManager.authorizationStatus()
        motionBlocked = !CMMotionActivityManager.isActivityAvailable() || status == .denied || status == .restricted
        guard allowsPassiveMotion, !motionBlocked,
              status == .authorized || (request && foreground && status == .notDetermined) else {
            if passiveMotion != nil || walkSession != nil { stopPassiveMotion() }
            return
        }
        guard passiveMotion == nil else { return }
        let token = UUID()
        motionGeneration = token
        let motion = CMMotionActivityManager()
        passiveMotion = motion
        motion.startActivityUpdates(to: .main) { [weak self] activity in
            let mode = activity.flatMap { Self.motionMode($0) }
            let start = activity?.startDate
            Task { @MainActor in
                guard let self, token == self.motionGeneration, self.allowsPassiveMotion else { return }
                guard CMMotionActivityManager.authorizationStatus() == .authorized else {
                    self.reconcileMotion()
                    return
                }
                let now = Date()
                self.passiveSignal = nil
                guard let mode, let start, start <= now else { return }
                self.passiveSignal = .init(mode: mode, at: now)
                if mode != .stationary, self.passive.resting || self.standardUpdatesPausedAt != nil {
                    self.passive = PassiveSampling()
                    self.tuneLocation()
                    self.resumeStandardUpdatesIfPaused(at: now)
                }
            }
        }
    }

    private nonisolated static func motionMode(_ activity: CMMotionActivity) -> FootprintJourneyClassifier.Motion? {
        guard activity.confidence != .low else { return nil }
        if activity.automotive { return .automotive }
        if activity.running { return .running }
        if activity.cycling { return .cycling }
        if activity.walking { return .walking }
        if activity.stationary { return .stationary }
        return nil
    }

    private func beginJourneyMotion(requestPermission: Bool) {
        guard CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() == .authorized ||
                (requestPermission && CMMotionActivityManager.authorizationStatus() == .notDetermined),
              let sessionID = walkSession?.id else { return }
        let motion = CMMotionActivityManager()
        journeyMotion = motion
        motion.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            let mode = Self.motionMode(activity)
            let at = activity.startDate
            Task { @MainActor in
                guard let self, self.walkSession?.id == sessionID else { return }
                self.recentMotion = mode.map { ($0, at) }
            }
        }
    }

    /// Writes confirmed stage transitions to the bounded local shadow log. No
    /// coordinates or place names are kept, and nothing is uploaded from here.
    private func recordStateShadow(stage: FootprintWalkActivityStage,
                                   motion: FootprintJourneyClassifier.Motion?,
                                   speed: Double?, accuracy: Double, at date: Date) {
        let key = pref + ".state-shadow"
        let defaults = UserDefaults.standard
        var log = FootprintStateShadowLog.decode(defaults.data(forKey: key))
        log.record(FootprintStateShadowEntry(at: date, stage: stage, motion: motion?.shadowName,
                                             speedMetersPerSecond: speed, horizontalAccuracyMeters: accuracy))
        if let data = log.encoded() { defaults.set(data, forKey: key) }
    }

    private func journeyPlace(near point: CLLocation) -> FootprintJourneyClassifier.Place? {
        let accuracy = point.horizontalAccuracy
        let position = FootprintEntry(kind: .point, at: FootprintEntry.timestamp(point.timestamp),
                                      latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
                                      accuracy: accuracy)
        guard allowsPublicLookup(position) else { return nil }
        if point.speed < 2.5 {
            switch FootprintLocalVenue.match(position, in: venues) {
            case .coffee: return .cafe
            case .outdoors: return .park
            default: break
            }
        }

        // A conservative interior radius of Nong Buak Haad Park, used by the
        // bundled Chiang Mai walk. A city name or a nearby park pin is insufficient.
        let park = CLLocation(latitude: 18.78262, longitude: 98.98043)
        if point.distance(from: park) + accuracy <= 50 { return .park }

        if (1.5...30).contains(point.speed), FootprintJourneyOcean.contains(point.coordinate) { return .water }
        return nil
    }

    private func observeSaved(_ point: CLLocation, entry: FootprintEntry, now: Date) {
        if walkSession != nil { updateWalk(with: point, now: now); return }
        guard isEnabled, let disk, let segment = entry.segment, point.horizontalAccuracy <= 35 else { return }
        let signal = passiveSignal.flatMap { signal in
            allowsPassiveMotion && CMMotionActivityManager.authorizationStatus() == .authorized
                ? signal.value(at: point.timestamp) : nil
        }
        let sample = FootprintJourneyClassifier.Sample(
            at: point.timestamp, latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
            accuracy: point.horizontalAccuracy, speed: point.speedAccuracy >= 0 && point.speedAccuracy <= 4 ? point.speed : nil,
            altitude: point.altitude, verticalAccuracy: point.verticalAccuracy, motion: signal, place: journeyPlace(near: point)
        )
        if let batch = recognition.observe(sample, id: entry.id, segment: segment),
           (try? disk.savePassiveEvidence(batch.activity, ids: batch.ids)) == true {
            revision += 1
            historyChanges.recordEvidence(from: batch.from, through: point.timestamp, revision: revision)
        }
    }

    private func updateWalk(with point: CLLocation, now: Date) {
        guard var walk = walkSession, point.timestamp >= walk.startedAt,
              (1...35).contains(point.horizontalAccuracy),
              (0...45).contains(now.timeIntervalSince(point.timestamp)),
              lastJourneySample.map({ point.timestamp.timeIntervalSince($0) >= 10 }) ?? true
        else { return }
        guard walk.isCurrent(at: now) else { endWalk(); return }
        lastJourneySample = point.timestamp

        let motion = recentMotion.flatMap { signal in
            (0...120).contains(point.timestamp.timeIntervalSince(signal.at)) ? signal.mode : nil
        }
        let speed = point.speedAccuracy >= 0 && point.speedAccuracy <= 4 ? point.speed : nil
        let sample = FootprintJourneyClassifier.Sample(
            at: point.timestamp, latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
            accuracy: point.horizontalAccuracy, speed: speed, altitude: point.altitude,
            verticalAccuracy: point.verticalAccuracy, motion: motion, place: journeyPlace(near: point)
        )
        guard let state = journeyClassifier.observe(sample), journeyClassifier.lastObservationSupportsState
        else { return }
        let previousState = walk.activity
        let previousObservation = walk.lastObservedAt
        if state.stage != previousState?.stage {
            recordStateShadow(stage: state.stage, motion: motion, speed: speed,
                              accuracy: point.horizontalAccuracy, at: point.timestamp)
        }
        if let last = walkPoint {
            let elapsed = point.timestamp.timeIntervalSince(last.timestamp)
            let distance = point.distance(from: last)
            let paceCeiling = state.stage == .running ? 5.0 : 2.8
            if (10...90).contains(elapsed), (0.55...paceCeiling).contains(distance / elapsed),
               state.stage == .walking || state.stage == .stroll || state.stage == .park
                || state.stage == .running || state.stage == .hiking {
                walk.distance += distance
            }
        }
        walkPoint = point
        walk.activity = state
        walk.lastObservedAt = point.timestamp
        walkSession = walk
        reconcileActiveStop(state: state, point: point)
        walk = walkSession ?? walk

        guard let disk else { return }
        let changed = state != previousState
        if state.stage != .unknown {
            let continuous = previousObservation.flatMap { previous in
                point.timestamp.timeIntervalSince(previous) <= 20 ? previous : nil
            }
            let evidenceStart = max(walk.startedAt, changed ? state.startedAt : (continuous ?? point.timestamp))
            if (try? disk.saveJourneyEvidence(FootprintActivity(state.stage), from: evidenceStart, through: point.timestamp)) == true {
                revision += 1
                historyChanges.recordEvidence(from: evidenceStart, through: point.timestamp, revision: revision)
            }
        }
        let shouldPublish = changed || (lastWalkUpdate.map { now.timeIntervalSince($0) >= 45 } ?? true)
        guard shouldPublish else { return }
        try? disk.setActiveWalk(walk)
        lastWalkUpdate = now
        let updated = walk
        Task {
            guard walkSession?.id == updated.id else { return }
            await LiveActivityService.shared.updateFootprintWalk(
                id: updated.id, stage: state.stage, distanceMeters: updated.distance,
                stageStartedAt: activeStop?.date ?? state.startedAt, observedAt: point.timestamp,
                stop: islandStop(for: updated.id)
            )
        }
    }

    func setPostcardProtection(_ protected: Bool, for entry: FootprintEntry,
                               journal: FootprintJournalIdentity) -> Bool {
        guard journalIdentity == journal, !isClearingRoutes, let disk, entry.kind == .visit else { return false }
        let succeeded = (try? disk.setPostcardProtection(protected, for: entry.id)) != nil
        guard reloadPostcardPrivacy(for: journal) != nil, succeeded else { return false }
        revision += 1
        if let activeStop, !allowsPublicLookup(activeStop) {
            activeStopLookup?.cancel()
            activeStopSuggestion = nil
            publishActiveStop()
        }
        return true
    }

    var companionVisitEvidenceScope: CompanionVisitEvidenceScope? {
        guard foreground, isEnabled, !isClearingRoutes, let journalIdentity,
              authorization == .authorizedAlways || authorization == .authorizedWhenInUse else { return nil }
        return CompanionVisitEvidenceScope(journal: journalIdentity, accessRevision: companionVisitAccessRevision)
    }

    var savedVisitEvidenceScope: CompanionVisitEvidenceScope? {
        guard !isClearingRoutes, let journalIdentity else { return nil }
        return CompanionVisitEvidenceScope(journal: journalIdentity, accessRevision: reviewAccessRevision)
    }

    var canClearDownloadedCopies: Bool { hasAccount && journalIdentity != nil && !isSyncing && !isClearingRoutes }

    func clearRoutes(for journal: FootprintJournalIdentity) async throws {
        guard journalIdentity == journal, let disk, !isClearingRoutes else { throw CancellationError() }
        let directory = disk.url.deletingLastPathComponent()
        let requested = FootprintEntry.timestamp(Date())
        let signedIn = hasAccount
        companionVisitAccessRevision &+= 1
        isClearingRoutes = true
        endWalk()
        cancelSync()
        defer {
            isClearingRoutes = false
            if journalIdentity == journal { nextCloudRead = nil }
            sync()
        }

        let cutoff: Int64
        if signedIn && !Secrets.usesLocalOnlyRuntime {
            struct Receipt: Decodable { let routes_cleared_through_ms: Int64 }
            let body = try JSONEncoder().encode(["through_ms": requested])
            let data = try await request("routes", method: "DELETE", body: body)
            cutoff = try JSONDecoder().decode(Receipt.self, from: data).routes_cleared_through_ms
            guard cutoff >= requested else { throw URLError(.badServerResponse) }
        } else {
            cutoff = requested
        }
        guard journalIdentity == journal else { throw CancellationError() }
        let advanced: Bool
        if signedIn {
            let scope = journal.scope
            advanced = try await Task.detached(priority: .userInitiated) {
                try FootprintDisk(scope: scope, directory: directory).clearRoutes(through: cutoff)
            }.value
        } else {
            // Finish before yielding so sign-in cannot seal a pre-cleanup guest archive.
            advanced = try disk.clearRoutes(through: cutoff)
        }
        guard journalIdentity == journal else { throw CancellationError() }
        if advanced { routesDidClear() }
        hasRejectedUploads = try disk.hasRejectedUploads()
        if !hasAccount && hasUnownedPendingFootprints { hasUnownedPendingFootprints = try disk.hasEntries() }
    }

    private func clearAtlasCache() {
        guard !scope.isEmpty else { return }
        Task { [scope] in await AtlasTileStore.shared.clear(scope: scope) }
    }

    private func routesDidClear() {
        clearAtlasCache()
        endWalk()
        companionVisitAccessRevision &+= 1
        reviewAccessRevision &+= 1
        resetTrackEvidence()
        revision += 1
    }

    func clearDownloadedCopies(for expectedJournal: FootprintJournalIdentity) throws -> Int {
        guard canClearDownloadedCopies, journalIdentity == expectedJournal, let disk else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let removed = try disk.clearDownloadedCopies()
        if removed > 0 {
            clearAtlasCache()
            companionVisitAccessRevision &+= 1
            reviewAccessRevision &+= 1
            nextCloudRead = Date().addingTimeInterval(60)
            revision += 1
        }
        return removed
    }

    func sampleCount(in window: DateInterval) async throws -> Int? {
        try await readHistory { try FootprintDisk.sampleCount(at: $0, in: window) }
    }

    func localSummary() async throws -> FootprintLocalSummary? {
        try await readHistory { try FootprintDisk.localSummary(at: $0) }
    }

    func recentMapPreview(calendar: Calendar) async throws -> FootprintHistory {
        let memory = stopMemory
        return try await readHistory { url in
            let entries = try FootprintDisk.mapEntries(at: url, calendar: calendar)
            return FootprintHistory(entries: entries.map { Self.displayStopLabel($0, memory: memory) }, calendar: calendar)
        } ?? FootprintHistory()
    }

    func mapHistory(cities: [FootprintCity], calendar: Calendar, previous: FootprintHistory,
                    since previousRevision: Int?, through revision: Int) async throws -> FootprintHistory {
        let memory = stopMemory
        let changes = previousRevision.flatMap { historyChanges.changes(since: $0, through: revision) }
        return try await readHistory { url in
            if let changes, previous.calendar == calendar, previous.catalog == cities {
                let dates = previous.affectedDays(changes)
                let entries = try FootprintDisk.mapEntries(at: url, calendar: calendar, days: dates)
                return previous.replacing(dates, with: entries.map { Self.displayStopLabel($0, memory: memory) })
            }
            var entries = try FootprintDisk.history(at: url, includePhotos: true)
            // Mutate just the stops, without allocating a second lifetime-sized
            // array of points while constructing the per-day index.
            for index in entries.indices where entries[index].kind == .visit {
                entries[index] = Self.displayStopLabel(entries[index], memory: memory)
            }
            return FootprintHistory(entries: entries, cities: cities, calendar: calendar)
        } ?? FootprintHistory()
    }

    func atlasChanges(since revision: Int?) -> FootprintHistoryChanges.Delta? {
        revision.flatMap { historyChanges.changes(since: $0, through: self.revision) }
    }

    func atlasDay(on date: Date, calendar: Calendar, period: AtlasPeriod = .day) async throws -> AtlasDay {
        guard let day = period.interval(through: date, calendar: calendar) else { throw CocoaError(.fileReadUnknown) }
        let range = FootprintEntry.timestamp(day.start)..<FootprintEntry.timestamp(day.end)
        let venues = self.venues
        let privacy = postcardPrivacySnapshot
        let memory = stopMemory
        guard let page = try await readHistory({ url in
            let entries = try FootprintDisk.history(at: url, includePhotos: true, range: range)
            try Task.checkCancellation()
            let map = FootprintDayStory.map(entries.map { Self.displayStopLabel($0, memory: memory) })
            let corrections = (try? FootprintDisk.activityCorrections(at: url)) ?? [:]
            let story = FootprintDayStory(day: map, interval: day, corrections: corrections,
                                          allowGaps: !entries.contains { $0.deleted == true },
                                          venues: venues, memory: memory, privacy: privacy)
            return AtlasDay(map, story: story, period: period, calendar: calendar, interval: day)
        }) else { throw CancellationError() }
        return page
    }

    func latestMemory(before boundary: Date) async throws -> Date? {
        try await readHistory { try FootprintDisk.latestMemory(at: $0, before: boundary) } ?? nil
    }

    func memory(on date: Date) async throws -> AutomaticMemory {
        guard let interval = Calendar.current.dateInterval(of: .day, for: date) else { return .init() }
        return try await readHistory { try FootprintDisk.memory(at: $0, day: interval) } ?? .init()
    }

    func journalDay(on date: Date, allowedEntryIDs: Set<UUID>?, preview: Bool) async throws
        -> (map: FootprintMapDay, hasMore: Bool, story: FootprintDayStory) {
        guard let day = Calendar.current.dateInterval(of: .day, for: date) else { return (FootprintMapDay(), false, FootprintDayStory()) }
        let range = FootprintEntry.timestamp(day.start)..<FootprintEntry.timestamp(day.end)
        let venues = self.venues
        let privacy = postcardPrivacySnapshot
        let memory = stopMemory
        return try await readHistory { url in
            let raw = try FootprintDisk.history(at: url, includePhotos: !preview, range: range)
            let map = FootprintDayStory.map(raw.map { Self.displayStopLabel($0, memory: memory) }, allowed: allowedEntryIDs)
            let corrections = (try? FootprintDisk.activityCorrections(at: url)) ?? [:]
            let story = FootprintDayStory(day: map, interval: day, corrections: corrections,
                                          allowGaps: allowedEntryIDs == nil && !raw.contains { $0.deleted == true },
                                          venues: venues, memory: memory, privacy: privacy)
            let hasMore = preview ? try FootprintDisk.hasPhotos(at: url, in: range) : false
            return (map, hasMore, story)
        } ?? (FootprintMapDay(), false, FootprintDayStory())
    }

    func reviewHistory(now: Date, calendar: Calendar) async throws -> FootprintReview {
        let window = FootprintReview.Window(now: now, calendar: calendar)
        let memory = stopMemory
        return try await readHistory { url in
            let entries = try FootprintDisk.reviewEntries(at: url, window: window)
            return FootprintReview(entries: entries.map { Self.displayStopLabel($0, memory: memory) },
                                   now: now, calendar: calendar)
        } ?? FootprintReview(entries: [], now: now, calendar: calendar)
    }

    func companionVisitHistory(on day: DateInterval) async throws -> [FootprintEntry]? {
        guard let expectedScope = companionVisitEvidenceScope else { return nil }
        let visits = try await readSavedVisits(on: day)
        guard companionVisitEvidenceScope == expectedScope else { throw CancellationError() }
        return visits
    }

    func savedVisitHistory(on day: DateInterval) async throws -> [FootprintEntry]? {
        guard day.duration > 0, let expectedScope = savedVisitEvidenceScope else { return nil }
        let memory = stopMemory
        let privacy = postcardPrivacySnapshot
        let visits = try await readHistory { url in
            let range = FootprintEntry.timestamp(day.start)..<FootprintEntry.timestamp(day.end)
            let records = try FootprintDisk.companionVisits(at: url, in: range, includeOpen: true)
            return records.map { visit in
                var display = visit
                display.nightStay = Self.nightStay(for: visit, within: day, at: url, memory: memory, privacy: privacy)
                return display
            }
        }
        guard savedVisitEvidenceScope == expectedScope, memory == stopMemory, privacy == postcardPrivacySnapshot else { throw CancellationError() }
        return visits
    }

    /// Read only the relevant hours on the history queue. Evidence failures
    /// suppress the hint without preventing the ordinary visit from displaying.
    private nonisolated static func nightStay(for visit: FootprintEntry, within scope: DateInterval? = nil,
                                              at url: URL, memory: FootprintStopMemory?,
                                              privacy: FootprintPostcardPrivacy?) -> FootprintNightStay? {
        guard let night = FootprintNightStay.window(for: visit, within: scope), !Task.isCancelled else { return nil }
        let range = FootprintEntry.timestamp(night.start)..<FootprintEntry.timestamp(night.end)
        guard let records = try? FootprintDisk.history(at: url, includePhotos: false, range: range),
              let corrections = try? FootprintDisk.activityCorrections(at: url) else { return nil }
        return FootprintNightStay.evaluate(visit, during: night, memory: memory, privacy: privacy,
                                           entries: records, corrections: corrections)
    }

    private func readSavedVisits(on day: DateInterval, includeOpen: Bool = false) async throws -> [FootprintEntry]? {
        guard day.duration > 0 else { return nil }
        let window = FootprintEntry.timestamp(day.start)..<FootprintEntry.timestamp(day.end)
        return try await readHistory { try FootprintDisk.companionVisits(at: $0, in: window, includeOpen: includeOpen) }
    }

    func photoPreview(for entry: FootprintEntry) async -> Data? {
        try? await readHistory { url in
            try FootprintDisk.photoPreview(at: url, id: entry.id, version: entry.version)
        } ?? nil
    }

    func namedVisits(before entry: FootprintEntry) async -> [FootprintEntry] {
        (try? await readHistory { url in
            try FootprintDisk.namedVisits(at: url, before: entry.at)
        }) ?? []
    }

    private func readHistory<Value: Sendable>(_ read: @escaping @Sendable (URL) throws -> Value) async throws -> Value? {
        guard let url = disk?.url else {
            if storageFailed { throw CocoaError(.fileReadUnknown) }
            return nil
        }
        let scope = scope
        let generation = account.identityGeneration
        let task = Task.detached(priority: .userInitiated) { try read(url) }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        guard scope == self.scope, accountID == boundOwner,
              generation == account.identityGeneration, !Task.isCancelled else { throw CancellationError() }
        return result
    }

    private func openDiskIfNeeded() {
        guard !preparedJournal, !scope.isEmpty else { return }
        do {
            let defaults = UserDefaults.standard
            let guest = try FootprintDisk(scope: Self.guestScope)
            if hasAccount {
                let isOwner = try guest.sealGuestJournal(for: scope, mayClaim: !guest.hasPriorAccountJournal)
                let target = try FootprintDisk(scope: scope)
                if isOwner {
                    if try target.metadata("guest_imported") == nil {
                        importGuestHistory(from: guest.url.deletingLastPathComponent(), into: scope)
                        return
                    }
                    photoIdentityScope = Self.guestScope
                    let guestPref = "footprints.v1." + Self.guestScope
                    for suffix in [".setup", ".started", ".enabled", ".favorites", ".photoAlbum", ".background-continuous"] {
                        if defaults.object(forKey: pref + suffix) == nil,
                           let value = defaults.object(forKey: guestPref + suffix) {
                            defaults.set(value, forKey: pref + suffix)
                        }
                    }
                }
                hasUnclaimedHistory = try guest.hasEntries()
                disk = target
            } else {
                let unclaimed = try guest.metadata("guest_owner") == nil
                hasUnownedPendingFootprints = try unclaimed && !guest.hasPriorAccountJournal && guest.hasEntries()
                disk = guest
            }
            hasStarted = defaults.bool(forKey: pref + ".started")
            isEnabled = defaults.bool(forKey: pref + ".enabled")
            favoritesEnabled = (defaults.object(forKey: pref + ".favorites") as? Bool) ?? !hasStarted
            photoAlbumID = defaults.string(forKey: pref + ".photoAlbum")
            loadCloudPreference()
            loadBackgroundContinuousPreference()
            scopeNeedsSetup = !isEnabled && !defaults.bool(forKey: pref + ".setup")
            lastSync = defaults.object(forKey: pref + ".sync") as? Date
            lastUpload = defaults.object(forKey: pref + ".upload") as? Date
            hasRejectedUploads = try disk?.hasRejectedUploads() ?? false
            stopMemory = try? disk?.stopMemory()
            postcardPrivacySnapshot = try? disk?.postcardPrivacy()
            storageFailed = false
            preparedJournal = true
        } catch {
            disk = nil
            storageFailed = true
        }
    }

    private func importGuestHistory(from directory: URL, into targetScope: String) {
        guard guestImport == nil else { return }
        let guestScope = Self.guestScope
        let work = Task.detached(priority: .utility) {
            let source = try FootprintDisk(scope: guestScope, directory: directory)
            let target = try FootprintDisk(scope: targetScope, directory: directory)
            try target.importGuestJournal(source, scope: targetScope)
        }
        guestImport = Task { [weak self] in
            let result = await work.result
            guard let self else { return }
            self.guestImport = nil
            guard self.scope == targetScope, self.accountID == self.boundOwner else { return }
            switch result {
            case .success:
                self.stopMemory = try? self.disk?.stopMemory()
                self.postcardPrivacySnapshot = try? self.disk?.postcardPrivacy()
                self.revision += 1
                self.refresh(foreground: self.foreground)
            case .failure:
                self.storageFailed = true
                self.scheduleRetry(at: Date().addingTimeInterval(30))
            }
        }
    }

    private func refreshLocationAuthorization() {
        let status = manager.authorizationStatus
        if authorization != status { companionVisitAccessRevision &+= 1 }
        authorization = status
        if authorization != .authorizedAlways {
            UserDefaults.standard.removeObject(forKey: backgroundTrackSinceKey)
        }
    }

    private var hasJourneyLocationPermission: Bool {
        authorization == .authorizedAlways || authorization == .authorizedWhenInUse
    }

    private func tuneLocation() {
        let resting = passive.resting && !foreground && walkSession == nil
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled && !foreground
        let accuracy = resting ? kCLLocationAccuracyHundredMeters : kCLLocationAccuracyNearestTenMeters
        let distance = walkSession != nil ? kCLDistanceFilterNone : passive.distanceFilter(lowPower: lowPower)
        if manager.desiredAccuracy != accuracy { manager.desiredAccuracy = accuracy }
        if manager.distanceFilter != distance { manager.distanceFilter = distance }
    }

    private func reconcileLocation() {
        if let walk = walkSession, !walk.isCurrent(at: .now) || !hasJourneyLocationPermission {
            finishWalk()
        }
        let activeWalk = walkSession != nil
        guard isEnabled || activeWalk, disk != nil,
              PassiveSampling.permits(foreground: foreground, journey: activeWalk,
                                      background: backgroundContinuousEnabled, permission: authorization)
        else { stop(); return }
        if activeWalk, journeyMotion == nil { beginJourneyMotion(requestPermission: false) }
        let policy = backgroundPolicy
        manager.pausesLocationUpdatesAutomatically = policy.pausesAutomatically
        // Reuse the existing location subscription; short fixes are accepted only
        // during an explicit journey, including stationary evidence.
        if activeWalk || foreground { passive = PassiveSampling() }
        tuneLocation()
        let background = policy.monitorsVisits
        if manager.showsBackgroundLocationIndicator != policy.requestsIndicator {
            manager.showsBackgroundLocationIndicator = policy.requestsIndicator
        }
        if manager.allowsBackgroundLocationUpdates != policy.allowsUpdates {
            manager.allowsBackgroundLocationUpdates = policy.allowsUpdates
        }
        if !isRunning || background != monitoringBackground {
            let defaults = UserDefaults.standard
            let previous = defaults.object(forKey: backgroundTrackSinceKey) as? Date
            let now = Date()
            trackSince = FootprintCaptureScope.trackWindowStart(background: background, previousAlwaysStart: previous, now: now)
            if background { defaults.set(trackSince, forKey: backgroundTrackSinceKey) }
            if isRunning {
                if standardUpdatesPausedAt != nil {
                    resumeStandardUpdatesIfPaused(at: now)
                } else {
                    segment = UUID()
                    lastPoint = nil
                }
            } else {
                isRunning = true
                manager.startUpdatingLocation()
            }
        }
        if background != monitoringBackground {
            monitoringBackground = background
            if background {
                manager.startMonitoringVisits()
                manager.startMonitoringSignificantLocationChanges()
            } else {
                manager.stopMonitoringVisits()
                manager.stopMonitoringSignificantLocationChanges()
            }
        }
        reconcileMotion()
    }

    private func resumeStandardUpdatesIfPaused(at signal: Date) {
        guard isRunning, let paused = standardUpdatesPausedAt, signal >= paused else { return }
        standardUpdatesPausedAt = nil
        segment = UUID()
        lastPoint = nil
        manager.stopUpdatingLocation()
        manager.startUpdatingLocation()
    }

    private func resetTrackEvidence() {
        stopPassiveMotion()
        passive = PassiveSampling()
        journeyClassifier = FootprintJourneyClassifier()
        lastJourneySample = nil
        walkPoint = nil
        recentMotion = nil
        segment = UUID()
        lastPoint = nil
        if isRunning {
            tuneLocation()
            reconcileMotion()
        }
    }

    private func stop() {
        finishWalk()
        if isRunning {
            manager.stopUpdatingLocation()
            manager.allowsBackgroundLocationUpdates = false
            manager.showsBackgroundLocationIndicator = false
        }
        if monitoringBackground {
            manager.stopMonitoringVisits()
            manager.stopMonitoringSignificantLocationChanges()
        }
        nextPassiveUpload = .distantPast
        isRunning = false
        monitoringBackground = false
        resetTrackEvidence()
        trackSince = .distantFuture
        standardUpdatesPausedAt = nil
    }

    private func save(_ entry: FootprintEntry) -> Bool {
        guard let disk else { return false }
        do {
            guard try disk.save(entry, pending: !Secrets.usesLocalOnlyRuntime) else { return false }
            if entry.kind == .visit, postcardPrivacySnapshot?.protects(entry.id) == true {
                postcardPrivacySnapshot = try? disk.postcardPrivacy()
            }
            revision += 1
            historyChanges.record([entry], revision: revision)
            if !hasAccount, !hasUnownedPendingFootprints, try disk.metadata("guest_owner") == nil {
                hasUnownedPendingFootprints = !disk.hasPriorAccountJournal
            }
            return true
        }
        catch { storageFailed = true; return false }
    }

    private func record(samples: [CLLocation], from captureID: UUID) {
        if let walk = walkSession, !walk.isCurrent(at: .now) { endWalk() }
        let permission = manager.authorizationStatus
        guard captureScope.id == captureID, isEnabled || walkSession != nil, isRunning, let disk,
              account.identity?.userID == boundOwner,
              PassiveSampling.permits(foreground: foreground, journey: walkSession != nil,
                                      background: backgroundContinuousEnabled, permission: permission) else { return }
        let now = Date()
        let before = revision
        var precedingIsolated: FootprintEntry?
        for point in samples.sorted(by: { $0.timestamp < $1.timestamp }) {
            if point.timestamp >= trackSince, point.timestamp <= now,
               captureScope.accepts(captureID, at: point.timestamp) {
                resumeStandardUpdatesIfPaused(at: point.timestamp)
                if !foreground && walkSession == nil && now.timeIntervalSince(point.timestamp) < 120 {
                    passive.observe(point)
                    tuneLocation()
                }
            }
            guard captureScope.acceptsTrack(captureID, sample: point, since: trackSince, now: now),
                  walkSession != nil || PassiveSampling.useful(point, after: lastPoint, now: now) else { continue }
            var entry = FootprintEntry(kind: .point, at: FootprintEntry.timestamp(point.timestamp),
                                       latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
                                       accuracy: point.horizontalAccuracy, segment: segment)
            let elapsed = lastPoint.map { point.timestamp.timeIntervalSince($0.timestamp) }
            if let lastPoint, let elapsed, elapsed > 0 {
                let distance = point.distance(from: lastPoint)
                // Disk timestamps are milliseconds. Two callbacks in that same tick are one observation.
                guard entry.at > FootprintEntry.timestamp(lastPoint.timestamp) else { continue }
                guard elapsed >= 60 || distance >= (walkSession == nil ? min(18, manager.distanceFilter) : 18) else {
                    updateWalk(with: point, now: now)
                    continue
                }
                let verifiedFlightLeg = walkSession?.stage == .flight && (1...180).contains(elapsed)
                    && distance / elapsed <= 350
                if !verifiedFlightLeg && FootprintEntry.startsNewSegment(elapsed: elapsed, distance: distance) {
                    entry.segment = UUID()
                }
                if save(entry) {
                    segment = entry.segment ?? segment
                    self.lastPoint = point
                    observeSaved(point, entry: entry, now: now)
                }
            } else {
                do {
                    let stationary = walkSession == nil && lastPoint == nil && !PassiveSampling.reliableMovement(point)
                    guard let prepared = try disk.trackPointForInsertion(entry, followingIsolated: precedingIsolated,
                                                                        suppressDrift: stationary),
                          save(prepared.entry) else { continue }
                    precedingIsolated = prepared.isIsolated ? prepared.entry : nil
                    if !prepared.hasNewer && lastPoint == nil { lastPoint = point }
                    if !prepared.hasNewer { observeSaved(point, entry: prepared.entry, now: now) }
                } catch { storageFailed = true }
            }
        }
        guard revision != before || walkSession != nil else { return }
        refreshTravelEvidence()
        if foreground || walkSession != nil || now >= nextPassiveUpload {
            nextPassiveUpload = now.addingTimeInterval(180)
            sync()
        }
    }

    func confirmStop(_ item: FootprintEntry, name: String, remember: Bool, isCafe: Bool = false,
                     suggestedIcon: FootprintStopIcon? = nil, placeVisitIDs: [UUID] = [], requireCurrent: Bool = false,
                     journal: FootprintJournalIdentity) -> Bool {
        let name = Self.footprintLabel(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard journalSnapshot?.journal == journal, let disk, var memory = stopMemory else { return false }
        let stored = try? disk.visit(id: item.id)
        guard var visit = stored ?? activeStop.flatMap({ $0.id == item.id ? $0 : nil }),
              !memory.protects(visit) else { return false }

        if requireCurrent && (visit.version != item.version || !allowsPublicLookup(visit)) { return false }
        let otherIDs = Set(placeVisitIDs).subtracting([item.id])
        var otherVisits: [FootprintEntry] = []
        for id in otherIDs {
            guard let entry = try? disk.visit(id: id), !memory.protects(entry) else { return false }
            otherVisits.append(entry)
        }

        let ids = otherIDs.union([item.id])
        let previous = memory.anchors.last { $0.privatePlace == nil && ids.contains($0.sourceVisit) }
        let icon = suggestedIcon ?? previous?.suggestedIcon
        let cafe = isCafe || (suggestedIcon == nil && previous?.isCafe == true)
        memory.anchors.removeAll { $0.privatePlace == nil && ids.contains($0.sourceVisit) }
        if remember, !name.isEmpty,
           let anchor = FootprintStopAnchor(entry: visit, name: name, isCafe: cafe, suggestedIcon: icon) {
            memory.remember(anchor)
        } else {
            for id in ids { memory.skip(id) }
        }

        let label = name.isEmpty ? nil : name
        let version = FootprintEntry.timestamp(Date())
        func renamed(_ entry: FootprintEntry) -> FootprintEntry {
            var updated = entry
            if updated.label != label { updated.confirmedPurpose = nil }
            updated.label = label
            updated.version = max(entry.version + 1, version)
            return updated
        }
        let changed = visit.label != label
        if changed { visit = renamed(visit) }
        let otherChanges = otherVisits.filter { $0.label != label }.map(renamed)
        guard commitStopMemory(memory, visit: stored != nil && changed ? visit : nil, otherVisits: otherChanges)
        else { return false }
        if activeStop?.id == visit.id {
            activeStop = visit
            activeStopSuggestion = nil
            publishActiveStop()
        }
        return true
    }

    func setPurpose(_ purpose: VisitPurpose?, for item: FootprintEntry, journal: FootprintJournalIdentity) -> Bool {
        guard journalSnapshot?.journal == journal, let disk, let memory = stopMemory,
              var visit = try? disk.visit(id: item.id), visit.version == item.version,
              let label = item.label, !label.isEmpty, allowsPublicLookup(visit),
              visit.label == label || (visit.label == nil && memory.matchingPublicPlace(for: visit)?.name == label)
        else { return false }
        visit.label = label
        visit.confirmedPurpose = purpose
        visit.version = max(visit.version + 1, FootprintEntry.timestamp(Date()))
        return commitStopMemory(memory, visit: visit)
    }

    func setPrivatePlace(_ role: FootprintPrivatePlace?, for item: FootprintEntry,
                         journal: FootprintJournalIdentity) -> Bool {
        guard journalSnapshot?.journal == journal, let disk, var memory = stopMemory,
              let visit = (try? disk.visit(id: item.id)) ?? activeStop.flatMap({ $0.id == item.id ? $0 : nil })
        else { return false }
        if let role {
            guard let anchor = FootprintStopAnchor(entry: visit, privatePlace: role) else { return false }
            let previousID = memory.matchingPrivatePlace(for: visit)?.id
            memory.anchors.removeAll { $0.sourceVisit == item.id || $0.id == previousID }
            memory.remember(anchor)
        } else {
            guard let anchor = memory.matchingPrivatePlace(for: visit) else { return true }
            memory.anchors.removeAll { $0.id == anchor.id }
        }
        var cleared: FootprintEntry?
        if role != nil, visit.confirmedPurpose != nil {
            var copy = visit
            copy.confirmedPurpose = nil
            copy.version = max(visit.version + 1, FootprintEntry.timestamp(Date()))
            cleared = copy
        }
        guard commitStopMemory(memory, visit: cleared) else { return false }
        if let activeStop, memory.protects(activeStop) {
            activeStopSuggestion = nil
            activeStopLookup?.cancel()
            activeStopLookup = nil
        }
        publishActiveStop()
        return true
    }

    func skipStop(_ item: FootprintEntry, journal: FootprintJournalIdentity) {
        guard journalSnapshot?.journal == journal, var memory = stopMemory else { return }
        memory.skip(item.id)
        if commitStopMemory(memory), activeStop?.id == item.id {
            activeStopSuggestion = nil
            publishActiveStop()
        }
    }

    private func commitStopMemory(_ memory: FootprintStopMemory, visit: FootprintEntry? = nil,
                                  otherVisits: [FootprintEntry] = []) -> Bool {
        guard let disk else { return false }
        do {
            try disk.saveStopMemory(memory, visit: visit, otherVisits: otherVisits,
                                    pending: !Secrets.usesLocalOnlyRuntime)
            stopMemory = memory
            PersonalSync.shared.changed()
            cachedStopSuggestions.removeAll()
            postcardPrivacySnapshot = try? disk.postcardPrivacy()
            revision += 1
            if visit != nil || !otherVisits.isEmpty { sync() }
            return true
        } catch { return false }
    }

    func privateRole(for visit: FootprintEntry) -> FootprintPrivatePlace? {
        stopMemory?.matchingPrivatePlace(for: visit)?.privatePlace
    }

    var savedPrivatePlaces: [FootprintPrivatePlace] {
        guard journalSnapshot != nil else { return [] }
        return FootprintPrivatePlace.allCases.filter { role in
            stopMemory?.anchors.contains(where: { $0.privatePlace == role }) == true
        }
    }

    func removePrivatePlace(_ role: FootprintPrivatePlace, journal: FootprintJournalIdentity) -> Bool {
        guard journalSnapshot?.journal == journal, var memory = stopMemory else { return false }
        memory.anchors.removeAll { $0.privatePlace == role }
        guard commitStopMemory(memory) else { return false }
        publishActiveStop()
        return true
    }

    func streets(for owner: FootprintJournalIdentity) -> [FriendStreet]? {
        guard owner == journalIdentity, !isClearingRoutes, let disk else { return nil }
        return try? disk.streets()
    }

    func saveStreet(_ street: FriendStreet, in owner: FootprintJournalIdentity,
                    replacing expected: [FriendStreet]) -> [FriendStreet]? {
        guard let disk, streets(for: owner) == expected else { return nil }
        let updated = [street] + expected.filter { $0.id != street.id }
        do {
            try disk.setStreets(updated)
            return updated
        } catch { return nil }
    }

    func walkCandidates(_ entries: [FootprintEntry], journal: FootprintJournalSnapshot) -> [FootprintEntry] {
        guard journal == journalSnapshot else { return [] }
        return WalkRecommendation.candidates(entries, privacy: postcardPrivacySnapshot, memory: stopMemory)
    }

    private func allowsPublicLookup(_ entry: FootprintEntry) -> Bool {
        stopMemory?.protects(entry) == false && postcardPrivacySnapshot?.shareableEntries([entry]).isEmpty == false
    }

    func setStopIcon(_ icon: FootprintStopIcon?, for item: FootprintEntry, placeVisitIDs: [UUID] = [],
                     journal: FootprintJournalIdentity) -> Bool {
        guard journalSnapshot?.journal == journal, let disk, var memory = stopMemory else { return false }
        for id in Set(placeVisitIDs + [item.id]) {
            guard let entry = try? disk.visit(id: id) else { return false }
            memory.setIcon(icon, for: entry)
        }
        return commitStopMemory(memory)
    }

    func isProtectedStop(_ entry: FootprintEntry) -> Bool { !allowsPublicLookup(entry) }

    func reviewPresentation(of entry: FootprintEntry) -> FootprintEntry {
        displayedVisit(id: entry.id) ?? entry
    }

    func displayedVisit(id: UUID) -> FootprintEntry? {
        guard journalSnapshot != nil, let entry = try? disk?.visit(id: id) else { return nil }
        return Self.displayStopLabel(entry, memory: stopMemory)
    }

    func displayedVisit(id: UUID, journal: FootprintJournalIdentity) async -> FootprintEntry? {
        guard journalSnapshot?.journal == journal else { return nil }
        let entry: FootprintEntry? = try? await readHistory { try FootprintDisk.visit(at: $0, id: id) } ?? nil
        guard let entry, journalSnapshot?.journal == journal, !Task.isCancelled else { return nil }
        return Self.displayStopLabel(entry, memory: stopMemory)
    }

    private nonisolated static func displayStopLabel(_ entry: FootprintEntry, memory: FootprintStopMemory?) -> FootprintEntry {
        guard entry.kind == .visit else { return entry }
        var display = entry
        display.localPlaceID = memory?.placeID(for: entry)
        display.stopIcon = memory?.icon(for: entry)
        display.suggestedStopIcon = memory?.automaticIcon(for: entry)
        if let role = memory?.matchingPrivatePlace(for: entry)?.privatePlace {
            display.label = role.title
        } else if entry.label == nil, entry.displayedMinutes != nil,
                  let known = memory?.matchingPublicPlace(for: entry) {
            display.label = known.name
        }
        return display
    }

    private func canLookUpStop(_ item: FootprintEntry) -> Bool {
        foreground || (walkSession != nil && activeStop?.id == item.id && hasJourneyLocationPermission)
    }

    func stopSuggestions(for item: FootprintEntry, journal: FootprintJournalIdentity,
                         includeNamed: Bool = false) async -> FootprintStopSuggestion {
        guard canLookUpStop(item), journalSnapshot?.journal == journal, let memory = stopMemory,
              (includeNamed || !memory.skipped.contains(item.id)), allowsPublicLookup(item),
              let coordinate = item.coordinate, let accuracy = item.accuracy, (1...65).contains(accuracy),
              includeNamed || item.label == nil else { return .init() }
        if let cached = cachedStopSuggestions[item.id], cached.version == item.version,
           Date.now.timeIntervalSince(cached.at) < 300 { return cached.value }
        if let role = await suggestedPrivatePlace(for: item, memory: memory) {
            return journalSnapshot?.journal == journal && !Task.isCancelled ? .init(privatePlace: role) : .init()
        }
        guard canLookUpStop(item), journalSnapshot?.journal == journal, stopMemory == memory, !Task.isCancelled else { return .init() }
        var input = item
        if input.end == nil { input.end = input.at + 600_000 }
        let previouslyNamed = await namedVisits(before: input)
        guard canLookUpStop(item), journalSnapshot?.journal == journal, stopMemory == memory, allowsPublicLookup(item),
              !Task.isCancelled else { return .init() }
        let local = input.placeCandidates(from: journeyCatalog, previouslyNamed: previouslyNamed)
        let searchRadius = Int(max(60, accuracy + 30))
        let results = (try? await MapKitPOIService().fetchPOIs(near: coordinate, radiusMeters: searchRadius)) ?? []
        guard canLookUpStop(item), journalSnapshot?.journal == journal, stopMemory == memory,
              allowsPublicLookup(item), !Task.isCancelled
        else { return .init() }
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let mapped = results.map { poi in
            FootprintPlaceCandidate(id: "mapkit:" + String(poi.id), name: poi.name,
                                    address: poi.tags["addr"],
                                    distance: location.distance(from: CLLocation(latitude: poi.lat, longitude: poi.lon)),
                                    isCafe: poi.tags["amenity"] == "cafe", latitude: poi.lat, longitude: poi.lon,
                                    icon: FootprintStopIcon.forPOI(poi.tags))
        }
        let places = FootprintStopSuggestion.ranked(mapped + local, accuracy: accuracy)
        let privacy = postcardPrivacySnapshot
        var night: FootprintNightStay?
        if FootprintNightStay.window(for: item) != nil {
            night = try? await readHistory { url in
                Self.nightStay(for: item, at: url, memory: memory, privacy: privacy)
            } ?? nil
            guard canLookUpStop(item), journalSnapshot?.journal == journal, stopMemory == memory,
                  allowsPublicLookup(item), !Task.isCancelled else { return .init() }
        }
        let suggestion = FootprintStopSuggestion(nightStay: night, places: places)
        if cachedStopSuggestions.count >= 32 { cachedStopSuggestions.removeAll() }
        cachedStopSuggestions[item.id] = (item.version, .now, suggestion)
        return suggestion
    }

    /// Only runs in the visible stop detail. Text search also works in
    /// regions where the general MapKit POI request is unavailable.
    func visitAdvice(for entry: FootprintEntry, journal: FootprintJournalIdentity,
                     suggestion: FootprintStopSuggestion,
                     onPlaces: (FootprintStopSuggestion, VisitAdvice) -> Void) async -> (FootprintStopSuggestion, VisitAdvice)? {
        func current() -> Bool {
            foreground && journalSnapshot?.journal == journal && !Task.isCancelled &&
                stopMemory?.skipped.contains(entry.id) == false && allowsPublicLookup(entry)
        }
        guard current(), suggestion.privatePlace == nil, suggestion.nightStay == nil,
              entry.nightStay == nil, FootprintNightStay.window(for: entry) == nil,
              let coordinate = entry.coordinate, let accuracy = entry.accuracy, (1...120).contains(accuracy)
        else { return nil }
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        var result = suggestion
        var advice = VisitAdvice()
        let maps = MapKitPOIService()
        var choices = suggestion.places
        let queries = ["cafe", "park"] + (choices.isEmpty && entry.label == nil ? ["dining", "sights"] : [])
        for query in queries {
            guard current() else { return nil }
            let radius = query == "cafe" || query == "park" ? 1200 : 180
            let term = FootprintText.text("recognition.query." + query)
            let results = (try? await maps.search(query: term, near: coordinate, radiusMeters: radius)) ?? []
            let mapped = results.compactMap { poi -> FootprintPlaceCandidate? in
                let distance = location.distance(from: CLLocation(latitude: poi.lat, longitude: poi.lon))
                guard distance.isFinite, distance <= Double(radius),
                      let icon = FootprintStopIcon.forPOI(poi.tags) else { return nil }
                return FootprintPlaceCandidate(id: "mapkit:" + String(poi.id), name: poi.name,
                    address: poi.tags["addr"], distance: distance, isCafe: icon == .coffee,
                    latitude: poi.lat, longitude: poi.lon, icon: icon)
            }
            choices += mapped
            if radius == 1200, let nearby = mapped.filter({
                $0.icon == (query == "cafe" ? .coffee : .outdoors) && $0.name != entry.label &&
                    $0.distance > max(30, accuracy + 25)
            }).min(by: { $0.distance < $1.distance }) { advice.nearby.append(nearby) }
        }
        guard current() else { return nil }
        if entry.label == nil, accuracy <= 65 {
            result.places = FootprintStopSuggestion.ranked(choices, accuracy: accuracy)
        }
        onPlaces(result, advice)
        guard result.places.count > 1, let snapshot = journalSnapshot,
              (try? await TravelerHarnessClient().profile().ai_context_consent) == true,
              current(), journalSnapshot == snapshot else { return current() ? (result, advice) : nil }
        let evidence = result.places.enumerated().map { i, place in
            let category = place.icon?.rawValue ?? "unknown"
            let intent = VisitPurpose.suggestion(for: place.icon)?.rawValue ?? "null"
            return "\(i) \(category) \(Int(place.distance.rounded()))m possible=\(intent)"
        }.joined(separator: "\n")
        let prompt = """
        Rank stop candidates from distance, uncertainty and duration. A visit does not prove intent.
        Reply only JSON {"index":-1,"purpose":null}. Use -1 when indistinguishable.
        Otherwise select a zero-based index and its possible purpose or null.
        """
        let context = "accuracy=\(Int(accuracy))m minutes=\(entry.displayedMinutes.map(String.init) ?? "unknown")\n" + evidence
        let reply = try? await AIService().sendAgentMessage(messages: [
            .init(role: .system, content: prompt), .init(role: .user, content: context)
        ], tools: [], isCurrent: { [weak self] in
            self?.journalSnapshot == snapshot && self?.foreground == true && self?.allowsPublicLookup(entry) == true &&
                self?.stopMemory?.skipped.contains(entry.id) == false
        })
        guard current(), journalSnapshot == snapshot else { return nil }
        if let raw = reply?.content {
            advice.consider(AIService.stripMarkdownFences(raw), places: result.places)
        }
        return (result, advice)
    }

    private func suggestedPrivatePlace(for item: FootprintEntry, memory: FootprintStopMemory) async
        -> FootprintPrivatePlace? {
        guard (item.displayedMinutes ?? 0) >= 180 else { return nil }
        let range = (item.at - 28 * 86_400_000)..<item.at
        let history = (try? await readHistory { try FootprintDisk.companionVisits(at: $0, in: range) }) ?? []
        return memory.suggestedPrivatePlace(for: item, history: history, calendar: .current)
    }

    private func reconcileActiveStop(state: FootprintJourneyClassifier.State, point: CLLocation) {
        guard let walk = walkSession else { return }
        guard state.stage == .stop || state.stage == .cafe else {
            finishActiveStop()
            return
        }
        guard (1...35).contains(point.horizontalAccuracy) else { return }
        let location = FootprintEntry(kind: .visit, at: FootprintEntry.timestamp(state.startedAt),
                                      latitude: point.coordinate.latitude, longitude: point.coordinate.longitude,
                                      accuracy: point.horizontalAccuracy)
        if let activeStop, let distance = activeStop.distance(to: location), distance > 45 { finishActiveStop() }
        if activeStop == nil, let id = walkSession?.recordedStopID, let stored = try? disk?.visit(id: id) {
            if (stored.distance(to: location) ?? .infinity) <= 45 { activeStop = stored }
            else { closeWalkStop(id, at: walk.lastObservedAt ?? point.timestamp) }
        }
        if activeStop == nil {
            var entry = location
            if allowsPublicLookup(entry), let known = stopMemory?.matchingPublicPlace(for: entry) {
                entry.label = known.name
            }
            activeStop = entry
        }
        guard let activeStop else { return }
        let elapsed = point.timestamp.timeIntervalSince(activeStop.date)
        if elapsed >= 180, walkSession?.recordedStopID == nil,
           (!isEnabled || authorization == .authorizedWhenInUse), save(activeStop) {
            walkSession?.recordedStopID = activeStop.id
            try? disk?.setActiveWalk(walkSession)
            sync()
        }
        if elapsed >= 120 { prepareActiveStopSuggestion() }
    }

    private func prepareActiveStopSuggestion() {
        guard let stop = activeStop, canLookUpStop(stop), stop.label == nil, activeStopLookup == nil,
              let observedAt = walkSession?.lastObservedAt, observedAt.timeIntervalSince(stop.date) >= 120,
              let journal = journalSnapshot?.journal, stopMemory?.protects(stop) == false,
              stopMemory?.skipped.contains(stop.id) == false else { return }
        activeStopLookup = Task { [weak self] in
            guard let self else { return }
            let suggestion = await stopSuggestions(for: stop, journal: journal)
            guard !Task.isCancelled, activeStop?.id == stop.id, journalSnapshot?.journal == journal else { return }
            activeStopSuggestion = suggestion
            publishActiveStop()
        }
    }

    private func finishActiveStop() {
        activeStopLookup?.cancel()
        activeStopLookup = nil
        activeStop = nil
        activeStopSuggestion = nil
        if let walk = walkSession, let id = walk.recordedStopID {
            closeWalkStop(id, at: walk.lastObservedAt ?? .now)
        }
    }

    private func closeWalkStop(_ id: UUID, at date: Date) {
        walkSession?.recordedStopID = nil
        try? disk?.setActiveWalk(walkSession)
        guard var visit = try? disk?.visit(id: id), visit.end == nil else { return }
        let departed = FootprintEntry.timestamp(date)
        guard departed > visit.at else { return }
        visit.end = departed
        visit.version = max(visit.version + 1, FootprintEntry.timestamp(.now))
        if save(visit) { sync() }
    }

    private func islandStop(for walkID: UUID) -> FootprintWalkStopPresentation? {
        guard walkSession?.id == walkID, let stop = activeStop, allowsPublicLookup(stop)
        else { return nil }
        guard let memory = stopMemory, !memory.skipped.contains(stop.id) else { return nil }
        // ActivityKit only needs a public category. A label can contain a
        // private address, including when the category is missing or wrong.
        let icon = memory.icon(for: stop) ?? memory.automaticIcon(for: stop)
        guard icon == .coffee else { return nil }
        return .init(name: "", isConfirmed: true, isCafe: true)
    }

    private func publishActiveStop() {
        Task {
            guard let walk = walkSession, let observedAt = walk.lastObservedAt else { return }
            await LiveActivityService.shared.updateFootprintWalk(
                id: walk.id, stage: walk.stage, distanceMeters: walk.distance,
                stageStartedAt: activeStop?.date ?? walk.stageStartedAt, observedAt: observedAt,
                stop: islandStop(for: walk.id)
            )
        }
    }

    nonisolated static func footprintLabel(_ value: String) -> String {
        var budget = 800
        return String(value.prefix(100).prefix { character in
            let bytes = String(character).utf8.count
            guard bytes <= budget else { return false }
            budget -= bytes
            return true
        })
    }

    /// The bundled city catalogue is sufficient for a conservative city-level
    /// match near its known centers. No coordinates are sent to a geocoder.
    static func knownCity(near coordinate: CLLocationCoordinate2D, accuracy: Double?) -> String? {
        guard CLLocationCoordinate2DIsValid(coordinate), let accuracy, accuracy > 0, accuracy <= 200 else {
            return nil
        }
        let reference = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let candidates = Set(MapViewModel.knownCityCenters.compactMap { item -> String? in
            let center = CLLocation(latitude: item.value.latitude, longitude: item.value.longitude)
            guard reference.distance(from: center) + accuracy < 12_000 else { return nil }
            let fallback = item.key.replacingOccurrences(of: "-", with: " ").capitalized
            return MapViewModel.cityNameMap[item.key] ??
                CompanionPlacePresentation.cityName(code: item.key, fallback: fallback)
        })
        return candidates.count == 1 ? candidates.first : nil
    }

    private func record(visit: FootprintVisitObservation, from captureID: UUID) {
        guard captureScope.id == captureID, isEnabled, isRunning, monitoringBackground, backgroundContinuousEnabled,
              account.identity?.userID == boundOwner,
              manager.authorizationStatus == .authorizedAlways, CLLocationCoordinate2DIsValid(visit.coordinate) else { return }
        if visit.departureDate >= trackSince && visit.departureDate <= Date() {
            passive = PassiveSampling()
            tuneLocation()
            resumeStandardUpdatesIfPaused(at: visit.departureDate)
        }
        let hasArrival = visit.arrivalDate != .distantPast
        if hasArrival && !captureScope.accepts(captureID, at: visit.arrivalDate) { return }
        let previous = hasArrival ? try? disk?.visit(arriving: FootprintEntry.timestamp(visit.arrivalDate)) : try? disk?.openVisit()
        let closeBy = previous?.coordinate.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude)
            .distance(from: CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)) < 150 } ?? false
        let arrived = hasArrival ? FootprintEntry.timestamp(visit.arrivalDate) :
            (closeBy && previous?.end == nil ? previous?.at : nil)
        guard let arrived else { return }
        let arrival = Date(timeIntervalSince1970: Double(arrived) / 1_000)
        guard arrival >= trackSince, captureScope.accepts(captureID, at: arrival) else { return }
        let departed = visit.departureDate == .distantFuture ? nil : FootprintEntry.timestamp(visit.departureDate)
        guard departed.map({ $0 >= arrived }) ?? true else { return }
        let same = previous?.at == arrived && (hasArrival || closeBy)
        if same && (previous?.deleted == true || previous?.end != nil && departed == nil) { return }
        let accuracy = visit.horizontalAccuracy >= 0 && visit.horizontalAccuracy <= 100_000 ? visit.horizontalAccuracy : nil
        let refined = departed.flatMap { end -> (coordinate: CLLocationCoordinate2D, accuracy: CLLocationAccuracy)? in
            guard let accuracy, accuracy > 0, accuracy <= 250,
                  let range = FootprintEntry.refinementWindow(arrival: arrived, departure: end),
                  let points = try? disk?.trackPoints(in: range) else { return nil }
            return FootprintEntry.refineVisit(at: visit.coordinate, accuracy: accuracy,
                                              arrival: arrived, departure: end, points: points)
        }
        let coordinate = refined?.coordinate ?? visit.coordinate
        var entry = FootprintEntry(id: same ? previous?.id ?? UUID() : UUID(), kind: .visit, at: arrived, end: departed,
                                   latitude: coordinate.latitude, longitude: coordinate.longitude,
                                   accuracy: refined?.accuracy ?? accuracy,
                                   label: same ? previous?.label : nil,
                                   version: max(FootprintEntry.timestamp(Date()), same ? (previous?.version ?? 0) + 1 : 0),
                                   city: same ? previous?.city : nil, district: same ? previous?.district : nil,
                                   confirmedPurpose: same ? previous?.confirmedPurpose : nil)
        if entry.label == nil, entry.displayedMinutes != nil, allowsPublicLookup(entry) {
            entry.label = stopMemory?.matchingPublicPlace(for: entry)?.name
        }
        if save(entry) {
            sync()
            if departed == nil, let accuracy, allowsPublicLookup(entry), CompanionTravelSignals.shared.enabled {
                let point = CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: accuracy,
                                       verticalAccuracy: -1, timestamp: Date())
                if permitsTravelEvidence(point) {
                    CompanionTravelSignals.shared.receive(point, stage: "stop", start: arrival, source: "visit")
                }
            }
        }
    }

    private var canScanFavorites: Bool {
        foreground && isEnabled && account.identity?.userID == boundOwner &&
            favoritesEnabled && CompanionPhotoLibrary.canRead(photosAuthorization)
    }

    private func cancelPhotoScan() {
        scanning?.cancel()
        scanning = nil
        photoScanID = nil
        needsPhotoRescan = false
        if observingPhotoChanges {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
            observingPhotoChanges = false
        }
    }

    private func scanFavorites() {
        let photoAuthorizationAtStart = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        photosAuthorization = photoAuthorizationAtStart
        guard canScanFavorites, let disk else {
            cancelPhotoScan()
            return
        }
        guard scanning == nil else { return }
        if !observingPhotoChanges {
            // Register only after the user enables favorites and iOS grants photo access.
            PHPhotoLibrary.shared().register(self)
            observingPhotoChanges = true
        }
        let run = UUID()
        let scope = photoIdentityScope ?? scope
        let albumID = photoAlbumID
        let url = disk.url
        photoScanID = run
        let storeBatch: @Sendable ([FootprintEntry]) async -> Bool = { [weak self] batch in
            await self?.storePhotoBatch(batch, run: run, authorizationAtStart: photoAuthorizationAtStart,
                                        source: albumID ?? "") ?? false
        }
        let worker = Task.detached(priority: .utility) {
            try await Self.importPhotos(at: url, scope: scope, albumID: albumID,
                                           authorizationAtStart: photoAuthorizationAtStart, emit: storeBatch)
        }
        scanning = Task {
            defer {
                if photoScanID == run {
                    scanning = nil
                    photoScanID = nil
                    if needsPhotoRescan {
                        needsPhotoRescan = false
                        scanFavorites()
                    }
                    sync()
                }
            }
            do {
                try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
            } catch {
                if photoScanID == run, !Task.isCancelled { storageFailed = true }
            }
        }
    }

    private func storePhotoBatch(_ batch: [FootprintEntry], run: UUID,
                                 authorizationAtStart: PHAuthorizationStatus, source: String) -> Bool {
        guard photoScanID == run, canScanFavorites, source == (photoAlbumID ?? ""), let disk else { return false }
        let currentAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard CompanionPhotoLibrary.canRead(currentAuthorization),
              currentAuthorization == authorizationAtStart,
              source.isEmpty || currentAuthorization == .authorized else { return false }
        let canRemoveMissing = !needsPhotoRescan &&
            Self.canRemoveMissingFavorites(startedWith: authorizationAtStart, current: currentAuthorization)
        let entries = canRemoveMissing ? batch : batch.filter { $0.deleted != true }
        guard !entries.isEmpty else { return true }
        do {
            try disk.savePhotos(entries, pending: !Secrets.usesLocalOnlyRuntime, source: source)
            photoAccessRevision &+= 1
            revision += 1
            historyChanges.record(entries, revision: revision)
            if !hasAccount, !hasUnownedPendingFootprints, try disk.metadata("guest_owner") == nil {
                hasUnownedPendingFootprints = !disk.hasPriorAccountJournal && entries.contains { $0.deleted != true }
            }
            sync()
            return true
        } catch {
            storageFailed = true
            return false
        }
    }

    nonisolated static func canRemoveMissingFavorites(startedWith start: PHAuthorizationStatus,
                                                      current: PHAuthorizationStatus) -> Bool {
        start == .authorized && current == .authorized
    }

    private nonisolated static func importPhotos(
        at url: URL, scope: String, albumID: String?, authorizationAtStart: PHAuthorizationStatus,
        emit: @Sendable ([FootprintEntry]) async -> Bool
    ) async throws {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result: PHFetchResult<PHAsset>
        if let albumID {
            guard authorizationAtStart == .authorized,
                  let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject
            else { return }
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            result = PHAsset.fetchAssets(in: album, options: options)
        } else {
            options.predicate = NSPredicate(format: "favorite == YES")
            result = PHAsset.fetchAssets(with: .image, options: options)
        }
        let saved = try FootprintDisk.photos(at: url)
        let fromSource = try FootprintDisk.photos(at: url, source: albumID ?? "")
        let sourceIDs = Set(fromSource.map(\.id))
        let excluded = try FootprintDisk.photoImportExclusions(at: url)
        let stored = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
        var eligible = Set<UUID>()
        var batch: [FootprintEntry] = []
        let newest = Date().addingTimeInterval(600)
        for index in 0..<result.count {
            try Task.checkCancellation()
            let asset = result.object(at: index)
            guard let date = asset.creationDate, date <= newest else { continue }
            let id = favoriteID(scope: scope, localIdentifier: asset.localIdentifier)
            guard !excluded.contains(id) else { continue }
            eligible.insert(id)
            let coordinate = asset.location?.coordinate
            let old = stored[id]
            if old != nil, old?.deleted != true, !sourceIDs.contains(id) { continue }
            let at = FootprintEntry.timestamp(date)
            if old?.deleted != true, old?.at == at,
               old?.latitude == coordinate?.latitude, old?.longitude == coordinate?.longitude { continue }
            guard let image = try? await CompanionPhotoLibrary.thumbnail(asset),
                  let preview = image.jpegData(compressionQuality: 0.55),
                  preview.count <= 72 * 1_024 else { continue }
            batch.append(.init(id: id, kind: .photo, at: at, latitude: coordinate?.latitude,
                               longitude: coordinate?.longitude, preview: preview,
                               version: max(FootprintEntry.timestamp(Date()), (old?.version ?? 0) + 1)))
            if batch.count == 12 {
                try Task.checkCancellation()
                guard await emit(batch) else { return }
                batch.removeAll(keepingCapacity: true)
            }
        }
        // A limited library enumerates a projection. Missing assets in that
        // projection are not deletions, and authorization can change mid-scan.
        let canRemoveMissing = canRemoveMissingFavorites(
            startedWith: authorizationAtStart, current: PHPhotoLibrary.authorizationStatus(for: .readWrite)
        )
        for var item in fromSource where canRemoveMissing && item.deleted != true && !eligible.contains(item.id) {
            try Task.checkCancellation()
            item.removePhoto()
            batch.append(item)
            if batch.count == 12 {
                guard await emit(batch) else { return }
                batch.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        if !batch.isEmpty { _ = await emit(batch) }
    }

    nonisolated static func favoriteID(scope: String, localIdentifier: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data((scope + "/" + localIdentifier).utf8)).prefix(16))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    func networkRestored() {
        if foreground { syncNow() }
    }

    func syncNow(retryRejected: Bool = false) {
        guard hasAccount, accountID == boundOwner else { return }
        cancelRetry()
        retryAfter = nil
        nextCloudRead = nil
        openDiskIfNeeded()
        if retryRejected, cloudEnabled, !needsLogin, syncing == nil, let disk {
            do {
                try disk.retryRejectedUploads()
                hasRejectedUploads = false
            } catch {
                storageFailed = true
                return
            }
        }
        sync()
    }

    private func cancelSync() {
        cancelRetry()
        syncID = nil
        syncing?.cancel()
        syncing = nil
        isSyncing = false
        endBackgroundTime()
    }

    private func endBackgroundTime() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func scheduleRetry(at date: Date) {
        guard foreground, retryTask == nil else { return }
        let owner = boundOwner
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow))) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            guard self.foreground, self.accountID == owner else { return }
            self.openDiskIfNeeded()
            self.reconcileLocation()
            self.sync()
        }
    }

    private func sync() {
        guard canReadCloud, !isClearingRoutes, !needsLogin, NetworkMonitor.shared.isConnected, syncing == nil,
              let disk, isAccountReady else { return }
        do {
            if cloudEnabled { hasRejectedUploads = try disk.hasRejectedUploads() }
            if !cloudReadDue {
                guard cloudEnabled, try !disk.outbox().isEmpty else {
                    if let nextCloudRead { scheduleRetry(at: nextCloudRead) }
                    return
                }
            }
        } catch {
            storageFailed = true
            return
        }
        if let retryAfter, retryAfter > Date() {
            scheduleRetry(at: retryAfter)
            return
        }
        cancelRetry()
        let id = UUID()
        syncID = id
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Footprint sync") { [weak self] in
            Task { @MainActor in
                guard self?.syncID == id else { return }
                self?.cancelSync()
            }
        }
        receivedThisSync = 0
        isSyncing = true
        syncing = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.syncID == id {
                    self.syncID = nil
                    self.syncing = nil
                    self.endBackgroundTime()
                    self.isSyncing = false
                    if self.canReadCloud, !self.needsLogin, self.foreground {
                        self.scheduleRetry(at: self.retryAfter ?? self.nextCloudRead ?? Date())
                    }
                }
            }
            do {
                var attemptedDownload = false
                if self.cloudReadDue && self.cloudEnabled { await self.publishDayReceipt(disk, syncID: id, pendingOnly: true) }
                while !Task.isCancelled, self.syncID == id, self.canReadCloud {
                    let batch = self.cloudEnabled ? try disk.outbox() : []
                    if !batch.isEmpty {
                        try await FootprintBatchUpload.send(batch, upload: { part in
                            let response = try await self.upload(part)
                            try Self.validateAcknowledgement(response, expected: part.count)
                        }, acknowledge: { part in
                            try self.checkSync(id)
                            try disk.acknowledge(part)
                            self.didSync(uploaded: true)
                        }, reject: { entry in
                            try self.checkSync(id)
                            try disk.rejectUpload(entry)
                            self.hasRejectedUploads = try disk.hasRejectedUploads()
                        })
                    } else if self.cloudReadDue, !attemptedDownload {
                        attemptedDownload = true
                        try await self.restoreCloud(disk, syncID: id)
                        self.nextCloudRead = Date().addingTimeInterval(30)
                    } else {
                        break
                    }
                }
                try self.checkSync(id)
                if self.cloudEnabled {
                    self.hasRejectedUploads = try disk.hasRejectedUploads()
                    if attemptedDownload { await self.publishDayReceipt(disk, syncID: id, pendingOnly: false) }
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, self.syncID == id {
                    if (error as? URLError)?.code == .userAuthenticationRequired ||
                        (error as? EmailAccountService.Failure) == .rejected {
                        self.needsLogin = true
                        return
                    }
                    self.syncFailed = true
                    let retry = Date().addingTimeInterval(30)
                    self.retryAfter = retry
                    self.scheduleRetry(at: retry)
                }
            }
        }
    }

    private func publishDayReceipt(_ disk: FootprintDisk, syncID id: UUID, pendingOnly: Bool) async {
        guard serverSupportsDayReceipts, hasStarted, preparedJournal, !hasUnclaimedHistory else { return }
        let now = Date()
        guard let day = FootprintReceiptDay.yesterday(now: now, timeZone: .current) else { return }
        struct Receipt: Encodable {
            let device_id: String
            let date: String
            let time_zone: String
            let state: String
            let observed_at_ms: Int64
        }
        do {
            try checkSync(id)
            let pending = try disk.hasPendingMovement(in: day.window)
            if pendingOnly && !pending { return }
            if let lastDayReceipt, lastDayReceipt.day == day, lastDayReceipt.pending == pending { return }
            let body = try JSONEncoder().encode(Receipt(
                device_id: DeviceIdentityService.shared.deviceID, date: day.date, time_zone: day.timeZone,
                state: pending ? "pending" : "synced", observed_at_ms: FootprintEntry.timestamp(now)
            ))
            _ = try await request("day-receipt", method: "POST", body: body, timeout: 3)
            try checkSync(id)
            lastDayReceipt = (day, pending)
        } catch let error as URLError where error.code == .resourceUnavailable {
            // Existing backends can keep syncing records without day receipts.
            serverSupportsDayReceipts = false
        } catch {
            // The upload and restore queue can continue after a receipt failure.
        }
    }

    private func upload(_ batch: [FootprintEntry]) async throws -> Data {
        var includesOptionalFields = false
        let records = batch.map { entry in
            var record = entry
            if record.kind == .visit {
                if let label = record.label { record.label = Self.footprintLabel(label) }
                if record.city == nil, let coordinate = record.coordinate {
                    record.city = Self.knownCity(near: coordinate, accuracy: record.accuracy)
                }
                includesOptionalFields = includesOptionalFields || record.city != nil ||
                    record.district != nil || record.confirmedPurpose != nil
            }
            return record
        }
        do {
            let body = try JSONEncoder().encode(["records": records])
            return try await request("sync", method: "POST", body: body)
        } catch let error as URLError where error.code == .cannotParseResponse && includesOptionalFields {
            // An older backend's strict decoder rejects new optional fields.
            let compatibleRecords = records.map { entry in
                var record = entry
                record.city = nil
                record.district = nil
                record.confirmedPurpose = nil
                return record
            }
            let body = try JSONEncoder().encode(["records": compatibleRecords])
            return try await request("sync", method: "POST", body: body)
        }
    }

    private func checkSync(_ id: UUID) throws {
        try Task.checkCancellation()
        guard syncID == id, canReadCloud, isAccountReady else { throw CancellationError() }
    }

    private struct CloudPage: Decodable {
        let records: [FootprintEntry]
        let next_cursor: String
        let has_more: Bool
        let routes_cleared_through_ms: Int64?
    }

    private func restoreCloud(_ disk: FootprintDisk, syncID id: UUID) async throws {
        var cursor = try disk.cloudCursor()
        // Use the history endpoint's full page for track points. Limit consecutive
        // preview-heavy responses on slower connections.
        var limit = 100
        while true {
            let data: Data
            do {
                data = try await request("history", method: "GET", query: [
                    .init(name: "cursor", value: cursor), .init(name: "limit", value: String(limit))
                ])
            } catch let error as URLError where error.code == .timedOut && limit > 32 {
                try checkSync(id)
                limit = 32
                continue
            }
            let page = try JSONDecoder().decode(CloudPage.self, from: data)
            guard page.records.count <= limit, let previous = Int64(cursor), let next = Int64(page.next_cursor),
                  next >= previous, !page.has_more || next > previous else {
                throw URLError(.badServerResponse)
            }
            try checkSync(id)
            if try disk.mergeCloud(page.records, cursor: page.next_cursor, routesClearedThrough: page.routes_cleared_through_ms) {
                routesDidClear()
            }
            receivedThisSync += page.records.count
            limit = data.count > 1_500_000 ? 32 : 100
            if !page.records.isEmpty {
                if page.records.contains(where: { $0.kind == .photo }) { photoAccessRevision &+= 1 }
                if page.records.contains(where: { postcardPrivacySnapshot?.protects($0.id) == true }) {
                    postcardPrivacySnapshot = try? disk.postcardPrivacy()
                }
                let defaults = UserDefaults.standard
                if !hasStarted {
                    hasStarted = true
                    defaults.set(true, forKey: pref + ".started")
                }
                revision += 1
                historyChanges.record(page.records, revision: revision)
            }
            if !page.has_more {
                didSync()
                return
            }
            cursor = page.next_cursor
        }
    }

    private func didSync(uploaded: Bool = false) {
        confirmedCloudRoundTrip = true
        let now = Date()
        lastSync = now
        UserDefaults.standard.set(now, forKey: pref + ".sync")
        if uploaded {
            lastUpload = now
            UserDefaults.standard.set(now, forKey: pref + ".upload")
        }
        storageFailed = false
        syncFailed = false
        retryAfter = nil
    }

    nonisolated static func validateAcknowledgement(_ data: Data, expected: Int) throws {
        struct Acknowledgement: Decodable { let received: Int }
        guard try JSONDecoder().decode(Acknowledgement.self, from: data).received == expected else {
            throw URLError(.badServerResponse)
        }
    }

    func cloudStatus() async throws -> FootprintCloudStatus {
        let data = try await request("status", method: "GET")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FootprintCloudStatus.self, from: data)
    }

    func revokeGrant() async throws {
        _ = try await request("grant", method: "DELETE")
        grantRevision += 1
    }

    func revokeOAuth() async throws {
        _ = try await request("oauth", method: "DELETE")
        grantRevision += 1
    }

    private func request(_ path: String, method: String, body: Data? = nil,
                         query: [URLQueryItem] = [], timeout: TimeInterval = 20) async throws -> Data {
        guard let base = Secrets.resolvedHarnessBaseURL().flatMap({ TravelerHarnessClient.validatedOrigin($0.absoluteString) })
        else { throw URLError(.resourceUnavailable) }
        guard let owner = account.identity, owner.userID == boundOwner else { throw URLError(.userAuthenticationRequired) }
        let generation = account.identityGeneration
        let token: String
        do {
            token = try await account.accessToken()
        } catch EmailAccountService.Failure.rejected where account.identityGeneration == generation {
            // Another account request may have completed the same session refresh.
            token = try await account.accessToken()
        }
        try Task.checkCancellation()
        guard account.identity == owner, boundOwner == owner.userID,
              account.identityGeneration == generation else { throw CancellationError() }
        var url = base.appendingPathComponent("v1/footprints").appendingPathComponent(path)
        if !query.isEmpty { url = url.appending(queryItems: query) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await PrivateRoute.data(request, via: transport)
        try Task.checkCancellation()
        guard account.identity == owner, account.identityGeneration == generation else { throw CancellationError() }
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch response.statusCode {
        case 200..<300: return data
        case 400:
            if path == "sync", FootprintUploadRejection.matches(data) { throw FootprintUploadRejection.invalidRecord }
            throw URLError(.cannotParseResponse)
        case 401: throw URLError(.userAuthenticationRequired)
        case 404: throw URLError(.resourceUnavailable)
        default: throw URLError(.badServerResponse)
        }
    }
}

extension FootprintRecorder: PHPhotoLibraryChangeObserver {
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            guard self.observingPhotoChanges else { return }
            if self.scanning == nil { self.scanFavorites() }
            else { self.needsPhotoRescan = true }
        }
    }
}

extension ProcessInfo {
    var isMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        isiOSAppOnMac
        #endif
    }
}

extension FootprintRecorder {
    // A fresh Mac reads the journal without uploading new recordings. Its
    // explicit place edits can still sync unless the owner paused sync.
    var canUploadPersonalPlaces: Bool {
        cloudEnabled || (ProcessInfo.processInfo.isMac && automaticallyReadsCloud && UserDefaults.standard.object(forKey: pref + ".cloud") == nil)
    }

    func personalPlaces() throws -> PersonalRecords {
        guard isAccountReady, let memory = stopMemory else { throw CocoaError(.fileReadUnknown) }
        var records = PersonalRecords()
        for anchor in memory.anchors {
            let key = anchor.privatePlace.map { "private." + $0.rawValue } ?? "visit." + anchor.sourceVisit.uuidString
            try records.put(key, anchor)
        }
        for (id, icon) in memory.icons ?? [:] { try records.put("icon." + id.uuidString, icon) }
        for id in memory.skipped { try records.put("skip." + id.uuidString, true) }
        return records
    }

    func applyPersonalPlaces(_ records: PersonalRecords) throws {
        var memory = FootprintStopMemory()
        for key in records.keys.sorted() {
            guard let data = records[key] else { continue }
            if key.hasPrefix("private.") || key.hasPrefix("visit.") {
                let anchor = try JSONDecoder().decode(FootprintStopAnchor.self, from: data)
                let expected = anchor.privatePlace.map { "private." + $0.rawValue } ?? "visit." + anchor.sourceVisit.uuidString
                guard key == expected, CLLocationCoordinate2DIsValid(anchor.coordinate) else { throw CocoaError(.fileReadCorruptFile) }
                memory.remember(anchor)
            } else if key.hasPrefix("icon."), let id = UUID(uuidString: String(key.dropFirst(5))) {
                memory.icons = memory.icons ?? [:]
                memory.icons?[id] = try JSONDecoder().decode(FootprintStopIcon.self, from: data)
            } else if key.hasPrefix("skip."), let id = UUID(uuidString: String(key.dropFirst(5))) {
                memory.skip(id)
            }
        }
        guard isAccountReady, commitStopMemory(memory) else { throw CocoaError(.fileWriteUnknown) }
        if let activeStop, memory.protects(activeStop) {
            activeStopSuggestion = nil
            activeStopLookup?.cancel()
        }
        publishActiveStop()
    }
}
