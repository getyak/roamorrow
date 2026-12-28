import Foundation
import CoreLocation
import os

/// Test Overpass using a fixed location, independent of the user’s location.
@MainActor
public enum DataSourceProbe {

    private static let logger = Logger(subsystem: "com.solocompass", category: "DataSourceProbe")

    /// Outcome of a single probe.
    public struct Result: Sendable, Equatable {
        public let ok: Bool
        public let message: String
        /// Round-trip milliseconds, when a request actually went out.
        public let latencyMs: Int?

        public init(ok: Bool, message: String, latencyMs: Int?) {
            self.ok = ok
            self.message = message
            self.latencyMs = latencyMs
        }
    }

    private static let openMapProbeCenter = CLLocationCoordinate2D(latitude: 51.5079, longitude: -0.1281) // Trafalgar Square, London

    /// Checks Overpass at a fixed location and reports response time and decoding status.
    public static func probe(session: URLSession = .shared) async -> Result {
        guard let endpoint = URL(string: "https://overpass-api.de/api/interpreter") else {
            return Result(ok: false, message: badRequestMessage(), latencyMs: nil)
        }
        let query = OverpassService.buildQuery(
            lat: openMapProbeCenter.latitude,
            lon: openMapProbeCenter.longitude,
            radiusMeters: 500,
            limit: 1,
            category: nil
        )
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("SoloCompass-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        request.httpBody = "data=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")".data(using: .utf8)

        let start = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let latency = elapsedMs(since: start)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                return Result(ok: false, message: httpFailureMessage(status), latencyMs: latency)
            }
            let pois = try OverpassService.decodePOIs(from: data)
            return Result(ok: true, message: okMessage(count: pois.count), latencyMs: latency)
        } catch {
            logger.error("openMap probe failed: \(String(describing: error), privacy: .public)")
            return Result(ok: false, message: networkFailureMessage(error), latencyMs: elapsedMs(since: start))
        }
    }

    // MARK: - Messages

    private static func okMessage(count: Int) -> String {
        let fmt = NSLocalizedString("dev.dataSource.probe.ok", comment: "Probe OK with count")
        return String(format: fmt, count)
    }

    private static func httpFailureMessage(_ status: Int) -> String {
        let fmt = NSLocalizedString("dev.dataSource.probe.httpFailed", comment: "HTTP failed status")
        return String(format: fmt, status)
    }

    private static func networkFailureMessage(_ error: Error) -> String {
        let fmt = NSLocalizedString("dev.dataSource.probe.networkFailed", comment: "Network failed")
        let reason = (error as? URLError)?.localizedDescription ?? error.localizedDescription
        return String(format: fmt, reason)
    }

    private static func badRequestMessage() -> String {
        NSLocalizedString("dev.dataSource.probe.badRequest", comment: "Could not build request")
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int((Date().timeIntervalSince(start) * 1_000).rounded())
    }
}
