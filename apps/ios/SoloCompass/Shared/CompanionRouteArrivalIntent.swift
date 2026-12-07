#if !targetEnvironment(macCatalyst)
import ActivityKit
import AppIntents
import Foundation

struct CompanionRouteArrivalIntent: LiveActivityIntent {
    static let title = LocalizedStringResource("companion.route.arrived", defaultValue: "Mark as arrived")
    static let isDiscoverable = false

    @Parameter(title: "Live Activity") var activityID: String
    @Parameter(title: "Stop") var stop: Int

    init() {}

    init(activityID: String, stop: Int) {
        self.activityID = activityID
        self.stop = stop
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !COMPANION_WIDGET_EXTENSION
        guard stop > 0,
              let activity = Activity<SoloCompassActivityAttributes>.activities.first(where: { $0.id == activityID }),
              activity.attributes.kind == .route, activity.activityState == .active else {
            return .result()
        }
        let state = activity.content.state
        guard state.currentStopIndex == stop, state.isCompanionWalk, let contextID = state.contextID else {
            return .result()
        }
        let route = CompanionRouteSession()
        if !(await route.arrived(expectedContextID: contextID, expectedStopIndex: stop - 1)),
           let message = route.errorMessage {
            throw SaveFailure(message: message)
        }
        #endif
        return .result()
    }

    private struct SaveFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
#endif
