import MapKit

/// Forward-geocoding search wrapping MKLocalSearch.
/// All methods are `@MainActor` to keep MKLocalSearch on the main thread
/// (required by MapKit) and eliminate any sendability friction.
@MainActor
final class LocationSearchService {

    private var activeSearch: MKLocalSearch?
    private var calibrationTask: Task<Void, Never>?

    /// Search for locations by natural-language query.
    /// Cancels any in-flight search before starting a new one.
    /// - Throws: MKLocalSearch errors (network, no results → empty array)
    func search(_ query: String) async throws -> [MKMapItem] {
        try Task.checkCancellation()
        cancelAll()

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.address, .pointOfInterest]

        let search = MKLocalSearch(request: request)
        activeSearch = search
        defer { if activeSearch === search { activeSearch = nil } }

        do {
            let response = try await search.start()
            try Task.checkCancellation()
            guard activeSearch === search else { throw CancellationError() }
            calibrationTask = Task { @MainActor in
                for item in response.mapItems.prefix(5) {
                    guard !Task.isCancelled else { return }
                    try? await MapKitCoordinateSpace.shared.prepare(near: item.placemark.coordinate, countryCode: item.placemark.isoCountryCode)
                }
            }
            return response.mapItems
        } catch MKError.placemarkNotFound {
            try Task.checkCancellation()
            guard activeSearch === search else { throw CancellationError() }
            return []
        }
    }

    func resolvedSearchCoordinate(for item: MKMapItem, using coordinateSpace: MapKitCoordinateSpace? = nil) async throws -> CLLocationCoordinate2D {
        let space = coordinateSpace ?? .shared
        let coordinate = item.placemark.coordinate
        let countryCode = item.placemark.isoCountryCode
        try await space.prepare(near: coordinate, countryCode: countryCode)
        try Task.checkCancellation()
        guard let canonical = space.canonicalSearchCoordinate(coordinate, countryCode: countryCode) else {
            throw MapKitCoordinateSpace.CalibrationError.unavailable
        }
        return canonical
    }

    func cancelAll() {
        activeSearch?.cancel()
        activeSearch = nil
        calibrationTask?.cancel()
        calibrationTask = nil
    }
}
