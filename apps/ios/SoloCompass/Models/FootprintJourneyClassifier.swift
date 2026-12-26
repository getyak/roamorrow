import Foundation

/// Classifies the current stage using the fixes already collected by the active walk.
struct FootprintJourneyClassifier {
    struct Sample {
        let at: Date
        let latitude: Double
        let longitude: Double
        let accuracy: Double
        let speed: Double?
        let altitude: Double?
        let verticalAccuracy: Double?
        let motion: Motion?
        let place: Place?

        var hasValidFix: Bool {
            at.timeIntervalSinceReferenceDate.isFinite &&
                (-90...90).contains(latitude) && (-180...180).contains(longitude) &&
                (0...35).contains(accuracy)
        }

        var reportedSpeed: Double? {
            guard let speed, speed.isFinite, speed >= 0 else { return nil }
            return speed
        }

        var accurateAltitude: Double? {
            guard let altitude, altitude.isFinite,
                  let verticalAccuracy, (0...45).contains(verticalAccuracy) else { return nil }
            return altitude
        }

        func distance(to other: Sample) -> Double {
            let radians = Double.pi / 180
            let deltaLatitude = (other.latitude - latitude) * radians
            let deltaLongitude = (other.longitude - longitude) * radians
            let latitudeTerm = sin(deltaLatitude / 2)
            let longitudeTerm = sin(deltaLongitude / 2)
            let a = latitudeTerm * latitudeTerm + cos(latitude * radians) * cos(other.latitude * radians)
                * longitudeTerm * longitudeTerm
            return 12_742_000 * asin(sqrt(min(1, max(0, a))))
        }

        func combinedAccuracy(with other: Sample) -> Double {
            hypot(accuracy, other.accuracy)
        }
    }

    enum Motion {
        case stationary, walking, running, cycling, automotive

        var indicatesMovement: Bool { self != .stationary }

        var shadowName: String {
            switch self {
            case .stationary: "stationary"
            case .walking: "walking"
            case .running: "running"
            case .cycling: "cycling"
            case .automotive: "automotive"
            }
        }
    }

    /// Context supplied for the current fix by the recorder's known place coverage.
    enum Place {
        case cafe, park, water, airport
    }

    struct State: Codable, Equatable {
        let stage: FootprintWalkActivityStage
        let startedAt: Date
    }

    private struct Evidence {
        let stage: FootprintWalkActivityStage
        let first: Sample
        var count = 1

        func confirms(at sample: Sample) -> Bool {
            let minimum: (count: Int, seconds: TimeInterval, distance: Double)
            switch stage {
            case .unknown: return false
            case .walking: minimum = (2, 12, 7)
            case .stroll: minimum = (3, 36, 10)
            case .park: minimum = (3, 28, 9)
            case .stop: minimum = (3, 60, 0)
            case .cafe: minimum = (3, 90, 0)
            case .transit: minimum = (3, 20, 20)
            case .boat: minimum = (3, 60, 60)
            case .flight: minimum = (3, 45, 0)
            case .running: minimum = (2, 15, 20)
            case .hiking: minimum = (2, 20, 12)
            case .cycling: minimum = (2, 20, 30)
            }
            guard count >= minimum.count,
                  sample.at.timeIntervalSince(first.at) >= minimum.seconds else { return false }
            return minimum.distance == 0 ||
                first.distance(to: sample) >= max(minimum.distance, first.combinedAccuracy(with: sample))
        }
    }

    private struct Interval {
        let previous: Sample
        let current: Sample
        let seconds: TimeInterval
        let distance: Double
        let uncertainty: Double

        init(previous: Sample, current: Sample) {
            self.previous = previous
            self.current = current
            seconds = current.at.timeIntervalSince(previous.at)
            distance = previous.distance(to: current)
            uncertainty = previous.combinedAccuracy(with: current)
        }

        var positionSpeed: Double { distance / seconds }
        var minimumPositionSpeed: Double { max(0, distance - uncertainty) / seconds }

