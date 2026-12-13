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
        let first = Task { try await coordinator.awaitPrompt(generation: generation) }
        let second = Task { try await coordinator.awaitPrompt(generation: generation) }
        await Self.waitUntil { coordinator.waiterCount == 2 && prompt.startCount == 1 }

        first.cancel()
        switch await first.result {
        case .success:
            Issue.record("Cancelled waiter unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        // One waiter remains, so the prompt may still be submitted for it.
        #expect(prompt.beginLatest())
        #expect(prompt.submittedCount == 1)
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
        let stale = Task { try await coordinator.awaitPrompt(generation: staleGeneration) }
        await Self.waitUntil { coordinator.waiterCount == 1 && prompt.startCount == 1 }
        // The system prompt is actually on screen before the disable, so a
        // re-enable joins it instead of stacking a second one.
        #expect(prompt.beginLatest())
        #expect(coordinator.promptRequestIsSubmitted)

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
        let fresh = Task { try await coordinator.awaitPrompt(generation: freshGeneration) }
        await Self.waitUntil { coordinator.waiterCount == 1 }
        // Same on-screen prompt, not a second one.
        #expect(prompt.startCount == 1)
        prompt.finish(.success(true))
        #expect(try await fresh.value)
        #expect(coordinator.commit(generation: freshGeneration) {})

        // After completion the slot is clear: the next caller starts a fresh
        // prompt instead of inheriting the finished result.
        let next = Task { try await coordinator.awaitPrompt(generation: coordinator.generation) }
        await Self.waitUntil { prompt.startCount == 2 }
        prompt.finish(.success(false))
        #expect(try await next.value == false)
    }

    @Test func `disable before prompt submission prevents the prompt from appearing`() async throws {
        let prompt = HealthPromptFake()
        let coordinator = HealthEnableCoordinator(startPrompt: prompt.starter)
        let generation = coordinator.beginEnable()
        let waiter = Task { try await coordinator.awaitPrompt(generation: generation) }
        // Starter scheduled (main-actor hop still pending) but the system
        // request not yet submitted when the switch is turned off.
        await Self.waitUntil { coordinator.waiterCount == 1 && prompt.startCount == 1 }
        #expect(!coordinator.promptRequestIsSubmitted)

        coordinator.disable {}
        switch await waiter.result {
        case .success:
            Issue.record("Waiter from before disable unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        // The scheduled starter reaching its gate now must refuse: no
        // requestAuthorization call, no late prompt.
        #expect(!prompt.beginLatest())
        #expect(prompt.submittedCount == 0)

        // A fresh enable afterwards starts a new prompt normally.
        let freshGeneration = coordinator.beginEnable()
        let fresh = Task { try await coordinator.awaitPrompt(generation: freshGeneration) }
        await Self.waitUntil { coordinator.waiterCount == 1 && prompt.startCount == 2 }
        #expect(prompt.beginLatest())
        #expect(prompt.submittedCount == 1)
        prompt.finish(.success(true))
        #expect(try await fresh.value)
    }

    @Test func `cancelling the only enable waiter before submission prevents the prompt`() async throws {
        let prompt = HealthPromptFake()
        let coordinator = HealthEnableCoordinator(startPrompt: prompt.starter)
        let generation = coordinator.beginEnable()
        let waiter = Task { try await coordinator.awaitPrompt(generation: generation) }
        await Self.waitUntil { coordinator.waiterCount == 1 && prompt.startCount == 1 }

        waiter.cancel()
        switch await waiter.result {
        case .success:
            Issue.record("Cancelled waiter unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        #expect(!prompt.beginLatest())
        #expect(prompt.submittedCount == 0)
    }

    @Test func `enable that was still preparing during disable cannot start a prompt`() async throws {
        let prompt = HealthPromptFake()
        let coordinator = HealthEnableCoordinator(startPrompt: prompt.starter)
        // Captured before the consent/status-check phase; the disable lands
        // during that phase, before this caller ever became a waiter.
        let staleGeneration = coordinator.beginEnable()
        coordinator.disable {}

        do {
            _ = try await coordinator.awaitPrompt(generation: staleGeneration)
            Issue.record("Stale-generation enable unexpectedly joined a prompt")
        } catch is CancellationError {
            // Expected: rejected at join, starter never scheduled.
        }
        #expect(prompt.startCount == 0)
        #expect(prompt.submittedCount == 0)
    }

    @Test func `duration heart rate samples keep their duration and merge overlaps`() throws {
        let start = self.zoneRange.start
        // A 10-minute cardio sample is not truncated by the instantaneous
        // peak sample inside it; that sample is merged away, and the rest
        // sample at its end counts from there.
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

        // Two overlapping duration sources: the earlier owns the shared
        // span, the later counts only its remainder. No double counting.
        let overlapping = try #require(HealthSummaryService.heartRateZoneSeconds(
            samples: [
                .init(start: start, end: start.addingTimeInterval(600), bpm: 100),
                .init(
                    start: start.addingTimeInterval(300),
                    end: start.addingTimeInterval(900),
                    bpm: 130),
            ],
            restingHeartRate: 60,
            range: self.zoneRange))
        #expect(overlapping["cardio"] == 600)
        #expect(overlapping["peak"] == 300)

        // A duration sample that started before the range counts its
        // in-range remainder in full, not truncated by the next sample.
        let clipped = try #require(HealthSummaryService.heartRateZoneSeconds(
            samples: [
                .init(
                    start: start.addingTimeInterval(-300),
                    end: start.addingTimeInterval(300),
                    bpm: 100),
                self.instant(120, bpm: 130),
            ],
            restingHeartRate: 60,
            range: self.zoneRange))
        #expect(clipped["cardio"] == 300)
        #expect(clipped["peak"] == 0)
    }

    @Test func `summary coalescing joins only the same generation`() async throws {
        let coalescer = HealthSummaryCoalescer<Int>()
        let state = CoalescerStateFake(generation: 1)
        let gate = SummaryGateFake()
        let first = try #require(coalescer.acquire(
            period: .today,
            generation: 1,
            isGenerationCurrent: { state.generation == 1 },
            start: {
                state.recordStart()
                return Task { try await gate.wait(); return 7 }
            }))
        #expect(first.isOwner)
        let joined = try #require(coalescer.acquire(
            period: .today,
            generation: 1,
            isGenerationCurrent: { state.generation == 1 },
            start: {
                state.recordStart()
                return Task { 9 }
            }))
        #expect(!joined.isOwner)
        #expect(joined.token == first.token)
        #expect(state.starts == 1)

        // Revoke + re-enable: a request from the old generation neither
        // joins nor cancels the in-flight slot.
        state.generation = 2
        let stale = coalescer.acquire(
            period: .today,
            generation: 1,
            isGenerationCurrent: { state.generation == 1 },
            start: {
                state.recordStart()
                return Task { 9 }
            })
        #expect(stale == nil)
        #expect(state.starts == 1)
        gate.open()
        #expect(try await first.task.value == 7)
        coalescer.finish(period: .today, token: first.token)
        #expect(coalescer.inFlightPeriods.isEmpty)
    }

    @Test func `re-enabled summary supersedes and cancels the revoked task`() async throws {
        let coalescer = HealthSummaryCoalescer<Int>()
        let state = CoalescerStateFake(generation: 1)
        let old = try #require(coalescer.acquire(
            period: .week,
            generation: 1,
            isGenerationCurrent: { state.generation == 1 },
            start: {
                Task {
                    try await Task.sleep(for: .seconds(60))
                    return 1
                }
            }))
        // Revoked and re-enabled before the old queries finished: the new
        // request starts fresh instead of inheriting HEALTH_DISABLED from
        // the old task, and the old task is cancelled.
        state.generation = 2
        let fresh = try #require(coalescer.acquire(
            period: .week,
            generation: 2,
            isGenerationCurrent: { state.generation == 2 },
            start: { Task { 2 } }))
        #expect(fresh.isOwner)
        #expect(fresh.token != old.token)
        switch await old.task.result {
        case .success:
            Issue.record("Superseded task unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        #expect(try await fresh.task.value == 2)
        // The old owner finishing late must not clear the fresh slot.
        coalescer.finish(period: .week, token: old.token)
        #expect(coalescer.inFlightPeriods == [.week])
        coalescer.finish(period: .week, token: fresh.token)
        #expect(coalescer.inFlightPeriods.isEmpty)
    }

    @Test func `revocation cancels in-flight summary queries`() async throws {
        let coalescer = HealthSummaryCoalescer<Int>()
        let acquisition = try #require(coalescer.acquire(
            period: .month,
            generation: 1,
            isGenerationCurrent: { true },
            start: {
                Task {
                    try await Task.sleep(for: .seconds(60))
                    return 1
                }
            }))
        coalescer.cancelAll()
        #expect(coalescer.inFlightPeriods.isEmpty)
        switch await acquisition.task.result {
        case .success:
            Issue.record("Revoked query task unexpectedly succeeded")
        case .failure(let error):
            #expect(error is CancellationError)
        }
    }

    @Test func `sample cap reports truncation only when samples are dropped`() {
        let exact = HealthSummaryService.cappedSamples([1, 2, 3], limit: 3)
        #expect(exact.samples == [1, 2, 3])
        #expect(!exact.truncated)
        // Callers fetch limit + 1 newest-first: the extra oldest sample is
        // the proof of truncation and is the one dropped.
        let over = HealthSummaryService.cappedSamples([1, 2, 3, 4], limit: 3)
        #expect(over.samples == [1, 2, 3])
        #expect(over.truncated)
        let under = HealthSummaryService.cappedSamples([1], limit: 3)
        #expect(under.samples == [1])
        #expect(!under.truncated)
    }

    @Test func `payload carries explicit truncation flags and old payloads still decode`() throws {
        let payload = OpenClawHealthSummaryPayload(
            period: .month,
            startISO: "2026-06-13T00:00:00Z",
            endISO: "2026-07-12T00:00:00Z",
            timeZoneIdentifier: "UTC",
            stepCount: 1,
            sleepDurationMinutes: 2,
            restingHeartRateBpm: 60,
            workoutCount: 0,
            workoutDurationMinutes: 0,
            sleepSamplesTruncated: true,
            heartRateSamplesTruncated: false)
        let data = try JSONEncoder().encode(payload)
        let object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["sleepSamplesTruncated"] as? Bool == true)
        #expect(object["heartRateSamplesTruncated"] as? Bool == false)
        let roundTripped = try JSONDecoder().decode(
            OpenClawHealthSummaryPayload.self,
            from: data)
        #expect(roundTripped.sleepSamplesTruncated == true)
        #expect(roundTripped.heartRateSamplesTruncated == false)

        // Payloads from before the flags existed decode with nil flags.
        let legacy = Data("""
        {"period":"today","startISO":"2026-07-12T00:00:00Z",\
        "endISO":"2026-07-12T01:00:00Z","timeZoneIdentifier":"UTC"}
        """.utf8)
        let decoded = try JSONDecoder().decode(OpenClawHealthSummaryPayload.self, from: legacy)
        #expect(decoded.sleepSamplesTruncated == nil)
        #expect(decoded.heartRateSamplesTruncated == nil)
    }

    @Test func `scope migration decision prompts once and never without consent need`() {
        let current = HealthAuthorization.currentScopeVersion
        // Switch off or scope already current: never prompt.
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: false,
            storedScopeVersion: current - 1,
            promptedScopeVersion: 0,
            requestStatus: .shouldRequest) == .skip)
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: true,
            storedScopeVersion: current,
            promptedScopeVersion: 0,
            requestStatus: .shouldRequest) == .skip)
        // New types undecided: consent + prompt, but only once per scope.
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: true,
            storedScopeVersion: current - 1,
            promptedScopeVersion: 0,
            requestStatus: .shouldRequest) == .promptWithConsent)
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: true,
            storedScopeVersion: current - 1,
            promptedScopeVersion: current,
            requestStatus: .shouldRequest) == .skip)
        // Everything already decided: advance silently, no dialog, even if
        // a previous automatic prompt was declined.
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: true,
            storedScopeVersion: current - 1,
            promptedScopeVersion: current,
            requestStatus: .unnecessary) == .advanceSilently)
        // Unknown status (locked device, error): retry next foreground.
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: true,
            storedScopeVersion: current - 1,
            promptedScopeVersion: 0,
            requestStatus: nil) == .skip)
        #expect(HealthAuthorization.scopeMigrationDecision(
            isEnabled: true,
            storedScopeVersion: current - 1,
            promptedScopeVersion: 0,
            requestStatus: .unknown) == .skip)
    }

    private static func waitUntil(_ condition: @Sendable () -> Bool) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Condition never became true")
    }
}

