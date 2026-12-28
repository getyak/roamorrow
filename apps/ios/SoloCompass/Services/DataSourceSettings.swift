import Foundation

/// Developer override for the number of places to request from Overpass.
public enum DataSourceSettings {

    // MARK: Keys

    enum Keys {
        static let poiFetchLimit = "ds.poiFetchLimit"
    }

    // MARK: POI fetch limit

    public static let defaultPOIFetchLimit = 60

    public static let poiFetchLimitRange: ClosedRange<Int> = 10...120

    public static var poiFetchLimit: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Keys.poiFetchLimit)
            guard stored != 0 else { return defaultPOIFetchLimit }
            return min(max(stored, poiFetchLimitRange.lowerBound), poiFetchLimitRange.upperBound)
        }
        set {
            let clamped = min(max(newValue, poiFetchLimitRange.lowerBound), poiFetchLimitRange.upperBound)
            UserDefaults.standard.set(clamped, forKey: Keys.poiFetchLimit)
        }
    }

    /// Clears the saved Overpass result limit so the next request uses the default.
    public static func reset() {
        UserDefaults.standard.removeObject(forKey: Keys.poiFetchLimit)
    }
}
