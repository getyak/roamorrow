import CryptoKit
import Foundation
import Observation

/// Account authentication is explicit and independent of optional background sync.
/// Source: https://github.com/supabase/auth/blob/master/README.md
@Observable @MainActor
final class EmailAccountService {
    static let shared = EmailAccountService()

    struct Identity: Codable, Equatable, Sendable {
        let userID: String
        let email: String
    }

    enum Provider: String, Sendable {
        case google, apple
    }

    typealias PrepareNewAccount = @MainActor (String) throws -> Void

    private static let socialCallback = URLComponents(string: "solocompass://account-sign-in")

    enum Failure: Error, LocalizedError {
        case invalidEmail, invalidCode, unavailable, rejected, unverified, network, storage, providerUnavailable
        case reauthenticationRequired
        var errorDescription: String? {
            if case .reauthenticationRequired = self { return accountText("account.signInTitle") }
            return accountText("account.error.\(self)")
        }
    }

    private(set) var identity: Identity?
    private(set) var isWorking = false
    private(set) var codeSentTo: String?
    private(set) var lastCodeSentAt: Date?
    /// Invalidates account-scoped responses after sign-out, refresh or replacement.
    private(set) var generation: UInt64 = 0
    /// Advances when a login starts a new account session or the session is cleared.
    private(set) var identityGeneration: UInt64 = 0
    @ObservationIgnored private var tokenRefresh: (id: UUID, task: Task<String, Error>)?
    private var rejectedFirstPartyToken: String?
    private let transport: URLSession
    private let firstPartyAuth: Bool
    private let config: (() -> (url: URL, anonKey: String)?)
    private let readSession: () -> SupabaseClient.Session?
    private let saveSession: (SupabaseClient.Session) -> Bool
    private let clearSession: () -> Void
    private let saveIdentity: (Identity?) -> Bool

    init(
        transport: URLSession = AccountHTTP.transport(),
        firstPartyAuth: Bool = Secrets.usesFirstPartyAccountAuth,
        config: @escaping () -> (url: URL, anonKey: String)? = { Secrets.resolvedAccountAuthConfig() },
        readSession: @escaping () -> SupabaseClient.Session? = { EmailAccountService.storedSession() },
        saveSession: @escaping (SupabaseClient.Session) -> Bool = { EmailAccountService.storeSession($0) },
        clearSession: @escaping () -> Void = { _ = KeychainStore.delete(account: "sc.harness.email.session") },
        loadIdentity: (() -> Identity?)? = nil,
        saveIdentity: ((Identity?) -> Bool)? = nil
    ) {
        self.transport = transport
        self.firstPartyAuth = firstPartyAuth
        self.config = config
        self.readSession = readSession
        self.saveSession = saveSession
        self.clearSession = clearSession
        self.saveIdentity = saveIdentity ?? { value in
            guard let value else { return KeychainStore.delete(account: "sc.email.identity") }
            guard let data = try? JSONEncoder().encode(value) else { return false }
            return KeychainStore.write(account: "sc.email.identity", value: String(decoding: data, as: UTF8.self))
        }
        let saved: Identity?
        if let loadIdentity { saved = loadIdentity() }
        else { saved = Self.savedIdentity() }
        if let saved, let stored = readSession(), stored.userId == saved.userID,
           !firstPartyAuth || stored.accessToken.hasPrefix("rm_account_access_") { identity = saved }
    }

