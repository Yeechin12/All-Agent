import CoreLocation
import Foundation
import OpenClawKit

struct OpenClawCameraSnapResult: Encodable, Sendable {
    let format: String
    let base64: String
    let width: Int
    let height: Int
}

struct OpenClawCameraClipResult: Encodable, Sendable {
    let format: String
    let base64: String
    let durationMs: Int
    let hasAudio: Bool
}

struct OpenClawCameraDeviceInfo: Codable, Sendable {
    var id: String
    var name: String
    var position: String
    var deviceType: String
}

protocol CameraServicing: Sendable {
    func listDevices() async -> [OpenClawCameraDeviceInfo]
    func snap(
        params: OpenClawCameraSnapParams,
        defaultFacing: OpenClawCameraFacing) async throws -> OpenClawCameraSnapResult
    func clip(
        params: OpenClawCameraClipParams,
        defaultFacing: OpenClawCameraFacing) async throws -> OpenClawCameraClipResult
}

protocol ScreenRecordingServicing: Sendable {
    func record(
        screenIndex: Int?,
        durationMs: Int?,
        fps: Double?,
        includeAudio: Bool?,
        outPath: String?) async throws -> String
}

@MainActor
protocol LocationServicing: Sendable {
    func authorizationStatus() -> CLAuthorizationStatus
    func accuracyAuthorization() -> CLAccuracyAuthorization
    func authorizationSnapshot() -> LocationAuthorizationSnapshot
    func ensureAuthorization(
        mode: OpenClawLocationMode,
        isCurrent: @MainActor () -> Bool) async -> CLAuthorizationStatus
    func currentLocation(
        params: OpenClawLocationGetParams,
        desiredAccuracy: OpenClawLocationAccuracy,
        maxAgeMs: Int?,
        timeoutMs: Int?) async throws -> CLLocation
    func setBackgroundLocationUpdatesEnabled(_ enabled: Bool)
    func setAuthorizationChangeHandler(
        _ handler: @escaping @MainActor @Sendable (LocationAuthorizationSnapshot) -> Void)
    func startMonitoringSignificantLocationChanges(onUpdate: @escaping @Sendable (CLLocation) -> Void)
    func stopMonitoringSignificantLocationChanges()
}

@MainActor
protocol DeviceStatusServicing: Sendable {
    func status() async throws -> OpenClawDeviceStatusPayload
    func info() -> OpenClawDeviceInfoPayload
}

protocol PhotosServicing: Sendable {
    func latest(params: OpenClawPhotosLatestParams) async throws -> OpenClawPhotosLatestPayload
}

protocol ContactsServicing: Sendable {
    func search(params: OpenClawContactsSearchParams) async throws -> OpenClawContactsSearchPayload
    func add(params: OpenClawContactsAddParams) async throws -> OpenClawContactsAddPayload
}

protocol CalendarServicing: Sendable {
    func events(params: OpenClawCalendarEventsParams) async throws -> OpenClawCalendarEventsPayload
    func add(params: OpenClawCalendarAddParams) async throws -> OpenClawCalendarAddPayload
}

protocol RemindersServicing: Sendable {
    func list(params: OpenClawRemindersListParams) async throws -> OpenClawRemindersListPayload
    func add(params: OpenClawRemindersAddParams) async throws -> OpenClawRemindersAddPayload
}

protocol MotionServicing: Sendable {
    func activities(params: OpenClawMotionActivityParams) async throws -> OpenClawMotionActivityPayload
    func pedometer(params: OpenClawPedometerParams) async throws -> OpenClawPedometerPayload
}

typealias WatchMessagingStatus = OpenClawWatchStatusPayload

struct WatchExecApprovalResolveEvent: Codable, Equatable, Sendable {
    var replyId: String
    var approvalId: String
    var gatewayStableID: String?
    var decision: OpenClawWatchExecApprovalDecision
    var sentAtMs: Int64?
    var transport: String
}

typealias WatchExecApprovalSnapshotRequestItem = OpenClawWatchExecApprovalSnapshotRequestItem

struct WatchExecApprovalSnapshotRequestEvent: Equatable, Sendable {
    var requestId: String
    var gatewayStableID: String?
    var heldApprovals: [WatchExecApprovalSnapshotRequestItem] = []
    var sentAtMs: Int64?
    var transport: String
}

struct WatchAppSnapshotRequestEvent: Equatable, Sendable {
    var requestId: String
    var sentAtMs: Int64?
    var transport: String
}

struct WatchAppCommandEvent: Codable, Equatable, Sendable {
    var commandId: String
    var command: OpenClawWatchAppCommand
    var sessionKey: String?
    var gatewayStableID: String?
    var text: String?
    var sentAtMs: Int64?
    var transport: String
}

/// Admission gate for ephemeral Watch app commands. Interactive delivery can
/// fall back to a durable transferUserInfo copy that arrives long after the
/// user tapped, so time-sensitive commands expire and every command ID is
/// admitted at most once within a bounded recent window.
struct WatchAppCommandAdmissionGate {
    enum Decision: Equatable {
        case admit
        case duplicate
        case expired
    }

    static let maxRecentCommandIDs = 128
    /// A sentAtMs further than this ahead of the phone clock cannot be
    /// trusted as fresh; paired-device clock skew is normally seconds.
    static let maxFutureSkewMs: Int64 = 60_000

