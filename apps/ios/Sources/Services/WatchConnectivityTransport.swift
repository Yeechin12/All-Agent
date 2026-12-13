import Foundation
import OpenClawKit
import OSLog
import UIKit
@preconcurrency import WatchConnectivity

private struct WatchConnectivityTransportCallbacks {
    var statusUpdateHandler: (@Sendable (WatchMessagingStatus) -> Void)?
    var inboundEventHandler: (@Sendable (WatchMessagingInboundEvent) async throws -> Void)?
}

func updateWatchSnapshotApplicationContext(_ payload: [String: Any], with session: WCSession, lock: NSLock) throws {
    try lock.withLock {
        let context = WatchMessagingPayloadCodec.encodeSnapshotApplicationContext(
            payload,
            merging: session.applicationContext)
        // The caller may retire while another snapshot holds this lock.
        try Task.checkCancellation()
        try session.updateApplicationContext(context)
    }
}

/// Keeps the app running long enough for an inbound Watch payload to reach
/// durable custody (or an explicit rejection) instead of being suspended
/// between the delegate callback and the MainActor handler.
final class WatchInboundBackgroundAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var expirationHandler: (@Sendable () -> Void)?

    init(onExpiration: @escaping @Sendable () -> Void) {
        self.expirationHandler = onExpiration
    }

    func start() {
        let taskID = UIApplication.shared.beginBackgroundTask(
            withName: "watch-inbound-admission")
        { [weak self] in
            // The system reclaims the assertion here; ending it is mandatory
            // and the caller rejects the ACK so the Watch retains a copy.
            self?.expire()
        }
        self.lock.withLock { self.taskID = taskID }
    }

    private func expire() {
        let handler = self.lock.withLock {
            defer { self.expirationHandler = nil }
            return self.expirationHandler
        }
        handler?()
        self.end()
    }

    func end() {
        let taskID = self.lock.withLock {
            defer {
                self.taskID = .invalid
                self.expirationHandler = nil
            }
            return self.taskID
        }
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
    }
}

final class WatchConnectivityTransport: NSObject, @unchecked Sendable {
    private nonisolated static let logger = Logger(subsystem: "ai.openclawfoundation.app", category: "watch.messaging")

    private let session: WCSession?
    private let activationGate = WatchSessionActivationGate()
    private let callbacksLock = NSLock()
    private let snapshotContextLock = NSLock()
    private var callbacks = WatchConnectivityTransportCallbacks()

    override init() {
        if WCSession.isSupported() {
            self.session = WCSession.default
        } else {
            self.session = nil
        }
        super.init()
        if let session = self.session {
            session.delegate = self
        }
    }

    nonisolated static func isSupportedOnDevice() -> Bool {
        WCSession.isSupported()
    }

    func status() async -> WatchMessagingStatus {
        try? await self.ensureActivated()
        return self.currentStatusSnapshot()
    }

    func currentStatusSnapshot() -> WatchMessagingStatus {
        guard let session = self.session else {
            return WatchMessagingStatus(
                supported: false,
                paired: false,
                appInstalled: false,
                reachable: false,
                activationState: "unsupported")
        }
        return Self.status(for: session)
    }

    func setStatusUpdateHandler(_ handler: (@Sendable (WatchMessagingStatus) -> Void)?) {
        self.updateCallbacks { $0.statusUpdateHandler = handler }
    }

    func setInboundEventHandler(_ handler: (@Sendable (WatchMessagingInboundEvent) async throws -> Void)?) {
        self.updateCallbacks { $0.inboundEventHandler = handler }
    }

    func activate() {
        guard let session = self.session else { return }
        self.beginActivation(session)
    }

    func sendPayload(_ payload: [String: Any]) async throws -> WatchNotificationSendResult {
        try await self.sendPayload(payload, isSnapshot: false)
    }

    func sendSnapshotPayload(_ payload: [String: Any]) async throws -> WatchNotificationSendResult {
        try await self.sendPayload(payload, isSnapshot: true)
    }