    static func normalizedEmail(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.utf8.count <= 254,
              value.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    nonisolated static var sessionOrigin: URL? {
        guard let session = storedSession(), session.accessToken.hasPrefix("rm_account_access_") else { return nil }
        return session.serverOrigin
    }

    func connectPrivate(_ origin: URL, password: String, ticket: String?, lan: String? = nil,
                        prepareNewAccount: PrepareNewAccount? = nil) async throws {
        guard identity == nil, !isWorking, firstPartyAuth,
              PrivateConnection.origin(origin.absoluteString) == origin else { throw Failure.rejected }
        isWorking = true
        defer { isWorking = false }
        let start = generation
        let (settings, response, selectedLAN): (Data, URLResponse, String?)
        do {
            (settings, response, selectedLAN) = try await PrivateRoute.pairingSettings(origin: origin, lan: lan, via: transport)
        } catch let issue as PrivateRoute.AccessIssue {
            throw issue
        } catch {
            try Task.checkCancellation()
            throw Failure.network
        }
        try Task.checkCancellation()
        struct Settings: Decodable {
            let private_server: Bool
            let account_provider: String
            let `protocol`: Int
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url == origin.appendingPathComponent("auth/v1/settings"),
              settings.count <= 64 * 1024,
              let server = try? JSONDecoder().decode(Settings.self, from: settings),
              server.private_server, server.account_provider == "roamorrow", server.protocol == 1,
              start == generation else { throw Failure.unavailable }
        PrivateRoute.configure(origin, lan: selectedLAN)
        let owner = "owner@private.invalid"
        let payload = ticket.map { ["ticket": $0] } ?? ["email": owner, "password": password]
        let data = try await request(path: "token", query: ticket == nil ? "password" : "private_pair",
                                     body: payload, configuration: (origin, ""))
        guard start == generation, identity == nil else { throw Failure.rejected }
        try adopt(data, expectedEmail: owner, privateOrigin: origin, prepareNewAccount: prepareNewAccount)
    }

    func requestCode(email raw: String) async throws {
        guard !isWorking else { throw Failure.rejected }
        guard let email = Self.normalizedEmail(raw) else { throw Failure.invalidEmail }
        isWorking = true
        defer { isWorking = false }
        let generation = generation
        _ = try await request(path: "otp", body: ["email": email, "create_user": true])
        try Task.checkCancellation()
        guard self.generation == generation else { throw Failure.rejected }
        codeSentTo = email
        lastCodeSentAt = Date()
    }

    /// Cancels local code entry; a later verification cannot use the old address.
    func resetCode() {
        guard !isWorking else { return }
        codeSentTo = nil
        lastCodeSentAt = nil
        generation &+= 1
    }

    func verifyCode(_ raw: String, reauthenticate: Bool = false, prepareNewAccount: PrepareNewAccount? = nil) async throws {
        let existingIdentity = identity
        guard !isWorking, reauthenticate == (existingIdentity != nil) else { throw Failure.rejected }
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let email = codeSentTo, existingIdentity == nil || existingIdentity?.email == email, (6...10).contains(code.count), code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw Failure.invalidCode
        }
        isWorking = true
        defer { isWorking = false }
        let generation = generation
        let data = try await request(path: "verify", body: ["email": email, "token": code, "type": "email"])
        guard self.generation == generation else { throw Failure.rejected }
        try adopt(data, expectedEmail: email, expectedUserID: existingIdentity?.userID, prepareNewAccount: prepareNewAccount)
        codeSentTo = nil
    }

    func signIn(email raw: String, password: String, reauthenticate: Bool = false,
                prepareNewAccount: PrepareNewAccount? = nil) async throws {
        let existingIdentity = identity
        guard !isWorking, reauthenticate == (existingIdentity != nil) else { throw Failure.rejected }
        guard let email = Self.normalizedEmail(raw), !password.isEmpty,
              existingIdentity == nil || existingIdentity?.email == email else { throw Failure.invalidEmail }
        isWorking = true
        defer { isWorking = false }
        let generation = generation
        let data = try await request(path: "token", query: "password", body: ["email": email, "password": password])
        guard self.generation == generation else { throw Failure.rejected }
        try adopt(data, expectedEmail: email, expectedUserID: existingIdentity?.userID, prepareNewAccount: prepareNewAccount)
    }

    func signIn(provider: Provider, reauthenticate: Bool = false, prepareNewAccount: PrepareNewAccount? = nil,
                authenticate: @MainActor (URL) async throws -> URL) async throws {
        let existingIdentity = identity
        guard !isWorking, reauthenticate == (existingIdentity != nil), codeSentTo == nil else { throw Failure.rejected }
        guard let configuration = config(), configuration.url.scheme == "https", configuration.url.host != nil,
              configuration.url.user == nil, configuration.url.password == nil, configuration.url.query == nil,
              configuration.url.fragment == nil, let redirect = Self.socialCallback?.url else {
            throw Failure.unavailable
        }
        isWorking = true
        defer { isWorking = false }
        let generation = generation
        let authURL = configuration.url.appendingPathComponent("auth/v1")
        var settingsRequest = URLRequest(url: authURL.appendingPathComponent("settings"), timeoutInterval: 15)
        settingsRequest.setValue(configuration.anonKey, forHTTPHeaderField: "apikey")
        let settingsData = try await send(settingsRequest)
        guard self.generation == generation else { throw Failure.rejected }
        guard let settings = try? JSONDecoder().decode(SocialSettings.self, from: settingsData),
              settings.external[provider.rawValue] == true else { throw Failure.providerUnavailable }

        let randomBytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let verifier = Self.base64URL(randomBytes)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let authorizationURL = authURL.appendingPathComponent("authorize").appending(queryItems: [
            .init(name: "provider", value: provider.rawValue),
            .init(name: "redirect_to", value: redirect.absoluteString),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "s256")
        ])
        let callback = try await authenticate(authorizationURL)
        try Task.checkCancellation()
        guard self.generation == generation, let code = Self.socialAuthorizationCode(from: callback) else {
            throw Failure.rejected
        }
        let data = try await request(path: "token", query: "pkce",
            body: ["auth_code": code, "code_verifier": verifier], configuration: configuration)
        guard self.generation == generation else { throw Failure.rejected }
        try adopt(data, expectedEmail: existingIdentity?.email, expectedUserID: existingIdentity?.userID,
                  prepareNewAccount: prepareNewAccount)
    }

