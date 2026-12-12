import Foundation
import CoreLocation
import MapKit

/// Executes the device tools the backend companion loop can request.
///
/// The backend parks a run and waits for the device. It never invents a device
/// result, so every tool answers with the documented shape — including a plain
/// failure — and the model can report what the device could not do.
@MainActor
final class CompanionLocalToolBridge {
    struct Coordinate: Sendable, Equatable {
        let latitude: Double
        let longitude: Double

        var clCoordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
    }

    struct RouteRequest: Sendable {
        let destination: String
        let destinationID: String?
        let origin: String?
        let mode: String
    }

    struct RouteLeg: Sendable {
        let from: String
        let to: String
        let distanceM: Double
        let durationS: Double
        let mode: String
    }

    struct RouteOutcome: Sendable {
        let distanceM: Double
        let durationS: Double
        let legs: [RouteLeg]
    }

    /// The authorized foreground position of this turn, when the user granted it.
    var currentFix: @MainActor () -> CompanionNearbySearch.Fix? = { nil }
    /// A place identity the backend knows, resolved against the local data.
    var placeCoordinate: @MainActor (String) -> (name: String, coordinate: Coordinate)? = { _ in nil }
    /// Shows the place on the map and opens its detail.
    var placePresenter: @MainActor (String) async -> Bool = { _ in false }
    /// Saves the place to the user's favorites.
    var placeSaver: @MainActor (String) async -> Bool = { _ in false }

    func execute(_ pending: CompanionRun.PendingTool) async -> [String: CompanionJSONValue] {
        switch pending.name {
        case "get_current_location": return locationResult()
        case "plan_route": return await routeResult(pending.fields)
        case "present_place": return await presentResult(pending.fields)
        case "save_place": return await saveResult(pending.fields)
        default: return ["status": .string("error"), "error": .string("unsupported_tool")]
        }
    }

    /// The position the user already authorized for this turn. The bridge never
    /// opens a permission prompt on its own.
    private func locationResult() -> [String: CompanionJSONValue] {
        guard let fix = currentFix() else { return ["status": .string("denied")] }
        var payload: [String: CompanionJSONValue] = [
            "latitude": .number(fix.latitude),
            "longitude": .number(fix.longitude),
            "approximate": .bool(fix.isApproximate)
        ]
        if let accuracy = fix.horizontalAccuracy { payload["accuracy"] = .number(accuracy) }
        return payload
    }

    private func routeResult(_ fields: [String: CompanionJSONValue]) async -> [String: CompanionJSONValue] {
        let destination = fields["destination"]?.stringValue ?? ""
        let destinationID = fields["destination_id"]?.stringValue
        guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || destinationID != nil else {
            return ["status": .string("error"), "error": .string("invalid_arguments")]
        }
        let request = RouteRequest(destination: destination, destinationID: destinationID,
                                   origin: fields["origin"]?.stringValue,
                                   mode: fields["mode"]?.stringValue ?? "walk")
        guard let outcome = await planRoute(request) else {
            return ["status": .string("error"), "error": .string("route_unavailable")]
        }
        return [
            "status": .string("ok"),
            "distance_m": .number(outcome.distanceM),
            "duration_s": .number(outcome.durationS),
            "legs": .array(outcome.legs.map { leg in
                .object([
                    "from": .string(leg.from),
                    "to": .string(leg.to),
                    "distance_m": .number(leg.distanceM),
                    "duration_s": .number(leg.durationS),
                    "mode": .string(leg.mode)
                ])
            })
        ]
    }

    private func presentResult(_ fields: [String: CompanionJSONValue]) async -> [String: CompanionJSONValue] {
        guard let placeID = placeID(fields) else {
            return ["status": .string("error"), "error": .string("invalid_arguments")]
        }
        guard await placePresenter(placeID) else {
            return ["status": .string("error"), "error": .string("place_unavailable")]
        }
        return ["status": .string("ok"), "place_id": .string(placeID)]
    }

    private func saveResult(_ fields: [String: CompanionJSONValue]) async -> [String: CompanionJSONValue] {
        guard let placeID = placeID(fields) else {
            return ["status": .string("error"), "error": .string("invalid_arguments")]
        }
        guard await placeSaver(placeID) else {
            return ["status": .string("error"), "error": .string("save_failed")]
        }
        return ["status": .string("ok"), "place_id": .string(placeID)]
    }

    private func placeID(_ fields: [String: CompanionJSONValue]) -> String? {
        guard let value = fields["place_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    /// Plans one walking route with MapKit. The device reports only the legs,
    /// times and distances MapKit verified.
    func planRoute(_ request: RouteRequest) async -> RouteOutcome? {
        guard let destination = await resolvePlace(id: request.destinationID, name: request.destination) else {
            return nil
        }
        let originName = request.origin?.trimmingCharacters(in: .whitespacesAndNewlines)
        var origin: (name: String, coordinate: Coordinate)?
        if let originName, !originName.isEmpty {
            origin = await resolvePlace(id: nil, name: originName)
        }
        if origin == nil, let fix = currentFix() {
            origin = ("当前位置", Coordinate(latitude: fix.latitude, longitude: fix.longitude))
        }
        guard let origin else { return nil }
        let transport = Self.transport(for: request.mode)
        guard let route = try? await Self.directions(from: origin.coordinate.clCoordinate,
                                                     to: destination.coordinate.clCoordinate,
                                                     transport: transport) else { return nil }
        let mode = request.mode == "walk" ? "walk" : request.mode
        return RouteOutcome(distanceM: route.distance, durationS: route.expectedTravelTime,
                            legs: [RouteLeg(from: origin.name, to: destination.name,
                                            distanceM: route.distance, durationS: route.expectedTravelTime,
                                            mode: mode)])
    }

    private func resolvePlace(id: String?, name: String) async -> (name: String, coordinate: Coordinate)? {
        if let id, let resolved = placeCoordinate(id) { return resolved }
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let fix = currentFix() {
            let center = Coordinate(latitude: fix.latitude, longitude: fix.longitude).clCoordinate
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        }
        let search = MKLocalSearch(request: request)
        let items: [MKMapItem]
        do {
            items = try await withTaskCancellationHandler { try await search.start().mapItems }
                onCancel: { Task { @MainActor in search.cancel() } }
        } catch {
            return nil
        }
        guard let item = items.first else { return nil }
        let coordinate = item.placemark.coordinate
        return (name: item.name ?? query,
                coordinate: Coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude))
    }

    private static func transport(for mode: String) -> MKDirectionsTransportType {
        switch mode {
        case "drive": return .automobile
        case "transit": return .transit
        default: return .walking
        }
    }

    private static func directions(from source: CLLocationCoordinate2D, to destination: CLLocationCoordinate2D,
                                    transport: MKDirectionsTransportType) async throws -> MKRoute {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: source))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination))
        request.transportType = transport
        let directions = MKDirections(request: request)
        let response = try await withTaskCancellationHandler { try await directions.calculate() }
            onCancel: { Task { @MainActor in directions.cancel() } }
        guard let route = response.routes.first else { throw CocoaError(.fileReadCorruptFile) }
        return route
    }
}
