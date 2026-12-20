import Foundation

/// Account identity and refresh generation are checked across every request. No redirects or credential forwarding.
@MainActor final class TravelGatewayClient {
    struct Failure: Error { var code: String }
    private let account: EmailAccountService
    private let configuredOrigin: URL?
    private var baseURL: URL? {
        account === EmailAccountService.shared ? Secrets.resolvedHarnessBaseURL() : configuredOrigin
    }
    private let transport: URLSession
    init(account: EmailAccountService = .shared, baseURL: URL? = Secrets.resolvedHarnessBaseURL(), transport: URLSession = AccountHTTP.transport()) {
        self.account = account; self.configuredOrigin = baseURL.flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }; self.transport = transport
    }
    func call(_ path: String, method: String = "GET", body: TravelJSON? = nil, publicSource: Bool = false,
              isAdmitted: @MainActor () -> Bool = { true }) async throws -> TravelJSON {
        try await request(path, method: method, encoded: try body.map { try JSONEncoder().encode($0) },
                          contentType: "application/json", timeout: 20, publicSource: publicSource,
                          isAdmitted: isAdmitted)
    }

    func transcribeItinerary(_ sources: [TripImportSource]) async throws -> String {
        struct Source: Encodable {
            let id: String
            let text: String
        }
        struct RequestBody: Encodable {
            let sources: [Source]
            let language: String
        }
        let body = try JSONEncoder().encode(RequestBody(sources: sources.map { Source(id: $0.id, text: $0.text) }, language: Locale.preferredLanguages.first ?? "en"))
        let result = try await request("itinerary-import/transcribe", method: "POST", encoded: body,
                                       contentType: "application/json", timeout: 100, keepAcrossRefresh: true)
        let markdown = result["markdown"].string
        guard !markdown.isEmpty else { throw Failure(code: "invalid_response") }
        return markdown
    }

    func readItineraryDocument(_ data: Data, filename: String) async throws -> (text: String?, partial: Bool) {
        let candidate = URL(fileURLWithPath: filename).pathExtension.lowercased()
        let type = candidate.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) } ? candidate : ""
        let result = try await request("itinerary-import/read", method: "POST", encoded: data,
                                       contentType: "application/octet-stream", timeout: 175,
                                       fileExtension: String(type.prefix(24)), keepAcrossRefresh: true)
        return (result["text"].string, result["partial"] == .bool(true))
    }

    private func request(_ path: String, method: String, encoded: Data?, contentType: String,
                         timeout: TimeInterval, publicSource: Bool = false, fileExtension: String? = nil,
                         keepAcrossRefresh: Bool = false,
                         isAdmitted: @MainActor () -> Bool = { true }) async throws -> TravelJSON {
        try Task.checkCancellation()
        guard isAdmitted() else { throw CancellationError() }
        guard let baseURL else { throw Failure(code: "provider_unavailable") }
        guard !publicSource || path == "public-source" && method == "POST" else { throw Failure(code: "permission_required") }
        let expected = account.identity
        let identityGeneration = account.identityGeneration
        let token: String?
        if publicSource { token = nil }
        else {
            guard expected != nil else { throw Failure(code: "permission_required") }
            token = try await account.accessToken()
            guard account.identity == expected, !keepAcrossRefresh || account.identityGeneration == identityGeneration else { throw Failure(code: "scope_changed") }
        }
        let generation = account.generation
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/travel").appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = method; request.httpBody = encoded
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if let fileExtension { request.setValue(fileExtension, forHTTPHeaderField: "X-File-Extension") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        try Task.checkCancellation()
        guard isAdmitted() else { throw CancellationError() }
        let (data, response) = try await PrivateRoute.data(request, via: transport)
        try Task.checkCancellation()
        guard isAdmitted() else { throw CancellationError() }
        guard account.identity == expected,
              keepAcrossRefresh ? account.identityGeneration == identityGeneration : account.generation == generation else { throw Failure(code: "scope_changed") }
        guard data.count <= 512_000, let http = response as? HTTPURLResponse else { throw Failure(code: "invalid_response") }
        let result = try? JSONDecoder().decode(TravelJSON.self, from: data)
        if keepAcrossRefresh, http.statusCode == 429 { throw Failure(code: "rate_limited") }
        guard (200..<300).contains(http.statusCode), let result else {
            let code = result?["error"]["code"].string ?? ""
            throw Failure(code: ["invalid_arguments", "permission_required", "version_conflict", "proposal_expired", "digest_mismatch", "idempotency_conflict", "operation_uncertain", "capability_unsupported", "not_found"].contains(code) ? code : "provider_unavailable")
        }
        return result
    }
}
