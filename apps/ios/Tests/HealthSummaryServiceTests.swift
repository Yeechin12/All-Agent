import Foundation
import HealthKit
import OpenClawKit
import Testing
@testable import OpenClaw

struct HealthSummaryServiceTests {
    @Test func `authorization requests only the seven disclosed summary types`() {
        let identifiers = Set(HealthAuthorization.readTypes.map(\.identifier))

        #expect(identifiers == Set([
            "HKWorkoutTypeIdentifier",
            "HKQuantityTypeIdentifierStepCount",
            "HKCategoryTypeIdentifierSleepAnalysis",
            "HKQuantityTypeIdentifierRestingHeartRate",
            "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "HKQuantityTypeIdentifierOxygenSaturation",
            "HKQuantityTypeIdentifierHeartRate",
        ]))
    }

    @Test func `date range covers the current calendar day`() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-07-12T18:30:00Z"))

        let today = HealthSummaryService.dateRange(now: now, period: .today, calendar: calendar)

        #expect(today.end == now)
        #expect(calendar.component(.hour, from: today.start) == 0)
    }

    @Test func `week and month ranges start at day boundaries`() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let now = try #require(ISO8601DateFormatter().date(from: "2026-07-12T18:30:00Z"))
        let startOfToday = calendar.startOfDay(for: now)

        let week = HealthSummaryService.dateRange(now: now, period: .week, calendar: calendar)
        let month = HealthSummaryService.dateRange(now: now, period: .month, calendar: calendar)

        #expect(week.start == calendar.date(byAdding: .day, value: -6, to: startOfToday))
        #expect(month.start == calendar.date(byAdding: .day, value: -29, to: startOfToday))
        #expect(week.end == now)
        #expect(month.end == now)
        #expect(HealthSummaryService.dayRanges(period: .week, now: now, calendar: calendar).count == 7)
        #expect(HealthSummaryService.dayRanges(period: .month, now: now, calendar: calendar).count == 30)
    }

    @Test func `sleep stage wire keys match the payload contract`() throws {
        #expect(HealthSummaryService.sleepStageKey(for: .inBed) == "inBed")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepUnspecified) == "asleep")
        #expect(HealthSummaryService.sleepStageKey(for: .awake) == "awake")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepCore) == "asleepCore")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepDeep) == "asleepDeep")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepREM) == "asleepREM")
        #expect(HealthSummaryService.asleepStageKeys == ["asleep", "asleepCore", "asleepDeep", "asleepREM"])
        // A future stage must be skipped, never leaked as "unknown<rawValue>".
        let future = try #require(HKCategoryValueSleepAnalysis(rawValue: 99))
        #expect(HealthSummaryService.sleepStageKey(for: future) == nil)
    }

    @Test func `sleep intervals are clipped and merged before aggregation`() throws {
        let formatter = ISO8601DateFormatter()
        let range = try DateInterval(
            start: #require(formatter.date(from: "2026-07-12T00:00:00Z")),
            end: #require(formatter.date(from: "2026-07-12T12:00:00Z")))
        let intervals = try [
            DateInterval(
                start: #require(formatter.date(from: "2026-07-11T23:30:00Z")),
                end: #require(formatter.date(from: "2026-07-12T01:00:00Z"))),
            DateInterval(
                start: #require(formatter.date(from: "2026-07-12T00:30:00Z")),
                end: #require(formatter.date(from: "2026-07-12T02:00:00Z"))),
            DateInterval(
                start: #require(formatter.date(from: "2026-07-12T03:00:00Z")),
                end: #require(formatter.date(from: "2026-07-12T04:00:00Z"))),
        ]

        let duration = try #require(HealthSummaryService.mergedDuration(intervals: intervals, clippedTo: range))
        #expect(abs(duration - 3 * 60 * 60) < 0.001)
        #expect(HealthSummaryService.mergedDuration(intervals: [], clippedTo: range) == nil)
    }

    @Test func `sleep duration subtracts awake segments over a whole-night asleep interval`() throws {
        let formatter = ISO8601DateFormatter()
        let range = try DateInterval(
            start: #require(formatter.date(from: "2026-07-12T00:00:00Z")),
            end: #require(formatter.date(from: "2026-07-12T12:00:00Z")))
        // Third-party app: one 00:00-08:00 asleep interval, awake 02:00-02:30
        // and 05:00-05:15 written on top. Net sleep is 7h15m, not 8h.
        let asleep = try [DateInterval(
            start: #require(formatter.date(from: "2026-07-12T00:00:00Z")),
            end: #require(formatter.date(from: "2026-07-12T08:00:00Z")))]
        let awake = try [
            DateInterval(
                start: #require(formatter.date(from: "2026-07-12T02:00:00Z")),
                end: #require(formatter.date(from: "2026-07-12T02:30:00Z"))),
            DateInterval(
                start: #require(formatter.date(from: "2026-07-12T05:00:00Z")),
                end: #require(formatter.date(from: "2026-07-12T05:15:00Z"))),
        ]

        let duration = try #require(HealthSummaryService.sleepDurationSeconds(
            asleep: asleep,
            awake: awake,
            clippedTo: range))
        #expect(abs(duration - 7.25 * 60 * 60) < 0.001)
        // No awake segments: unchanged. Fully awake: nil, not zero-length sleep.
        let plain = try #require(HealthSummaryService.sleepDurationSeconds(
            asleep: asleep,
            awake: [],
            clippedTo: range))
        #expect(abs(plain - 8 * 60 * 60) < 0.001)
        #expect(HealthSummaryService.sleepDurationSeconds(
            asleep: asleep,
            awake: asleep,
            clippedTo: range) == nil)
    }

    @Test func `health errors map to stable codes`() {
        // Locked device: protected data inaccessible.
        let locked = HealthSummaryService.mappedHealthError(NSError(
            domain: HKErrorDomain,
            code: HKError.Code.errorDatabaseInaccessible.rawValue)) as NSError
        #expect(locked.localizedDescription.hasPrefix("HEALTH_LOCKED:"))

        // Unsupported device is unavailable, not locked: unlocking won't help.
        let unavailable = HealthSummaryService.mappedHealthError(NSError(
            domain: HKErrorDomain,
            code: HKError.Code.errorHealthDataUnavailable.rawValue)) as NSError
        #expect(unavailable.localizedDescription.hasPrefix("HEALTH_UNAVAILABLE:"))
        #expect(!unavailable.localizedDescription.hasPrefix("HEALTH_LOCKED:"))

        let denied = HealthSummaryService.mappedHealthError(NSError(
            domain: HKErrorDomain,
            code: HKError.Code.errorAuthorizationDenied.rawValue)) as NSError
        #expect(denied.localizedDescription.hasPrefix("HEALTH_UNAUTHORIZED:"))

        let other = HealthSummaryService.mappedHealthError(NSError(
            domain: "Other",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "boom"])) as NSError
        #expect(other.localizedDescription.hasPrefix("HEALTH_UNAVAILABLE:"))

        #expect(HealthSummaryService.disabledError().localizedDescription
            .hasPrefix("HEALTH_DISABLED:"))
        #expect(HealthAuthorization.currentScopeVersion == 2)
        #expect(HealthAuthorization.scopeVersionKey == "health.summary.scopeVersion")
    }

    @Test func `global health errors fail the summary while local ones degrade`() {
        for code in [
            HKError.Code.errorDatabaseInaccessible,
            .errorAuthorizationDenied,
            .errorAuthorizationNotDetermined,
            .errorHealthDataUnavailable,
        ] {
            #expect(HealthSummaryService.isGlobalHealthError(NSError(
                domain: HKErrorDomain,
                code: code.rawValue)))
        }
        #expect(!HealthSummaryService.isGlobalHealthError(NSError(
            domain: HKErrorDomain,
            code: HKError.Code.errorInvalidArgument.rawValue)))
        #expect(!HealthSummaryService.isGlobalHealthError(NSError(domain: "Other", code: 1)))
    }

    @Test func `dateISO is the local calendar date`() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        // 02:00 UTC is still the previous evening in Los Angeles.
        let instant = try #require(ISO8601DateFormatter().date(from: "2026-07-12T02:00:00Z"))
        #expect(HealthSummaryService.dateISO(for: instant, calendar: calendar) == "2026-07-11")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(identifier: "UTC"))
        #expect(HealthSummaryService.dateISO(for: instant, calendar: utc) == "2026-07-12")
    }

    private func instant(_ seconds: TimeInterval, bpm: Double) -> HealthSummaryService.HeartRateSamplePoint {
        let start = Date(timeIntervalSince1970: 1_700_000_000 + seconds)
        return .init(start: start, end: start, bpm: bpm)
    }

    private var zoneRange: DateInterval {
        DateInterval(
            start: Date(timeIntervalSince1970: 1_700_000_000),
            end: Date(timeIntervalSince1970: 1_700_000_000 + 86_400))
    }

    @Test func `instantaneous heart rate samples attribute capped time to zones`() throws {
        // Resting 60: rest <= 75, fatBurn <= 95, cardio <= 115, peak above.
        let zones = try #require(HealthSummaryService.heartRateZoneSeconds(
            samples: [
                self.instant(0, bpm: 70),
                self.instant(120, bpm: 90),
                self.instant(720, bpm: 130),
            ],
            restingHeartRate: 60,
            range: self.zoneRange))
        #expect(zones["rest"] == 120)
        // 10 minutes to the next sample, capped at 5.
        #expect(zones["fatBurn"] == 300)
        // Last sample reuses the previous gap, also capped.
        #expect(zones["peak"] == 300)
        #expect(zones["cardio"] == 0)
    }

    @Test func `heart rate zones merge overlapping sources without double counting`() throws {
        let duplicate = try #require(HealthSummaryService.heartRateZoneSeconds(
            samples: [
                self.instant(0, bpm: 70),
                self.instant(0, bpm: 130),
                self.instant(60, bpm: 70),
            ],
            restingHeartRate: 60,
            range: self.zoneRange))
        #expect(duplicate["rest"] == 120)
        #expect(duplicate["peak"] == 0)

        let start = self.zoneRange.start
        let explicit = try #require(HealthSummaryService.heartRateZoneSeconds(
            samples: [
                .init(start: start, end: start.addingTimeInterval(600), bpm: 100),
                self.instant(300, bpm: 130),
                self.instant(600, bpm: 70),
            ],
            restingHeartRate: 60,
            range: self.zoneRange))
        #expect(explicit["cardio"] == 600)
        #expect(explicit["peak"] == 0)
        #expect(explicit["rest"] == 300)
    }

    @Test func `heart rate zones are nil without usable samples`() {
        #expect(HealthSummaryService.heartRateZoneSeconds(
            samples: [],
            restingHeartRate: 60,
            range: self.zoneRange) == nil)
        #expect(HealthSummaryService.heartRateZoneSeconds(
            samples: [self.instant(-3600, bpm: 70)],
            restingHeartRate: 60,
            range: self.zoneRange) == nil)
        #expect(HealthSummaryService.heartRateZoneSeconds(
            samples: [self.instant(0, bpm: 70)],
            restingHeartRate: 0,
            range: self.zoneRange) == nil)
    }

    @Test func `sleep belongs to the wake day and stages share its window`() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try #require(calendar.date(from: DateComponents(
                year: 2026, month: 7, day: day, hour: hour, minute: minute)))
        }
        let stages: [String: [DateInterval]] = try [
            "inBed": [DateInterval(start: at(11, 22, 50), end: at(12, 7, 10))],
            "asleepCore": [DateInterval(start: at(11, 23), end: at(12, 3))],
            "asleepDeep": [DateInterval(start: at(12, 3), end: at(12, 7))],
            "awake": [DateInterval(start: at(12, 2), end: at(12, 2, 30))],
            "asleep": [DateInterval(start: at(12, 13), end: at(12, 14))],
            "unknown99": [DateInterval(start: at(12, 1), end: at(12, 2))],
        ]
        let day11 = try calendar.startOfDay(for: at(11, 12))
        let day12 = calendar.startOfDay(for: try at(12, 12))

        let byDay = HealthSummaryService.sleepDurationByWakeDay(
            stages: stages,
            days: [day11, day12],
            calendar: calendar)
        // Last night (8h minus 30m awake) plus the afternoon nap, all on the
        // wake day; nothing split onto the 11th at midnight.
        #expect(byDay[day11] == nil)
        #expect(byDay[day12] == 8.5 * 3600)

        let minutes = try #require(HealthSummaryService.sleepStageMinutes(
            stages: stages,
            days: [day12],
            calendar: calendar))
        #expect(minutes["asleepCore"] == 240)
        #expect(minutes["asleepDeep"] == 240)
        #expect(minutes["awake"] == 30)
        #expect(minutes["inBed"] == 500)
        #expect(minutes["asleep"] == 60)
        #expect(minutes["unknown99"] == nil)
    }

    @Test func `workouts merge overlaps and clip to the range`() throws {
        let formatter = ISO8601DateFormatter()
        func interval(_ start: String, _ end: String) throws -> DateInterval {
            try DateInterval(
                start: #require(formatter.date(from: start)),
                end: #require(formatter.date(from: end)))
        }
        let range = try interval("2026-07-12T00:00:00Z", "2026-07-12T12:00:00Z")
        let summary = try #require(HealthSummaryService.workoutSummary(
            intervals: try [
                interval("2026-07-11T23:00:00Z", "2026-07-12T01:00:00Z"),
                interval("2026-07-12T00:30:00Z", "2026-07-12T02:00:00Z"),
                interval("2026-07-12T03:00:00Z", "2026-07-12T04:00:00Z"),
            ],
            clippedTo: range))
        // Watch + phone recording the same workout merge into one session.
        #expect(summary.count == 2)
        #expect(summary.duration == 3 * 3600)
        #expect(HealthSummaryService.workoutSummary(intervals: [], clippedTo: range) == nil)
        #expect(HealthSummaryService.workoutSummary(
            intervals: try [interval("2026-07-10T03:00:00Z", "2026-07-10T04:00:00Z")],
            clippedTo: range) == nil)
    }

    @Test func `cancelling one enable waiter does not poison the shared prompt`() async throws {
        let prompt = HealthPromptFake()
        let coordinator = HealthEnableCoordinator(startPrompt: prompt.starter)
        let generation = coordinator.beginEnable()
        let first = Task { try await coordinator.awaitPrompt() }
        let second = Task { try await coordinator.awaitPrompt() }
        await Self.waitUntil { coordinator.waiterCount == 2 && prompt.startCount == 1 }

        first.cancel()
        switch await first.result {
        case .success:
            Issue.record("Cancelled waiter unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        prompt.finish(.success(true))
        #expect(try await second.value)
        var committed = false
        #expect(coordinator.commit(generation: generation) { committed = true })
        #expect(committed)
        #expect(prompt.startCount == 1)
    }

    @Test func `disable invalidates in-flight enable and re-enable joins the same prompt`() async throws {
        let prompt = HealthPromptFake()
        let coordinator = HealthEnableCoordinator(startPrompt: prompt.starter)
        let staleGeneration = coordinator.beginEnable()
        let stale = Task { try await coordinator.awaitPrompt() }
        await Self.waitUntil { coordinator.waiterCount == 1 && prompt.startCount == 1 }

        var disabled = false
        coordinator.disable { disabled = true }
        #expect(disabled)
        switch await stale.result {
        case .success:
            Issue.record("Waiter from before disable unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        // The prompt returning later cannot commit for the stale generation.
        #expect(!coordinator.commit(generation: staleGeneration) {})

        let freshGeneration = coordinator.beginEnable()
        #expect(freshGeneration != staleGeneration)
        let fresh = Task { try await coordinator.awaitPrompt() }
        await Self.waitUntil { coordinator.waiterCount == 1 }
        // Same on-screen prompt, not a second one.
        #expect(prompt.startCount == 1)
        prompt.finish(.success(true))
        #expect(try await fresh.value)
        #expect(coordinator.commit(generation: freshGeneration) {})

        // After completion the slot is clear: the next caller starts a fresh
        // prompt instead of inheriting the finished result.
        let next = Task { try await coordinator.awaitPrompt() }
        await Self.waitUntil { prompt.startCount == 2 }
        prompt.finish(.success(false))
        #expect(try await next.value == false)
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Condition never became true")
    }
}

/// Records shared-prompt starts and lets a test finish them by hand.
private final class HealthPromptFake: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@Sendable (Result<Bool, any Error>) -> Void] = []
    private var starts = 0

    var startCount: Int {
        self.lock.withLock { self.starts }
    }

    var starter: HealthEnableCoordinator.PromptStarter {
        { [self] completion in
            self.lock.withLock {
                self.starts += 1
                self.completions.append(completion)
            }
        }
    }

    func finish(_ result: Result<Bool, any Error>) {
        let completion: (@Sendable (Result<Bool, any Error>) -> Void)? = self.lock.withLock {
            self.completions.isEmpty ? nil : self.completions.removeFirst()
        }
        completion?(result)
    }
}