    private struct SocialSettings: Decodable {
        let external: [String: Bool]
    }

    private static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    func loginProviders() async -> [String: Bool]? {
        guard firstPartyAuth, let config = config() else { return nil }
        let url = config.url.appendingPathComponent("auth/v1/settings")
        guard let data = try? await send(URLRequest(url: url, timeoutInterval: 8)),
              let settings = try? JSONDecoder().decode(SocialSettings.self, from: data) else { return nil }
        return settings.external
    }

    func firstPartyAppleAvailable() async -> Bool {
        await loginProviders()?[Provider.apple.rawValue] == true
    }

    func signInWithNativeApple(reauthenticate: Bool, prepareNewAccount: PrepareNewAccount? = nil,
                               authorize: @MainActor (String) async throws -> String) async throws {
        let existingIdentity = identity
        guard firstPartyAuth, !isWorking,
              reauthenticate == (existingIdentity != nil) else { throw Failure.rejected }
        isWorking = true
        defer { isWorking = false }
        let generation = generation
        struct Challenge: Decodable { let nonce: String }
        let data = try await request(path: "apple/challenge", body: [:])
        guard let challenge = try? JSONDecoder().decode(Challenge.self, from: data),
              challenge.nonce.utf8.count == 43, self.generation == generation else { throw Failure.rejected }
        let token = try await authorize(challenge.nonce)
        try Task.checkCancellation()
        guard self.generation == generation else { throw Failure.rejected }
        let response = try await request(path: "token", query: "id_token", body: ["id_token": token])
        guard self.generation == generation else { throw Failure.rejected }
        try adopt(response, expectedEmail: existingIdentity?.email, expectedUserID: existingIdentity?.userID,
                  prepareNewAccount: prepareNewAccount)
    }

    private static func socialAuthorizationCode(from url: URL) -> String? {
        guard let callback = socialCallback,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let parameters = components.queryItems, parameters.count == 1, let parameter = parameters.first,
              parameter.name == "code", let code = parameter.value, (1...1024).contains(code.utf8.count) else { return nil }
        components.query = nil
        return components == callback ? code : nil
    }

    var needsFirstPartyReauthentication: Bool {
        guard firstPartyAuth, let identity else { return false }
        guard let session = readSession(), session.userId == identity.userID,
              session.accessToken.hasPrefix("rm_account_access_") else { return true }
        return rejectedFirstPartyToken == session.accessToken
    }

    /// A delayed relay rejection must never invalidate a replacement session.
    @discardableResult
    func rejectFirstPartySession(accessToken: String, expectedIdentityGeneration: UInt64) async throws -> Bool {
        // A concurrent refresh may have rotated the bearer while the relay was in flight.
        if let tokenRefresh { _ = try? await tokenRefresh.task.value }
        try Task.checkCancellation()
        guard firstPartyAuth, identityGeneration == expectedIdentityGeneration,
              let identity, let session = readSession(), session.userId == identity.userID,
              session.accessToken == accessToken, accessToken.hasPrefix("rm_account_access_") else { return false }
        rejectedFirstPartyToken = accessToken
        return true
    }