/// Records shared-prompt starts and lets a test submit/finish them by hand.
/// `startCount` counts scheduled starters; `submittedCount` counts prompts
/// whose gate actually ran the system request, which is the distinction the
/// revocation races turn on.
private final class HealthPromptFake: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [(
        begin: @Sendable (() -> Void) -> Bool,
        completion: @Sendable (Result<Bool, any Error>) -> Void
    )] = []
    private var starts = 0
    private var submissions = 0

    var startCount: Int {
        self.lock.withLock { self.starts }
    }

    var submittedCount: Int {
        self.lock.withLock { self.submissions }
    }

    var starter: HealthEnableCoordinator.PromptStarter {
        { [self] beginRequest, completion in
            self.lock.withLock {
                self.starts += 1
                self.pending.append((beginRequest, completion))
            }
        }
    }

    /// Runs the oldest scheduled prompt's submission gate, as the real
    /// starter does at the moment it would call `requestAuthorization`.
    /// Returns whether the gate allowed submission.
    @discardableResult
    func beginLatest() -> Bool {
        let begin: (@Sendable (() -> Void) -> Bool)? = self.lock.withLock {
            self.pending.last?.begin
        }
        guard let begin else { return false }
        return begin { [self] in
            self.lock.withLock { self.submissions += 1 }
        }
    }

    /// Finishes the most recently scheduled prompt. Earlier entries are
    /// prompts whose gate already refused; their completions are ignored
    /// by the coordinator and need no delivery in tests.
    func finish(_ result: Result<Bool, any Error>) {
        let completion: (@Sendable (Result<Bool, any Error>) -> Void)? = self.lock.withLock {
            self.pending.isEmpty ? nil : self.pending.removeLast().completion
        }
        completion?(result)
    }
}

/// Lets a coalescer test hold a query task open until it chooses.
private final class SummaryGateFake: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var isOpen = false

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let open = self.lock.withLock { () -> Bool in
                if self.isOpen { return true }
                self.continuation = continuation
                return false
            }
            if open { continuation.resume() }
        }
    }

    func open() {
        let continuation = self.lock.withLock { () -> CheckedContinuation<Void, any Error>? in
            self.isOpen = true
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

/// Mutable generation/start counter for coalescer tests, safe to capture in
/// the coalescer's `@Sendable` closures.
private final class CoalescerStateFake: @unchecked Sendable {
    private let lock = NSLock()
    private var generationValue: UInt64
    private var startCount = 0

    init(generation: UInt64) {
        self.generationValue = generation
    }

    var generation: UInt64 {
        get { self.lock.withLock { self.generationValue } }
        set { self.lock.withLock { self.generationValue = newValue } }
    }

    var starts: Int {
        self.lock.withLock { self.startCount }
    }

    func recordStart() {
        self.lock.withLock { self.startCount += 1 }
    }
}
