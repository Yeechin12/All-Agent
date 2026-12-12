import Foundation
import HealthKit
import OpenClawKit

/// Coordinates one shared HealthKit authorization prompt for concurrent
/// `enable()` callers without letting any single caller poison the others.
///
/// The prompt itself is shared (HealthKit must never see two at once), but
/// every caller waits on its own continuation: cancelling one caller, or
/// `disable()` invalidating the current generation, resumes only the affected
/// waiters and never commits the sharing switch for them. A caller that
/// re-enables while a prompt from before a `disable()` is still on screen
/// joins that same prompt under the new generation instead of stacking a
/// second one. The in-flight slot is cleared before waiters resume, so a
/// caller arriving after completion starts fresh rather than inheriting the
/// finished prompt's result.
final class HealthEnableCoordinator: @unchecked Sendable {
    typealias PromptStarter = @Sendable (@Sendable (Result<Bool, any Error>) -> Void) -> Void

    private let lock = NSLock()
    private let startPrompt: PromptStarter
    private var generationValue: UInt64 = 0
    private var waiters: [UUID: CheckedContinuation<Bool, any Error>] = [:]
    private var promptToken: UUID?
    private var promptStarted = false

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
    /// that has not actually started yet is dropped so it never appears after
    /// revocation; one already on screen stays joinable by a later re-enable,
    /// but its result can no longer commit for the cancelled waiters.
    func disable(write: () -> Void) {
        let pending: [CheckedContinuation<Bool, any Error>]
        self.lock.lock()
        self.generationValue &+= 1
        write()
        pending = Array(self.waiters.values)
        self.waiters.removeAll()
        if !self.promptStarted {
            self.promptToken = nil
        }
        self.lock.unlock()
        for continuation in pending {
            continuation.resume(throwing: CancellationError())
        }
    }

    /// Joins the in-flight prompt, or starts it if this is the first waiter.
    /// Throws `CancellationError` if this caller is cancelled or a `disable()`
    /// invalidates it while waiting; other waiters are unaffected.
    func awaitPrompt() async throws -> Bool {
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
                self.waiters[waiterID] = continuation
                if self.promptToken == nil {
                    let token = UUID()
                    self.promptToken = token
                    self.promptStarted = false
                    tokenToStart = token
                }
                self.lock.unlock()
                if let tokenToStart {
                    self.startPromptIfCurrent(token: tokenToStart)
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(waiterID)
        }
    }

    private func cancelWaiter(_ waiterID: UUID) {
        let continuation = self.lock.withLock { self.waiters.removeValue(forKey: waiterID) }
        continuation?.resume(throwing: CancellationError())
    }

