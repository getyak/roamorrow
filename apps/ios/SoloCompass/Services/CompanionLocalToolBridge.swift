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
        var waypoints: [String] = []
        let origin: String?
        let mode: String
        var country: String?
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
        var failureStage: String?
    }

    typealias Stop = (name: String, coordinate: Coordinate)
    typealias Measurement = (distance: Double, expectedTravelTime: Double)
    var lookup: (@MainActor (String, Coordinate?) async -> Stop?)?
    var measure: @MainActor (Coordinate, Coordinate, MKDirectionsTransportType) async throws -> Measurement = { from, to, mode in
        let route = try await CompanionLocalToolBridge.directions(from: from.clCoordinate, to: to.clCoordinate, transport: mode)
        return (route.distance, route.expectedTravelTime)
    }

    /// A place identity the backend knows, resolved against the local data.
    var placeCoordinate: @MainActor (String) -> (name: String, coordinate: Coordinate)? = { _ in nil }
    /// Shows the place on the map and opens its detail.
    var placePresenter: @MainActor (String) async -> Bool = { _ in false }
    /// Saves the place to the user's favorites.
    var placeSaver: @MainActor (String) async -> Bool = { _ in false }

    func execute(_ pending: CompanionRun.PendingTool,
                 onPublicPlace: (OverpassService.POI) -> Void = { _ in },
                 routeFix: @MainActor () -> CompanionNearbySearch.Fix?) async -> [String: CompanionJSONValue] {
        switch pending.name {
        case "plan_route": return await routeResult(pending.fields, onPublicPlace: onPublicPlace, routeFix: routeFix)
        case "present_place": return await presentResult(pending.fields)
        case "save_place": return await saveResult(pending.fields)
        default: return ["status": .string("error"), "error": .string("unsupported_tool")]
        }
    }

    private func routeResult(_ fields: [String: CompanionJSONValue],
                             onPublicPlace: (OverpassService.POI) -> Void,
                             routeFix: @MainActor () -> CompanionNearbySearch.Fix?) async -> [String: CompanionJSONValue] {
        let destination = fields["destination"]?.stringValue ?? ""
        let destinationID = fields["destination_id"]?.stringValue
        guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || destinationID != nil else {
            return ["status": .string("error"), "error": .string("invalid_arguments")]
        }
        var waypoints: [String] = []
        if let raw = fields["waypoints"] {
            guard case .array(let values) = raw else { return ["status": .string("error")] }
            for value in values {
                guard let name = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty, name.count <= 200 else { return ["status": .string("error")] }
                waypoints.append(name)
            }
        }
        let request = RouteRequest(destination: destination, destinationID: destinationID, waypoints: waypoints,
                                   origin: fields["origin"]?.stringValue,
                                   mode: fields["mode"]?.stringValue ?? "walk",
                                   country: fields["country"]?.stringValue?.uppercased())
        guard ["walk", "drive", "transit"].contains(request.mode) else {
            return ["status": .string("error"), "error": .string("invalid_arguments")]
        }
        guard let outcome = await planRoute(request, onPublicPlace: onPublicPlace, routeFix: routeFix) else {
            return ["status": .string("error"), "error": .string("route_unavailable")]
        }
        let complete = outcome.legs.count == request.waypoints.count + 1
        var result: [String: CompanionJSONValue] = [
            "status": .string(complete ? "ok" : (outcome.legs.isEmpty ? "error" : "partial")),
            "mode": .string(request.mode),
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
        if complete {
            result["distance_m"] = .number(outcome.distanceM)
            result["duration_s"] = .number(outcome.durationS)
        } else {
            result["error"] = .string(outcome.legs.isEmpty ? "route_unavailable" : "route_leg_unavailable")
            result["first_unverified_leg"] = .number(Double(outcome.legs.count))
            if let stage = outcome.failureStage {
                result["failed_stage"] = .string(stage)
                result["failed_stop_index"] = .number(stage == "origin_lookup" ? 0 : Double(outcome.legs.count + 1))
            }
        }
        return result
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

    /// Resolves an ordered itinerary with MapKit. The device reports only the legs,
    /// times and distances MapKit verified.
    private func planRoute(_ request: RouteRequest,
                           onPublicPlace: (OverpassService.POI) -> Void,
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
            guard let named = await resolvePlace(id: nil, name: originName, country: request.country, onPublicPlace: onPublicPlace) else {
                guard !Task.isCancelled else { return nil }
                return RouteOutcome(distanceM: 0, durationS: 0, legs: [], failureStage: "origin_lookup")
            }
            origin = named
        }
        var previous = origin
        var legs: [RouteLeg] = []
        var failureStage: String?
        for (index, name) in (request.waypoints + [request.destination]).enumerated() {
            let id = index == request.waypoints.count ? request.destinationID : nil
            guard !Task.isCancelled, !originName.isEmpty || routeFix() != nil else { return nil }
            guard let next = await resolvePlace(id: id, name: name, near: previous.coordinate, country: request.country,
                                                onPublicPlace: onPublicPlace) else {
                guard !Task.isCancelled, !originName.isEmpty || routeFix() != nil else { return nil }
                failureStage = "stop_lookup"
                break
            }
            guard !Task.isCancelled, !originName.isEmpty || routeFix() != nil,
                  let route = try? await measure(previous.coordinate, next.coordinate, Self.transport(for: request.mode)),
                  route.distance.isFinite, route.expectedTravelTime.isFinite,
                  route.distance >= 0, route.expectedTravelTime >= 0 else {
                guard !Task.isCancelled, !originName.isEmpty || routeFix() != nil else { return nil }
                failureStage = "directions"
                break
            }
            guard !Task.isCancelled, !originName.isEmpty || routeFix() != nil else { return nil }
            legs.append(.init(from: previous.name, to: next.name, distanceM: route.distance,
                              durationS: route.expectedTravelTime, mode: request.mode))
            previous = next
        }
        return RouteOutcome(distanceM: legs.reduce(0) { $0 + $1.distanceM },
                            durationS: legs.reduce(0) { $0 + $1.durationS }, legs: legs, failureStage: failureStage)
    }

    private func resolvePlace(id: String?, name: String, near center: Coordinate? = nil,
                              country: String?, onPublicPlace: (OverpassService.POI) -> Void) async -> (name: String, coordinate: Coordinate)? {
        if let id, let resolved = placeCoordinate(id) { return resolved }
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        if let lookup { return await lookup(query, center) }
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
        // A regional search can return a namesake thousands of kilometres away.
        guard let item = items.first(where: { item in
            guard let country else { return true }
            return item.placemark.isoCountryCode?.uppercased() == country
        }) else { return nil }
        // Capture only a provider POI, never the traveler's fix or a residential address.
        if item.pointOfInterestCategory != nil, let poi = MapKitPOIService.poi(from: item) {
            onPublicPlace(poi)
        }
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
