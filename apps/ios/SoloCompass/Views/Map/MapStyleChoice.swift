import MapKit
import SwiftUI

enum MapStyleChoice: String, CaseIterable {
    case standard
    case imagery
    case hybrid

    var coordinateStyle: MapKitCoordinateSpace.Style {
        switch self {
        case .standard: return .standard
        case .imagery: return .imagery
        case .hybrid: return .hybrid
        }
    }

    var label: String {
        switch self {
        case .standard: return NSLocalizedString("map.style.standard", comment: "Standard map")
        case .imagery:  return NSLocalizedString("map.style.satellite", comment: "Satellite map")
        case .hybrid:   return NSLocalizedString("map.style.hybrid", comment: "Hybrid map")
        }
    }

    var icon: String {
        switch self {
        case .standard: return "map"
        case .imagery:  return "globe.americas"
        case .hybrid:   return "square.on.square"
        }
    }

    var mapStyle: MapStyle {
        let diningPointsOfInterest = PointOfInterestCategories.including([.cafe, .restaurant, .bakery])
        switch self {
        case .standard: return .standard(elevation: .flat, pointsOfInterest: diningPointsOfInterest)
        case .imagery:  return .imagery(elevation: .flat)
        case .hybrid:   return .hybrid(elevation: .flat, pointsOfInterest: diningPointsOfInterest)
        }
    }

    mutating func cycle() {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return }
        self = all[(idx + 1) % all.count]
    }
}
