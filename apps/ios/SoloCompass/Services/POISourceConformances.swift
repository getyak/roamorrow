import Foundation
import CoreLocation

// MARK: - POISource conformances

extension OverpassService: POISource {
    public var sourceName: String { "overpass" }
}

extension MapKitPOIService: POISource {
    public var sourceName: String { "mapkit" }
}

extension FoursquareService: POISource {
    public var sourceName: String { "foursquare" }
}
