import Foundation
import HealthKit
import OpenClawKit

/// Coordinates one shared HealthKit authorization prompt for concurrent
/// `enable()` callers without letting any single caller poison the others,
/// and without the system prompt itself appearing after the user cancelled
/// or turned the switch off.
///
/// The prompt itself is shared (HealthKit must never see two at once), but
/// every caller waits on its own continuation tagged with the revocation
/// generation it started in: cancelling one caller, or `disable()`
/// invalidating the current generation, resumes only the affected waiters
/// and never commits the sharing switch for them. A caller that re-enables
/// while a prompt from before a `disable()` is already on screen joins that
/// same prompt under the new generation instead of stacking a second one.
/// The in-flight slot is cleared before waiters resume, so a caller arriving
/// after completion starts fresh rather than inheriting the finished
/// prompt's result.
///
/// Prompt initiation is gated at the last possible moment. Scheduling the
/// starter (which hops to the main actor and through
/// `PermissionRequestBridge`) does not count as starting: the starter must
/// call the `beginRequest` gate it is handed, which re-checks — under the
/// same lock `disable()` and waiter cancellation take — that the prompt is
/// still the current one and at least one waiter from the current
/// generation is still waiting, and only then invokes the actual
/// `requestAuthorization` call, still under that lock. A `disable()` or
/// cancellation therefore either lands before the gate (the request is
/// never submitted and no prompt appears) or after it (the request was
/// already submitted to HealthKit, which offers no way to retract it, so
/// the prompt may still appear; its result cannot commit for the revoked
/// generation). That post-submission window is the residual risk: it is
/// bounded by the synchronous `requestAuthorization` call itself, not by
/// any scheduling delay.
final class HealthEnableCoordinator: @unchecked Sendable {
    /// Starts one shared prompt. `beginRequest` must wrap the synchronous
    /// system request call (e.g. `HKHealthStore.requestAuthorization`): it
    /// runs the closure only if the prompt may still start, and returns
    /// whether it did. When it returns false the starter must not submit
    /// any request; it should still call `completion` so its own plumbing
    /// unwinds, but the coordinator has already resumed or dropped the
    /// affected waiters and ignores that completion.
    // The request closure itself is deliberately not `@Sendable`: it runs
    // synchronously on the starter's thread (the main actor) inside the
    // gate, and captures main-actor state such as the `HKHealthStore`.
    typealias PromptStarter = @Sendable (
        _ beginRequest: @Sendable (() -> Void) -> Bool,
        _ completion: @escaping @Sendable (Result<Bool, any Error>) -> Void) -> Void

    private let lock = NSLock()
    private let startPrompt: PromptStarter
    private var generationValue: UInt64 = 0
    private var waiters: [UUID: (generation: UInt64, continuation: CheckedContinuation<Bool, any Error>)] = [:]
    private var promptToken: UUID?
    /// True only once the gate has actually submitted the system request.
    /// Before that, `disable()`/cancellation drops the token and the gate
    /// refuses to start; after that, the prompt is HealthKit's and a later
    /// re-enable joins it instead of stacking a second prompt.
    private var promptRequestSubmitted = false

    init(startPrompt: @escaping PromptStarter) {
        self.startPrompt = startPrompt
    }

    /// Bumped by every `disable()`. Callers capture it when they start and may
    /// only commit while it is unchanged, so a result that returns after a
    /// revocation can never resurrect the switch.
    var generation: UInt64 {
        self.lock.withLock { self.generationValue }
    }

    func beginEnable() -> UInt64 {
        self.generation
    }

    /// Waiters currently joined to the prompt; exposed for tests.
    var waiterCount: Int {
        self.lock.withLock { self.waiters.count }
    }

    /// Whether the system request has actually been submitted; exposed for
    /// tests so they can pin the before/after-gate distinction.
    var promptRequestIsSubmitted: Bool {
        self.lock.withLock { self.promptRequestSubmitted }
    }

    /// Runs `write` under the same lock `disable()` takes, so the generation
    /// check and the switch write are atomic against a concurrent revocation.
    func commit(generation: UInt64, write: () -> Void) -> Bool {
        self.lock.withLock {
            guard self.generationValue == generation else { return false }
            write()
            return true
        }
    }

    /// Invalidates the current generation and cancels every waiter. A prompt
    /// whose system request has not been submitted yet is dropped so it
    /// never appears after revocation; one already submitted stays joinable
    /// by a later re-enable, but its result can no longer commit for the
    /// cancelled waiters.
    func disable(write: () -> Void) {
        let pending: [CheckedContinuation<Bool, any Error>]
        self.lock.lock()
        self.generationValue &+= 1
        write()
        pending = self.waiters.values.map(\.continuation)
        self.waiters.removeAll()
        if !self.promptRequestSubmitted {
            self.promptToken = nil
        }
        self.lock.unlock()
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }

