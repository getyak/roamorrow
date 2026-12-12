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

    /// A place identity the backend knows, resolved against the local data.
    var placeCoordinate: @MainActor (String) -> (name: String, coordinate: Coordinate)? = { _ in nil }
    /// Shows the place on the map and opens its detail.
    var placePresenter: @MainActor (String) async -> Bool = { _ in false }
    /// Saves the place to the user's favorites.
    var placeSaver: @MainActor (String) async -> Bool = { _ in false }

    func execute(_ pending: CompanionRun.PendingTool,
                 routeFix: @MainActor () -> CompanionNearbySearch.Fix?) async -> [String: CompanionJSONValue] {
        switch pending.name {
        case "get_current_location": return ["status": .string("denied")]
        case "plan_route": return await routeResult(pending.fields, routeFix: routeFix)
        case "present_place": return await presentResult(pending.fields)
        case "save_place": return await saveResult(pending.fields)
        default: return ["status": .string("error"), "error": .string("unsupported_tool")]
        }
    }

    private func routeResult(_ fields: [String: CompanionJSONValue],
                             routeFix: @MainActor () -> CompanionNearbySearch.Fix?) async -> [String: CompanionJSONValue] {
        let destination = fields["destination"]?.stringValue ?? ""
        let destinationID = fields["destination_id"]?.stringValue
        guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || destinationID != nil else {
            return ["status": .string("error"), "error": .string("invalid_arguments")]
        }
        let request = RouteRequest(destination: destination, destinationID: destinationID,
                                   origin: fields["origin"]?.stringValue,
                                   mode: fields["mode"]?.stringValue ?? "walk")
        guard let outcome = await planRoute(request, routeFix: routeFix) else {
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
    private func planRoute(_ request: RouteRequest,
                           routeFix: @MainActor () -> CompanionNearbySearch.Fix?) async -> RouteOutcome? {
        let originName = request.origin?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let origin: (name: String, coordinate: Coordinate)
        if originName.isEmpty {
            guard let fix = routeFix(), fix.isFresh() else { return nil }
            let accuracyLimit: Double = request.mode == "walk" ? 1_000 : 5_000
            if fix.isApproximate, let accuracy = fix.horizontalAccuracy, accuracy > accuracyLimit { return nil }
            origin = ("当前位置", Coordinate(latitude: fix.latitude, longitude: fix.longitude))
        } else {
            // A named origin must resolve on its own. A failed lookup cannot
            // turn a public route into a route from the traveler's position.
            guard let named = await resolvePlace(id: nil, name: originName) else { return nil }
            origin = named
        }
        guard !Task.isCancelled,
              let destination = await resolvePlace(id: request.destinationID, name: request.destination,
                                                   near: origin.coordinate),
              !Task.isCancelled, !originName.isEmpty || routeFix() != nil else { return nil }
        let transport = Self.transport(for: request.mode)
        guard let route = try? await Self.directions(from: origin.coordinate.clCoordinate,
                                                     to: destination.coordinate.clCoordinate,
                                                     transport: transport) else { return nil }
        guard !Task.isCancelled, !originName.isEmpty || routeFix() != nil else { return nil }
        let mode = request.mode
        return RouteOutcome(distanceM: route.distance, durationS: route.expectedTravelTime,
                            legs: [RouteLeg(from: origin.name, to: destination.name,
                                            distanceM: route.distance, durationS: route.expectedTravelTime,
                                            mode: mode)])
    }

    private func resolvePlace(id: String?, name: String, near center: Coordinate? = nil) async -> (name: String, coordinate: Coordinate)? {
        if let id, let resolved = placeCoordinate(id) { return resolved }
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let center {
            request.region = MKCoordinateRegion(center: center.clCoordinate, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        }
        let search = MKLocalSearch(request: request)
        let cancelSearch: @MainActor @Sendable () -> Void = { search.cancel() }
        let items: [MKMapItem]
        do {
            items = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await search.start().mapItems
            } onCancel: {
                Task { @MainActor in cancelSearch() }
            }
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
        let cancelDirections: @MainActor @Sendable () -> Void = { directions.cancel() }
        let response = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await directions.calculate()
        } onCancel: {
            Task { @MainActor in cancelDirections() }
        }
        guard let route = response.routes.first else { throw CocoaError(.fileReadCorruptFile) }
        return route
    }
}
