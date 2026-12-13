import Foundation
@preconcurrency import WatchConnectivity

/// Owns the SDK's non-Sendable reply closure across the application admission hop.
final class WatchMessageAcknowledgment: @unchecked Sendable {
    private let lock = NSLock()
    private var replyHandler: (([String: Any]) -> Void)?

    init(replyHandler: @escaping ([String: Any]) -> Void) {
        self.replyHandler = replyHandler
    }

    func accept() {
        self.reply(["ok": true])
    }

    func reject(reason: String) {
        self.reply(["ok": false, "error": reason])
    }

    private func reply(_ payload: [String: Any]) {
        let replyHandler = self.lock.withLock {
            defer { self.replyHandler = nil }
            return self.replyHandler
        }
        replyHandler?(payload)
    }
}

enum WatchMessageAcknowledgmentError: LocalizedError {
    case rejected(String)

    /// The explicit rejection reason the counterpart sent back, verbatim.
    /// Callers branch on well-known reasons (for example a notification the
    /// Watch deferred for another gateway) instead of treating every
    /// rejection as a transport failure worth queueing a retry copy for.
    var rejectionReason: String {
        switch self {
        case let .rejected(reason):
            reason
        }
    }

    var errorDescription: String? {
        switch self {
        case let .rejected(reason):
            "WATCH_DELIVERY_REJECTED: \(reason)"
        }
    }
}

