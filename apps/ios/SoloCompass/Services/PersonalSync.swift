import CryptoKit
import Foundation
import Observation

// Values are typed JSON. A zero-length wire value is a deletion, never JSON null.
typealias PersonalRecords = [String: Data]

enum PersonalSyncFailure: Error { case serverBehind }

struct PersonalSyncRequest: Encodable {
    let domain: String
    let revision: Int64
    let changes: PersonalRecords
}

struct PersonalSyncReply: Decodable {
    let revision: Int64
    let applied: Bool
    let records: PersonalRecords?
}

struct PersonalBaseline: Codable {
    var revision: Int64 = 0
    var hashes: [String: Data] = [:]

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    func changes(in local: PersonalRecords) -> PersonalRecords {
        var edits = local.filter { hashes[$0.key] != Self.digest($0.value) }
        for key in hashes.keys where local[key] == nil { edits[key] = Data() }
        return edits
    }

    // Remote wins same-key conflicts, including tombstones. Preserve unrelated
    // local additions and edits whose base has not changed on the server.
    func merge(local: PersonalRecords, remote: PersonalRecords) -> PersonalRecords {
        var merged = remote.filter { !$0.value.isEmpty }
        for (key, value) in changes(in: local) {
            if let other = remote[key] {
                guard !other.isEmpty, hashes[key] == Self.digest(other) else { continue }
            } else if hashes[key] != nil { continue }
            merged[key] = value.isEmpty ? nil : value
        }
        return merged
    }
}

extension Dictionary where Key == String, Value == Data {
    mutating func put<T: Encodable>(_ key: String, _ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self[key] = try encoder.encode(value)
    }

    func read<T: Decodable>(_ key: String, default fallback: T) throws -> T {
        guard let data = self[key] else { return fallback }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func group<T: Decodable>(_ prefix: String, as type: T.Type) throws -> [String: T] {
        var items: [String: T] = [:]
        for (key, data) in self where key.hasPrefix(prefix) {
            items[String(key.dropFirst(prefix.count))] = try JSONDecoder().decode(T.self, from: data)
        }
        return items
    }
}

@MainActor @Observable
final class PersonalSync {
    static let shared = PersonalSync()
    private(set) var status = "personalSync.waiting"
    private(set) var enabled = false
    private var boundScope: TravelScope?
    private weak var preferences: UserPreferences?
    private weak var notes: TravelerNoteStore?
    @ObservationIgnored private let client = TravelerHarnessClient()
    private var running: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var dirty = false
    private var active = false
    private var session = UUID()

    func configure(_ preferences: UserPreferences, notes: TravelerNoteStore, active: Bool) {
        let scope = TripWorkspace.currentScope
        if scope != boundScope {
            cancel()
            boundScope = scope
            self.preferences = preferences
            self.notes = notes
            guard preferences.bindPersonalScope(scope) else { enabled = false; boundScope = nil; return }
            enabled = scope.isAccount && !Secrets.usesLocalOnlyRuntime &&
                UserDefaults.standard.object(forKey: "personalSync.disabled." + scope.reference) as? Bool != true
            status = "personalSync.waiting"
        }
        self.active = active
        if active && running == nil { refresh() }
    }

    func setEnabled(_ value: Bool) {
        guard let scope = boundScope, scope == TripWorkspace.currentScope, scope.isAccount else { return }
        cancel()
        enabled = value
        UserDefaults.standard.set(!value, forKey: "personalSync.disabled." + scope.reference)
        status = "personalSync.waiting"
        if value { refresh() }
    }

    private func cancel() {
        session = UUID()
        pending?.cancel()
        running?.cancel()
        pending = nil
        running = nil
        dirty = false
    }

    func changed() {
        guard enabled, active, boundScope == TripWorkspace.currentScope else { return }
        pending?.cancel()
        pending = Task {
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            refresh()
        }
    }

    func pollIfIdle() {
        if running == nil { refresh() }
    }

