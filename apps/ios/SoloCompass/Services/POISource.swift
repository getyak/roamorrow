import Foundation
import CoreLocation

// MARK: - POISource

/// Common fetch interface for Overpass, MapKit and Foursquare.
public protocol POISource: AnyObject {
    /// Provider-recognisable identifier used in logs / dedup keys.
    /// Defaults to the conforming type's name; override to disambiguate
    /// multiple instances of the same service.
    var sourceName: String { get }

    /// Fetch POIs within `radiusMeters` of `coordinate`. Implementations
    /// must be safe to call concurrently across distinct coordinates and
    /// must NOT throw on empty results — return `[]` so the merger can
    /// treat absence as "no signal" rather than "transient failure".
    func fetchPOIs(
        near coordinate: CLLocationCoordinate2D,
        radiusMeters: Int,
        category: ExperienceCategory?
    ) async throws -> [POI]
}

public extension POISource {
    var sourceName: String { String(describing: type(of: self)) }
}