    private func startPromptIfCurrent(token: UUID) {
        let shouldStart = self.lock.withLock { () -> Bool in
            guard self.promptToken == token, !self.promptStarted else { return false }
            self.promptStarted = true
            return true
        }
        guard shouldStart else { return }
        self.startPrompt { [weak self] result in
            self?.finishPrompt(token: token, result: result)
        }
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
        self.promptStarted = false
        pending = Array(self.waiters.values)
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
    /// enabled under an older scope are re-asked for just the new types the
    /// next time `enable()` runs (HealthKit only prompts for undecided types).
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

    private static let coordinator = HealthEnableCoordinator { completion in
        Task { @MainActor in
            let store = HKHealthStore()
            let readTypes = HealthAuthorization.readTypes
            let errorBox = HealthPromptErrorBox()
            // The shared prompt deliberately has no single caller's isCurrent:
            // each waiter applies its own currency/cancellation/generation
            // check before committing, so one stale caller cannot cancel the
            // prompt out from under a fresh one.
            let granted = await PermissionRequestBridge.awaitRequest(isCurrent: { true }) { bridgeCompletion in
                store.requestAuthorization(toShare: [], read: readTypes) { @Sendable success, error in
                    if let error { errorBox.store(error) }
                    bridgeCompletion(success && error == nil)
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

    @MainActor
    static func enable(isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) async throws {
        guard self.isAvailable else {
            throw NSError(domain: "Health", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "HEALTH_UNAVAILABLE: Health data is unavailable on this device.",
            ])
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let generation = self.coordinator.beginEnable()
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
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        if status == .unnecessary {
            guard self.coordinator.commit(generation: generation, write: self.writeEnabled) else {
                throw CancellationError()
            }
            return
        }
        let granted = try await self.coordinator.awaitPrompt()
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
    /// bumps the generation and cancels in-flight enable waiters so a prompt
    /// returning afterwards cannot turn the switch back on.
    static func disable() {
        self.coordinator.disable {
            UserDefaults.standard.removeObject(forKey: self.enabledKey)
        }
    }
}

protocol HealthSummaryServicing: Sendable {
    func summary(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload
}

actor HealthSummaryService: HealthSummaryServicing {
    private let healthStore = HKHealthStore()
    /// Same-period summaries coalesce onto one query set. Joiners still apply
    /// their own revocation check before receiving the shared result.
    private var inFlight: [
        OpenClawHealthSummaryPeriod: (token: UUID, task: Task<OpenClawHealthSummaryPayload, any Error>)
    ] = [:]

    func summary(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload {
        let generation = HealthAuthorization.generation
        guard HealthAuthorization.isEnabled else {
            throw Self.disabledError()
        }
        if let existing = self.inFlight[params.period] {
            do {
                let payload = try await existing.task.value
                try Self.checkStillEnabled(generation: generation)
                guard !Task.isCancelled else { throw CancellationError() }
                return payload
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Self.mappedHealthError(error)
            }
        }
        let task = Task { try await self.summaryImpl(params: params, generation: generation) }
        let token = UUID()
        self.inFlight[params.period] = (token, task)
        do {
            let payload = try await task.value
            if self.inFlight[params.period]?.token == token {
                self.inFlight[params.period] = nil
            }
            try Self.checkStillEnabled(generation: generation)
            guard !Task.isCancelled else { throw CancellationError() }
            return payload
        } catch is CancellationError {
            if self.inFlight[params.period]?.token == token {
                self.inFlight[params.period] = nil
            }
            throw CancellationError()
        } catch {
            if self.inFlight[params.period]?.token == token {
                self.inFlight[params.period] = nil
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

        // Sleep is queried once, widened 18 hours before the period so the
        // night that woke on the first day is whole, and shared by the period
        // total, the stage breakdown, and every daily point.
        let sleepRange = DateInterval(
            start: range.start.addingTimeInterval(-18 * 60 * 60),
            end: range.end)
        let stages = try await self.degradedValue {
            try await self.sleepStages(in: sleepRange)
        }
        let sleepByDay = stages.map {
            Self.sleepDurationByWakeDay(stages: $0, days: dayStarts, calendar: calendar)
        } ?? [:]
        let sleepStageMinutes = stages.flatMap {
            Self.sleepStageMinutes(stages: $0, days: dayStarts, calendar: calendar)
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
            daily: daily)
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
                var end = min(sample.end, range.end)
                if let next = nextDistinctStart[index], next > allocationStart {
                    end = min(end, next)
                }
                allocationEnd = end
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
    /// cannot load unboundedly; the cap keeps the most recent data.
    private func sleepStages(in range: DateInterval) async throws -> [String: [DateInterval]]? {
        let predicate = HKQuery.predicateForSamples(
            withStart: range.start,
            end: range.end,
            options: [])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
            sortDescriptors: [SortDescriptor(\HKCategorySample.startDate, order: .reverse)],
            limit: 20_000)
        let samples = try await descriptor.result(for: self.healthStore)
        var stages: [String: [DateInterval]] = [:]
        for sample in samples {
            guard let value = HKCategoryValueSleepAnalysis(rawValue: sample.value),
                  let key = Self.sleepStageKey(for: value)
            else { continue }
            let interval = DateInterval(start: sample.startDate, end: sample.endDate)
            stages[key, default: []].append(interval)
        }
        return stages.mapValues { intervals in
            Self.mergedIntervals(intervals: intervals, clippedTo: range)
        }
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
    /// where it keeps the most recent samples.
    private func heartRateZoneMinutes(
        in range: DateInterval,
        restingHeartRate: Double?) async throws -> (
            minutes: [String: Int],
            anchorSource: OpenClawHealthHeartRateZoneAnchorSource)?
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
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [SortDescriptor(\HKQuantitySample.startDate, order: .reverse)],
            limit: 100_000)
        let samples = try await descriptor.result(for: self.healthStore)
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
        return (zones.mapValues(Self.roundedMinutes), anchorSource)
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
