@preconcurrency import MapKit

@MainActor
enum CompanionCurrentLocationRoute {
    static let tool = AIService.AgentTool(
        name: "plan_route_from_current_location",
        description: "Calculate a walking or driving route from the traveler’s authorized foreground location in the exact stop order given. Provide place IDs returned by this turn's search, or distinct destination names or addresses. Omit coordinates. Returns verified route estimates or destination choices when the name is ambiguous.",
        parametersJSON: #"""
        {"type":"object","additionalProperties":false,"required":["stops","mode"],"properties":{
          "stops":{"type":"array","minItems":1,"maxItems":3,"items":{"type":"string","maxLength":160}},
          "mode":{"type":"string","enum":["walk","drive"]}
        }}
        """#
    )

    struct Input {
        enum Mode: String { case walk, drive }
        struct VerifiedStop {
            let name: String
            let coordinate: CLLocationCoordinate2D
        }
        let stops: [String]
        let mode: Mode
        var nearbyStops: [String: VerifiedStop] = [:]

        init?(_ argumentsJSON: String) {
            guard let fields = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any],
                  Set(fields.keys) == ["stops", "mode"],
                  let rawStops = fields["stops"] as? [String], (1...3).contains(rawStops.count),
                  let rawMode = fields["mode"] as? String, let mode = Mode(rawValue: rawMode) else { return nil }
            let stops = rawStops.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard stops.allSatisfy({ !$0.isEmpty && $0.count <= 160 }) else { return nil }
            self.stops = stops
            self.mode = mode
        }

        init(verifiedStopID: String, stop: VerifiedStop, mode: Mode) {
            stops = [verifiedStopID]
            self.mode = mode
            nearbyStops = [verifiedStopID: stop]
        }
    }

    struct Receipt: Codable, Sendable {
        enum Status: String, Codable, Sendable {
            case ok, invalidRequest, locationTooCoarse, destinationAmbiguous, destinationUnavailable, routeUnavailable
        }
        struct Leg: Codable, Sendable {
            let destination: String
            let meters: Int
            let seconds: Int
        }
        let status: Status
        var provider = "Apple Maps"
        var originApproximate: Bool? = nil
        var mode: String? = nil
        var unresolvedStop: String? = nil
        var choices: [String]? = nil
        var legs: [Leg]? = nil
    }

    static func calculate(_ fix: CompanionNearbySearch.Fix, _ input: Input,
                          isCurrent: @escaping @MainActor () -> Bool) async throws -> Receipt {
        try checkCurrent(isCurrent)
        let accuracyLimit: Double = input.mode == .walk ? 1_000 : 5_000
        if fix.isApproximate, let accuracy = fix.horizontalAccuracy, accuracy > accuracyLimit {
            return .init(status: .locationTooCoarse, originApproximate: true)
        }
        let origin = CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude)
        let space = MapKitCoordinateSpace.shared
        do { try await space.prepare(near: origin) }
        catch {
            try checkCurrent(isCurrent)
            return .init(status: .routeUnavailable)
        }
        try checkCurrent(isCurrent)
        guard let start = space.searchCoordinate(origin) else { return .init(status: .routeUnavailable) }
        var from = MKMapItem(placemark: MKPlacemark(coordinate: start))
        var legs: [Receipt.Leg] = []

        for stop in input.stops {
            let destination: MKMapItem
            do {
                if let verified = input.nearbyStops[stop] {
                    try await space.prepare(near: verified.coordinate)
                    try checkCurrent(isCurrent)
                    guard let coordinate = space.searchCoordinate(verified.coordinate) else {
                        return .init(status: .destinationUnavailable, unresolvedStop: verified.name)
                    }
                    destination = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
                    destination.name = verified.name
                } else {
                    let candidates = try await search(for: stop, near: from.placemark.coordinate)
                    try checkCurrent(isCurrent)
                    guard let candidate = candidates.first else {
                        return .init(status: .destinationUnavailable, unresolvedStop: stop)
                    }
                    guard candidates.count == 1 else {
                        return .init(status: .destinationAmbiguous, unresolvedStop: stop, choices: candidates.prefix(3).map {
                            [$0.name, $0.placemark.thoroughfare, $0.placemark.locality].compactMap { $0 }.joined(separator: ", ")
                        })
                    }
                    destination = candidate
                }
            } catch {
                try checkCurrent(isCurrent)
                return .init(status: .destinationUnavailable, unresolvedStop: stop)
            }
            try checkCurrent(isCurrent)
            let request = MKDirections.Request()
            request.source = from
            request.destination = destination
            request.transportType = input.mode == .walk ? .walking : .automobile
            let directions = MKDirections(request: request)
            let response: MKDirections.Response
            do {
                response = try await withTaskCancellationHandler { try await directions.calculate() }
                    onCancel: { Task { @MainActor in directions.cancel() } }
            } catch {
                try checkCurrent(isCurrent)
                return .init(status: .routeUnavailable, unresolvedStop: stop)
            }
            try checkCurrent(isCurrent)
            guard let route = response.routes.first,
                  route.distance.isFinite, (0...50_000_000).contains(route.distance),
                  route.expectedTravelTime.isFinite, (0...10_000_000).contains(route.expectedTravelTime) else {
                return .init(status: .routeUnavailable, unresolvedStop: stop)
            }
            legs.append(.init(destination: destination.name ?? stop, meters: Int(route.distance.rounded()),
                              seconds: Int(route.expectedTravelTime.rounded())))
            from = destination
        }
        return .init(status: .ok, originApproximate: fix.isApproximate, mode: input.mode.rawValue, legs: legs)
    }

    private static func search(for stop: String, near coordinate: CLLocationCoordinate2D) async throws -> [MKMapItem] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = stop
        request.resultTypes = [.pointOfInterest, .address]
        request.region = .init(center: coordinate, latitudinalMeters: 35_000, longitudinalMeters: 35_000)
        let search = MKLocalSearch(request: request)
        let matches = try await withTaskCancellationHandler { try await search.start().mapItems }
            onCancel: { Task { @MainActor in search.cancel() } }
        let exact = matches.filter { $0.name?.compare(stop, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame }
        return exact.isEmpty ? matches : exact
    }

    private static func checkCurrent(_ isCurrent: @MainActor () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }
}

extension CompanionNearbyCardState {
    mutating func completeRoute(_ receipt: CompanionCurrentLocationRoute.Receipt) {
        guard receipt.status == .ok, receipt.legs?.count == 1, let leg = receipt.legs?.first,
              selection != nil, leg.meters >= 0, leg.seconds >= 0 else {
            route = nil
            phase = receipt.status == .locationTooCoarse ? .needsAccuracy : .routeUnavailable
            return
        }
        route = .init(meters: leg.meters, seconds: leg.seconds, mode: receipt.mode ?? preferredMode,
                      approximate: receipt.originApproximate == true)
        replacesRouteText = true
        phase = .ready
    }
}