    private func sendPayload(
        _ rawPayload: [String: Any],
        isSnapshot: Bool) async throws -> WatchNotificationSendResult
    {
        // Bound before any transport attempt: an oversize payload otherwise
        // fails the interactive send and then fails again, silently, inside
        // the background transfer queue.
        let payload = try Self.boundedPayload(rawPayload)
        // An already-expired notification will never display on the Watch,
        // reachable or not: refuse it here instead of queueing a copy and
        // reporting queuedForDelivery for it.
        if Self.isExpiredNotificationPayload(payload, nowMs: WatchMessagingPayloadCodec.nowMs()) {
            throw WatchMessageAcknowledgmentError.rejected("stale_or_expired")
        }
        return try await Self.deliverPayload(
            prepareSession: {
                try await self.ensureActivated()
                return try self.requireReadySession()
            },
            sendImmediately: { session in
                guard session.isReachable else { return false }
                try await sendReachableWatchMessage(payload, with: session)
                return true
            },
            enqueue: { session in
                if isSnapshot {
                    do {
                        try updateWatchSnapshotApplicationContext(
                            payload,
                            with: session,
                            lock: self.snapshotContextLock)
                        return (transport: "applicationContext", queuedForDelivery: true)
                    } catch {
                        Self.logger.error(
                            "watch updateApplicationContext failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
                try Task.checkCancellation()
                let transfer = session.transferUserInfo(payload)
                // Only report queued while the system actually holds the
                // transfer; a transfer that already finished (success or
                // failure, reported via didFinish) is not queued anymore.
                let queued = transfer.isTransferring
                    || session.outstandingUserInfoTransfers.contains { $0 === transfer }
                if !queued {
                    Self.logger.error("watch transferUserInfo was not retained in the delivery queue")
                    GatewayDiagnostics.log("watch messaging: transferUserInfo not queued")
                }
                return (transport: "transferUserInfo", queuedForDelivery: queued)
            })
    }

    static func isExpiredNotificationPayload(_ payload: [String: Any], nowMs: Int64) -> Bool {
        guard payload["type"] as? String == OpenClawWatchPayloadType.notify.rawValue,
              let expiresAtMs = (payload["expiresAtMs"] as? NSNumber)?.int64Value
        else { return false }
        return expiresAtMs <= nowMs
    }

    /// WatchConnectivity rejects oversize dictionaries; align with the
    /// existing 48 KiB Watch chat envelope bound.
    static let maxPayloadBytes = 48 * 1024

    static func serializedByteCount(_ payload: [String: Any]) throws -> Int {
        do {
            return try PropertyListSerialization.data(
                fromPropertyList: payload,
                format: .binary,
                options: 0).count
        } catch {
            throw WatchMessagingError.invalidPayload
        }
    }

    /// Notifications degrade by truncating display text so the alert still
    /// arrives; other message families are rejected explicitly rather than
    /// silently dropped by the transport (an approval prompt must never be
    /// shown with a truncated command). Snapshots are exempt: they travel
    /// via applicationContext, which carries larger state, and a truly
    /// oversize context throws there and falls back to a transfer whose
    /// failure is recorded by the didFinish delegate callback.
    static func boundedPayload(_ payload: [String: Any]) throws -> [String: Any] {
        var payload = payload
        var bytes = try self.serializedByteCount(payload)
        guard bytes > self.maxPayloadBytes else { return payload }
        let type = payload["type"] as? String
        if type == OpenClawWatchPayloadType.appSnapshot.rawValue
            || type == OpenClawWatchPayloadType.execApprovalSnapshot.rawValue
        {
            return payload
        }
        guard type == OpenClawWatchPayloadType.notify.rawValue else {
            throw WatchMessagingError.payloadTooLarge(bytes: bytes, limit: self.maxPayloadBytes)
        }
        for field in ["details", "body", "title"] where bytes > self.maxPayloadBytes {
            guard let value = payload[field] as? String, !value.isEmpty else { continue }
            let keepAtLeast = field == "details" ? 0 : 1
            payload[field] = Self.truncated(
                value,
                removingAtLeastBytes: bytes - self.maxPayloadBytes,
                keepingAtLeast: keepAtLeast)
            bytes = try self.serializedByteCount(payload)
        }
        if bytes > self.maxPayloadBytes {
            payload.removeValue(forKey: "actions")
            payload.removeValue(forKey: "details")
            bytes = try self.serializedByteCount(payload)
        }
        guard bytes <= self.maxPayloadBytes else {
            throw WatchMessagingError.payloadTooLarge(bytes: bytes, limit: self.maxPayloadBytes)
        }
        Self.logger.notice("watch notify payload truncated to fit \(self.maxPayloadBytes, privacy: .public) bytes")
        return payload
    }

    private static func truncated(
        _ value: String,
        removingAtLeastBytes excessBytes: Int,
        keepingAtLeast minimumCharacters: Int) -> String
    {
        // Each removed character frees at least one UTF-8 byte, so removing
        // excessBytes characters plus room for the 3-byte ellipsis (and a
        // byte of margin) is sufficient.
        let keep = max(minimumCharacters, value.count - excessBytes - 4)
        guard keep < value.count else { return value }
        if keep == 0 { return "" }
        return String(value.prefix(keep)) + "…"
    }

    static func deliverPayload<Session>(
        prepareSession: () async throws -> Session,
        sendImmediately: (Session) async throws -> Bool,
        enqueue: (Session) throws -> (transport: String, queuedForDelivery: Bool))
        async throws -> WatchNotificationSendResult
    {
        let session = try await prepareSession()
        // Activation may outlive its caller; only a live request may start a transfer.
        try Task.checkCancellation()
        do {
            if try await sendImmediately(session) {
                return WatchNotificationSendResult(
                    deliveredImmediately: true,
                    queuedForDelivery: false,
                    transport: "sendMessage")
            }
        } catch let rejection as WatchMessageAcknowledgmentError {
            // The Watch answered and explicitly refused the payload. Queueing
            // a transferUserInfo copy would only deliver the same refusal
            // later while reporting "queued" now: a rejected DirectNode setup
            // looked queued instead of failed, and an expired notification
            // reported queuedForDelivery for something that will never show.
            if rejection.rejectionReason == "deferred_other_gateway" {
                // The one refusal that already took custody: the Watch stored
                // the notification in its deferred queue for its own gateway.
                // Report queued honestly without adding a second copy that
                // would occupy another deferred slot on arrival.
                return WatchNotificationSendResult(
                    deliveredImmediately: false,
                    queuedForDelivery: true,
                    transport: "watchDeferred")
            }
            Self.logger.error(
                "watch payload rejected: \(rejection.rejectionReason, privacy: .public)")
            throw rejection
        } catch {
            Self.logger.error("watch sendMessage failed: \(error.localizedDescription, privacy: .public)")
        }
        // A failed interactive attempt has not admitted a new background transfer.
        try Task.checkCancellation()
        let enqueued = try enqueue(session)
        return WatchNotificationSendResult(
            deliveredImmediately: false,
            queuedForDelivery: enqueued.queuedForDelivery,
            transport: enqueued.transport)
    }

    private func updateCallbacks(_ update: (inout WatchConnectivityTransportCallbacks) -> Void) {
        self.callbacksLock.withLock { update(&self.callbacks) }
    }

    private func callbacksSnapshot() -> WatchConnectivityTransportCallbacks {
        self.callbacksLock.withLock { self.callbacks }
    }

    private func requireReadySession() throws -> WCSession {
        guard let session = self.session else {
            throw WatchMessagingError.unsupported
        }
        guard session.activationState == .activated else {
            throw WatchSessionActivationError.failed("session stayed inactive")
        }
        let snapshot = Self.status(for: session)
        guard snapshot.paired else {
            throw WatchMessagingError.notPaired
        }
        guard snapshot.appInstalled else {
            throw WatchMessagingError.watchAppNotInstalled
        }
        return session
    }

    private func beginActivation(_ session: WCSession) {
        // Reconcile against the live state so a stale recorded success
        // cannot block reactivation after the session drops out of
        // `.activated` without an observable delegate callback.
        if self.activationGate.beginActivationIfNeeded(activationState: session.activationState) {
            session.activate()
        }
    }

    private func ensureActivated() async throws {
        guard let session = self.session else { return }
        if session.activationState == .activated {
            self.activationGate.complete(activated: true, errorDescription: nil)
            return
        }
        self.beginActivation(session)
        try await self.activationGate.waitUntilActivated()
    }

    private func emitStatusUpdate(_ snapshot: WatchMessagingStatus) {
        guard let handler = self.callbacksSnapshot().statusUpdateHandler else {
            return
        }
        Task { @MainActor in
            handler(snapshot)
        }
    }

    private func receivePayload(
        _ payload: [String: Any],
        transport: String,
        acknowledgment: WatchMessageAcknowledgment? = nil)
    {
        do {
            guard let event = try WatchMessagingPayloadCodec.parseInboundPayload(payload, transport: transport) else {
                acknowledgment?.reject(reason: "unsupported_payload")
                return
            }
            guard let handler = self.callbacksSnapshot().inboundEventHandler else {
                throw WatchMessagingError.admissionUnavailable
            }
            // Hold a background assertion from the delegate callback until
            // admission settles, so suspension cannot strand the payload
            // between delivery and durable custody.
            let assertion = WatchInboundBackgroundAssertion {
                acknowledgment?.reject(reason: "admission_unavailable")
                GatewayDiagnostics.log("watch messaging: inbound background assertion expired")
            }
            assertion.start()
            Task { @MainActor in
                defer { assertion.end() }
                do {
                    // A transfer is not custody. The application must finish its commit before ACK.
                    try await handler(event)
                    acknowledgment?.accept()
                } catch {
                    Self.rejectInbound(error, acknowledgment: acknowledgment)
                }
            }
        } catch {
            Self.rejectInbound(error, acknowledgment: acknowledgment)
        }
    }

    private static func rejectInbound(_ error: any Error, acknowledgment: WatchMessageAcknowledgment?) {
        let code = (error as? OpenClawWatchChatDeliveryError)?.code ?? "admission_unavailable"
        acknowledgment?.reject(reason: code)
        // Background userInfo has no reply channel; retain a local diagnostic without payload text.
        GatewayDiagnostics.log("watch messaging: inbound rejected code=\(code)")
    }

    private nonisolated static func status(for session: WCSession) -> WatchMessagingStatus {
        let activationState = session.activationState
        let isActivated = activationState == .activated
        return WatchMessagingStatus(
            supported: true,
            paired: isActivated && session.isPaired,
            appInstalled: isActivated && session.isWatchAppInstalled,
            reachable: isActivated && session.isReachable,
            activationState: self.activationStateLabel(activationState))
    }

    private nonisolated static func activationStateLabel(_ state: WCSessionActivationState) -> String {
        switch state {
        case .notActivated:
            "notActivated"
        case .inactive:
            "inactive"
        case .activated:
            "activated"
        @unknown default:
            "unknown"
        }
    }
}

extension WatchConnectivityTransport: WCSessionDelegate {
    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?)
    {
        self.activationGate.complete(
            activated: activationState == .activated,
            errorDescription: error?.localizedDescription)
        GatewayDiagnostics.log(
            "watch messaging: activation complete "
                + "state=\(Self.activationStateLabel(activationState)) "
                + "error=\(error?.localizedDescription ?? "none")")
        if let error {
            Self.logger.error("watch activation failed: \(error.localizedDescription, privacy: .public)")
        }
        self.emitStatusUpdate(Self.status(for: session))
    }

    func sessionDidBecomeInactive(_ session: WCSession) {
        GatewayDiagnostics.log("watch messaging: session became inactive")
        self.activationGate.markInactive()
        self.emitStatusUpdate(Self.status(for: session))
    }

    func sessionDidDeactivate(_ session: WCSession) {
        GatewayDiagnostics.log("watch messaging: session did deactivate; reactivating")
        self.activationGate.reset()
        self.beginActivation(session)
        self.emitStatusUpdate(Self.status(for: session))
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        self.emitStatusUpdate(Self.status(for: session))
    }

    func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        self.receivePayload(message, transport: "sendMessage")
    }

    func session(
        _: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void)
    {
        self.receivePayload(
            message,
            transport: "sendMessage",
            acknowledgment: WatchMessageAcknowledgment(replyHandler: replyHandler))
    }

    func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        self.receivePayload(userInfo, transport: "transferUserInfo")
    }

