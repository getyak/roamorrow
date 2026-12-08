import CoreLocation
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
    var version: Int64 = FootprintEntry.timestamp(Date())

    enum Kind: String, Codable { case point, visit, photo }

    static func timestamp(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

    static func startsNewSegment(elapsed: TimeInterval, distance: CLLocationDistance) -> Bool {
        elapsed > 10 * 60 || (elapsed > 0 && distance / elapsed > 175)
    }
    var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }
    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return .init(latitude: latitude, longitude: longitude)
    }
    var displayedMinutes: Int? {
        guard let end, end - at >= 10 * 60 * 1000 else { return nil }
        return Int((end - at) / 60_000)
    }

    mutating func removePhoto() {
        latitude = nil
        longitude = nil
        preview = nil
        deleted = true
        version = max(version + 1, Self.timestamp(Date()))
    }
}

// This SQLite file is independent of shared app caches and account document sync.
@MainActor
private final class FootprintDisk {
    private let db: OpaquePointer
    let url: URL

    init(scope: String) throws {
        var root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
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
                CREATE TABLE IF NOT EXISTS entries(id TEXT PRIMARY KEY, kind TEXT, at INTEGER,
                    version INTEGER, pending INTEGER, deleted INTEGER, body BLOB);
                CREATE INDEX IF NOT EXISTS entries_date ON entries(at);
                CREATE INDEX IF NOT EXISTS entries_pending ON entries(pending, at);
                CREATE INDEX IF NOT EXISTS entries_kind ON entries(kind, deleted);
                """, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            sqlite3_close(handle)
            throw error
        }
        db = handle
        url = path
    }

    // The handle owns no references to actor-isolated Swift values.
    isolated deinit { sqlite3_close(db) }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK, let query else {
            throw CocoaError(.fileReadUnknown)
        }
        return query
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    func save(_ entry: FootprintEntry) throws {
        let data = try JSONEncoder().encode(entry)
        let q = try prepare("""
            INSERT OR REPLACE INTO entries(id,kind,at,version,pending,deleted,body) VALUES(?,?,?,?,1,?,?)
            """)
        defer { sqlite3_finalize(q) }
        sqlite3_bind_text(q, 1, entry.id.uuidString, -1, transient)
        sqlite3_bind_text(q, 2, entry.kind.rawValue, -1, transient)
        sqlite3_bind_int64(q, 3, entry.at)
        sqlite3_bind_int64(q, 4, entry.version)
        sqlite3_bind_int(q, 5, entry.deleted == true ? 1 : 0)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(q, 6, $0.baseAddress, Int32($0.count), transient) }
        guard sqlite3_step(q) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    func day(_ start: Int64, _ end: Int64) throws -> [FootprintEntry] {
        try read("SELECT body FROM entries WHERE at >= ? AND at < ? AND deleted=0 ORDER BY at") {
            sqlite3_bind_int64($0, 1, start)
            sqlite3_bind_int64($0, 2, end)
        }
    }

    nonisolated static func history(at url: URL) throws -> [FootprintEntry] {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let handle else {
            if let handle { sqlite3_close(handle) }
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 1_000)
        return try read(handle, """
            SELECT CASE WHEN kind = 'photo' THEN json_remove(CAST(body AS TEXT), '$.preview') ELSE body END
            FROM entries WHERE deleted=0 ORDER BY at, id
            """) { _ in }
    }

    func photos() throws -> [FootprintEntry] {
        try read("SELECT json_remove(CAST(body AS TEXT),'$.preview') FROM entries WHERE kind='photo'") { _ in }
    }

    func visit(arriving at: Int64) throws -> FootprintEntry? {
        try read("SELECT body FROM entries WHERE kind='visit' AND at=? LIMIT 1") {
            sqlite3_bind_int64($0, 1, at)
        }.first
    }

    func openVisit() throws -> FootprintEntry? {
        try read("SELECT body FROM entries WHERE kind='visit' ORDER BY at DESC LIMIT 1") { _ in }.first
    }

    func outbox() throws -> [FootprintEntry] {
        try read("SELECT body FROM entries WHERE pending=1 ORDER BY at LIMIT 16") { _ in }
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
                values.append(try decoder.decode(FootprintEntry.self, from: data))
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }
}

@MainActor @Observable
final class FootprintRecorder: NSObject {
    static let shared = FootprintRecorder()
    private(set) var isEnabled = false
    private(set) var hasStarted = false
    private(set) var favoritesEnabled = false
    private(set) var cloudEnabled = false
    private(set) var authorization = CLAuthorizationStatus.notDetermined
    private(set) var photosAuthorization = PHAuthorizationStatus.notDetermined
    private(set) var isSyncing = false
    private(set) var syncFailed = false
    private(set) var storageFailed = false
    private(set) var lastSync: Date?
    private(set) var revision = 0
    private(set) var scopeNeedsSetup = false
    private let manager = CLLocationManager()
    private let account = EmailAccountService.shared
    private let transport = AccountHTTP.transport()
    private var disk: FootprintDisk?
    private var scope = ""
    private var boundOwner: String?
    private var foreground = false
    private var isRunning = false
    private var monitoringBackground = false
    private var retryAfter: Date?
    private var segment = UUID()
    private var lastPoint: CLLocation?
    private var syncing: Task<Void, Never>?
    private var scanning: Task<Void, Never>?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    private var pref: String { "footprints.v1." + scope }
    var hasAccount: Bool { account.identity != nil }
    var endpoint: URL? {
        Secrets.resolvedHarnessBaseURL().flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }?
            .appendingPathComponent("mcp/footprints")
    }

    override private init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = 18
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = true
        manager.showsBackgroundLocationIndicator = true
        PHPhotoLibrary.shared().register(self)
    }

    func refresh(foreground: Bool) {
        self.foreground = foreground
        let owner = account.identity?.userID ?? "device"
        let key = SHA256.hash(data: Data(owner.utf8)).map { String(format: "%02x", $0) }.joined()
        if key != scope {
            stop()
            cancelSync()
            scanning?.cancel()
            scanning = nil
            scope = key
            boundOwner = account.identity?.userID
            hasStarted = UserDefaults.standard.bool(forKey: pref + ".started")
            disk = nil
            isEnabled = UserDefaults.standard.bool(forKey: pref + ".enabled")
            cloudEnabled = hasAccount && UserDefaults.standard.bool(forKey: pref + ".cloud")
            favoritesEnabled = UserDefaults.standard.bool(forKey: pref + ".favorites")
            scopeNeedsSetup = !UserDefaults.standard.bool(forKey: pref + ".setup")
            lastSync = UserDefaults.standard.object(forKey: pref + ".sync") as? Date
            syncFailed = false
            retryAfter = nil
            storageFailed = false
            revision += 1
        }
        authorization = manager.authorizationStatus
        photosAuthorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        openDiskIfNeeded()
        reconcileLocation()
        if foreground { scanFavorites(); sync() }
    }

    func deferSetup() {
        UserDefaults.standard.set(true, forKey: pref + ".setup")
        scopeNeedsSetup = false
    }

    func enable(favorites: Bool, cloud: Bool) {
        deferSetup()
        isEnabled = true
        hasStarted = true
        UserDefaults.standard.set(true, forKey: pref + ".started")
        favoritesEnabled = favorites
        cloudEnabled = cloud && hasAccount
        UserDefaults.standard.set(true, forKey: pref + ".enabled")
        UserDefaults.standard.set(favoritesEnabled, forKey: pref + ".favorites")
        UserDefaults.standard.set(cloudEnabled, forKey: pref + ".cloud")
        openDiskIfNeeded()
        reconcileLocation()
        if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
        else if authorization == .authorizedWhenInUse { manager.requestAlwaysAuthorization() }
        scanFavorites()
        sync()
    }

    func pause() {
        isEnabled = false
        UserDefaults.standard.set(false, forKey: pref + ".enabled")
        stop()
        scanning?.cancel()
    }

    func setCloud(_ enabled: Bool) {
        cloudEnabled = enabled && hasAccount
        UserDefaults.standard.set(cloudEnabled, forKey: pref + ".cloud")
        retryAfter = nil
        if cloudEnabled { sync() } else { cancelSync() }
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

    func entries(on date: Date) -> [FootprintEntry] {
        guard let day = Calendar.current.dateInterval(of: .day, for: date), let disk else { return [] }
        return (try? disk.day(FootprintEntry.timestamp(day.start), FootprintEntry.timestamp(day.end))) ?? []
    }

    var historyScope: String { scope }

    func history(cities: [FootprintCity]) async throws -> FootprintHistory {
        guard let url = disk?.url else {
            if storageFailed { throw CocoaError(.fileReadUnknown) }
            return FootprintHistory()
        }
        let task = Task.detached(priority: .userInitiated) {
            let entries = try FootprintDisk.history(at: url)
            return FootprintHistory(entries: entries, cities: cities)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func openDiskIfNeeded() {
        guard disk == nil, !scope.isEmpty else { return }
        do { disk = try FootprintDisk(scope: scope); storageFailed = false }
        catch { storageFailed = true }
    }

    private func reconcileLocation() {
        guard isEnabled, disk != nil, authorization == .authorizedAlways ||
                (foreground && authorization == .authorizedWhenInUse) else { stop(); return }
        let background = authorization == .authorizedAlways
        if manager.allowsBackgroundLocationUpdates != background { manager.allowsBackgroundLocationUpdates = background }
        if !isRunning {
            isRunning = true
            manager.startUpdatingLocation()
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
    }

    private func stop() {
        if isRunning {
            manager.stopUpdatingLocation()
            manager.allowsBackgroundLocationUpdates = false
        }
        if monitoringBackground {
            manager.stopMonitoringVisits()
            manager.stopMonitoringSignificantLocationChanges()
        }
        isRunning = false
        monitoringBackground = false
        segment = UUID()
        lastPoint = nil
    }

    private func save(_ entry: FootprintEntry) -> Bool {
        guard let disk else { return false }
        do { try disk.save(entry); revision += 1; return true }
        catch { storageFailed = true; return false }
    }

    private func record(samples: [CLLocation]) {
        guard isEnabled, isRunning, account.identity?.userID == boundOwner else { return }
        for point in samples.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard point.horizontalAccuracy >= 0, point.horizontalAccuracy <= 100,
                  CLLocationCoordinate2DIsValid(point.coordinate),
                  abs(point.timestamp.timeIntervalSinceNow) < 15 * 60 else { continue }
            if let lastPoint {
                let elapsed = point.timestamp.timeIntervalSince(lastPoint.timestamp)
                let distance = point.distance(from: lastPoint)
                guard elapsed > 0, elapsed >= 60 || distance >= 18 else { continue }
                if FootprintEntry.startsNewSegment(elapsed: elapsed, distance: distance) { segment = UUID() }
            }
            if save(.init(kind: .point, at: FootprintEntry.timestamp(point.timestamp), latitude: point.coordinate.latitude,
                          longitude: point.coordinate.longitude, accuracy: point.horizontalAccuracy, segment: segment)) {
                lastPoint = point
            }
        }
        sync()
    }

    func nameStop(_ item: FootprintEntry, name: String) {
        guard item.kind == .visit, account.identity?.userID == boundOwner,
              var current = try? disk?.visit(arriving: item.at), current.id == item.id else { return }
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        current.label = name.isEmpty ? nil : name
        current.version = max(current.version + 1, FootprintEntry.timestamp(Date()))
        if save(current) { sync() }
    }

    private func record(visit: FootprintVisitObservation) {
        guard isEnabled, account.identity?.userID == boundOwner, authorization == .authorizedAlways, CLLocationCoordinate2DIsValid(visit.coordinate) else { return }
        let hasArrival = visit.arrivalDate != .distantPast
        let previous = hasArrival ? try? disk?.visit(arriving: FootprintEntry.timestamp(visit.arrivalDate)) : try? disk?.openVisit()
        let closeBy = previous?.coordinate.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude)
            .distance(from: CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)) < 150 } ?? false
        let arrived = hasArrival ? FootprintEntry.timestamp(visit.arrivalDate) :
            (closeBy && previous?.end == nil ? previous?.at : nil)
        guard let arrived else { return }
        let departed = visit.departureDate == .distantFuture ? nil : FootprintEntry.timestamp(visit.departureDate)
        guard departed.map({ $0 >= arrived }) ?? true else { return }
        let same = closeBy && previous?.at == arrived
        if same && previous?.end != nil && departed == nil { return }
        let entry = FootprintEntry(id: same ? previous?.id ?? UUID() : UUID(), kind: .visit, at: arrived, end: departed,
                                   latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude,
                                   accuracy: visit.horizontalAccuracy >= 0 && visit.horizontalAccuracy <= 100_000 ? visit.horizontalAccuracy : nil,
                                   label: same ? previous?.label : nil,
                                   version: max(FootprintEntry.timestamp(Date()), same ? (previous?.version ?? 0) + 1 : 0))
        if save(entry) { sync() }
    }

    private func scanFavorites() {
        guard foreground, isEnabled, account.identity?.userID == boundOwner, favoritesEnabled, CompanionPhotoLibrary.canRead(photosAuthorization),
              scanning == nil, let disk else { return }
        let scope = scope
        scanning = Task { [weak self] in
            guard let self else { return }
            defer { if self.scope == scope { self.scanning = nil; self.sync() } }
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "favorite == YES")
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let result = PHAsset.fetchAssets(with: .image, options: options)
            guard let saved = try? disk.photos() else { return }
            let stored = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
            var eligible = Set<UUID>()
            for index in 0..<result.count {
                if Task.isCancelled || self.scope != scope || !self.isEnabled { return }
                let asset = result.object(at: index)
                guard let date = asset.creationDate, date <= Date().addingTimeInterval(600) else { continue }
                let hash = SHA256.hash(data: Data((scope + "/" + asset.localIdentifier).utf8))
                let hex = Array(hash.prefix(16)).map { String(format: "%02x", $0) }.joined()
                let chars = Array(hex)
                let uuidText = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(chars[$0]) }.joined(separator: "-")
                guard let id = UUID(uuidString: uuidText) else { continue }
                eligible.insert(id)
                let loc = asset.location?.coordinate
                let old = stored[id]
                if old?.deleted != true, old?.at == FootprintEntry.timestamp(date),
                   old?.latitude == loc?.latitude, old?.longitude == loc?.longitude { continue }
                guard let image = try? await CompanionPhotoLibrary.thumbnail(asset) else { continue }
                guard !Task.isCancelled, self.scope == scope, self.isEnabled,
                      let preview = image.jpegData(compressionQuality: 0.55), preview.count <= 72 * 1024 else { continue }
                _ = self.save(.init(id: id, kind: .photo, at: FootprintEntry.timestamp(date), latitude: loc?.latitude,
                                    longitude: loc?.longitude, preview: preview,
                                    version: max(FootprintEntry.timestamp(Date()), (old?.version ?? 0) + 1)))
            }
            guard !Task.isCancelled, self.scope == scope else { return }
            for var item in saved where item.deleted != true && !eligible.contains(item.id) {
                item.removePhoto()
                _ = self.save(item)
            }
        }
    }

    private func cancelSync() {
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

    private func sync() {
        guard cloudEnabled, syncing == nil, let disk, hasAccount,
              retryAfter.map({ $0 <= Date() }) ?? true else { return }
        let scope = scope
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Footprint sync") { [weak self] in
            Task { @MainActor in self?.cancelSync() }
        }
        isSyncing = true
        syncing = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.scope == scope, !Task.isCancelled {
                    self.syncing = nil
                    self.endBackgroundTime()
                    self.isSyncing = false
                }
            }
            do {
                while !Task.isCancelled, self.scope == scope, self.cloudEnabled {
                    let batch = try disk.outbox()
                    guard !batch.isEmpty else { break }
                    _ = try await self.request("sync", method: "POST", body: JSONEncoder().encode(["records": batch]))
                    try Task.checkCancellation()
                    guard self.scope == scope, self.cloudEnabled else { break }
                    try disk.acknowledge(batch)
                    self.lastSync = Date()
                    UserDefaults.standard.set(self.lastSync, forKey: self.pref + ".sync")
                    self.syncFailed = false
                    self.retryAfter = nil
                }
            } catch {
                if !Task.isCancelled, self.scope == scope {
                    self.syncFailed = true
                    self.retryAfter = Date().addingTimeInterval(30)
                }
            }
        }
    }

    func issueGrant(raw: Bool, previews: Bool) async throws -> String {
        let body = try JSONEncoder().encode(["raw_tracks": raw, "photo_previews": previews])
        let data = try await request("grant", method: "POST", body: body)
        struct Grant: Decodable { let token: String }
        return try JSONDecoder().decode(Grant.self, from: data).token
    }

    func revokeGrant() async throws { _ = try await request("grant", method: "DELETE") }

    private func request(_ path: String, method: String, body: Data? = nil) async throws -> Data {
        guard let base = Secrets.resolvedHarnessBaseURL().flatMap({ TravelerHarnessClient.validatedOrigin($0.absoluteString) }),
              let owner = account.identity, owner.userID == boundOwner else { throw URLError(.userAuthenticationRequired) }
        let token = try await account.accessToken()
        try Task.checkCancellation()
        guard account.identity == owner else { throw CancellationError() }
        var request = URLRequest(url: base.appendingPathComponent("v1/footprints").appendingPathComponent(path), timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard account.identity == owner, let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }
}

extension FootprintRecorder: CLLocationManagerDelegate, PHPhotoLibraryChangeObserver {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.authorization = self.manager.authorizationStatus
            self.reconcileLocation()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor in self.record(samples: locations) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let observation = FootprintVisitObservation(coordinate: visit.coordinate, arrivalDate: visit.arrivalDate,
                                                   departureDate: visit.departureDate, horizontalAccuracy: visit.horizontalAccuracy)
        Task { @MainActor in self.record(visit: observation) }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.scanFavorites() }
    }
}