    /// Refreshes only the same verified account. A different cached user cannot inherit it.
    func accessToken() async throws -> String {
        guard let identity, let session = readSession(), session.userId == identity.userID,
              !needsFirstPartyReauthentication else {
            throw firstPartyAuth ? Failure.reauthenticationRequired : Failure.rejected
        }
        if session.expiresAt.timeIntervalSinceNow > 60 { return session.accessToken }
        try Task.checkCancellation()
        guard !isWorking else { throw Failure.unavailable }

        // Profile, Agent and Footprints can share one rotating refresh.
        let pending: (id: UUID, task: Task<String, Error>)
        if let tokenRefresh {
            pending = tokenRefresh
        } else {
            let id = UUID()
            let task = Task { try await self.refreshToken(session, for: identity, requestID: id) }
            pending = (id, task)
            tokenRefresh = pending
        }
        let expectedIdentityGeneration = identityGeneration
        let token = try await pending.task.value
        try Task.checkCancellation()
        guard identityGeneration == expectedIdentityGeneration, self.identity == identity,
              readSession()?.accessToken == token else { throw CancellationError() }
        return token
    }

    private func refreshToken(_ session: SupabaseClient.Session, for identity: Identity, requestID: UUID) async throws -> String {
        defer { if tokenRefresh?.id == requestID { tokenRefresh = nil } }
        try Task.checkCancellation()
        let generation = generation
        let data: Data
        do {
            data = try await request(path: "token", query: "refresh_token", body: ["refresh_token": session.refreshToken])
        } catch Failure.reauthenticationRequired {
            guard self.generation == generation, self.identity == identity,
                  readSession()?.accessToken == session.accessToken else { throw CancellationError() }
            rejectedFirstPartyToken = session.accessToken
            throw Failure.reauthenticationRequired
        }
        guard self.generation == generation, self.identity == identity,
              !isWorking, readSession()?.accessToken == session.accessToken else { throw CancellationError() }
        try adopt(data, expectedEmail: identity.email, expectedUserID: identity.userID, isRefresh: true)
        guard let refreshed = readSession(), refreshed.userId == identity.userID else { throw Failure.storage }
        return refreshed.accessToken
    }

    /// Removes this account locally even if the provider cannot be reached.
    func signOut() async {
        let departing = config()
        // A legacy credential may keep the local account partition visible
        // during migration but cannot authorize requests to the new origin.
        let session = readSession()
        let canRevokeSession = !firstPartyAuth || (session?.userId == identity?.userID
            && session?.accessToken.hasPrefix("rm_account_access_") == true)
        let token = canRevokeSession ? session?.accessToken : nil
        let signedOutUser = identity?.userID
        // The island binding can only be dropped while this account can still
        // authorize the request. Ending the island after the session is gone
        // makes the unregister call fail silently, and the server would keep
        // pushing to a lock screen that belongs to nobody.
        if self === Self.shared { await CompanionChecks.signOut() }
        tokenRefresh?.task.cancel()
        tokenRefresh = nil
        generation &+= 1
        clearSession()
        rejectedFirstPartyToken = nil
        identity = nil
        identityGeneration &+= 1
        codeSentTo = nil
        _ = saveIdentity(nil)
        if self === Self.shared, let token, let signedOutUser {
            await PushTokenService.shared.disableChecksForSignOut(accessToken: token, userID: signedOutUser, origin: departing?.url)
            await PushTokenService.shared.disableDailyBriefForSignOut(accessToken: token, userID: signedOutUser, origin: departing?.url)
        }
        if let token, let departing { _ = try? await request(path: "logout", body: [:], token: token, configuration: departing) }
    }

    private struct AuthResponse: Decodable {
        struct User: Decodable {
            let id: String
            let email: String?
            let email_confirmed_at: String?
            let is_anonymous: Bool?
        }
        let access_token: String
        let refresh_token: String
        let expires_in: Int
        let user: User
    }

