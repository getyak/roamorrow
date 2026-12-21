import Foundation

@MainActor
final class DailyBriefClient {
    enum Failure: Error, LocalizedError {
        case unconfigured, signInRequired, conflict, unavailable, notFound, invalid

        var errorDescription: String? {
            switch self {
            case .unconfigured, .unavailable: return dailyBriefText("unavailable")
            case .signInRequired: return dailyBriefText("signIn")
            case .conflict: return dailyBriefText("conflict")
            case .notFound: return dailyBriefText("notFound")
            case .invalid: return dailyBriefText("invalid")
            }
        }
    }

    private struct Schedules: Decodable { let schedules: [DailyBriefSchedule] }
    private struct Reports: Decodable { let reports: [DailyBriefReport] }
    private struct Generate: Encodable {
        let requestId: String
        let timeZone: String
        let destination: String
        let includeFootprints: Bool
    }
    private struct DeviceSettings: Encodable {
        let token: String
        let environment: String
        let enabled: Bool
    }

    private let account: EmailAccountService
    private let configuredOrigin: URL?
    private let fixed: Bool
    private var baseURL: URL? {
        !fixed && account === EmailAccountService.shared ? Secrets.resolvedHarnessBaseURL() : configuredOrigin
    }
    private let transport: URLSession

    init(account: EmailAccountService = .shared, baseURL: URL? = Secrets.resolvedHarnessBaseURL(), fixed: Bool = false,
         transport: URLSession = AccountHTTP.transport()) {
        self.account = account
        self.fixed = fixed
        self.configuredOrigin = baseURL.flatMap { TravelerHarnessClient.validatedOrigin($0.absoluteString) }
        self.transport = transport
    }

    func capabilities() async throws -> DailyBriefCapabilities {
        try await decode(["capabilities"])
    }

    func schedules() async throws -> [DailyBriefSchedule] {
        let result: Schedules = try await decode(["schedules"])
        return result.schedules
    }

    func save(_ schedule: DailyBriefScheduleDraft) async throws -> DailyBriefSchedule {
        let result: DailyBriefSchedule = try await decode(
            ["schedules", schedule.id.uuidString.lowercased()],
            method: "PUT",
            body: JSONEncoder().encode(schedule)
        )
        guard result.id == schedule.id else { throw Failure.invalid }
        return result
    }

    func delete(_ schedule: DailyBriefScheduleDraft) async throws {
        let revision = URLQueryItem(name: "expectedRevision", value: String(schedule.expectedRevision))
        _ = try await request(["schedules", schedule.id.uuidString.lowercased()], method: "DELETE",
                              body: nil, timeout: 20, query: [revision])
    }

    func reports() async throws -> [DailyBriefReport] {
        let result: Reports = try await decode(["reports"])
        return result.reports
    }

    func report(_ id: UUID) async throws -> DailyBriefReport {
        let result: DailyBriefReport = try await decode(["reports", id.uuidString.lowercased()])
        guard result.id == id else { throw Failure.invalid }
        return result
    }

    func generate(requestID: UUID, options: DailyBriefScheduleDraft) async throws -> DailyBriefReport {
        let body = Generate(requestId: requestID.uuidString.lowercased(), timeZone: options.timeZone,
                            destination: options.destination, includeFootprints: options.includeFootprints)
        return try await decode(["reports"], method: "POST", body: JSONEncoder().encode(body), timeout: 80)
    }

    func setDevice(id: UUID, token: String, environment: String, enabled: Bool) async throws {
        let body = try JSONEncoder().encode(DeviceSettings(token: token, environment: environment, enabled: enabled))
        _ = try await request(["devices", id.uuidString.lowercased()], method: "PUT", body: body, timeout: 8)
    }

    /// The old verified token is scoped to one best-effort disable after local sign-out.
    func revokeDeviceAfterSignOut(id: UUID, accessToken: String) async throws {
        let body = try JSONEncoder().encode(DeviceSettings(token: "", environment: "", enabled: false))
        _ = try await perform(["devices", id.uuidString.lowercased()], method: "PUT",
                              body: body, timeout: 8, token: accessToken)
    }

    private func decode<Value: Decodable>(_ path: [String], method: String = "GET", body: Data? = nil,
                                          timeout: TimeInterval = 20) async throws -> Value {
        let data = try await request(path, method: method, body: body, timeout: timeout)
        do { return try JSONDecoder().decode(Value.self, from: data) }
        catch { throw Failure.invalid }
    }

