import Foundation
import StoreKit

enum AppBuildInfo {
    static var version: String { bundleValue("CFBundleShortVersionString") }
    static var build: String { bundleValue("CFBundleVersion") }
    static var display: String { "\(version) (\(build))" }

    static var isTestFlightBuild: Bool {
        #if targetEnvironment(simulator) || DEBUG
        return false
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
    }

    static func isTestFlightInstall() async -> Bool {
        #if targetEnvironment(simulator) || DEBUG
        return false
        #else
        if case .verified(let transaction)? = try? await AppTransaction.shared {
            return transaction.environment == .sandbox
        }
        return isTestFlightBuild
        #endif
    }

    private static func bundleValue(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "—"
    }
}