    private func adopt(_ data: Data, expectedEmail: String?, expectedUserID: String? = nil, isRefresh: Bool = false, privateOrigin: URL? = nil,
                       prepareNewAccount: PrepareNewAccount? = nil) throws {
        try Task.checkCancellation()
        let response: AuthResponse
        do { response = try JSONDecoder().decode(AuthResponse.self, from: data) }
        catch { throw Failure.rejected }
        let origin = privateOrigin ?? (expectedUserID == nil ? nil : readSession()?.serverOrigin)
        // A private host can choose any UUID. Give it its own local namespace.
        let owner = origin.map { PrivateConnection.owner(response.user.id, at: $0) } ?? response.user.id
        guard UUID(uuidString: response.user.id) != nil,
              response.user.is_anonymous != true,
              response.user.email_confirmed_at?.isEmpty == false,
              let confirmedEmail = Self.normalizedEmail(response.user.email ?? ""),
              expectedEmail == nil || confirmedEmail == expectedEmail,
              expectedUserID == nil || owner == expectedUserID,
              !response.access_token.isEmpty, !response.refresh_token.isEmpty,
              !firstPartyAuth || (response.access_token.hasPrefix("rm_account_access_")
                  && response.refresh_token.hasPrefix("rm_account_refresh_")),
              (1...604_800).contains(response.expires_in) else { throw Failure.unverified }
        let newIdentity = Identity(userID: owner, email: confirmedEmail)
        var session = SupabaseClient.Session(userId: owner, accessToken: response.access_token,
            refreshToken: response.refresh_token, expiresAt: Date().addingTimeInterval(Double(response.expires_in)))
        session.serverOrigin = origin
        // Finish preparing the verified owner before its session can be restored or observed.
        if expectedUserID == nil {
            try prepareNewAccount?(newIdentity.userID)
            guard saveSession(session), saveIdentity(newIdentity) else {
                clearSession()
                identity = nil
                identityGeneration &+= 1
                _ = saveIdentity(nil)
                throw Failure.storage
            }
        } else {
            // Refresh and reauthentication already proved this exact owner.
            guard saveSession(session) else { throw Failure.storage }
        }
        rejectedFirstPartyToken = nil
        identity = newIdentity
        if !isRefresh { identityGeneration &+= 1 }
        generation &+= 1
    }

    private func request(path: String, query: String? = nil, body: [String: Any], token: String? = nil,
                         configuration: (url: URL, anonKey: String)? = nil) async throws -> Data {
        guard let config = configuration ?? config(), config.url.scheme == "https", config.url.host != nil else { throw Failure.unavailable }
        var url = config.url.appendingPathComponent("auth/v1").appendingPathComponent(path)
        if let query { url = url.appending(queryItems: [.init(name: "grant_type", value: query)]) }
        if path == "logout" { url = url.appending(queryItems: [.init(name: "scope", value: "local")]) }
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "POST"
        if !config.anonKey.isEmpty { request.setValue(config.anonKey, forHTTPHeaderField: "apikey") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request, firstPartyRefresh: firstPartyAuth && query == "refresh_token")
    }

    private func send(_ request: URLRequest, firstPartyRefresh: Bool = false) async throws -> Data {
        let data: Data
        let response: URLResponse
        do { (data, response) = try await PrivateRoute.data(request, via: transport) }
        catch { if Task.isCancelled { throw CancellationError() }; throw Failure.network }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 && firstPartyRefresh { throw Failure.reauthenticationRequired }
            if http.statusCode == 429 || http.statusCode >= 500 { throw Failure.unavailable }
            throw Failure.rejected
        }
        guard data.count <= 64 * 1024 else { throw Failure.rejected }
        return data
    }

    private static func savedIdentity() -> Identity? {
        guard let raw = KeychainStore.read(account: "sc.email.identity") else { return nil }
        return try? JSONDecoder().decode(Identity.self, from: Data(raw.utf8))
    }

    // A separate Keychain account prevents legacy anonymous sync/bootstrap from
    // overwriting email auth, or uploading old sync outbox rows under a new user.
    // This account authorizes harness profile/provider tools, not legacy sync migration.
    nonisolated private static func storedSession() -> SupabaseClient.Session? {
        guard let raw = KeychainStore.read(account: "sc.harness.email.session") else { return nil }
        return try? JSONDecoder().decode(SupabaseClient.Session.self, from: Data(raw.utf8))
    }

    nonisolated private static func storeSession(_ session: SupabaseClient.Session) -> Bool {
        guard let data = try? JSONEncoder().encode(session) else { return false }
        return KeychainStore.write(account: "sc.harness.email.session", value: String(decoding: data, as: UTF8.self))
    }
}

/// A separate, cookie-free transport never follows credential-bearing redirects.
enum AccountHTTP {
    static func transport(allowsProxies: Bool = true) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        if !allowsProxies { configuration.connectionProxyDictionary = [:] }
        return URLSession(configuration: configuration, delegate: AccountNoRedirect(), delegateQueue: nil)
    }
}

private final class AccountNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

func accountText(_ key: String) -> String { NSLocalizedString(key, comment: "Email account and travel context") }