    private var recentCommandIDs: [String]
    private let defaults: UserDefaults?
    private let synchronizeDefaults: (UserDefaults) -> Bool
    /// Whether the most recent dedupe write reached disk; nil before the
    /// first persisted admission. A failed synchronize means the in-memory
    /// window still dedupes this process, but a relaunch could re-admit a
    /// redelivered copy, so the failure is recorded instead of silent.
    private(set) var lastDedupePersistSucceeded: Bool?
    private static let persistedIDsKey = "watch.appCommand.recentIDs.v1"

    init(
        defaults: UserDefaults? = .standard,
        synchronizeDefaults: @escaping (UserDefaults) -> Bool = { $0.synchronize() })
    {
        self.defaults = defaults
        self.synchronizeDefaults = synchronizeDefaults
        // Dedupe must survive relaunch: a queued stopTalk/startTalk copy can
        // be redelivered after the phone app restarts.
        self.recentCommandIDs = defaults?.stringArray(forKey: Self.persistedIDsKey) ?? []
    }

    static func ttlMs(for command: OpenClawWatchAppCommand) -> Int64? {
        switch command {
        case .startTalk:
            30_000
        case .openChat:
            60_000
        case .refresh, .sendChat, .stopTalk:
            nil
        }
    }

    mutating func admit(_ event: WatchAppCommandEvent, nowMs: Int64) -> Decision {
        if self.recentCommandIDs.contains(event.commandId) {
            return .duplicate
        }
        if let ttlMs = Self.ttlMs(for: event.command) {
            // Shipped Watch builds always stamp sentAtMs; an undated
            // time-sensitive command cannot prove it is still fresh.
            guard let sentAtMs = event.sentAtMs,
                  sentAtMs <= nowMs + Self.maxFutureSkewMs,
                  nowMs - sentAtMs <= ttlMs
            else {
                return .expired
            }
        }
        self.recentCommandIDs.append(event.commandId)
        if self.recentCommandIDs.count > Self.maxRecentCommandIDs {
            self.recentCommandIDs.removeFirst(
                self.recentCommandIDs.count - Self.maxRecentCommandIDs)
        }
        if let defaults = self.defaults {
            defaults.set(self.recentCommandIDs, forKey: Self.persistedIDsKey)
            // Admission is ACKed to the Watch, so the dedupe record must be
            // flushed before returning; a queued copy redelivered after a
            // kill/relaunch would otherwise execute a second time.
            let persisted = self.synchronizeDefaults(defaults)
            self.lastDedupePersistSucceeded = persisted
            if !persisted {
                GatewayDiagnostics.log(
                    "watch app command dedupe persist failed commandId=\(event.commandId)")
            }
        }
        return .admit
    }
}

typealias WatchNotificationSendResult = OpenClawWatchNotifyPayload

protocol WatchMessagingServicing: AnyObject, Sendable {
    func status() async -> WatchMessagingStatus
    func setStatusHandler(_ handler: (@Sendable (WatchMessagingStatus) -> Void)?)
    func setChatDeliveryHandler(
        _ handler: (@Sendable (OpenClawWatchChatDeliveryCommand) async throws -> Void)?)
    func setChatDeliveryReceiptAckHandler(
        _ handler: (@Sendable (OpenClawWatchChatDeliveryReceiptAck) async throws -> Void)?)
    func setLegacyChatRejectedHandler(_ handler: (@Sendable () -> Void)?)
    /// Returning is the admission ACK: the handler must durably enqueue the
    /// decision before returning, and throw when it cannot take custody.
    func setExecApprovalResolveHandler(
        _ handler: (@Sendable (WatchExecApprovalResolveEvent) async throws -> Void)?)
    func setExecApprovalSnapshotRequestHandler(
        _ handler: (@Sendable (WatchExecApprovalSnapshotRequestEvent) -> Void)?)
    func setAppSnapshotRequestHandler(_ handler: (@Sendable (WatchAppSnapshotRequestEvent) -> Void)?)
    /// Returning ACKs admission (including a logged TTL/duplicate drop);
    /// throw only when no handler took custody of the command.
    func setAppCommandHandler(_ handler: (@Sendable (WatchAppCommandEvent) async throws -> Void)?)
    func sendDirectNodeSetup(setupCode: String) async throws -> WatchNotificationSendResult
    func sendNotification(
        id: String,
        params: OpenClawWatchNotifyParams,
        gatewayStableID: String?,
        chatDeliveryContext: OpenClawWatchChatDeliveryContext?) async throws -> WatchNotificationSendResult
    func sendExecApprovalPrompt(
        _ message: OpenClawWatchExecApprovalPromptMessage) async throws -> WatchNotificationSendResult
    func sendExecApprovalResolved(
        _ message: OpenClawWatchExecApprovalResolvedMessage) async throws -> WatchNotificationSendResult
    func sendExecApprovalExpired(
        _ message: OpenClawWatchExecApprovalExpiredMessage) async throws -> WatchNotificationSendResult
    func syncExecApprovalSnapshot(
        _ message: OpenClawWatchExecApprovalSnapshotMessage) async throws -> WatchNotificationSendResult
    func syncAppSnapshot(
        _ message: OpenClawWatchAppSnapshotMessage) async throws -> WatchNotificationSendResult
    func sendChatDeliveryReceipt(
        _ receipt: OpenClawWatchChatDeliveryReceipt) async throws -> WatchNotificationSendResult
}
