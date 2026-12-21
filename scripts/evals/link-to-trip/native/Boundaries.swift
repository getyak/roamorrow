import Foundation
import Observation
import MapKit
@MainActor @Observable final class EmailAccountService {
 static let shared = EmailAccountService()
 struct Identity: Equatable { var userID: String }
 var identity: Identity?; var generation: UInt64 = 0; var identityGeneration: UInt64 = 0
 func accessToken() async throws -> String { "" }
}
enum AccountHTTP { static func transport() -> URLSession { .shared } }
enum Secrets {
 // The shared account resolves its origin for every request, including after refresh.
 static func resolvedHarnessBaseURL() -> URL? { URL(string: "https://travel-service-eval.invalid") }
}
@MainActor final class TravelerHarnessClient {
 enum Failure: Error { case unavailable, rejected }
 struct Profile { var ai_context_consent: Bool }
 static func validatedOrigin(_ raw: String) -> URL? { URL(string: raw) }
 func profile() async throws -> Profile { .init(ai_context_consent: false) }
}
enum VoiceAgentSession {
 enum Role: String { case system, user, assistant, tool }
 struct ToolCall { var id: String; var name: String; var argumentsJSON: String }
 struct Message { init(role: Role, content: String?, toolCalls: [ToolCall], toolCallId: String?, name: String?) {} }
}
@MainActor final class AIService {
 struct AgentTool { var name: String; var description: String; var parametersJSON: String }
 struct AgentResponse { var content: String?; var toolCalls: [VoiceAgentSession.ToolCall] }
 func sendAgentMessage(messages: [VoiceAgentSession.Message], tools: [AgentTool], maxOutputTokens: Int = 512,
                       isCurrent: (@MainActor @Sendable () async -> Bool)? = nil) async throws -> AgentResponse {
   try Task.checkCancellation()
   if let isCurrent, await !isCurrent() { throw CancellationError() }
   return .init(content: nil, toolCalls: [])
 }
}
struct TravelResearchReference: Codable, Equatable, Sendable { var taskID: UUID; var scopeRef: String }
struct CompanionHomeEntry {
 enum Role { case user, companion }
 struct Quote { var entryID: UUID }
 var id: UUID; var role: Role; var text: String; var researchReference: TravelResearchReference?; var quotedMessage: Quote?; var replyToID: UUID?
}
struct CompanionHomeSearchArea { var name: String; var longitude: Double; var latitude: Double }
enum CompanionHomeAgent { static func messageContent(_ entry: CompanionHomeEntry) -> String { entry.text } }
@MainActor final class WebSearchService {
 static let shared = WebSearchService()
 struct Page { var url: String; var title: String; var content: String }
 struct Outcome { var available: Bool; var results: [Page] }
 func searchOutcome(query: String) async -> Outcome { .init(available:false, results:[]) }
}
@MainActor final class MapKitCoordinateSpace {
 static let shared = MapKitCoordinateSpace()
 func prepare(near: CLLocationCoordinate2D, countryCode: String? = nil) async throws {}
 func searchCoordinate(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D? { coordinate }
 func mapCoordinate(_ coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D? { coordinate }
 func canonicalSearchCoordinate(_ coordinate: CLLocationCoordinate2D, countryCode: String? = nil) -> CLLocationCoordinate2D? { coordinate }
}
