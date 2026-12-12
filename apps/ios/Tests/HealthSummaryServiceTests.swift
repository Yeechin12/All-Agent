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

    @Test func `sleep stage wire keys match the payload contract`() {
        #expect(HealthSummaryService.sleepStageKey(for: .inBed) == "inBed")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepUnspecified) == "asleep")
        #expect(HealthSummaryService.sleepStageKey(for: .awake) == "awake")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepCore) == "asleepCore")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepDeep) == "asleepDeep")
        #expect(HealthSummaryService.sleepStageKey(for: .asleepREM) == "asleepREM")
        #expect(HealthSummaryService.asleepStageKeys == ["asleep", "asleepCore", "asleepDeep", "asleepREM"])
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
        let locked = HealthSummaryService.mappedHealthError(NSError(
            domain: HKErrorDomain,
            code: HKError.Code.errorHealthDataUnavailable.rawValue)) as NSError
        #expect(locked.localizedDescription.hasPrefix("HEALTH_LOCKED:"))

        let denied = HealthSummaryService.mappedHealthError(NSError(
            domain: HKErrorDomain,
            code: HKError.Code.errorAuthorizationDenied.rawValue)) as NSError
        #expect(denied.localizedDescription.hasPrefix("HEALTH_UNAUTHORIZED:"))

        let other = HealthSummaryService.mappedHealthError(NSError(
            domain: "Other",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "boom"])) as NSError
        #expect(other.localizedDescription.hasPrefix("HEALTH_UNAVAILABLE:"))
    }
}
