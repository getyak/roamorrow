import Foundation
import UIKit
import UserNotifications

/// US-021: APNs remote-push registration + device-token upload.
///
/// Solo Compass uses **local** notifications for geofence check-ins
/// (`NotificationService`), but friend-graph features (friend requests,
/// meetup invites, route joins) need server-pushed notifications even when
/// the app is closed. That requires registering with APNs and persisting the
/// device token server-side so an Edge Function can target the device.
///
/// Lifecycle:
///   1. `requestAuthorizationAndRegister()` — asks for push permission at an
///      appropriate (non-cold-start) moment, then calls
///      `registerForRemoteNotifications()` when granted.
///   2. The system calls back into the `AppDelegate`, which forwards the raw
///      `Data` token to `handle(deviceToken:)`.
///   3. We hex-encode the token and **upsert** it into `device_push_tokens`
///      keyed by device id — so re-registration (token rotation) overwrites
///      the stale row rather than creating duplicates.
///   4. `invalidate()` removes the local row when APNs reports the token is no
///      longer valid (`didFailToRegister` / feedback), so we stop targeting it.
///
/// Social registration uses `FeatureFlags.backendSync`. Daily Brief uses the
/// separately verified email account and explicit per-install opt-in.
@MainActor
@Observable
public final class PushTokenService {
    public static let shared = PushTokenService()

    /// The most recently registered APNs token, hex-encoded. `nil` until the
    /// system delivers one. Surfaced for diagnostics / tests.
    public private(set) var currentToken: String?

    /// Whether the user granted push authorization in this process.
    public private(set) var isRegistered: Bool = false

    enum DailyBriefDelivery: Equatable {
        case off, waitingForDevice, ready, denied, unavailable
        // The server's own answer to whether an alert can reach this account.
        case noDevice, leaseExpired, senderUnavailable
    }

    private(set) var dailyBriefDelivery: DailyBriefDelivery = .off
    @ObservationIgnored private var dailyBriefUpload: Task<Void, Never>?
    @ObservationIgnored private var dailyBriefUploadID: UUID?
    private static let dailyBriefOwnerKey = "dailyBrief.notificationOwner"

    private let client: any SupabaseClientProtocol
    private let center: UNUserNotificationCenter

    /// PostgREST table the token rows live in. Primary key is `device_id`
    /// so upserts (merge-duplicates) rotate the token in place.
    private static let tokenTable = "device_push_tokens"

    private convenience init() {
        self.init(client: SupabaseClient.shared, center: .current())
    }

    /// Dependency-injected initialiser for unit tests.
    init(client: any SupabaseClientProtocol, center: UNUserNotificationCenter) {
        self.client = client
        self.center = center
    }

    // Separate installation consent. A Daily Brief token never opts into checks.
    private static let checkOwnerKey = "companionCheck.notificationOwner"
    private(set) var checkDelivery: DailyBriefDelivery = .off
    /// What the server last reported about this account's alert path.
    private(set) var serverCheckDelivery: CheckDeliveryState?
    @ObservationIgnored private var checkUpload: Task<Void, Never>?
    var checkNotificationsEnabled: Bool {
        guard let user = EmailAccountService.shared.identity?.userID else { return false }
        return UserDefaults.standard.string(forKey: Self.checkOwnerKey) == user
    }

    func setCheckNotifications(_ enabled: Bool) async {
        guard let user = EmailAccountService.shared.identity?.userID else { return }
        if enabled {
            UserDefaults.standard.set(user, forKey: Self.checkOwnerKey)
            checkDelivery = .waitingForDevice
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            guard checkNotificationsEnabled else { return }
            await registerIfAuthorized()
        } else {
            UserDefaults.standard.removeObject(forKey: Self.checkOwnerKey)
            checkDelivery = .off
            serverCheckDelivery = nil
            await revokeCheckDevice(user)
        }
    }

    private func revokeCheckDevice(_ owner: String) async {
        await checkUpload?.value
        guard EmailAccountService.shared.identity?.userID == owner,
              let id = UUID(uuidString: DeviceIdentityService.shared.deviceID) else { return }
        do { try await DailyBriefClient().setCheckDevice(id: id, token: "", environment: "", enabled: false) }
        catch { checkDelivery = .unavailable }
    }

    func disableChecksForSignOut(accessToken: String, userID: String, origin: URL?) async {
        serverCheckDelivery = nil
        guard UserDefaults.standard.string(forKey: Self.checkOwnerKey) == userID else { return }
        UserDefaults.standard.removeObject(forKey: Self.checkOwnerKey)
        checkDelivery = .off
        await checkUpload?.value
        guard let origin, !checkNotificationsEnabled,
              let id = UUID(uuidString: DeviceIdentityService.shared.deviceID) else { return }
        try? await DailyBriefClient(baseURL: origin, fixed: true).setCheckDevice(
            id: id, token: "", environment: "", enabled: false, departingToken: accessToken)
    }

