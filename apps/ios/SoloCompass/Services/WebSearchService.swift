import Foundation

/// One web page returned by a live search. The chat agent summarizes the
/// `content` snippets into a sourced answer, and the UI renders `title` + `url`
/// as tappable source-link cards (Perplexity-style provenance).
public struct WebSearchResult: Codable, Equatable, Identifiable, Sendable {
    /// Stable identity for SwiftUI lists — the URL is unique within a result set
    /// (the Edge Function dedupes by URL).
    public var id: String { url }
    public let title: String
    public let url: String
    /// Extracted page snippet. Bounded server-side so a chatty page can't blow
    /// the model's context budget.
    public let content: String

    public init(title: String, url: String, content: String) {
        self.title = title
        self.url = url
        self.content = content
    }

    /// Human-facing host label for a source card ("example.com"), stripped of a
    /// leading "www.". Falls back to the raw URL when it won't parse.
    public var host: String {
        guard let host = URL(string: url)?.host else { return url }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}

/// The app uses the active Roamorrow server for live web search. An
/// explicitly supplied client owns the Edge Function contract instead.
/// Provider keys stay on the server in either case.
///
/// `searchOutcome` distinguishes a completed empty search from unavailable
/// search. `search` retains the older best-effort array contract for callers
/// that only need source cards.
@MainActor
public final class WebSearchService {
    public static let shared = WebSearchService()

    private let edgeClient: SupabaseClientProtocol?
    private static let firstPartyTransport = AccountHTTP.transport()
    private let backendEnabled: @MainActor () -> Bool

    public init(
        client: SupabaseClientProtocol? = nil,
        backendEnabled: @escaping @MainActor () -> Bool = { FeatureFlags.backendSync }
    ) {
        edgeClient = client ?? (Secrets.usesFirstPartyAccountAuth ? nil : SupabaseClient.shared)
        self.backendEnabled = backendEnabled
    }

    /// Topic hint passed to Tavily. `.news` biases toward recent, time-sensitive
    /// pages (events, "what's on now"); `.general` is the default.
    public enum Topic: String, Sendable {
        case general
        case news
    }

    /// Search results and availability, with a safe error category when search could not complete.
    public struct SearchOutcome: Equatable, Sendable {
        /// Distinguishes sourced results, a completed empty search and an unavailable search.
        public enum Status: String, Sendable { case results, empty, unavailable }
        /// Safe categories only. Never carry a response body, exception text or token.
        public enum ErrorCategory: String, Sendable {
            case backendDisabled = "backend_disabled"
            case notConfigured = "not_configured"
            case authenticationRequired = "authentication_required"
            case accessDenied = "access_denied"
            case rateLimited = "rate_limited"
            case requestFailed = "request_failed"
            case invalidResponse = "invalid_response"
            case invalidQuery = "invalid_query"
            case cancelled
        }

        public let status: Status
        public let results: [WebSearchResult]
        public let errorCategory: ErrorCategory?
        /// A source image and its provider-supplied caption.
        public struct ImageResult: Decodable, Equatable, Sendable { let url: String; let description: String }
        var images: [ImageResult] = []
        public var available: Bool { status != .unavailable }

        fileprivate static func completed(_ results: [WebSearchResult]) -> Self {
            .init(status: results.isEmpty ? .empty : .results, results: results, errorCategory: nil)
        }

        fileprivate static func unavailable(_ category: ErrorCategory) -> Self {
            .init(status: .unavailable, results: [], errorCategory: category)
        }
    }

    /// Run a live web search. Returns up to a handful of deduped pages, or an
    /// empty array on any failure. Use `searchOutcome` when failure semantics matter.
    ///
    /// - Parameters:
    ///   - query: The natural-language search string.
    ///   - topic: `.news` for time-sensitive queries, else `.general`.
    ///   - days: For `.news`, how far back to look (ignored otherwise).
    public func search(
        query: String,
        topic: Topic = .general,
        days: Int? = nil
    ) async -> [WebSearchResult] {
        await searchOutcome(query: query, topic: topic, days: days).results
    }

    /// Only a valid results envelope proves that a live search completed.
    /// In particular, the client's disabled-backend empty-Data no-op is not
    /// evidence of a completed search with no matches.
    public func searchOutcome(
        query: String,
        topic: Topic = .general,
        days: Int? = nil, images: Bool = false
    ) async -> SearchOutcome {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unavailable(.invalidQuery) }
        guard !Task.isCancelled else { return .unavailable(.cancelled) }
        guard edgeClient == nil || backendEnabled() else { return .unavailable(.backendDisabled) }

        var payload: [String: Any] = [
            "query": trimmed,
            "topic": topic.rawValue,
        ]
        if images, edgeClient == nil { payload["images"] = true }
        if topic == .news, let days { payload["days"] = days }

        guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
            return .unavailable(.invalidQuery)
        }

        let result: Result<Data, SupabaseClient.SupabaseError>
        if let edgeClient {
            result = await edgeClient.invoke(function: "tavily-search", body: body)
        } else {
            result = await firstPartySearch(body: body)
        }
        guard !Task.isCancelled else { return .unavailable(.cancelled) }
        let data: Data
        switch result {
        case .success(let response): data = response
        case .failure(let error):
            switch error {
            case .backendDisabled: return .unavailable(.backendDisabled)
            case .missingConfig: return .unavailable(.notConfigured)
            case .notSignedIn: return .unavailable(.authenticationRequired)
            case .decoding: return .unavailable(.invalidResponse)
            case .requestFailed(let status, _):
                switch status {
                case 401: return .unavailable(.authenticationRequired)
                case 403: return .unavailable(.accessDenied)
                case 429: return .unavailable(.rateLimited)
                // The client collapses non-HTTP failures into status 0. There
                // is no reliable evidence here to label them offline or auth.
                default: return .unavailable(.requestFailed)
                }
            }
        }

        struct Envelope: Decodable {
            let results: [WebSearchResult]
            let images: [SearchOutcome.ImageResult]?
        }
        guard !data.isEmpty, let decoded = try? JSONDecoder().decode(Envelope.self, from: data) else {
            return .unavailable(.invalidResponse)
        }
        var outcome = SearchOutcome.completed(decoded.results)
        outcome.images = decoded.images ?? []
        return outcome
    }

    private func firstPartySearch(body: Data) async -> Result<Data, SupabaseClient.SupabaseError> {
        guard let base = Secrets.resolvedHarnessBaseURL() else { return .failure(.missingConfig) }
        guard let token = try? await EmailAccountService.shared.accessToken() else { return .failure(.notSignedIn) }
        var request = URLRequest(url: base.appendingPathComponent("v1/harness/web-search"), timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        do {
            let (data, response) = try await Self.firstPartyTransport.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.decoding("Invalid search response")) }
            guard http.statusCode == 200 else { return .failure(.requestFailed(status: http.statusCode, body: "")) }
            return .success(data)
        } catch {
            return .failure(.requestFailed(status: 0, body: ""))
        }
    }

}
