import XCTest
@testable import SoloCompass

/// Covers entitlement compatibility for existing internal testers.
@MainActor
final class SettingsAdminUnlockTest: XCTestCase {
    func testAllowListedEmailSetsAdminProEntitlement() {
        let service = SubscriptionService()
        // Seed a known non-Pro baseline so the assertion is meaningful even on
        // DEBUG builds that default to .pro via FF_DEBUG_FORCE_PRO.
        service._setEntitlementForTesting(.free)
        XCTAssertFalse(service.entitlement.isActive,
                       "Precondition: tester starts without Pro before the unlock")

        let adminEmail = SubscriptionService.adminEmails.first!
        let unlocked = service.unlockWithAdminEmail(adminEmail)

        XCTAssertTrue(unlocked, "An allow-listed email must report a successful unlock")
        XCTAssertEqual(service.entitlement, .pro,
                       "Admin unlock must flip the entitlement flag to .pro")
        XCTAssertTrue(service.entitlement.isActive,
                      "Unlocked tester must have an active (Pro) entitlement")
    }

    func testAdminUnlockIsCaseAndWhitespaceTolerant() {
        let service = SubscriptionService()
        service._setEntitlementForTesting(.free)

        let messyInput = "  \(SubscriptionService.adminEmails.first!.uppercased())  "
        let unlocked = service.unlockWithAdminEmail(messyInput)

        XCTAssertTrue(unlocked, "Unlock must tolerate surrounding whitespace and casing")
        XCTAssertEqual(service.entitlement, .pro)
    }

    func testNonAllowListedEmailDoesNotUnlock() {
        let service = SubscriptionService()
        service._setEntitlementForTesting(.free)

        let unlocked = service.unlockWithAdminEmail("stranger@example.com")

        XCTAssertFalse(unlocked, "A non-allow-listed email must not unlock Pro")
        XCTAssertEqual(service.entitlement, .free,
                       "A rejected unlock must leave the entitlement untouched")
        XCTAssertFalse(service.entitlement.isActive)
    }

    func testEmptyEmailDoesNotUnlock() {
        let service = SubscriptionService()
        service._setEntitlementForTesting(.free)

        let unlocked = service.unlockWithAdminEmail("")

        XCTAssertFalse(unlocked, "An empty email field must not unlock Pro")
        XCTAssertEqual(service.entitlement, .free)
    }
}