    func session(
        _: WCSession,
        didFinish userInfoTransfer: WCSessionUserInfoTransfer,
        error: (any Error)?)
    {
        guard let error else { return }
        // The original sender already received a queued result; this is the
        // only place a background transfer failure surfaces, so record it
        // with the payload family (never payload text) for diagnosis.
        let type = userInfoTransfer.userInfo["type"] as? String ?? "unknown"
        let businessID = (userInfoTransfer.userInfo["id"] as? String)
            ?? (userInfoTransfer.userInfo["replyId"] as? String)
            ?? (userInfoTransfer.userInfo["approvalId"] as? String)
            ?? (userInfoTransfer.userInfo["commandId"] as? String)
            ?? "none"
        Self.logger.error(
            "watch transferUserInfo failed type=\(type, privacy: .public): "
                + "\(error.localizedDescription, privacy: .public)")
        GatewayDiagnostics.log(
            "watch messaging: transferUserInfo failed type=\(type) id=\(businessID) "
                + "error=\(error.localizedDescription)")
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        // Reachability returning is a recovery opportunity even when no
        // inactive/deactivate callback preceded it.
        if WatchSessionActivationGate.shouldReactivate(
            activationState: session.activationState,
            isReachable: session.isReachable)
        {
            self.beginActivation(session)
        }
        self.emitStatusUpdate(Self.status(for: session))
    }
}