        var groundSpeed: Double? {
            if let speed = current.reportedSpeed {
                // GPS displacement and the instantaneous speed can differ during acceleration.
                // A disagreement beyond both error and that allowance cannot confirm movement.
                guard abs(speed - positionSpeed) <= max(2, speed / 2) + uncertainty / seconds else { return nil }
                return speed
            }
            return distance >= max(7, uncertainty) ? positionSpeed : nil
        }

        var supportsFlight: Bool {
            // Airport proximity or speed alone also occurs on the ground. Require
            // independent horizontal displacement and accurate airborne-height evidence.
            guard (140...330).contains(minimumPositionSpeed),
                  current.reportedSpeed.map({ (125...345).contains($0) }) ?? true,
                  let startAltitude = previous.accurateAltitude,
                  let endAltitude = current.accurateAltitude else { return false }
            if min(startAltitude, endAltitude) >= 3_000 { return true }
            let climb = endAltitude - startAltitude
            return startAltitude >= 800 && endAltitude >= 1_200 && climb >= 150 && climb / seconds >= 5
        }

        var supportsBoat: Bool {
            // Repeated fixes inside known water, sustained displacement and no positive
            // foot/wheeled motion signal protect against shore and bridge approaches.
            previous.place == .water && current.place == .water &&
                previous.accuracy <= 20 && current.accuracy <= 20 &&
                previous.motion?.indicatesMovement != true && current.motion?.indicatesMovement != true &&
                minimumPositionSpeed >= 1.2 && positionSpeed <= 25 &&
                (current.reportedSpeed.map { (1...25).contains($0) } ?? true)
        }
    }

    private var state: State?
    private var lastSample: Sample?
    private var stationaryAnchor: Sample?
    private var climbAnchor: Sample?
    private var evidence: Evidence?
    private var requiresReconfirmation: Bool
    /// Whether the latest fix supports publishing or extending the returned stage.
    private(set) var lastObservationSupportsState = false

    init(restoring state: State? = nil) {
        self.state = state
        requiresReconfirmation = state.map { $0.stage != .unknown } ?? false
    }

    mutating func observe(_ sample: Sample) -> State? {
        lastObservationSupportsState = false
        guard sample.hasValidFix,
              state.map({ sample.at >= $0.startedAt }) ?? true,
              lastSample.map({ sample.at > $0.at }) ?? true else { return nil }

        let previous = lastSample
        lastSample = sample
        if state == nil {
            state = State(stage: .unknown, startedAt: sample.at)
        }

        if let previous, sample.at.timeIntervalSince(previous.at) <= 90 {
            let interval = Interval(previous: previous, current: sample)
            let stage = classify(interval)
            confirm(stage, at: sample)
        } else {
            // Suspension and loss of GPS do not count as time at a place or in transit.
            stationaryAnchor = nil
            climbAnchor = nil
            evidence = nil
            if previous != nil, state?.stage != .unknown {
                requiresReconfirmation = true
            }
            let stage = stationaryStage(for: sample)
            confirm(stage, at: sample)
        }
        return state
    }

    private mutating func classify(_ interval: Interval) -> FootprintWalkActivityStage? {
        if interval.supportsFlight {
            stationaryAnchor = nil
            climbAnchor = nil
            return .flight
        }
        if interval.supportsBoat {
            stationaryAnchor = nil
            climbAnchor = nil
            return .boat
        }
        let sample = interval.current
        if let stage = stationaryStage(for: sample) {
            climbAnchor = nil
            return stage
        }
        guard let speed = interval.groundSpeed, speed >= 0.35 else {
            climbAnchor = nil
            return nil
        }
        if sample.motion == .automotive || sample.motion == .cycling {
            climbAnchor = nil
            if sample.motion == .cycling {
                if speed > 9 { return .transit }
                return speed >= 1.5 ? .cycling : nil
            }
            return speed >= 2 ? .transit : nil
        }
        let fastestFootSpeed = sample.motion == .running ? 6.0 : 4.0
        if speed >= fastestFootSpeed {
            climbAnchor = nil
            return .transit
        }
        guard sample.motion != .stationary else {
            climbAnchor = nil
            return nil
        }
        if speed <= 2.4, confirmsClimb(interval) { return .hiking }
        if sample.motion == .running, speed >= 1.6 { return .running }
        if sample.place == .park && interval.previous.place == .park &&
            sample.accuracy <= 25 && interval.previous.accuracy <= 25 {
            return .park
        }
        let strollCeiling = state?.stage == .stroll ? 1.05 : 0.85
        return speed <= strollCeiling ? .stroll : .walking
    }

