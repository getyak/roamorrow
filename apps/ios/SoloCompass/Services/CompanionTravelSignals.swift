import CoreLocation
import UIKit

/// Observe the recorder that already owns location permission. Never start a
/// second GPS subscription, nor turn a transport guess into an arrival.
@MainActor
final class CompanionTravelSignals {
    static let shared = CompanionTravelSignals()
    private let account = EmailAccountService.shared
    private let client = DailyBriefClient()
    private let geocoder = CLGeocoder()
    private let key = "companionCheck.travelScope"
    private struct Scope: Codable, Equatable {
        let owner: String
        let conversation: String
        let ids: Set<String>
    }
    private struct Evidence {
        let point: CLLocation?
        let stage: String
        let start: Date?
        let source: String
        let observed: Date
    }
    private var last: Evidence?
    private var pending: Evidence?
    private var zone = TimeZone.autoupdatingCurrent.identifier
    private var due: Date?
    private var work: Task<Void, Never>?
    private var generation = UUID()
    private var scope: Scope? {
        guard let raw = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(Scope.self, from: raw),
              value.owner == account.identity?.userID, !Secrets.usesLocalOnlyRuntime else { return nil }
        return value
    }

    var enabled: Bool { scope != nil }

    private init() {
        NotificationCenter.default.addObserver(self, selector: #selector(zoneChanged),
                                               name: .NSSystemTimeZoneDidChange, object: nil)
    }

    func configure(_ items: [CompanionCheckItem], conversation: String) {
        guard let owner = account.identity?.userID else { return }
        let active = items.filter { $0.rule.enabled && $0.rule.mode == "journey" && $0.rule.regions == true }
        guard !active.isEmpty else {
            if scope != nil { reset() }
            return
        }
        let value = Scope(owner: owner, conversation: conversation, ids: Set(active.map(\.id)))
        if scope != value {
            reset()
            UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
        }
        due = active.contains { $0.last == "waiting" } ? .distantPast : active.compactMap(\.next).min()
    }

    func reset() {
        generation = UUID()
        work?.cancel()
        work = nil
        geocoder.cancelGeocode()
        last = nil
        pending = nil
        due = nil
        UserDefaults.standard.removeObject(forKey: key)
    }

    @objc private func zoneChanged() {
        guard zone != TimeZone.autoupdatingCurrent.identifier else { return }
        enqueue(Evidence(point: nil, stage: "unknown", start: nil, source: "timezone", observed: .now))
    }

    func receive(_ point: CLLocation, stage: String, start: Date?, source: String) {
        guard scope != nil, abs(point.timestamp.timeIntervalSinceNow) < 120 else { return }
        // This is an acquisition throttle only. Rechecks and stage changes bypass it.
        if let last, let previous = last.point, last.stage == stage, last.start == start,
           last.source == source, zone == TimeZone.autoupdatingCurrent.identifier,
           (due ?? .distantFuture) > .now,
           point.timestamp.timeIntervalSince(last.observed) < 60 ||
            (point.distance(from: previous) < 1000 && point.timestamp.timeIntervalSince(last.observed) < 600) { return }
        enqueue(Evidence(point: point, stage: stage, start: start, source: source, observed: point.timestamp))
    }

    private func enqueue(_ event: Evidence) {
        guard scope != nil else { return }
        guard event.observed > (last?.observed ?? .distantPast) else { return }
        pending = event
        guard work == nil else { return }
        let ticket = generation
        work = Task {
            let app = UIApplication.shared
            let token = app.beginBackgroundTask(withName: "Companion travel context") { [self] in
                Task { @MainActor in
                    guard self.generation == ticket else { return }
                    self.work?.cancel()
                }
            }
            defer {
                if token != .invalid { app.endBackgroundTask(token) }
                if ticket == generation { work = nil }
            }
            while let event = pending, ticket == generation, !Task.isCancelled {
                pending = nil
                do { try await submit(event) } catch {
                    if ticket == generation { last = nil }
                }
            }
        }
    }

    static func shouldSubmit(_ item: CompanionCheckItem, stage: String, start: Date,
                             at observed: Date, region: CheckRegion) -> Bool {
        guard item.rule.enabled, item.rule.regions == true, item.rule.mode == "journey",
              observed >= (item.granted ?? .distantFuture), observed >= start else { return false }
        guard let old = item.observation else { return true }
        return observed > old.observed && (old.stage != stage || old.region != region ||
            abs(old.start.timeIntervalSince(start)) >= 1 || item.last == "waiting")
    }

    private func submit(_ event: Evidence) async throws {
        guard let scope else { return }
        let journal = FootprintRecorder.shared
        let version = account.identityGeneration
        func allowed() -> Bool {
            !Task.isCancelled && self.scope == scope && account.identityGeneration == version &&
            journal.canShareTravelEvidence && abs(event.observed.timeIntervalSinceNow) < 120 &&
            (event.point.map { journal.permitsTravelEvidence($0) } ?? true)
        }
        guard allowed() else { return }
        if let last, event.observed <= last.observed { return }
        let data = try await client.checkRequest([], query: [.init(name: "conversation", value: scope.conversation), .init(name: "scope", value: "account")])
        let feed: CompanionCheckFeed = try CompanionCheckFeed.decode(data)
        guard allowed() else { return }
        let rules = feed.items.filter { scope.ids.contains($0.id) && $0.rule.enabled &&
            $0.rule.regions == true && $0.rule.mode == "journey" && ($0.granted ?? .distantFuture) <= event.observed }
        guard !rules.isEmpty else { return }
        if rules.allSatisfy({ ($0.observation?.observed ?? .distantPast) >= event.observed }) { return }
        var city: String?
        var country: String?
        if let point = event.point {
            // Round before Apple lookup. Only locality, ISO code and device zone go to the Agent.
            let rounded = CLLocation(latitude: (point.coordinate.latitude * 100).rounded() / 100,
                                     longitude: (point.coordinate.longitude * 100).rounded() / 100)
            let placemark = try? await geocoder.reverseGeocodeLocation(rounded).first
            city = placemark?.locality ?? FootprintRecorder.knownCity(near: point.coordinate, accuracy: point.horizontalAccuracy)
            country = placemark?.isoCountryCode?.uppercased()
        }
        let region = CheckRegion(city: city, country: country, zone: TimeZone.autoupdatingCurrent.identifier)
        for item in rules {
            guard allowed() else { return }
            let same = item.observation?.stage == event.stage
            let start = max(item.granted ?? event.observed, event.start ?? (same ? item.observation?.start : nil) ?? event.observed)
            guard Self.shouldSubmit(item, stage: event.stage, start: start, at: event.observed, region: region) else { continue }
            let nearby = item.rule.nearby && event.source == "activity" ? journal.checkSuggestions() : []
            let sample = CompanionChecks.Sample(revision: item.rule.revision, stage: event.stage, start: start,
                observed: event.observed, suggestions: nearby, region: region, source: event.source)
            _ = try await client.checkRequest(["observe", item.id], method: "POST", body: CompanionCheckFeed.encode(sample))
        }
        guard allowed() else { return }
        zone = region.zone
        last = event
        due = rules.compactMap(\.next).filter { $0 > .now }.min()
    }
}
