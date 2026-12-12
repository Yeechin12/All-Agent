import Foundation
import HealthKit
import OpenClawKit

enum HealthAuthorization {
    static let enabledKey = "health.summary.enabled"

    static var isAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    static var isEnabled: Bool {
        self.isAvailable && UserDefaults.standard.bool(forKey: self.enabledKey)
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

    /// Coalesces concurrent enable() calls so HealthKit never sees two
    /// requestAuthorization prompts at once (e.g. a cancelled web request
    /// racing a fresh native toggle).
    @MainActor private static var enableInFlight: (token: UUID, task: Task<Bool, Never>)?

    @MainActor
    static func enable(isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) async throws {
        guard self.isAvailable else {
            throw NSError(domain: "Health", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "HEALTH_UNAVAILABLE: Health data is unavailable on this device.",
            ])
        }
        let granted: Bool
        if let inFlight = self.enableInFlight {
            granted = await inFlight.task.value
        } else {
            let store = HKHealthStore()
            let readTypes = self.readTypes
            let task = Task { @MainActor in
                await PermissionRequestBridge.awaitRequest(isCurrent: isCurrent) { completion in
                    store.requestAuthorization(toShare: [], read: readTypes) { success, error in
                        completion(success && error == nil)
                    }
                }
            }
            let token = UUID()
            self.enableInFlight = (token, task)
            granted = await task.value
            if self.enableInFlight?.token == token {
                self.enableInFlight = nil
            }
        }
        guard granted else {
            if Task.isCancelled || !isCurrent() {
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
        UserDefaults.standard.set(true, forKey: self.enabledKey)
    }

    static func disable() {
        UserDefaults.standard.removeObject(forKey: self.enabledKey)
    }
}

protocol HealthSummaryServicing: Sendable {
    func summary(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload
}

actor HealthSummaryService: HealthSummaryServicing {
    private let healthStore = HKHealthStore()

    func summary(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload {
        do {
            return try await self.summaryImpl(params: params)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mappedHealthError(error)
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
        case .errorHealthDataUnavailable, .errorDatabaseInaccessible:
            message = "HEALTH_LOCKED: Health data is unavailable while the device is locked; retry after unlock"
        case .errorAuthorizationDenied, .errorAuthorizationNotDetermined:
            message = "HEALTH_UNAUTHORIZED: HealthKit read authorization is not granted"
        default:
            message = "HEALTH_UNAVAILABLE: \(error.localizedDescription)"
        }
        return NSError(domain: "Health", code: 4, userInfo: [
            NSLocalizedDescriptionKey: message,
        ])
    }

    private func summaryImpl(params: OpenClawHealthSummaryParams) async throws -> OpenClawHealthSummaryPayload {
        guard HealthAuthorization.isEnabled else {
            throw NSError(domain: "Health", code: 2, userInfo: [
                NSLocalizedDescriptionKey:
                    "HEALTH_ACCESS_DISABLED: enable Apple Health Summaries in OpenClaw Settings",
            ])
        }

        let now = Date()
        let calendar = Calendar.current
        let range = Self.dateRange(now: now, period: params.period, calendar: calendar)
        let stepCount = try await self.stepCount(in: range)
        let sleepDuration = try await self.sleepDuration(in: range)
        let restingHeartRate = try await self.restingHeartRate(in: range)
        let workouts = try await self.workouts(in: range)
        let hrv = try await self.hrv(in: range)
        let oxygenSaturation = try await self.oxygenSaturation(in: range)
        let sleepStageMinutes = try await self.sleepStageMinutes(in: range)
        let heartRateZones = try await self.heartRateZoneMinutes(
            in: range,
            restingHeartRate: restingHeartRate)
        let daily = try await self.dailySeries(
            period: params.period,
            now: now,
            calendar: calendar)
        let formatter = ISO8601DateFormatter()

        return OpenClawHealthSummaryPayload(
            period: params.period,
            startISO: formatter.string(from: range.start),
            endISO: formatter.string(from: range.end),
            timeZoneIdentifier: TimeZone.current.identifier,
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
    /// day boundary so daily buckets align with calendar days.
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

    /// Wire keys for sleep stages, matching the `sleepStageMinutes` contract in
    /// HealthCommands. `asleepUnspecified` keeps the historical "asleep" key.
    static func sleepStageKey(for value: HKCategoryValueSleepAnalysis) -> String {
        switch value {
        case .inBed: "inBed"
        case .asleepUnspecified: "asleep"
        case .awake: "awake"
        case .asleepCore: "asleepCore"
        case .asleepDeep: "asleepDeep"
        case .asleepREM: "asleepREM"
        @unknown default: "unknown\(value.rawValue)"
        }
    }

    /// Stage keys that count toward total sleep duration.
    static let asleepStageKeys: Set<String> = ["asleep", "asleepCore", "asleepDeep", "asleepREM"]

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
        }.sorted { $0.start < $1.start }
        guard var current = clipped.first else { return [] }
        var merged: [DateInterval] = []
        for interval in clipped.dropFirst() {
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

    /// Stage wire keys ("inBed", "asleep", "awake", "asleepCore", "asleepDeep",
    /// "asleepREM") to merged intervals inside the range. Overlapping writes of the
    /// same stage merge; stages can still overlap each other.
    private func sleepStages(in range: DateInterval) async throws -> [String: [DateInterval]] {
        let predicate = HKQuery.predicateForSamples(
            withStart: range.start,
            end: range.end,
            options: [])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
            sortDescriptors: [],
            limit: nil)
        let samples = try await descriptor.result(for: self.healthStore)
        var stages: [String: [DateInterval]] = [:]
        for sample in samples {
            guard let value = HKCategoryValueSleepAnalysis(rawValue: sample.value) else { continue }
            let interval = DateInterval(start: sample.startDate, end: sample.endDate)
            stages[Self.sleepStageKey(for: value), default: []].append(interval)
        }
        return stages.mapValues { intervals in
            Self.mergedIntervals(intervals: intervals, clippedTo: range)
        }
    }

    private func sleepDuration(in range: DateInterval) async throws -> TimeInterval? {
        let stages = try await self.sleepStages(in: range)
        let asleepIntervals = stages.compactMap { stage, intervals -> [DateInterval]? in
            guard Self.asleepStageKeys.contains(stage) else { return nil }
            return intervals
        }.flatMap(\.self)
        let awakeIntervals = stages["awake"] ?? []
        // Sleep stages and sources can overlap. Merge intervals so a minute is
        // never counted twice, and subtract awake segments so time awake in
        // bed (often written over a whole-night asleep interval by third-party
        // apps) is not counted as sleep.
        return Self.sleepDurationSeconds(
            asleep: asleepIntervals,
            awake: awakeIntervals,
            clippedTo: range)
    }

    private func sleepStageMinutes(in range: DateInterval) async throws -> [String: Int]? {
        let stages = try await self.sleepStages(in: range)
        guard !stages.isEmpty else { return nil }
        var minutes: [String: Int] = [:]
        for (stage, intervals) in stages {
            minutes[stage] = Self.mergedDuration(intervals: intervals, clippedTo: range)
                .map(Self.roundedMinutes)
        }
        return minutes.isEmpty ? nil : minutes
    }

    /// Heart-rate zones anchored to the measured resting heart rate: rest ≤ resting+15,
    /// fatBurn ≤ resting+35, cardio ≤ resting+55, peak above that. These are resting-relative
    /// approximations; a date-of-birth-anchored Karvonen split is a follow-up once age is
    /// readable without a new permission prompt. Returns nil without resting heart rate
    /// or samples.
    private func heartRateZoneMinutes(
        in range: DateInterval,
        restingHeartRate: Double?) async throws -> (minutes: [String: Int], anchorSource: String)?
    {
        // Today's resting heart rate often has no sample yet in the morning.
        // Fall back to the trailing 7-day average instead of dropping zones
        // entirely, and say so in the payload via anchorSource.
        let resting: Double
        let anchorSource: String
        if let restingHeartRate {
            resting = restingHeartRate
            anchorSource = "period"
        } else {
            let fallbackRange = DateInterval(
                start: range.end.addingTimeInterval(-7 * 24 * 60 * 60),
                end: range.end)
            guard let fallback = try await self.restingHeartRate(in: fallbackRange) else {
                return nil
            }
            resting = fallback
            anchorSource = "recent7Days"
        }
        let predicate = Self.quantityPredicate(type: HKQuantityType(.heartRate), range: range)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [predicate],
            sortDescriptors: [],
            limit: nil)
        let samples = try await descriptor.result(for: self.healthStore)
        guard !samples.isEmpty else { return nil }
        let beatsPerMinute = HKUnit.count().unitDivided(by: .minute())
        var zones: [String: Double] = ["rest": 0, "fatBurn": 0, "cardio": 0, "peak": 0]
        for sample in samples {
            let bpm = sample.quantity.doubleValue(for: beatsPerMinute)
            let start = max(sample.startDate, range.start)
            let end = min(sample.endDate, range.end)
            guard end > start else { continue }
            let zone: String
            if bpm <= resting + 15 {
                zone = "rest"
            } else if bpm <= resting + 35 {
                zone = "fatBurn"
            } else if bpm <= resting + 55 {
                zone = "cardio"
            } else {
                zone = "peak"
            }
            zones[zone, default: 0] += end.timeIntervalSince(start)
        }
        let minutes = zones.mapValues { Self.roundedMinutes($0) }
        return minutes.isEmpty ? nil : (minutes, anchorSource)
    }

    /// Per-day series (steps, sleep, resting heart rate, HRV) over the period.
    /// Days with no data keep their slot with nil fields so the series stays
    /// calendar-aligned.
    private func dailySeries(
        period: OpenClawHealthSummaryPeriod,
        now: Date,
        calendar: Calendar) async throws -> [OpenClawHealthDailyPoint]
    {
        let formatter = ISO8601DateFormatter()
        var points: [OpenClawHealthDailyPoint] = []
        for day in Self.dayRanges(period: period, now: now, calendar: calendar) {
            let stepCount = try await self.stepCount(in: day)
            let sleepDuration = try await self.sleepDuration(in: day)
            let restingHeartRate = try await self.restingHeartRate(in: day)
            let hrv = try await self.hrv(in: day)
            points.append(
                OpenClawHealthDailyPoint(
                    dateISO: formatter.string(from: day.start),
                    stepCount: stepCount,
                    sleepDurationMinutes: sleepDuration.map(Self.roundedMinutes),
                    restingHeartRateBpm: restingHeartRate.map { ($0 * 10).rounded() / 10 },
                    hrvMs: hrv.map { ($0 * 10).rounded() / 10 }))
        }
        return points
    }

    private func workouts(in range: DateInterval) async throws -> (count: Int, duration: TimeInterval)? {
        let predicate = HKQuery.predicateForSamples(
            withStart: range.start,
            end: range.end,
            options: .strictStartDate)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [],
            limit: nil)
        let samples = try await descriptor.result(for: self.healthStore)
        guard !samples.isEmpty else { return nil }
        let duration = samples.reduce(0) { $0 + $1.duration }
        return (samples.count, duration)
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