    /// Joins the in-flight prompt, or schedules it if this is the first
    /// waiter. The caller must pass the generation it captured when its
    /// enable began: a caller that was still doing preliminary work (the
    /// consent dialog, the authorization-status check) while a `disable()`
    /// landed is rejected here instead of starting or joining a prompt
    /// after revocation. Throws `CancellationError` if this caller is
    /// cancelled or a `disable()` invalidates it while waiting; other
    /// waiters are unaffected.
    func awaitPrompt(generation: UInt64) async throws -> Bool {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                [weak self] (continuation: CheckedContinuation<Bool, any Error>) in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                var tokenToStart: UUID?
                self.lock.lock()
                guard generation == self.generationValue else {
                    self.lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.waiters[waiterID] = (generation, continuation)
                if self.promptToken == nil {
                    let token = UUID()
                    self.promptToken = token
                    self.promptRequestSubmitted = false
                    tokenToStart = token
                }
                self.lock.unlock()
                if let tokenToStart {
                    self.startPrompt(token: tokenToStart)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(waiterID)
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        let continuation: CheckedContinuation<Bool, any Error>? = self.lock.withLock {
            let removed = self.waiters.removeValue(forKey: waiterID)?.continuation
            // The last waiter leaving before submission retires the prompt:
            // the scheduled starter's gate will refuse, so cancelling the
            // only enable cannot leave a prompt to appear on its own.
            if removed != nil, self.waiters.isEmpty, !self.promptRequestSubmitted {
                self.promptToken = nil
            }
            return removed
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func startPrompt(token: UUID) {
        let beginRequest: @Sendable (() -> Void) -> Bool = { [weak self] request in
            guard let self else { return false }
            return self.beginPromptRequest(token: token, request: request)
        }
        self.startPrompt(beginRequest) { [weak self] result in
            self?.finishPrompt(token: token, result: result)
        }
    }

    /// The last-moment gate described on the type: validates currency and
    /// submits the system request atomically against `disable()` and waiter
    /// cancellation. Returns false without running `request` when the
    /// prompt was revoked, superseded, or abandoned by every waiter.
    private func beginPromptRequest(token: UUID, request: () -> Void) -> Bool {
        var abandoned: [CheckedContinuation<Bool, any Error>] = []
        self.lock.lock()
        let hasCurrentWaiter = self.waiters.values.contains { $0.generation == self.generationValue }
        guard self.promptToken == token, !self.promptRequestSubmitted, hasCurrentWaiter else {
            // Retire only our own slot: a token mismatch means a newer
            // prompt owns the waiters now and they must not be touched.
            if self.promptToken == token, !self.promptRequestSubmitted {
                self.promptToken = nil
                abandoned = self.waiters.values.map(\.continuation)
                self.waiters.removeAll()
            }
            self.lock.unlock()
            for continuation in abandoned {
                continuation.resume(throwing: CancellationError())
            }
            return false
        }
        self.promptRequestSubmitted = true
        // Submitted under the lock so a concurrent disable()/cancel either
        // strictly precedes submission (and the checks above refused) or
        // strictly follows it. `requestAuthorization` only enqueues work
        // with HealthKit and calls its completion asynchronously, so this
        // cannot re-enter the coordinator on this thread.
        request()
        self.lock.unlock()
        return true
    }

    private func finishPrompt(token: UUID, result: Result<Bool, any Error>) {
        let pending: [CheckedContinuation<Bool, any Error>]
        self.lock.lock()
        guard self.promptToken == token else {
            self.lock.unlock()
            return
        }
        // Clear before resuming: a caller that arrives from here on must not
        // be handed this finished prompt's result.
        self.promptToken = nil
        self.promptRequestSubmitted = false
        pending = self.waiters.values.map(\.continuation)
        self.waiters.removeAll()
        self.lock.unlock()
        for continuation in pending {
            continuation.resume(with: result)
        }
    }
}

/// Captures the HealthKit prompt's error, which `PermissionRequestBridge`
/// reduces to a Bool, so a locked/unavailable failure is not misreported as
/// an authorization denial.
private final class HealthPromptErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Error)?

    func store(_ error: any Error) {
        self.lock.withLock { self.stored = error }
    }

    var error: (any Error)? {
        self.lock.withLock { self.stored }
    }
}

enum HealthAuthorization {
    static let enabledKey = "health.summary.enabled"
    static let scopeVersionKey = "health.summary.scopeVersion"
    /// Bump whenever `readTypes` grows. Version 1 was steps/sleep/resting/
    /// workouts; version 2 added HRV, blood oxygen, and heart rate. Users who
    /// enabled under an older scope are re-asked for just the new types by
    /// `migrateScopeIfNeeded` when the app next foregrounds with the switch
    /// on, or by the next manual `enable()` (HealthKit only prompts for
    /// undecided types).
    static let currentScopeVersion = 2

    static var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    static var isEnabled: Bool {
        self.isAvailable && UserDefaults.standard.bool(forKey: self.enabledKey)
    }

    static var storedScopeVersion: Int {
        UserDefaults.standard.integer(forKey: self.scopeVersionKey)
    }

    /// Revocation generation; see `HealthEnableCoordinator.generation`.
    static var generation: UInt64 {
        self.coordinator.generation
    }

    /// Read scope for the health summary: steps, sleep stages, resting heart rate,
    /// workouts, HRV (SDNN), blood oxygen, and raw heart rate (for zone minutes).
    /// Enabling the toggle re-prompts for the newly added types only.
    static var readTypes: Set<HKObjectType> {
        [
            HKWorkoutType.workoutType(),
            HKQuantityType(.stepCount),
            HKCategoryType(.sleepAnalysis),
            HKQuantityType(.restingHeartRate),
            HKQuantityType(.heartRateVariabilitySDNN),
            HKQuantityType(.oxygenSaturation),
            HKQuantityType(.heartRate),
        ]
    }

    private static let coordinator = HealthEnableCoordinator { beginRequest, completion in
        Task { @MainActor in
            let store = HKHealthStore()
            let readTypes = HealthAuthorization.readTypes
            let errorBox = HealthPromptErrorBox()
            // The shared prompt deliberately has no single caller's isCurrent:
            // each waiter applies its own currency/cancellation/generation
            // check before committing, so one stale caller cannot cancel the
            // prompt out from under a fresh one. Whether the prompt may
            // start at all is the coordinator gate's decision, taken at the
            // moment of submission below: if every waiter cancelled or a
            // disable() landed while this task was hopping to the main
            // actor, `beginRequest` refuses and no prompt ever appears.
            let granted = await PermissionRequestBridge.awaitRequest(isCurrent: { true }) { bridgeCompletion in
                let submitted = beginRequest {
                    store.requestAuthorization(toShare: [], read: readTypes) { @Sendable success, error in
                        if let error { errorBox.store(error) }
                        bridgeCompletion(success && error == nil)
                    }
                }
                if !submitted {
                    bridgeCompletion(false)
                }
            }
            if granted {
                completion(.success(true))
            } else if let error = errorBox.error {
                completion(.failure(HealthSummaryService.mappedHealthError(error)))
            } else {
                completion(.success(false))
            }
        }
    }

    /// Enables sharing, prompting HealthKit for any undecided read types.
    ///
    /// `expectedGeneration` binds this enable to the revocation generation
    /// the caller captured before showing its own consent dialog: if a
    /// `disable()` landed while consent was on screen, the enable is
    /// cancelled instead of capturing the post-revocation generation and
    /// turning the switch back on. Callers that show consent should pass
    /// `HealthAuthorization.generation` captured before the dialog.
    @MainActor
    static func enable(
        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        expectedGeneration: UInt64? = nil) async throws
    {
        guard self.isAvailable else {
            throw NSError(domain: "Health", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "HEALTH_UNAVAILABLE: Health data is unavailable on this device.",
            ])
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let generation = self.coordinator.beginEnable()
        if let expectedGeneration, expectedGeneration != generation {
            throw CancellationError()
        }
        // Already on with the current scope: nothing to ask HealthKit. The
        // generation check still applies so a disable racing this call wins.
        if self.isEnabled, self.storedScopeVersion >= self.currentScopeVersion {
            guard self.coordinator.commit(generation: generation, write: {}) else {
                throw CancellationError()
            }
            return
        }
        // Ask HealthKit whether a prompt is even needed. This is what migrates
        // users enabled under an older scope: undecided (new) types report
        // .shouldRequest and prompt, already-decided types never re-prompt,
        // and a fully decided scope reports .unnecessary so the version can
        // advance silently.
        let status: HKAuthorizationRequestStatus
        do {
            status = try await HKHealthStore().getRequestStatusForAuthorization(
                toShare: [],
                read: self.readTypes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HealthSummaryService.mappedHealthError(error)
        }
        // A disable() during the status check must stop this enable here:
        // it was not a prompt waiter yet, so nothing cancelled it, and
        // joining the prompt now would pop it after revocation. The
        // coordinator repeats this check atomically when joining.
        guard !Task.isCancelled, isCurrent(), self.coordinator.generation == generation else {
            throw CancellationError()
        }
        if status == .unnecessary {
            guard self.coordinator.commit(generation: generation, write: self.writeEnabled) else {
                throw CancellationError()
            }
            return
        }
        let granted = try await self.coordinator.awaitPrompt(generation: generation)
        guard granted else {
            if Task.isCancelled || !isCurrent() || self.coordinator.generation != generation {
                throw CancellationError()
            }
            throw NSError(domain: "Health", code: 3, userInfo: [
                NSLocalizedDescriptionKey:
                    "HEALTH_UNAUTHORIZED: HealthKit authorization was not granted.",
            ])
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        // HealthKit intentionally does not reveal read denial. This flag records only
        // the user's explicit OpenClaw sharing choice, never inferred authorization.
        guard self.coordinator.commit(generation: generation, write: self.writeEnabled) else {
            throw CancellationError()
        }
    }

    private static func writeEnabled() {
        UserDefaults.standard.set(true, forKey: self.enabledKey)
        UserDefaults.standard.set(self.currentScopeVersion, forKey: self.scopeVersionKey)
    }

    /// Callable from any thread (settings UI, web bridge, revocation paths):
    /// bumps the generation, cancels in-flight enable waiters so a prompt
    /// returning afterwards cannot turn the switch back on, and cancels any
    /// summary queries still running under the revoked consent so HealthKit
    /// work actually stops instead of merely discarding its result.
    static func disable() {
        self.coordinator.disable {
            UserDefaults.standard.removeObject(forKey: self.enabledKey)
        }
        HealthSummaryService.cancelInFlightSummaries()
    }

    // MARK: - Scope migration

    /// Scope version for which an automatic migration prompt was already
    /// shown (and declined or failed), so foregrounding does not nag. A
    /// manual toggle still re-asks through `enable()`.
    static let scopeMigrationPromptedVersionKey = "health.summary.scopeMigrationPromptedVersion"

    /// The switch is on but was enabled under an older read scope, so newer
    /// types have never been asked about.
    static var needsScopeMigration: Bool {
        self.isEnabled && self.storedScopeVersion < self.currentScopeVersion
    }

    /// Main-actor confined: `migrateScopeIfNeeded` is the only accessor and
    /// its check-and-set runs synchronously before any await, so concurrent
    /// foreground triggers (bridge + settings screen) cannot both prompt.
    @MainActor private static var migrationInFlight = false

    /// Decision for one automatic migration attempt, split out as pure
    /// logic so the no-nag / no-surprise-prompt rules are testable without
    /// HealthKit.
    enum ScopeMigrationDecision: Equatable {
        /// Nothing to do: switch off, scope current, or a prompt for this
        /// scope version was already shown automatically.
        case skip
        /// Every type is already decided; advance the stored version
        /// silently through `enable()` without any dialog.
        case advanceSilently
        /// New types are undecided: show the app consent disclosure first,
        /// then the HealthKit prompt for just those types.
        case promptWithConsent
    }

    static func scopeMigrationDecision(
        isEnabled: Bool,
        storedScopeVersion: Int,
        promptedScopeVersion: Int,
        requestStatus: HKAuthorizationRequestStatus?) -> ScopeMigrationDecision
    {
        guard isEnabled, storedScopeVersion < self.currentScopeVersion,
              let requestStatus
        else { return .skip }
        switch requestStatus {
        case .unnecessary:
            return .advanceSilently
        case .shouldRequest:
            return promptedScopeVersion >= self.currentScopeVersion ? .skip : .promptWithConsent
        default:
            return .skip
        }
    }

    /// Automatic scope migration for users who enabled under an older read
    /// scope. Call when the app foregrounds (or a settings surface appears)
    /// while the switch is on; it does nothing unless new types are
    /// undecided, and then only after `confirm` shows the current consent
    /// disclosure. Declining consent, or a failed prompt, is remembered for
    /// this scope version so the next foreground does not ask again; the
    /// user can still migrate by toggling the switch. Cancellation (the
    /// surface went away, or the switch was turned off meanwhile) is not
    /// remembered, so a later foreground can retry.
    ///
    /// `confirm` returning false must mean the user declined; callers that
    /// cannot present right now should not call this at all, or the attempt
    /// would be recorded as a decline.
    @MainActor
    static func migrateScopeIfNeeded(confirm: @MainActor () async -> Bool) async {
        guard self.needsScopeMigration, !self.migrationInFlight else { return }
        self.migrationInFlight = true
        defer { self.migrationInFlight = false }

        // Bind to the generation at attempt start: turning the switch off
        // while consent or the HealthKit prompt is up cancels the migration
        // instead of letting it re-enable sharing.
        let generation = self.generation
        let status = try? await HKHealthStore().getRequestStatusForAuthorization(
            toShare: [],
            read: self.readTypes)
        guard !Task.isCancelled, self.generation == generation else { return }
        let decision = self.scopeMigrationDecision(
            isEnabled: self.isEnabled,
            storedScopeVersion: self.storedScopeVersion,
            promptedScopeVersion: UserDefaults.standard.integer(
                forKey: self.scopeMigrationPromptedVersionKey),
            requestStatus: status)
        switch decision {
        case .skip:
            return
        case .advanceSilently:
            // No dialog: every type is decided, `enable()` just records the
            // current scope version.
            try? await self.enable(expectedGeneration: generation)
        case .promptWithConsent:
            guard await confirm() else {
                if !Task.isCancelled, self.generation == generation {
                    self.markScopeMigrationPrompted()
                }
                return
            }
            guard !Task.isCancelled, self.generation == generation else { return }
            do {
                try await self.enable(expectedGeneration: generation)
            } catch is CancellationError {
                return
            } catch {
                // Prompt failed or was not granted: do not re-ask on every
                // foreground. The switch stays on under the old scope.
                self.markScopeMigrationPrompted()
            }
        }
    }

    private static func markScopeMigrationPrompted() {
        UserDefaults.standard.set(
            self.currentScopeVersion,
            forKey: self.scopeMigrationPromptedVersionKey)
    }
}

protocol HealthSummaryServicing: Sendable {
    func summary(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload
}

/// Coalesces same-period summary queries, keyed by revocation generation.
///
/// A request only joins an in-flight query set started under its own
/// generation: after a revoke-and-re-enable, the new request must not join
/// the old task (which is being cancelled and would hand it
/// `HEALTH_DISABLED`); it supersedes it and starts a fresh query set. The
/// storage is lock-based rather than actor state so `disable()` — callable
/// from any thread, with no reference to the service instance — can cancel
/// the underlying query tasks synchronously at revocation time. Cancelling
/// the task cancels the HealthKit descriptor queries it is awaiting and
/// stops it issuing further ones, instead of letting queries run to
/// completion and merely discarding the result.
final class HealthSummaryCoalescer<Value: Sendable>: @unchecked Sendable {
    struct Acquisition {
        var task: Task<Value, any Error>
        var token: UUID
        /// True when this caller created the task and owns clearing the
        /// slot; joiners leave clearing to the owner (or to revocation).
        var isOwner: Bool
    }

    private let lock = NSLock()
    private var inFlight: [
        OpenClawHealthSummaryPeriod: (token: UUID, generation: UInt64, task: Task<Value, any Error>)
    ] = [:]

    /// Joins the in-flight task for `period` when it belongs to
    /// `generation`, otherwise starts a new one via `start` (cancelling a
    /// superseded older-generation task). Returns nil without touching the
    /// slot when `generation` is no longer current — a caller that began
    /// before a revocation must neither join a post-re-enable task nor
    /// cancel it. `isGenerationCurrent` is evaluated under the slot lock;
    /// revocation bumps the generation before cancelling slots, so a task
    /// created here is either seen by that cancellation or never created.
    func acquire(
        period: OpenClawHealthSummaryPeriod,
        generation: UInt64,
        isGenerationCurrent: @Sendable () -> Bool,
        start: @Sendable () -> Task<Value, any Error>) -> Acquisition?
    {
        var superseded: Task<Value, any Error>?
        let acquisition: Acquisition? = self.lock.withLock {
            guard isGenerationCurrent() else { return nil }
            if let existing = self.inFlight[period], existing.generation == generation {
                return Acquisition(task: existing.task, token: existing.token, isOwner: false)
            }
            superseded = self.inFlight[period]?.task
            let token = UUID()
            let task = start()
            self.inFlight[period] = (token, generation, task)
            return Acquisition(task: task, token: token, isOwner: true)
        }
        superseded?.cancel()
        return acquisition
    }

    /// Clears the slot if it still holds `token` (a superseding or revoked
    /// slot belongs to someone else now).
    func finish(period: OpenClawHealthSummaryPeriod, token: UUID) {
        self.lock.withLock {
            if self.inFlight[period]?.token == token {
                self.inFlight[period] = nil
            }
        }
    }

    /// Revocation: cancel every in-flight query task and clear all slots,
    /// so no query keeps running under withdrawn consent and the next
    /// request (after a re-enable) starts fresh.
    func cancelAll() {
        let tasks = self.lock.withLock { () -> [Task<Value, any Error>] in
            let tasks = self.inFlight.values.map(\.task)
            self.inFlight.removeAll()
            return tasks
        }
        for task in tasks {
            task.cancel()
        }
    }

    /// In-flight periods; exposed for tests.
    var inFlightPeriods: Set<OpenClawHealthSummaryPeriod> {
        self.lock.withLock { Set(self.inFlight.keys) }
    }
}

actor HealthSummaryService: HealthSummaryServicing {
    private let healthStore = HKHealthStore()
    /// Shared across instances so `HealthAuthorization.disable()` can cancel
    /// in-flight queries without holding a service reference. Same-period,
    /// same-generation summaries coalesce onto one query set; joiners still
    /// apply their own revocation check before receiving the shared result.
    private static let coalescer = HealthSummaryCoalescer<OpenClawHealthSummaryPayload>()

    /// Called by `HealthAuthorization.disable()`: stops the HealthKit
    /// queries themselves, not just delivery of their results.
    static func cancelInFlightSummaries() {
        self.coalescer.cancelAll()
    }

    func summary(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload {
        let generation = HealthAuthorization.generation
        guard HealthAuthorization.isEnabled else {
            throw Self.disabledError()
        }
        guard let acquisition = Self.coalescer.acquire(
            period: params.period,
            generation: generation,
            isGenerationCurrent: {
                HealthAuthorization.isEnabled && HealthAuthorization.generation == generation
            },
            start: {
                Task { try await self.summaryImpl(params: params, generation: generation) }
            })
        else {
            // Revoked (and possibly re-enabled) between the check above and
            // acquiring a slot: this request belongs to the old consent.
            throw Self.disabledError()
        }
        do {
            let payload = try await acquisition.task.value
            if acquisition.isOwner {
                Self.coalescer.finish(period: params.period, token: acquisition.token)
            }
            try Self.checkStillEnabled(generation: generation)
            guard !Task.isCancelled else { throw CancellationError() }
            return payload
        } catch is CancellationError {
            if acquisition.isOwner {
                Self.coalescer.finish(period: params.period, token: acquisition.token)
            }
            // Cancellation caused by revocation (disable() cancels the query
            // task) is reported as HEALTH_DISABLED, matching the previous
            // discard-the-result behavior; a caller's own cancellation
            // stays a CancellationError.
            if HealthAuthorization.generation != generation || !HealthAuthorization.isEnabled {
                throw Self.disabledError()
            }
            throw CancellationError()
        } catch {
            if acquisition.isOwner {
                Self.coalescer.finish(period: params.period, token: acquisition.token)
            }
            throw Self.mappedHealthError(error)
        }
    }

    static func disabledError() -> NSError {
        NSError(domain: "Health", code: 2, userInfo: [
            NSLocalizedDescriptionKey:
                "HEALTH_DISABLED: enable Apple Health Summaries in OpenClaw Settings",
        ])
    }

    /// Re-checked just before a summary is handed back: revoking sharing (or
    /// revoking and re-enabling) while queries were running discards the
    /// result instead of returning data gathered under the old consent.
    static func checkStillEnabled(generation: UInt64) throws {
        guard !Task.isCancelled else { throw CancellationError() }
        guard HealthAuthorization.isEnabled, HealthAuthorization.generation == generation else {
            throw Self.disabledError()
        }
    }

    /// Failures that invalidate the whole summary rather than one metric:
    /// device locked, authorization missing, or Health data unavailable.
    /// Anything else degrades that single metric to nil.
    static func isGlobalHealthError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == HKErrorDomain,
              let code = HKError.Code(rawValue: nsError.code)
        else { return false }
        switch code {
        case .errorDatabaseInaccessible, .errorAuthorizationDenied,
             .errorAuthorizationNotDetermined, .errorHealthDataUnavailable:
            return true
        default:
            return false
        }
    }

    /// Stable, machine-readable health error codes so the agent can tell
    /// "switch off" from "phone locked" from "not authorized" instead of
    /// blindly retrying. Message prefixes follow the CAMERA_DISABLED /
    /// LOCATION_DISABLED convention used by other node commands.
    static func mappedHealthError(_ error: any Error) -> any Error {
        let nsError = error as NSError
        if nsError.domain == "Health" {
            return error
        }
        guard nsError.domain == HKErrorDomain,
              let code = HKError.Code(rawValue: nsError.code)
        else {
            return NSError(domain: "Health", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "HEALTH_UNAVAILABLE: \(error.localizedDescription)",
            ])
        }
        let message: String
        switch code {
        case .errorDatabaseInaccessible:
            // Protected data is inaccessible because the device is locked.
            message = "HEALTH_LOCKED: Health data is unavailable while the device is locked; retry after unlock"
        case .errorHealthDataUnavailable:
            // The device does not support Health data at all; unlocking will
            // not help, so this is not HEALTH_LOCKED.
            message = "HEALTH_UNAVAILABLE: Health data is unavailable on this device"
        case .errorAuthorizationDenied, .errorAuthorizationNotDetermined:
            message = "HEALTH_UNAUTHORIZED: HealthKit read authorization is not granted"
        default:
            message = "HEALTH_UNAVAILABLE: \(error.localizedDescription)"
        }
        return NSError(domain: "Health", code: 4, userInfo: [
            NSLocalizedDescriptionKey: message,
        ])
    }

    /// Runs one metric query, degrading a metric-local failure to nil while
    /// letting global failures (locked, unauthorized, unavailable) and
    /// cancellation fail the whole summary.
    private func degradedValue<T>(_ operation: () async throws -> T?) async throws -> T? {
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Self.isGlobalHealthError(error) { throw error }
            return nil
        }
    }

    private func summaryImpl(
        params: OpenClawHealthSummaryParams,
        generation: UInt64) async throws -> OpenClawHealthSummaryPayload
    {
        try Self.checkStillEnabled(generation: generation)

        let now = Date()
        let calendar = Calendar.current
        let range = Self.dateRange(now: now, period: params.period, calendar: calendar)
        let days = Self.dayRanges(period: params.period, now: now, calendar: calendar)
        let dayStarts = days.map(\.start)
        let beatsPerMinute = HKUnit.count().unitDivided(by: .minute())

        // One bucketed collection query per daily metric instead of four
        // queries per day. A failed collection degrades only that metric.
        let dailySteps = try await self.degradedValue {
            try await self.dailyBuckets(
                type: .stepCount,
                options: .cumulativeSum,
                unit: .count(),
                days: days,
                range: range,
                calendar: calendar)
        }
        let dailyResting = try await self.degradedValue {
            try await self.dailyBuckets(
                type: .restingHeartRate,
                options: .discreteAverage,
                unit: beatsPerMinute,
                days: days,
                range: range,
                calendar: calendar)
        }
        let dailyHRV = try await self.degradedValue {
            try await self.dailyBuckets(
                type: .heartRateVariabilitySDNN,
                options: .discreteAverage,
                unit: .secondUnit(with: .milli),
                days: days,
                range: range,
                calendar: calendar)
        }

        // Stop issuing further queries promptly if consent was revoked (or
        // this task cancelled) while earlier queries were running; the
        // descriptor queries themselves are cancelled with the task, and
        // these checks cover a query that returns despite cancellation.
        try Self.checkStillEnabled(generation: generation)
        // Sleep is queried once, widened 18 hours before the period so the
        // night that woke on the first day is whole, and shared by the period
        // total, the stage breakdown, and every daily point.
        let sleepRange = DateInterval(
            start: range.start.addingTimeInterval(-18 * 60 * 60),
            end: range.end)
        let sleep = try await self.degradedValue {
            try await self.sleepStages(in: sleepRange)
        }
        let sleepByDay = sleep.map {
            Self.sleepDurationByWakeDay(stages: $0.stages, days: dayStarts, calendar: calendar)
        } ?? [:]
        let sleepStageMinutes = sleep.flatMap {
            Self.sleepStageMinutes(stages: $0.stages, days: dayStarts, calendar: calendar)
        }
        let sleepDuration: TimeInterval? = sleepByDay.isEmpty
            ? nil
            : sleepByDay.values.reduce(0, +)

        let daily = days.map { day in
            OpenClawHealthDailyPoint(
                dateISO: Self.dateISO(for: day.start, calendar: calendar),
                stepCount: dailySteps?[day.start].map { Int($0.rounded()) },
                sleepDurationMinutes: sleepByDay[day.start].map(Self.roundedMinutes),
                restingHeartRateBpm: dailyResting?[day.start].map { ($0 * 10).rounded() / 10 },
                hrvMs: dailyHRV?[day.start].map { ($0 * 10).rounded() / 10 })
        }

        // Today reuses its daily bucket instead of re-querying the same day;
        // only a failed bucket query (not merely missing data) falls back to a
        // range query. Week/month period aggregates keep their own queries so
        // averages stay sample-weighted rather than day-weighted.
        let stepCount: Int?
        let restingHeartRate: Double?
        let hrv: Double?
        if params.period == .today, let today = dayStarts.first {
            if let dailySteps {
                stepCount = dailySteps[today].map { Int($0.rounded()) }
            } else {
                stepCount = try await self.degradedValue { try await self.stepCount(in: range) }
            }
            if let dailyResting {
                restingHeartRate = dailyResting[today]
            } else {
                restingHeartRate = try await self.degradedValue {
                    try await self.restingHeartRate(in: range)
                }
            }
            if let dailyHRV {
                hrv = dailyHRV[today]
            } else {
                hrv = try await self.degradedValue { try await self.hrv(in: range) }
            }
        } else {
            stepCount = try await self.degradedValue { try await self.stepCount(in: range) }
            restingHeartRate = try await self.degradedValue {
                try await self.restingHeartRate(in: range)
            }
            hrv = try await self.degradedValue { try await self.hrv(in: range) }
        }
        try Self.checkStillEnabled(generation: generation)
        let oxygenSaturation = try await self.degradedValue {
            try await self.oxygenSaturation(in: range)
        }
        let workouts = try await self.degradedValue { try await self.workouts(in: range) }
        let heartRateZones = try await self.degradedValue {
            try await self.heartRateZoneMinutes(in: range, restingHeartRate: restingHeartRate)
        }

        // Revocation during the queries discards everything gathered.
        try Self.checkStillEnabled(generation: generation)
        guard !Task.isCancelled else { throw CancellationError() }

        let formatter = ISO8601DateFormatter()
        return OpenClawHealthSummaryPayload(
            period: params.period,
            startISO: formatter.string(from: range.start),
            endISO: formatter.string(from: range.end),
            timeZoneIdentifier: calendar.timeZone.identifier,
            stepCount: stepCount,
            sleepDurationMinutes: sleepDuration.map(Self.roundedMinutes),
            restingHeartRateBpm: restingHeartRate.map { ($0 * 10).rounded() / 10 },
            workoutCount: workouts?.count,
            workoutDurationMinutes: workouts.map { Self.roundedMinutes($0.duration) },
            hrvMs: hrv.map { ($0 * 10).rounded() / 10 },
            oxygenSaturationPercent: oxygenSaturation.map { Self.roundedPercent($0) },
            sleepStageMinutes: sleepStageMinutes,
            heartRateZoneMinutes: heartRateZones?.minutes,
            heartRateZoneAnchorSource: heartRateZones?.anchorSource,
            daily: daily,
            sleepSamplesTruncated: sleep?.truncated,
            heartRateSamplesTruncated: heartRateZones?.truncated)
    }

    /// today = today-to-now; week = the last 7 calendar days including today;
    /// month = the last 30 calendar days including today. Every range starts at a
    /// day boundary so daily buckets align with calendar days. Sleep is the one
    /// exception to plain calendar attribution: it belongs to the day the
    /// sleeper woke up (see `sleepDurationByWakeDay`).
    static func dateRange(
        now: Date,
        period: OpenClawHealthSummaryPeriod,
        calendar: Calendar) -> DateInterval
    {
        let startOfToday = calendar.startOfDay(for: now)
        let days: Int = switch period {
        case .today: 1
        case .week: 7
        case .month: 30
        }
        return DateInterval(
            start: calendar.date(byAdding: .day, value: -(days - 1), to: startOfToday) ?? startOfToday,
            end: now)
    }

    /// The calendar days the period covers, oldest first, clipped so the last day
    /// never runs past now.
    static func dayRanges(
        period: OpenClawHealthSummaryPeriod,
        now: Date,
        calendar: Calendar) -> [DateInterval]
    {
        let range = Self.dateRange(now: now, period: period, calendar: calendar)
        let startOfToday = calendar.startOfDay(for: now)
        let days: Int = switch period {
        case .today: 1
        case .week: 7
        case .month: 30
        }
        let dayStarts = (0..<days).map { offset in
            calendar.date(byAdding: .day, value: -(days - 1 - offset), to: startOfToday) ?? startOfToday
        }
        return dayStarts.map { start in
            let next = calendar.date(byAdding: .day, value: 1, to: start) ?? range.end
            return DateInterval(start: start, end: min(next, range.end))
        }
    }

    /// Local calendar date as `yyyy-MM-dd` in the calendar's time zone. Built
    /// from components so no locale or formatter time zone can shift the day.
    static func dateISO(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0)
    }

    /// Wire keys for sleep stages, matching the `sleepStageMinutes` contract in
    /// HealthCommands. `asleepUnspecified` keeps the historical "asleep" key.
    /// Unknown (future) stages return nil and are skipped entirely rather than
    /// leaking a synthesized "unknown<rawValue>" key into the payload.
    static func sleepStageKey(for value: HKCategoryValueSleepAnalysis) -> String? {
        switch value {
        case .inBed: "inBed"
        case .asleepUnspecified: "asleep"
        case .awake: "awake"
        case .asleepCore: "asleepCore"
        case .asleepDeep: "asleepDeep"
        case .asleepREM: "asleepREM"
        @unknown default: nil
        }
    }

    /// Stage keys that count toward total sleep duration.
    static let asleepStageKeys: Set<String> = ["asleep", "asleepCore", "asleepDeep", "asleepREM"]

    /// Every stage key the payload contract knows; anything else is dropped.
    static let knownStageKeys: Set<String> = [
        "inBed", "asleep", "awake", "asleepCore", "asleepDeep", "asleepREM",
    ]

    /// Merges overlapping or touching intervals into a sorted, disjoint list.
    static func mergeIntervals(_ intervals: [DateInterval]) -> [DateInterval] {
        let sorted = intervals.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        guard var current = sorted.first else { return [] }
        var merged: [DateInterval] = []
        for interval in sorted.dropFirst() {
            if interval.start <= current.end {
                current = DateInterval(start: current.start, end: max(current.end, interval.end))
            } else {
                merged.append(current)
                current = interval
            }
        }
        merged.append(current)
        return merged
    }

    /// The same merge as `mergedDuration`, kept as intervals so per-stage breakdowns can
    /// reuse it without double counting overlapping writes of one stage.
    static func mergedIntervals(
        intervals: [DateInterval],
        clippedTo range: DateInterval) -> [DateInterval]
    {
        let clipped = intervals.compactMap { interval -> DateInterval? in
            let start = max(interval.start, range.start)
            let end = min(interval.end, range.end)
            return end > start ? DateInterval(start: start, end: end) : nil
        }
        return Self.mergeIntervals(clipped)
    }

    static func mergedDuration(
        intervals: [DateInterval],
        clippedTo range: DateInterval) -> TimeInterval?
    {
        let merged = Self.mergedIntervals(intervals: intervals, clippedTo: range)
        guard !merged.isEmpty else { return nil }
        return merged.reduce(0) { $0 + $1.duration }
    }

    /// Interval difference: merged `intervals` minus merged `subtracting`.
    /// Third-party sleep apps often write one whole-night asleep interval with
    /// awake segments on top; without subtracting awake, time spent awake in
    /// bed is counted as sleep.
    static func subtractingIntervals(
        _ intervals: [DateInterval],
        subtracting: [DateInterval],
        clippedTo range: DateInterval) -> [DateInterval]
    {
        let base = Self.mergedIntervals(intervals: intervals, clippedTo: range)
        let cuts = Self.mergedIntervals(intervals: subtracting, clippedTo: range)
        guard !cuts.isEmpty else { return base }
        var result: [DateInterval] = []
        for interval in base {
            var segments = [interval]
            for cut in cuts {
                segments = segments.flatMap { segment -> [DateInterval] in
                    guard cut.start < segment.end, cut.end > segment.start else {
                        return [segment]
                    }
                    var pieces: [DateInterval] = []
                    if cut.start > segment.start {
                        pieces.append(DateInterval(start: segment.start, end: cut.start))
                    }
                    if cut.end < segment.end {
                        pieces.append(DateInterval(start: cut.end, end: segment.end))
                    }
                    return pieces
                }
            }
            result.append(contentsOf: segments)
        }
        return result
    }

    static func sleepDurationSeconds(
        asleep: [DateInterval],
        awake: [DateInterval],
        clippedTo range: DateInterval) -> TimeInterval?
    {
        let net = Self.subtractingIntervals(asleep, subtracting: awake, clippedTo: range)
        guard !net.isEmpty else { return nil }
        return net.reduce(0) { $0 + $1.duration }
    }

    /// Groups asleep intervals into sleep sessions: overlapping writes merge,
    /// and gaps up to `maximumGap` (an awake stretch in the middle of the
    /// night) stay in the same session, while a nap hours after waking is its
    /// own session.
    static func sleepSessions(
        asleep: [DateInterval],
        maximumGap: TimeInterval = 60 * 60) -> [DateInterval]
    {
        let merged = Self.mergeIntervals(asleep)
        guard var current = merged.first else { return [] }
        var sessions: [DateInterval] = []
        for interval in merged.dropFirst() {
            if interval.start.timeIntervalSince(current.end) <= maximumGap {
                current = DateInterval(start: current.start, end: max(current.end, interval.end))
            } else {
                sessions.append(current)
                current = interval
            }
        }
        sessions.append(current)
        return sessions
    }

    private static func asleepIntervals(in stages: [String: [DateInterval]]) -> [DateInterval] {
        stages.compactMap { stage, intervals -> [DateInterval]? in
            guard Self.asleepStageKeys.contains(stage) else { return nil }
            return intervals
        }.flatMap(\.self)
    }

    /// Net sleep seconds per wake day. Each session belongs entirely to the
    /// calendar day it ended on, so last night counts toward today instead of
    /// being split at midnight; a nap belongs to the day it ended too. Days
    /// with a session that nets to zero (asleep fully covered by awake) are
    /// present with 0; days with no session are absent (nil in the payload).
    static func sleepDurationByWakeDay(
        stages: [String: [DateInterval]],
        days: [Date],
        calendar: Calendar) -> [Date: TimeInterval]
    {
        let wanted = Set(days)
        let asleep = Self.asleepIntervals(in: stages)
        let awake = stages["awake"] ?? []
        var result: [Date: TimeInterval] = [:]
        for session in Self.sleepSessions(asleep: asleep) {
            let wakeDay = calendar.startOfDay(for: session.end)
            guard wanted.contains(wakeDay) else { continue }
            let inSession = asleep.filter { $0.start < session.end && $0.end > session.start }
            let net = Self.sleepDurationSeconds(
                asleep: inSession,
                awake: awake,
                clippedTo: session) ?? 0
            result[wakeDay, default: 0] += net
        }
        return result
    }

    /// Stage minutes over the same wake-day window as
    /// `sleepDurationByWakeDay`: a stage interval belongs to the session it
    /// overlaps most (so in-bed edges around the night count with that night),
    /// or, with no overlapping session, to the day it ended. Unknown stage
    /// keys are dropped. Nil when nothing is attributed to the given days.
    static func sleepStageMinutes(
        stages: [String: [DateInterval]],
        days: [Date],
        calendar: Calendar) -> [String: Int]?
    {
        let wanted = Set(days)
        let sessions = Self.sleepSessions(asleep: Self.asleepIntervals(in: stages))
        var seconds: [String: TimeInterval] = [:]
        for (stage, intervals) in stages where Self.knownStageKeys.contains(stage) {
            for interval in intervals where interval.end > interval.start {
                var attributedDay = calendar.startOfDay(for: interval.end)
                var bestOverlap: TimeInterval = 0
                for session in sessions {
                    let overlap = min(interval.end, session.end)
                        .timeIntervalSince(max(interval.start, session.start))
                    if overlap > bestOverlap {
                        bestOverlap = overlap
                        attributedDay = calendar.startOfDay(for: session.end)
                    }
                }
                guard wanted.contains(attributedDay) else { continue }
                seconds[stage, default: 0] += interval.duration
            }
        }
        guard !seconds.isEmpty else { return nil }
        return seconds.mapValues(Self.roundedMinutes)
    }

    /// Merged workout sessions overlapping the range. Count is the number of
    /// merged sessions, not raw samples: the same workout recorded by watch
    /// and phone counts once, matching the merged, range-clipped duration.
    /// Nil when no workout overlaps the range.
    static func workoutSummary(
        intervals: [DateInterval],
        clippedTo range: DateInterval) -> (count: Int, duration: TimeInterval)?
    {
        let merged = Self.mergedIntervals(intervals: intervals, clippedTo: range)
        guard !merged.isEmpty else { return nil }
        return (merged.count, merged.reduce(0) { $0 + $1.duration })
    }

    /// One heart-rate sample reduced to what zone attribution needs.
    /// Watch samples are usually instantaneous (`start == end`).
    struct HeartRateSamplePoint: Equatable, Sendable {
        var start: Date
        var end: Date
        var bpm: Double
    }

    /// Zone seconds from heart-rate samples. An instantaneous sample is
    /// attributed the time until the next distinct sample, capped at
    /// `maximumAttribution` so a sparse background reading cannot claim hours;
    /// the final sample reuses the previous gap (also capped), or the cap
    /// itself when it is the only sample. A sample with an explicit duration
    /// keeps that duration. Allocation is in time order over a single cursor,
    /// so overlapping sources never double count: the earlier sample owns the
    /// shared span and a later instantaneous sample inside it is skipped.
    /// Nil when no sample contributes any time; individual zones may be 0.
    static func heartRateZoneSeconds(
        samples: [HeartRateSamplePoint],
        restingHeartRate: Double,
        range: DateInterval,
        maximumAttribution: TimeInterval = 5 * 60) -> [String: TimeInterval]?
    {
        guard restingHeartRate.isFinite, restingHeartRate > 0 else { return nil }
        let sorted = samples
            .filter { sample in
                sample.bpm.isFinite && sample.bpm > 0
                    && sample.start < range.end
                    && max(sample.end, sample.start) > range.start
                    && !(sample.end <= sample.start && sample.start < range.start)
            }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                if lhs.end != rhs.end { return lhs.end > rhs.end }
                return lhs.bpm < rhs.bpm
            }
        guard !sorted.isEmpty else { return nil }

        // Next/previous distinct start per sample, precomputed so attribution
        // stays linear at the sample cap.
        var nextDistinctStart = [Date?](repeating: nil, count: sorted.count)
        var upcoming: Date?
        for index in sorted.indices.reversed() {
            nextDistinctStart[index] = upcoming
            if index == 0 || sorted[index - 1].start < sorted[index].start {
                upcoming = sorted[index].start
            }
        }
        var previousDistinctStart = [Date?](repeating: nil, count: sorted.count)
        var previous: Date?
        for index in sorted.indices {
            previousDistinctStart[index] = previous
            if index + 1 == sorted.count || sorted[index + 1].start > sorted[index].start {
                previous = sorted[index].start
            }
        }

        var zones: [String: TimeInterval] = ["rest": 0, "fatBurn": 0, "cardio": 0, "peak": 0]
        var cursor = range.start
        var total: TimeInterval = 0
        for (index, sample) in sorted.enumerated() {
            let isInstantaneous = sample.end <= sample.start
            // Already covered by an earlier sample's span (duplicate source).
            if isInstantaneous, sample.start < cursor { continue }
            let allocationStart = max(sample.start, cursor, range.start)
            guard allocationStart < range.end else { continue }
            let allocationEnd: Date
            if isInstantaneous {
                let inferredEnd: Date
                if let next = nextDistinctStart[index] {
                    inferredEnd = min(next, sample.start.addingTimeInterval(maximumAttribution))
                } else if let previous = previousDistinctStart[index] {
                    let gap = sample.start.timeIntervalSince(previous)
                    inferredEnd = sample.start.addingTimeInterval(min(gap, maximumAttribution))
                } else {
                    inferredEnd = sample.start.addingTimeInterval(maximumAttribution)
                }
                allocationEnd = min(inferredEnd, range.end)
            } else {
                // A sample with an explicit duration keeps that duration:
                // the next sample does not truncate it. Samples starting
                // inside this span are merged by the cursor instead — an
                // instantaneous one is skipped above, a later duration
                // sample only counts from where this span ends — so
                // overlapping sources still never double count.
                allocationEnd = min(sample.end, range.end)
            }
            guard allocationEnd > allocationStart else { continue }
            let zone: String
            if sample.bpm <= restingHeartRate + 15 {
                zone = "rest"
            } else if sample.bpm <= restingHeartRate + 35 {
                zone = "fatBurn"
            } else if sample.bpm <= restingHeartRate + 55 {
                zone = "cardio"
            } else {
                zone = "peak"
            }
            let seconds = allocationEnd.timeIntervalSince(allocationStart)
            zones[zone, default: 0] += seconds
            total += seconds
            cursor = allocationEnd
        }
        return total > 0 ? zones : nil
    }

    private static func roundedMinutes(_ seconds: TimeInterval) -> Int {
        Int((seconds / 60).rounded())
    }

    private static func roundedPercent(_ fraction: Double) -> Double {
        // HealthKit stores SpO2 in percent units as a 0–1 fraction.
        let percent = fraction * 100
        return ((percent * 10).rounded()) / 10
    }

    /// Applies a newest-first sample cap, reporting whether anything was
    /// actually dropped. Callers fetch `limit + 1` samples so an exactly-at-
    /// cap result is not misreported as truncated; truncation is surfaced
    /// in the payload instead of silently understating the period.
    static func cappedSamples<T>(_ samples: [T], limit: Int) -> (samples: [T], truncated: Bool) {
        guard samples.count > limit else { return (samples, false) }
        return (Array(samples.prefix(limit)), true)
    }

    private func stepCount(in range: DateInterval) async throws -> Int? {
        let predicate = Self.quantityPredicate(type: HKQuantityType(.stepCount), range: range)
        let statistics = try await HKStatisticsQueryDescriptor(
            predicate: predicate,
            options: .cumulativeSum).result(for: self.healthStore)
        return statistics?.sumQuantity().map { Int($0.doubleValue(for: .count()).rounded()) }
    }

    private func restingHeartRate(in range: DateInterval) async throws -> Double? {
        let predicate = Self.quantityPredicate(type: HKQuantityType(.restingHeartRate), range: range)
        let statistics = try await HKStatisticsQueryDescriptor(
            predicate: predicate,
            options: .discreteAverage).result(for: self.healthStore)
        let beatsPerMinute = HKUnit.count().unitDivided(by: .minute())
        return statistics?.averageQuantity()?.doubleValue(for: beatsPerMinute)
    }

    private func hrv(in range: DateInterval) async throws -> Double? {
        let predicate = Self.quantityPredicate(
            type: HKQuantityType(.heartRateVariabilitySDNN),
            range: range)
        let statistics = try await HKStatisticsQueryDescriptor(
            predicate: predicate,
            options: .discreteAverage).result(for: self.healthStore)
        return statistics?.averageQuantity()?.doubleValue(for: .secondUnit(with: .milli))
    }

    private func oxygenSaturation(in range: DateInterval) async throws -> Double? {
        let predicate = Self.quantityPredicate(
            type: HKQuantityType(.oxygenSaturation),
            range: range)
        let statistics = try await HKStatisticsQueryDescriptor(
            predicate: predicate,
            options: .discreteAverage).result(for: self.healthStore)
        return statistics?.averageQuantity()?.doubleValue(for: .percent())
    }

    /// Per-day values for one quantity from a single bucketed collection
    /// query, keyed by local day start. Days without data are absent. The
    /// anchor is the first day's local midnight and buckets are calendar
    /// days, so DST days bucket correctly; a bucket is attributed to the
    /// local day its start falls in.
    private func dailyBuckets(
        type: HKQuantityTypeIdentifier,
        options: HKStatisticsOptions,
        unit: HKUnit,
        days: [DateInterval],
        range: DateInterval,
        calendar: Calendar) async throws -> [Date: Double]?
    {
        guard let firstDay = days.first else { return [:] }
        let predicate = Self.quantityPredicate(
            type: HKQuantityType(type),
            range: DateInterval(start: firstDay.start, end: range.end))
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: predicate,
            options: options,
            anchorDate: firstDay.start,
            intervalComponents: DateComponents(day: 1))
        let collection = try await descriptor.result(for: self.healthStore)
        let wanted = Set(days.map(\.start))
        var values: [Date: Double] = [:]
        for statistics in collection.statistics() {
            let day = calendar.startOfDay(for: statistics.startDate)
            guard wanted.contains(day) else { continue }
            let quantity = options == .cumulativeSum
                ? statistics.sumQuantity()
                : statistics.averageQuantity()
            if let quantity {
                values[day] = quantity.doubleValue(for: unit)
            }
        }
        return values
    }