    private func uploadCheckToken(_ token: String) async {
        guard checkNotificationsEnabled, let id = UUID(uuidString: DeviceIdentityService.shared.deviceID) else { return }
        let generation = EmailAccountService.shared.identityGeneration
        let previous = checkUpload
        let upload = Task { [weak self] in
            await previous?.value
            guard let self, await self.center.notificationSettings().authorizationStatus == .authorized,
                  self.checkNotificationsEnabled, generation == EmailAccountService.shared.identityGeneration else { return }
            do {
                try await DailyBriefClient().setCheckDevice(id: id, token: token, environment: Self.dailyBriefPushEnvironment, enabled: true)
                if self.checkNotificationsEnabled { self.checkDelivery = .ready }
                // An upload that succeeded is not proof that alerts can reach
                // this account: ask the server what it actually holds.
                await self.refreshCheckDelivery()
            } catch {
                if self.checkNotificationsEnabled && generation == EmailAccountService.shared.identityGeneration {
                    self.checkDelivery = .unavailable
                }
            }
        }
        checkUpload = upload
        await upload.value
    }

    // MARK: - Registration

    /// Request push authorization, then register for remote notifications when
    /// granted. Call this from a **non-cold-start** moment (e.g. when the user
    /// first opens a social surface) so the system prompt has context.
    ///
    /// Safe to call repeatedly — if already authorized it re-registers, which
    /// refreshes a possibly-rotated token.
    public func requestAuthorizationAndRegister() async {
        let granted: Bool
        do {
            granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            isRegistered = false
            return
        }
        isRegistered = granted
        guard granted else { return }
        registerForRemoteNotifications()
    }

    /// Re-register for remote notifications when authorization already exists
    /// (e.g. on a warm launch). No prompt is shown if the user previously
    /// granted permission. Does nothing when push is not authorized.
    public func registerIfAuthorized() async {
        let status = await center.notificationSettings().authorizationStatus
        isRegistered = status == .authorized
        if checkNotificationsEnabled, !isRegistered, let user = EmailAccountService.shared.identity?.userID {
            checkDelivery = .denied
            await revokeCheckDevice(user)
        }
        if let owner = dailyBriefOptedInOwner {
            guard await reconcileDailyBriefAuthorization(status, owner: owner, revoke: removeDailyBriefDevice),
                  dailyBriefOptedInOwner == owner else { return }
        }
        guard isRegistered else { return }
        registerForRemoteNotifications()
    }

    /// Ask the server whether an alert can reach this account, and fold the
    /// answer into the state the UI shows. A failed question is not an answer.
    func refreshCheckDelivery() async {
        guard checkNotificationsEnabled, EmailAccountService.shared.identity != nil else { return }
        let generation = EmailAccountService.shared.identityGeneration
        do {
            let state = try await DailyBriefClient().checkDelivery()
            guard generation == EmailAccountService.shared.identityGeneration, checkNotificationsEnabled else { return }
            serverCheckDelivery = state
            // A revoked OS permission outranks anything the server says.
            guard checkDelivery != .denied else { return }
            switch state.state {
            case "ready": checkDelivery = .ready
            case "no_device": checkDelivery = .noDevice
            case "lease_expired": checkDelivery = .leaseExpired
            case "sender_unavailable": checkDelivery = .senderUnavailable
            default: break
            }
        } catch { }
    }

    /// Register again so the 48 hour lease starts over. This is the recovery
    /// action for a lapsed or missing registration.
    func renewCheckDelivery() async {
        guard checkNotificationsEnabled else { return }
        checkDelivery = .waitingForDevice
        await registerIfAuthorized()
        if let token = currentToken { await uploadCheckToken(token) }
        await refreshCheckDelivery()
    }

    /// Refresh the OS setting and renew the server lease through a fresh APNs callback.
    func refreshDailyBriefRegistration() async {
        guard dailyBriefOptedInOwner != nil || checkNotificationsEnabled else { return }
        await registerIfAuthorized()
    }

    func reconcileDailyBriefAuthorization(_ status: UNAuthorizationStatus, owner: String,
                                          revoke: (String) async -> Void) async -> Bool {
        guard status == .authorized else {
            dailyBriefDelivery = .denied
            await revoke(owner)
            return false
        }
        dailyBriefDelivery = .waitingForDevice
        return true
    }

    /// Triggers the APNs handshake. The OS responds asynchronously via the
    /// `AppDelegate` callbacks below. Must run on the main thread (UIKit rule).
    public func registerForRemoteNotifications() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    // MARK: - AppDelegate callbacks

    /// Called from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    /// Hex-encodes the raw token and upserts it server-side. Token rotation is
    /// handled implicitly: a new token for the same device overwrites the row.
    public func handle(deviceToken: Data) async {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        currentToken = hex
        await uploadCheckToken(hex)
        await uploadDailyBriefToken(hex)
        await uploadToken(hex)
    }