func requireAcceptedWatchMessageReply(_ reply: [String: Any]) throws {
    guard let accepted = reply["ok"] as? Bool else {
        throw WatchMessageAcknowledgmentError.rejected("malformed acknowledgment")
    }
    guard accepted else {
        let reason = (reply["error"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw WatchMessageAcknowledgmentError.rejected(
            reason.flatMap { $0.isEmpty ? nil : $0 } ?? "payload was rejected")
    }
}

final class WatchMessageSendCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?

    init(_ continuation: CheckedContinuation<Void, any Error>) {
        self.continuation = continuation
    }

    func complete(_ result: Result<Void, any Error>) {
        let continuation = self.lock.withLock { () -> CheckedContinuation<Void, any Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}

func sendReachableWatchMessage(
    _ payload: [String: Any],
    with session: WCSession,
    isolation _: isolated (any Actor)? = #isolation) async throws
{
    // WatchConnectivity callbacks use their own executor and can race despite their
    // documented exactly-once contract; only the first callback owns this continuation.
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        // An executor hop can retire the caller before this SDK enqueue begins.
        guard !Task.isCancelled else {
            continuation.resume(throwing: CancellationError())
            return
        }
        let completion = WatchMessageSendCompletion(continuation)
        session.sendMessage(
            payload,
            replyHandler: { reply in
                completion.complete(Result { try requireAcceptedWatchMessageReply(reply) })
            },
            errorHandler: { error in
                completion.complete(.failure(error))
            })
    }
}

enum WatchSessionActivationError: LocalizedError {
    case failed(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case let .failed(reason):
            "WATCH_UNAVAILABLE: Apple Watch session activation failed (\(reason))"
        case .timedOut:
            "WATCH_UNAVAILABLE: Apple Watch session activation timed out"
        }
    }
}

/// Joins concurrent sends to one WCSession activation and bounds the wait for its delegate callback.
/// A failed or timed-out generation remains retryable so a later foreground launch can recover.
final class WatchSessionActivationGate: @unchecked Sendable {
    private typealias Waiter = CheckedContinuation<Void, any Error>

    private enum State {
        case idle
        case activating(UInt64)
        case completed(Result<Void, WatchSessionActivationError>)
    }

    private let lock = NSLock()
    private let timeoutNanoseconds: UInt64
    private var generation: UInt64 = 0
    private var state = State.idle
    private var waiters: [Waiter] = []

    init(timeoutNanoseconds: UInt64 = 15_000_000_000) {
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    /// Reachability returning while the session is not activated is the
    /// watchOS-visible recovery signal: `sessionDidBecomeInactive` and
    /// `sessionDidDeactivate` are iOS-only callbacks that never fire on the
    /// Watch, so recovery there must key off reachability and the live
    /// `activationState` instead.
    static func shouldReactivate(
        activationState: WCSessionActivationState,
        isReachable: Bool) -> Bool
    {
        isReachable && activationState != .activated
    }

    @discardableResult
    func beginActivation() -> Bool {
        self.beginActivation(reconciling: nil)
    }

    /// Starts activation unless one is already in flight or the session is
    /// already activated, reconciling the gate against the session's live
    /// state first. A completed success is stale when the session has since
    /// left `.activated` without a delegate callback the gate could observe
    /// (the watchOS case above); trusting it would make every later send
    /// wait on a success that no longer exists and fail forever. Returns
    /// true when the caller must call `session.activate()`.
    @discardableResult
    func beginActivationIfNeeded(activationState: WCSessionActivationState) -> Bool {
        if activationState == .activated {
            self.complete(activated: true, errorDescription: nil)
            return false
        }
        return self.beginActivation(reconciling: activationState)
    }

    @discardableResult
    private func beginActivation(reconciling activationState: WCSessionActivationState?) -> Bool {
        let generationToStart: UInt64? = self.lock.withLock {
            switch self.state {
            case .idle:
                break
            case .activating:
                return nil
            case let .completed(result):
                if case .success = result {
                    // Only a live non-activated state proves the recorded
                    // success stale; without one, keep trusting it.
                    guard let activationState, activationState != .activated else {
                        return nil
                    }
                }
            }

            self.generation &+= 1
            self.state = .activating(self.generation)
            return self.generation
        }

        guard let generationToStart else { return false }
        Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.timeoutNanoseconds ?? 0)
            } catch {
                return
            }
            self?.finish(.failure(.timedOut), generation: generationToStart)
        }
        return true
    }

    func waitUntilActivated() async throws {
        try await withCheckedThrowingContinuation { (continuation: Waiter) in
            let completedResult: Result<Void, WatchSessionActivationError>? = self.lock.withLock {
                switch self.state {
                case .idle:
                    return .failure(.failed("activation was not started"))
                case .activating:
                    self.waiters.append(continuation)
                    return nil
                case let .completed(result):
                    return result
                }
            }
            if let completedResult {
                continuation.resume(with: completedResult)
            }
        }
    }

    func complete(activated: Bool, errorDescription: String?) {
        let result: Result<Void, WatchSessionActivationError>
        if activated {
            result = .success(())
        } else {
            let reason = errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
            let failureReason = reason.flatMap { $0.isEmpty ? nil : $0 } ?? "session stayed inactive"
            result = .failure(.failed(failureReason))
        }
        self.finish(result, generation: nil)
    }

    /// The session went inactive after a successful activation (paired Watch
    /// switched). Drop the stale success so the next send reactivates
    /// instead of failing forever against a dead session.
    func markInactive() {
        self.lock.withLock {
            if case let .completed(result) = self.state, case .success = result {
                self.state = .idle
            }
        }
    }

    func reset() {
        let waiters: [Waiter] = self.lock.withLock {
            self.state = .idle
            let waiters = self.waiters
            self.waiters.removeAll()
            return waiters
        }
        let result = Result<Void, WatchSessionActivationError>.failure(
            .failed("active Apple Watch changed"))
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    private func finish(
        _ result: Result<Void, WatchSessionActivationError>,
        generation expectedGeneration: UInt64?)
    {
        let waiters: [Waiter]? = self.lock.withLock {
            if let expectedGeneration {
                guard case let .activating(activeGeneration) = self.state,
                      activeGeneration == expectedGeneration
                else {
                    return nil
                }
            }
            self.state = .completed(result)
            let waiters = self.waiters
            self.waiters.removeAll()
            return waiters
        }
        guard let waiters else { return }
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }
}