    /// Stage wire keys ("inBed", "asleep", "awake", "asleepCore", "asleepDeep",
    /// "asleepREM") to merged intervals inside the range. Overlapping writes of the
    /// same stage merge; stages can still overlap each other. Unknown stages
    /// are skipped. Newest-first with a cap so a month of stage fragments
    /// cannot load unboundedly; the cap keeps the most recent data and
    /// `truncated` says whether older samples were dropped, so the payload
    /// never understates sleep silently.
    private func sleepStages(
        in range: DateInterval) async throws -> (stages: [String: [DateInterval]], truncated: Bool)
    {
        let predicate = HKQuery.predicateForSamples(
            withStart: range.start,
            end: range.end,
            options: [])
        let limit = 20_000
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
            sortDescriptors: [SortDescriptor(\HKCategorySample.startDate, order: .reverse)],
            limit: limit + 1)
        let fetched = try await descriptor.result(for: self.healthStore)
        let capped = Self.cappedSamples(fetched, limit: limit)
        var stages: [String: [DateInterval]] = [:]
        for sample in capped.samples {
            guard let value = HKCategoryValueSleepAnalysis(rawValue: sample.value),
                  let key = Self.sleepStageKey(for: value)
            else { continue }
            let interval = DateInterval(start: sample.startDate, end: sample.endDate)
            stages[key, default: []].append(interval)
        }
        let merged = stages.mapValues { intervals in
            Self.mergedIntervals(intervals: intervals, clippedTo: range)
        }
        return (merged, capped.truncated)
    }

    /// Heart-rate zones anchored to the measured resting heart rate: rest ≤ resting+15,
    /// fatBurn ≤ resting+35, cardio ≤ resting+55, peak above that. These are resting-relative
    /// approximations; a date-of-birth-anchored Karvonen split is a follow-up once age is
    /// readable without a new permission prompt. Returns nil without resting heart rate
    /// or samples.
    ///
    /// Samples are loaded newest-first under a cap rather than bucketed with
    /// `HKStatisticsCollectionQuery`: bucket averages would blur samples
    /// across zone thresholds, while the cap (far above a month of background
    /// readings plus workouts) only bites in pathological multi-source data,
    /// where it keeps the most recent samples and `truncated` reports that
    /// older samples were dropped instead of understating zones silently.
    private func heartRateZoneMinutes(
        in range: DateInterval,
        restingHeartRate: Double?) async throws -> (
            minutes: [String: Int],
            anchorSource: OpenClawHealthHeartRateZoneAnchorSource,
            truncated: Bool)?
    {
        // Today's resting heart rate often has no sample yet in the morning.
        // Fall back to the trailing 7-day average instead of dropping zones
        // entirely, and say so in the payload via anchorSource. A fallback
        // failure degrades zones to nil unless it is a global failure.
        let resting: Double
        let anchorSource: OpenClawHealthHeartRateZoneAnchorSource
        if let restingHeartRate {
            resting = restingHeartRate
            anchorSource = .period
        } else {
            let fallbackRange = DateInterval(
                start: range.end.addingTimeInterval(-7 * 24 * 60 * 60),
                end: range.end)
            let fallback: Double?
            do {
                fallback = try await self.restingHeartRate(in: fallbackRange)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isGlobalHealthError(error) { throw error }
                return nil
            }
            guard let fallback else { return nil }
            resting = fallback
            anchorSource = .recent7Days
        }
        let predicate = Self.quantityPredicate(type: HKQuantityType(.heartRate), range: range)
        let limit = 100_000
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.startDate, order: .reverse)],
            limit: limit + 1)
        let fetched = try await descriptor.result(for: self.healthStore)
        let capped = Self.cappedSamples(fetched, limit: limit)
        let samples = capped.samples
        guard !samples.isEmpty else { return nil }
        let beatsPerMinute = HKUnit.count().unitDivided(by: .minute())
        let points = samples.map {
            HeartRateSamplePoint(
                start: $0.startDate,
                end: $0.endDate,
                bpm: $0.quantity.doubleValue(for: beatsPerMinute))
        }
        guard let zones = Self.heartRateZoneSeconds(
            samples: points,
            restingHeartRate: resting,
            range: range)
        else { return nil }
        return (zones.mapValues(Self.roundedMinutes), anchorSource, capped.truncated)
    }

    private func workouts(in range: DateInterval) async throws -> (count: Int, duration: TimeInterval)? {
        // Overlapping workouts count, clipped to the range, so one that
        // started before the period still contributes its in-period part.
        let predicate = HKQuery.predicateForSamples(
            withStart: range.start,
            end: range.end,
            options: [])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [SortDescriptor(\HKWorkout.startDate, order: .reverse)],
            limit: 10_000)
        let samples = try await descriptor.result(for: self.healthStore)
        return Self.workoutSummary(
            intervals: samples.map { DateInterval(start: $0.startDate, end: $0.endDate) },
            clippedTo: range)
    }

    private static func quantityPredicate(
        type: HKQuantityType,
        range: DateInterval) -> HKSamplePredicate<HKQuantitySample>
    {
        let predicate = HKQuery.predicateForSamples(
            withStart: range.start,
            end: range.end,
            options: [])
        return .quantitySample(type: type, predicate: predicate)
    }
}
