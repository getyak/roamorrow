import SwiftUI
import Observation

// Only compile this file in the isolated QA scheme. Row, menus, gestures,
// photo/file/audio tiles, AudioSession and AudioMessage are production code.
// These boundaries avoid the main app, model providers and live map data.
@MainActor @Observable final class ExperienceService {
    func getExperience(id: String) -> FixtureExperience? {
        id == "fixture-experience" ? FixtureExperience(shortName: "Fixture bookshop") : nil
    }
}
struct FixtureExperience { let shortName: String }
enum CompanionHomeAgent {
    static func userFacingResponse(_ text: String) -> String { text }
}
struct TravelResearchCard: View {
    let reference: TravelResearchReference
    let onOpen: (TravelResearchReference) -> Void
    var body: some View { EmptyView() }
}
struct AgentToolCheckpoint: Codable, Sendable {}
struct AgentToolBatch: Codable, Sendable {}

// The injected recognition closure exercises AudioMessage's lifecycle but does
// not contact Speech or claim recognition success. Production media UI remains.
@MainActor @Observable final class FixtureTranscriptionMetrics {
    static let shared = FixtureTranscriptionMetrics()
    var calls = 0
    static func failRecognition(_ attachment: CompanionMediaAttachment) async throws -> String {
        shared.calls += 1
        throw URLError(.cannotConnectToHost)
    }
}
