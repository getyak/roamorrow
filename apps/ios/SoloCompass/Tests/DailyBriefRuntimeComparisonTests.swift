import XCTest
@testable import SoloCompass

/// The X03 paired runtime comparison measured the device's own model rounds:
/// how many model calls a scenario needed, which device tools were dispatched,
/// how often the place provider and the walking-time provider ran, and what
/// the tool receipt contained.
///
/// The Companion agent loop now runs on the backend. The device owns no model
/// round, no tool dispatch and no place-provider call, so the paired runtime
/// comparison has no device side left to measure. The scenarios themselves stay
/// in `Tests/fixtures/x03-scenarios.json` for the backend harness.
@MainActor
final class DailyBriefRuntimeComparisonTests: XCTestCase {
}
