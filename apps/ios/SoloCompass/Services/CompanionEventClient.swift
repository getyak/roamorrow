import Foundation

/// Account-scoped client for the harness companion-events feed.
///
/// Mirrors `TravelerHarnessClient`: the same origin validation, the same
/// bearer token source (`EmailAccountService.shared.accessToken()`) and the
/// same identity-generation guard, so a response can never reach a different
/// account than the one that asked for it.
///
/// Contract:
///  • `POST /v1/harness/companion-events/signals` — upload journey signals.
///  • `GET  /v1/harness/companion-events?since=&limit=` — pull events.
///  • `POST /v1/harness/companion-events/{id}/ack` — acknowledge one event.
/// The seam the uploader and the coordinator use to reach the feed.
///
/// The production implementation is `CompanionEventClient`; the tests use a
/// fake, so the feed can be driven without a network.
@MainActor
protocol CompanionEventServing: AnyObject {
    func upload(signals: [CompanionJourneySignal], whileAuthorized: @escaping @MainActor () -> Bool) async throws
    func events(since cursor: String?, limit: Int) async throws -> (events: [CompanionFeedEvent], cursor: String?)
    func acknowledge(id: String) async throws
}

@MainActor
final class CompanionEventClient: CompanionEventServing {
    enum Failure: Error, LocalizedError, Equatable {
        case unconfigured, signInRequired, unavailable, network, rejected
        /// The server refused this identity or this origin. A new sign-in
        /// cannot change that answer, so it is never reported as one.
        case forbidden

        var errorDescription: String? { accountText("harness.error.\(self)") }
    }

    /// The failure one HTTP status means for this feed; `nil` is a success.
    ///
    /// 401 asks for a new session. 403 refuses this identity or origin — the
    /// origin guard and the account checks answer with it — so telling the
    /// traveler to sign in again would be wrong.
    static func failure(forStatus status: Int) -> Failure? {
        switch status {
        case 200..<300: return nil
        case 401: return .signInRequired
        case 403: return .forbidden
        case 429, 503: return .unavailable
        default: return .rejected
        }
    }

    private struct SignalBatch: Encodable { let signals: [CompanionJourneySignal] }
    private struct EventPage: Decodable {
        let events: [CompanionFeedEvent]
        /// The position of the last row the server delivered, oldest first. The
        /// device never derives a cursor from its own clock, so a skewed device
        /// cannot skip events, and the value is opaque: the server owns its
        /// format and may carry the row identity inside it.
        let cursor: String?
    }
    private struct AckReceipt: Decodable { let acknowledged: Bool }

    /// Route prefix below the harness origin.
    private static let route = "v1/harness/companion-events"

    private let configuredOrigin: URL?
    private var baseURL: URL? {
        account === EmailAccountService.shared ? Secrets.resolvedHarnessBaseURL() : configuredOrigin
    }
    private let transport: URLSession
    private let account: EmailAccountService

    init(baseURL: URL? = Secrets.resolvedHarnessBaseURL(), transport: URLSession = AccountHTTP.transport(),
         account: EmailAccountService = .shared) {
        self.configuredOrigin = baseURL.flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }
        self.transport = transport
        self.account = account
    }

    /// Uploads one batch of journey signals. The batch is all-or-nothing.
    func upload(signals: [CompanionJourneySignal], whileAuthorized: @escaping @MainActor () -> Bool) async throws {
        guard whileAuthorized() else { throw CancellationError() }
        guard !signals.isEmpty else { return }
        let body = try JSONEncoder().encode(SignalBatch(signals: signals))
        _ = try await request("/signals", method: "POST", body: body, whileAuthorized: whileAuthorized)
    }

    /// Pulls the events composed after `cursor`, oldest first, together with the
    /// cursor the next pull has to start from.
    func events(since cursor: String?, limit: Int = 50) async throws -> (events: [CompanionFeedEvent], cursor: String?) {
        var query = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 100)))]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "since", value: cursor))
        }
        let data = try await request("", method: "GET", query: query)
        do {
            let page = try JSONDecoder().decode(EventPage.self, from: data)
            return (page.events, page.cursor)
        } catch { throw Failure.rejected }
    }

    /// Acknowledges one event so the server stops offering it.
    func acknowledge(id: String) async throws {
        guard Self.isSafePathComponent(id) else { throw Failure.rejected }
        let data = try await request("/\(id)/ack", method: "POST")
        guard let receipt = try? JSONDecoder().decode(AckReceipt.self, from: data),
              receipt.acknowledged else { throw Failure.rejected }
    }

    /// The server owns the identifier space — only accept a plain component so
    /// a hostile id can never walk out of the route.
    private static func isSafePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128
            && value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    private func request(_ path: String, method: String, body: Data? = nil,
                         query: [URLQueryItem] = [],
                         whileAuthorized: @MainActor () -> Bool = { true }) async throws -> Data {
        guard let baseURL else { throw Failure.unconfigured }
        let expectedIdentity = account.identity
        let identityGeneration = account.identityGeneration
        let token: String
        do { token = try await account.accessToken() }
        catch {
            try Task.checkCancellation()
            switch error as? EmailAccountService.Failure {
            case .network: throw Failure.network
            case .unavailable, .storage: throw Failure.unavailable
            default: throw Failure.signInRequired
            }
        }
        try Task.checkCancellation()
        guard account.identity == expectedIdentity, account.identityGeneration == identityGeneration else {
            throw Failure.signInRequired
        }

        let endpoint = baseURL.appendingPathComponent(Self.route + path)
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw Failure.unconfigured
        }
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw Failure.unconfigured }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let generation = account.generation
        let data: Data
        let response: URLResponse
        // Refreshing an access token can suspend across a change in consent.
        guard whileAuthorized() else { throw CancellationError() }
        do { (data, response) = try await PrivateRoute.data(request, via: transport) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.network
        }
        try Task.checkCancellation()
        guard account.identity == expectedIdentity, account.generation == generation else {
            throw Failure.signInRequired
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        if let failure = Self.failure(forStatus: http.statusCode) { throw failure }
        guard data.count <= 512 * 1_024 else { throw Failure.rejected }
        return data
    }
}