    func refresh() {
        guard enabled, active, !Secrets.usesLocalOnlyRuntime, let scope = boundScope,
              scope == TripWorkspace.currentScope, scope.isAccount,
              let preferences, let notes else { return }
        guard running == nil else { dirty = true; return }
        let token = session
        status = "personalSync.running"
        running = Task {
            defer {
                if session == token {
                    running = nil
                    if dirty { dirty = false; changed() }
                }
            }
            let recorder = FootprintRecorder.shared
            var failure: String?
            for domain in ["places", "preferences", "trips", "notes"] {
                guard token == session, scope == TripWorkspace.currentScope, !Task.isCancelled else { return }
                do {
                    switch domain {
                    case "places":
                        guard recorder.isAccountReady, let journal = recorder.journalIdentity else {
                            failure = "personalSync.retry"
                            continue
                        }
                        guard recorder.cloudEnabled || recorder.automaticallyReadsCloud else { continue }
                        let uploading = recorder.canUploadPersonalPlaces
                        try await sync(domain, scope, canUpload: uploading, read: {
                            guard recorder.journalIdentity == journal, uploading == recorder.canUploadPersonalPlaces,
                                  uploading || recorder.automaticallyReadsCloud else { throw CancellationError() }
                            return try recorder.personalPlaces()
                        }, apply: { try recorder.applyPersonalPlaces($0) })
                    case "preferences":
                        try await sync(domain, scope, read: preferences.personalRecords, apply: preferences.applyPersonalRecords)
                    case "trips":
                        let workspace = try TripWorkspace.open(scope: scope)
                        try await sync(domain, scope, read: workspace.personalTrips, apply: workspace.applyPersonalTrips)
                    default:
                        try await sync(domain, scope, read: notes.personalNotes, apply: notes.applyPersonalNotes)
                    }
                } catch PersonalSyncFailure.serverBehind {
                    failure = "personalSync.behind"
                } catch TravelerHarnessClient.Failure.network {
                    failure = "personalSync.network"
                } catch TravelerHarnessClient.Failure.signInRequired {
                    failure = "footprints.syncNeedsLogin"
                } catch {
                    failure = failure ?? "personalSync.retry"
                }
            }
            if session == token { status = failure ?? "personalSync.done" }
        }
    }

    private func sync(_ domain: String, _ scope: TravelScope, canUpload: Bool = true,
                      read: () throws -> PersonalRecords, apply: (PersonalRecords) throws -> Void) async throws {
        let key = "personalSync.v1." + scope.reference + "." + domain
        let defaults = UserDefaults.standard
        var base = try defaults.data(forKey: key).map { try JSONDecoder().decode(PersonalBaseline.self, from: $0) } ?? PersonalBaseline()
        let local = try read()
        let changes = canUpload ? base.changes(in: local) : [:]
        // A rollback must not repopulate an empty or restored server from stale device data.
        let response = try await client.personalSync(.init(domain: domain, revision: base.revision, changes: changes))
        guard response.revision >= base.revision else { throw PersonalSyncFailure.serverBehind }
        try Task.checkCancellation()
        guard scope == TripWorkspace.currentScope, enabled else { throw CancellationError() }
        let latest = try read()
        if response.applied {
            // Edits made during the request must still differ from the new baseline.
            if canUpload { base.hashes = local.mapValues(PersonalBaseline.digest) }
            if latest != local { dirty = true }
        } else {
            guard latest == local else { dirty = true; return }
            let remote = response.records ?? [:]
            let merged = base.merge(local: local, remote: remote)
            if merged != local { try apply(merged) }
            base.hashes = remote.filter { !$0.value.isEmpty }.mapValues(PersonalBaseline.digest)
            if canUpload && !base.changes(in: merged).isEmpty { dirty = true }
        }
        base.revision = response.revision
        defaults.set(try JSONEncoder().encode(base), forKey: key)
    }
}