    func setCheckDevice(id: UUID, token: String, environment: String, enabled: Bool, departingToken: String? = nil) async throws {
        let path = ["companion-checks", "devices", id.uuidString.lowercased()]
        let body = try JSONEncoder().encode(DeviceSettings(token: token, environment: environment, enabled: enabled))
        if let departingToken {
            _ = try await perform(path, method: "PUT", body: body, timeout: 8, token: departingToken)
        } else {
            _ = try await request(path, method: "PUT", body: body, timeout: 15)
        }
    }

    /// Whether an alert can reach this account, and why not when it cannot.
    func checkDelivery() async throws -> CheckDeliveryState {
        let data = try await request(["companion-checks", "delivery"], method: "GET", body: nil, timeout: 15)
        do { return try CompanionCheckFeed.decode(data) }
        catch { throw Failure.invalid }
    }

    /// Register the pinned island's own ActivityKit push token, so the server
    /// can move or end it after the app stops running.
    func putCheckActivity(activityID: String, checkID: String, token: String, environment: String) async throws {
        let body = try JSONEncoder().encode(["activityId": activityID, "checkId": checkID, "token": token, "environment": environment])
        _ = try await request(["companion-checks", "activity"], method: "PUT", body: body, timeout: 15)
    }

    /// Drop a binding this app ended itself, so the server stops pushing to it.
    func dropCheckActivity(activityID: String, departingToken: String? = nil) async throws {
        let body = try JSONEncoder().encode(["activityId": activityID])
        let path = ["companion-checks", "activity", "unregister"]
        if let departingToken {
            _ = try await perform(path, method: "POST", body: body, timeout: 8, token: departingToken)
        } else {
            _ = try await request(path, method: "POST", body: body, timeout: 15)
        }
    }

    func reactToCheck(_ id: UUID, feedback: CheckFeedback) async throws {
        _ = try await request(["companion-checks", "feedback", id.uuidString.lowercased()], method: "PUT",
                              body: JSONEncoder().encode(feedback), timeout: 12)
    }

    func checkRequest(_ path: [String], method: String = "GET", body: Data? = nil, query: [URLQueryItem] = []) async throws -> Data {
        try await request(["companion-checks"] + path, method: method, body: body, timeout: 90, query: query)
    }

    private func request(_ path: [String], method: String, body: Data?, timeout: TimeInterval,
                         query: [URLQueryItem] = []) async throws -> Data {
        guard let owner = account.identity else { throw Failure.signInRequired }
        let identityGeneration = account.identityGeneration
        let token: String
        do { token = try await account.accessToken() }
        catch {
            try Task.checkCancellation()
            throw Failure.signInRequired
        }
        try Task.checkCancellation()
        guard account.identity == owner, account.identityGeneration == identityGeneration else {
            throw CancellationError()
        }
        let generation = account.generation
        let data = try await perform(path, method: method, body: body, timeout: timeout, token: token, query: query)
        guard account.identity == owner, account.identityGeneration == identityGeneration,
              account.generation == generation else { throw CancellationError() }
        return data
    }

    private func perform(_ path: [String], method: String, body: Data?, timeout: TimeInterval,
                         token: String, query: [URLQueryItem] = []) async throws -> Data {
        guard let baseURL else { throw Failure.unconfigured }
        let prefix = path.first == "companion-checks" ? ["v1", "harness"] : ["v1", "agent", "daily-brief"]
        let endpoint = (prefix + path).reduce(baseURL) { url, component in
            url.appendingPathComponent(component)
        }
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw Failure.invalid }
        parts.queryItems = query.isEmpty ? nil : query
        guard let url = parts.url else { throw Failure.invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        do { (data, response) = try await PrivateRoute.data(request, via: transport) }
        catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
        try Task.checkCancellation()
        guard data.count <= 512_000, let result = response as? HTTPURLResponse else { throw Failure.invalid }
        switch result.statusCode {
        case 200..<300: return data
        case 401, 403: throw Failure.signInRequired
        case 404: throw Failure.notFound
        case 409: throw Failure.conflict
        case 429, 500..<600: throw Failure.unavailable
        default: throw Failure.invalid
        }
    }
}

func dailyBriefText(_ key: String) -> String {
    let localizationKey = "dailyBrief." + key
    return NSLocalizedString(localizationKey, comment: "Daily travel brief")
}