    /// Called from `application(_:didFailToRegisterForRemoteNotificationsWithError:)`.
    /// Registration failed (no entitlement, no network, simulator) — clear local
    /// state. We deliberately do NOT delete the server row here, because a
    /// transient failure shouldn't drop a still-valid token.
    public func handleRegistrationFailure(_ error: Error) {
        isRegistered = false
        if checkNotificationsEnabled { checkDelivery = .unavailable }
        if dailyBriefOptedInOwner != nil { dailyBriefDelivery = .unavailable }
    }

    // MARK: - Daily Brief delivery

    func enableDailyBriefNotifications() async {
        guard let owner = EmailAccountService.shared.identity?.userID else { return }
        UserDefaults.standard.set(owner, forKey: Self.dailyBriefOwnerKey)
        dailyBriefDelivery = .waitingForDevice
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true
        guard dailyBriefOptedInOwner == owner else { return }
        guard granted else {
            dailyBriefDelivery = .denied
            await removeDailyBriefDevice(owner)
            return
        }
        registerForRemoteNotifications()
    }

    func disableDailyBriefForSignOut(accessToken: String, userID: String, origin: URL? = nil) async {
        guard UserDefaults.standard.string(forKey: Self.dailyBriefOwnerKey) == userID else { return }
        UserDefaults.standard.removeObject(forKey: Self.dailyBriefOwnerKey)
        let currentOwnerID = EmailAccountService.shared.identity?.userID
        if currentOwnerID == nil || currentOwnerID == userID { dailyBriefDelivery = .off }
        await dailyBriefUpload?.value
        guard dailyBriefOptedInOwner != userID,
              let id = UUID(uuidString: DeviceIdentityService.shared.deviceID) else { return }
        guard let origin else { return }
        try? await DailyBriefClient(baseURL: origin, fixed: true).revokeDeviceAfterSignOut(id: id, accessToken: accessToken)
    }

    private var dailyBriefOptedInOwner: String? {
        guard let userID = EmailAccountService.shared.identity?.userID,
              UserDefaults.standard.string(forKey: Self.dailyBriefOwnerKey) == userID else { return nil }
        return userID
    }

    private func uploadDailyBriefToken(_ token: String) async {
        guard let owner = dailyBriefOptedInOwner,
              let id = UUID(uuidString: DeviceIdentityService.shared.deviceID) else { return }
        let previous = dailyBriefUpload
        let uploadID = UUID()
        let upload = Task {
            await previous?.value
            guard dailyBriefOptedInOwner == owner else { return }
            let settings = await center.notificationSettings()
            guard dailyBriefOptedInOwner == owner, settings.authorizationStatus == .authorized else { return }
            do {
                try await DailyBriefClient().setDevice(id: id, token: token,
                    environment: Self.dailyBriefPushEnvironment, enabled: true)
                if dailyBriefOptedInOwner == owner { dailyBriefDelivery = .ready }
            } catch {
                if dailyBriefOptedInOwner == owner { dailyBriefDelivery = .unavailable }
            }
        }
        dailyBriefUploadID = uploadID
        dailyBriefUpload = upload
        await upload.value
        if dailyBriefUploadID == uploadID {
            dailyBriefUpload = nil
            dailyBriefUploadID = nil
        }
    }

    private func removeDailyBriefDevice(_ owner: String) async {
        await dailyBriefUpload?.value
        guard EmailAccountService.shared.identity?.userID == owner,
              let id = UUID(uuidString: DeviceIdentityService.shared.deviceID) else { return }
        try? await DailyBriefClient().setDevice(id: id, token: "", environment: "", enabled: false)
    }

    static var dailyBriefPushEnvironment: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "RoamorrowPushEnvironment") as? String,
           ["development", "production"].contains(value) { return value }
        #if DEBUG
        return "development"
        #else
        return "production"
        #endif
    }

    // MARK: - Token persistence

    /// Upsert the device token into `device_push_tokens`. Keyed by `device_id`
    /// with `resolution=merge-duplicates` (SupabaseClient.post default) so a
    /// rotated token replaces the stale one instead of inserting a duplicate.
    private func uploadToken(_ token: String) async {
        guard FeatureFlags.backendSync else { return }
        guard let userId = client.currentSession?.userId else { return }

        let payload: [String: Any] = [
            "device_id": DeviceIdentityService.shared.deviceID,
            "user_id": userId,
            "token": token,
            "platform": "ios",
            "updated_at": ISO8601DateFormatter().string(from: Date()),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        _ = await client.post(table: Self.tokenTable, body: body)
    }

    /// US-021: token invalidation. Remove the device's row from
    /// `device_push_tokens` when APNs feedback reports the token is stale, or
    /// when the user signs out. After this the device is no longer targeted.
    public func invalidate() async {
        currentToken = nil
        isRegistered = false
        guard FeatureFlags.backendSync else { return }
        _ = await client.delete(table: Self.tokenTable, id: DeviceIdentityService.shared.deviceID)
    }
}
