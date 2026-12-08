import CoreLocation
import CryptoKit
import Foundation

/// Positive evidence for open water from bundled Natural Earth land and minor islands.
/// Each accepted quarter-degree cell is at least 25 km from mapped land.
enum FootprintJourneyOcean {
    private struct OceanGrid: Decodable {
        let openOceanColumns: [[Int]]
    }

    private static let rows = 600
    private static let columns = 1_440
    private static let cellsPerDegree = 4.0
    private static let latitudeLimit = 75.0
    private static let resourceSHA256 = "06104050ac6a86b76cb0d7b37c40e964d47ec6ef88c98050a0f31ec6afee1a3d"

    private static let openOcean: [[Range<Int>]]? = {
        let name = "footprint_open_ocean"
        let url = Bundle.main.url(forResource: name, withExtension: "json")
            ?? Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "JSON")
        guard let url, let data = try? Data(contentsOf: url),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == resourceSHA256,
              let grid = try? JSONDecoder().decode(OceanGrid.self, from: data),
              grid.openOceanColumns.count == rows,
              grid.openOceanColumns.allSatisfy({ row in
                  row.count.isMultiple(of: 2) && (row.first ?? 0) >= 0 && (row.last ?? 0) <= columns
                      && zip(row, row.dropFirst()).allSatisfy { $0.0 < $0.1 }
              }) else { return nil }

        return grid.openOceanColumns.map { endpoints in
            stride(from: 0, to: endpoints.count, by: 2).map { index in
                endpoints[index]..<endpoints[index + 1]
            }
        }
    }()

    static func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        guard (-180...180).contains(coordinate.longitude),
              coordinate.latitude >= -latitudeLimit, coordinate.latitude < latitudeLimit,
              let openOcean else { return false }

        // Core Location accepts either spelling of the antimeridian.
        let longitude = coordinate.longitude == 180 ? -180 : coordinate.longitude
        let row = min(Int((coordinate.latitude + latitudeLimit) * cellsPerDegree), rows - 1)
        let column = min(Int((longitude + 180) * cellsPerDegree), columns - 1)
        return openOcean[row].contains { $0.contains(column) }
    }
}