    /// Hiking needs a sustained, accurately measured ascent at foot pace. The
    /// anchor is the lowest recent walking fix; descending below it starts a
    /// fresh baseline so stairs or a lift cannot keep extending a climb.
    private mutating func confirmsClimb(_ interval: Interval) -> Bool {
        let current = interval.current
        guard interval.seconds <= 120,
              interval.previous.accurateAltitude != nil,
              let previousVertical = interval.previous.verticalAccuracy, previousVertical <= 25,
              let vertical = current.verticalAccuracy, vertical <= 25,
              let currentAltitude = current.accurateAltitude else {
            climbAnchor = nil
            return false
        }
        guard let anchor = climbAnchor, let anchorAltitude = anchor.accurateAltitude,
              current.at.timeIntervalSince(anchor.at) <= 900 else {
            climbAnchor = current
            return false
        }
        if currentAltitude < anchorAltitude - 6 {
            climbAnchor = current
            return false
        }
        let gain = currentAltitude - anchorAltitude
        let seconds = current.at.timeIntervalSince(anchor.at)
        return seconds >= 120 && gain >= 15 && gain / (seconds / 60) >= 2
    }

    private mutating func stationaryStage(for sample: Sample) -> FootprintWalkActivityStage? {
        guard sample.accuracy <= 25, sample.motion?.indicatesMovement != true,
              sample.reportedSpeed.map({ $0 < 0.35 }) ?? true else {
            stationaryAnchor = nil
            return nil
        }
        let anchor = stationaryAnchor ?? sample
        let radius = min(20, max(9, anchor.combinedAccuracy(with: sample)))
        guard anchor.distance(to: sample) <= radius else {
            // Compare with one fixed anchor so adjacent fixes cannot "walk" a dwell cluster.
            stationaryAnchor = sample
            return nil
        }
        stationaryAnchor = anchor
        return sample.place == .cafe && sample.accuracy <= 18 ? .cafe : .stop
    }

    private mutating func confirm(_ stage: FootprintWalkActivityStage?, at sample: Sample) {
        guard let stage else {
            evidence = nil
            return
        }
        if !requiresReconfirmation, stage == state?.stage {
            evidence = nil
            lastObservationSupportsState = true
            return
        }
        if evidence?.stage == stage {
            evidence?.count += 1
        } else {
            evidence = Evidence(stage: stage, first: sample)
        }
        guard let evidence, evidence.confirms(at: sample) else { return }
        state = State(stage: stage, startedAt: evidence.first.at)
        self.evidence = nil
        requiresReconfirmation = false
        lastObservationSupportsState = true
    }
}

/// One confirmed stage transition recorded for offline evaluation. It stores no
/// coordinates, place names or street addresses, only the classification inputs
/// needed to replay threshold changes against a traveler's own walk history.
struct FootprintStateShadowEntry: Codable, Equatable, Sendable {
    let at: Date
    let stage: FootprintWalkActivityStage
    let motion: String?
    let speedMetersPerSecond: Double?
    let horizontalAccuracyMeters: Double?
}

/// Bounded, device-local shadow log. It never drives UI or leaves the device.
struct FootprintStateShadowLog: Codable, Equatable, Sendable {
    static let capacity = 300
    private(set) var entries: [FootprintStateShadowEntry]

    init(entries: [FootprintStateShadowEntry] = []) {
        self.entries = Array(entries.suffix(Self.capacity))
    }

    mutating func record(_ entry: FootprintStateShadowEntry) {
        entries.append(entry)
        if entries.count > Self.capacity {
            entries.removeFirst(entries.count - Self.capacity)
        }
    }

    static func decode(_ data: Data?) -> FootprintStateShadowLog {
        guard let data, let log = try? JSONDecoder().decode(FootprintStateShadowLog.self, from: data) else {
            return FootprintStateShadowLog()
        }
        return log
    }

    func encoded() -> Data? {
        try? JSONEncoder().encode(self)
    }
}
