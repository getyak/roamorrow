import MapKit
import Observation
import SwiftUI

@MainActor @Observable
final class CompanionMapLocation {
    private(set) var fix: LocationService.ForegroundFix?
    private(set) var quality: LocationService.ForegroundFix.Quality?

    func update(_ fix: LocationService.ForegroundFix?) {
        if self.fix != fix { self.fix = fix }
        if quality != fix?.quality { quality = fix?.quality }
    }
}

/// Keep sample tracking and expiry inside a leaf. The map can read the fix,
/// while the status label only needs changes in availability or precision.
struct CompanionMapLocationFeed: View {
    let service: LocationService
    let display: CompanionMapLocation
    let showsLocation: Bool
    let awaitsLocation: Bool
    let calibrationCoordinates: [CLLocationCoordinate2D]?
    let coordinateSpace: MapKitCoordinateSpace
    let onLocationChange: () -> Void
    @State private var clock = Date.distantPast

    var body: some View {
        let fix = showsLocation ? service.foregroundFix(now: max(Date(), clock)) : nil
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: fix, initial: true) { _, fix in display.update(fix) }
            .onChange(of: awaitsLocation ? service.latestForegroundSample : nil) { _, _ in
                if awaitsLocation { onLocationChange() }
            }
            .onChange(of: awaitsLocation ? service.accuracyAuthorization : nil) { _, _ in
                if awaitsLocation { onLocationChange() }
            }
            .task(id: fix?.expiresAt) {
                guard let deadline = fix?.expiresAt else { return }
                do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                catch { return }
                clock = deadline
            }
            .task(id: calibrationTargets(for: fix)) {
                await MapCalibrationTarget.refresh(calibrationTargets(for: fix), using: coordinateSpace)
            }
    }

    private func calibrationTargets(for fix: LocationService.ForegroundFix?) -> [MapCalibrationTarget] {
        guard let calibrationCoordinates else { return [] }
        return MapCalibrationTarget.targets(for: calibrationCoordinates + [fix?.location.coordinate].compactMap { $0 })
    }
}

struct CompanionMapUserLocation: MapContent {
    let isVisible: Bool
    let fix: LocationService.ForegroundFix?
    let coordinateSpace: MapKitCoordinateSpace

    var body: some MapContent {
        if isVisible {
            if let fix, let coordinate = coordinateSpace.mapCoordinate(fix.location.coordinate) {
                MapCircle(center: coordinate, radius: fix.location.horizontalAccuracy)
                    .foregroundStyle(Color.blue.opacity(0.12))
                    .stroke(Color.blue.opacity(0.35), lineWidth: 1)
                if fix.quality == .reliable {
                    Annotation("", coordinate: coordinate, anchor: .center) {
                        Circle().fill(.blue)
                            .overlay { Circle().strokeBorder(.white, lineWidth: 2.5) }
                            .frame(width: 16, height: 16)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(companionText("companion.nearby.currentPosition", "当前位置"))
                            .accessibilityIdentifier("companion.map.currentPosition")
                            .allowsHitTesting(false)
                    }
                }
            } else if !ProcessInfo.processInfo.arguments.contains("-uiTestBypassLocationPrompt") {
                UserAnnotation()
            }
        }
    }
}

struct CompanionMapLocationStatus: View {
    let display: CompanionMapLocation
    let isFinding: Bool
    let timeoutKey: String?
    let viewportKey: String?

    private var messageKey: String? {
        if isFinding { return "companion.location.finding" }
        if display.quality == .approximate { return "companion.location.approximate" }
        if display.quality == nil, let timeoutKey { return timeoutKey }
        return viewportKey
    }

    var body: some View {
        if let messageKey {
            Text(NSLocalizedString(messageKey, comment: "Status of the location shown on the map"))
                .font(.caption)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .companionGlass(in: Capsule(), interactive: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("companion.map.locationStatus")
        }
    }
}
