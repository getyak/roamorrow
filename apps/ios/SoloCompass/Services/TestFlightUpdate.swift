import Foundation

struct TestFlightUpdate: Decodable, Sendable {
    let version: String
    let build: String
    let minimumOS: String
    let expiresAt: Int

    func isAvailable(installedVersion: String, installedBuild: String, os: OperatingSystemVersion, now: Date) -> Bool {
        let currentOS = [os.majorVersion, os.minorVersion, os.patchVersion]
        guard isUnexpired(at: now),
              let requiredOS = Self.versionComponents(minimumOS), !currentOS.lexicographicallyPrecedes(requiredOS),
              let available = Self.versionComponents(version), let installed = Self.versionComponents(installedVersion),
              let availableBuild = Self.number(build), let installedBuild = Self.number(installedBuild) else {
            return false
        }
        if available == installed { return availableBuild > installedBuild }
        return installed.lexicographicallyPrecedes(available)
    }

    func isUnexpired(at now: Date) -> Bool {
        TimeInterval(expiresAt) > now.timeIntervalSince1970
    }

    private static func versionComponents(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        let numbers = parts.compactMap { number(String($0)) }
        guard numbers.count == parts.count else { return nil }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    private static func number(_ value: String) -> Int? {
        guard (1...9).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }
}

@MainActor
enum TestFlightUpdateClient {
    private static let transport = AccountHTTP.transport()

    static func latest() async -> TestFlightUpdate? {
        guard let configured = Secrets.resolvedHarnessBaseURL(),
              let origin = TravelerHarnessClient.validatedOrigin(configured.absoluteString) else { return nil }
        let endpoint = origin.appending(path: "v1/ios/testflight-update")
        let request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        guard let (data, response) = try? await transport.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(TestFlightUpdate.self, from: data)
    }
}
