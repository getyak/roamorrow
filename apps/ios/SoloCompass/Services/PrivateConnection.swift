import Foundation
import CryptoKit
import Network

/// Pairing is explicit. No deep-link handler may silently select a server.
struct PrivateConnection {
    let origin: URL
    let ticket: String
    let lan: String?

    static func isLocal(_ value: String) -> Bool {
        let parts = value.split(separator:".",omittingEmptySubsequences:false).compactMap { UInt8($0) }
        guard parts.count == 4, parts.map({String($0)}).joined(separator:".") == value else { return false }
        return parts[0] == 10 || parts[0] == 192 && parts[1] == 168 ||
            parts[0] == 172 && (16...31).contains(parts[1])
    }


    static func origin(_ input: String) -> URL? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = raw.hasPrefix("https://") ? String(raw.dropFirst(8)) : raw
        guard address.utf8.count <= 300,
              address.range(of: #"^[a-zA-Z0-9.-]+(:[0-9]{1,5})?/?$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://" + address.lowercased()), let host = url.host,
              host.contains("."), !host.contains(".."), !host.hasSuffix("."),
              (1...65535).contains(url.port ?? 443) else { return nil }
        return URL(string: "https://" + host + (url.port.map { ":\($0)" } ?? ""))
    }

    init?(qr: String) {
        guard qr.hasPrefix("roamorrow://pair#"), qr.utf8.count < 600 else { return nil }
        let fields = qr.dropFirst("roamorrow://pair#".count).split(separator: "|", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count), let url = Self.origin(String(fields[0])),
              fields[1].range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil else { return nil }
        if fields.count == 3 {
            guard url.host?.hasSuffix(".ts.net") == true, url.port == 19487,
                  Self.isLocal(String(fields[2])) else { return nil }
            lan = String(fields[2])
        } else { lan = nil }
        origin = url
        ticket = String(fields[1])
    }

    static func owner(_ id: String, at origin: URL) -> String {
        let b = Array(SHA256.hash(data: Data((origin.absoluteString + "/" + id.lowercased()).utf8)))
        return UUID(uuid: (b[0],b[1],b[2],b[3],b[4],b[5],b[6],b[7],b[8],b[9],b[10],b[11],b[12],b[13],b[14],b[15])).uuidString.lowercased()
    }
}

// Only the local CONNECT hop is on Wi-Fi. URLSession still checks the server's
// real DNS name, certificate and TLS chain. No app credentials go to the proxy.
enum PrivateRoute {
    private static func key(_ url: URL) -> String? {
        guard url.scheme == "https", let host = url.host, host.hasSuffix(".ts.net"), url.port == 19487 else { return nil }
        return "roamorrow.private.route." + host
    }
    static func configure(_ url: URL, lan: String?) {
        guard let id = key(url) else { return }
        if let lan, PrivateConnection.isLocal(lan) { UserDefaults.standard.set(lan,forKey:id) }
        else { UserDefaults.standard.removeObject(forKey:id) }
    }
    enum AccessIssue: Error { case localNetwork, wirelessData }

    // Only probe the public settings endpoint twice. The single-use ticket,
    // password and all subsequent writes are sent once on the selected route.
    static func pairingSettings(origin: URL, lan: String?, via transport: URLSession) async throws -> (Data, URLResponse, String?) {
        let endpoint = origin.appendingPathComponent("auth/v1/settings")
        guard key(origin) != nil, let lan, PrivateConnection.isLocal(lan) else {
            let (data, response) = try await transport.data(for: URLRequest(url: endpoint, timeoutInterval: 12))
            return (data, response, nil)
        }
        do {
            let request = URLRequest(url: endpoint, timeoutInterval: 5)
            let (body, response) = try await data(request, via: transport, lan: lan)
            return (body, response, lan)
        } catch let localError as URLError {
            try Task.checkCancellation()
            guard [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost,
                   .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed].contains(localError.code) else {
                throw localError
            }
            do {
                let request = URLRequest(url: endpoint, timeoutInterval: 5)
                let (body, response) = try await transport.data(for: request)
                return (body, response, nil)
            } catch {
                try Task.checkCancellation()
                if let issue = await accessIssue(at: lan) { throw issue }
                throw localError
            }
        }
    }

    // Ask Network.framework why the path is unavailable. A -1009 from
    // URLSession alone cannot distinguish Wi-Fi loss from a privacy denial.
    private static func accessIssue(at ip: String) async -> AccessIssue? {
        let connection = NWConnection(host: NWEndpoint.Host(ip), port: 19488, using: .tcp)
        let results = AsyncStream<AccessIssue> { stream in
            connection.stateUpdateHandler = { [weak connection] state in
                switch state {
                case .waiting, .failed:
                    switch connection?.currentPath?.unsatisfiedReason {
                    case .localNetworkDenied: stream.yield(.localNetwork)
                    case .wifiDenied: stream.yield(.wirelessData)
                    default: break
                    }
                    stream.finish()
                case .ready, .cancelled: stream.finish()
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { stream.finish() }
        }
        defer { connection.cancel() }
        for await issue in results { return issue }
        return nil
    }

    static func data(_ request: URLRequest, via transport: URLSession) async throws -> (Data,URLResponse) {
        let ip = request.url.flatMap(key).flatMap { UserDefaults.standard.string(forKey: $0) }
        return try await data(request, via: transport, lan: ip)
    }

    static func data(_ request: URLRequest, via transport: URLSession, lan: String?) async throws -> (Data, URLResponse) {
        guard let url = request.url, key(url) != nil, let ip = lan, PrivateConnection.isLocal(ip) else {
            return try await transport.data(for: request)
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy:.hostPort(host:NWEndpoint.Host(ip),port:19488))]
        let local = URLSession(configuration:config,delegate:PrivateNoRedirect(),delegateQueue:nil)
        defer { local.finishTasksAndInvalidate() }
        return try await local.data(for:request)
    }
}

private final class PrivateNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
