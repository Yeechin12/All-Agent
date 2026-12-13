import Foundation

public enum OpenClawHealthCommand: String, Codable, Sendable {
    case summary = "health.summary"
}

public enum OpenClawHealthSummaryPeriod: String, Codable, Sendable, CaseIterable {
    case today
    case week
    case month
}

/// Where the heart-rate zone anchor came from. Encodes as the plain string
/// ("period" / "recent7Days") it always was on the wire; the enum only makes
/// the Swift side exhaustive.
public enum OpenClawHealthHeartRateZoneAnchorSource: String, Codable, Sendable, CaseIterable {
    /// The period's own resting heart rate anchored the zones.
    case period
    /// The trailing 7-day resting average was used because the period had none
    /// (common in the morning, before today's resting sample exists).
    case recent7Days
}

public struct OpenClawHealthSummaryParams: Codable, Sendable, Equatable {
    public var period: OpenClawHealthSummaryPeriod

    public init(period: OpenClawHealthSummaryPeriod = .today) {
        self.period = period
    }

    private enum CodingKeys: String, CodingKey {
        case period
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Missing period defaults to today; an invalid value still throws.
        self.period = try container.decodeIfPresent(
            OpenClawHealthSummaryPeriod.self,
            forKey: .period) ?? .today
    }
}

/// One calendar day of the daily trend series. Fields are nil when Apple Health has
/// no data for that day; the day itself is always present so consumers can align the
/// series with calendar dates. A present-but-zero value (e.g. a night fully spent
/// awake) stays 0 rather than collapsing to nil.
public struct OpenClawHealthDailyPoint: Codable, Sendable, Equatable {
    /// Local calendar date of this point, `yyyy-MM-dd` in the payload's
    /// `timeZoneIdentifier` — not a UTC instant.
    public var dateISO: String
    public var stepCount: Int?
    /// Sleep for the night that ended (woke) on this date, plus any nap that
    /// ended on this date. Steps, resting heart rate, and HRV use the plain
    /// calendar day; only sleep is attributed to its wake day, so "today"
    /// sleep means last night through this morning.
    public var sleepDurationMinutes: Int?
    public var restingHeartRateBpm: Double?
    public var hrvMs: Double?

    public init(
        dateISO: String,
        stepCount: Int?,
        sleepDurationMinutes: Int?,
        restingHeartRateBpm: Double?,
        hrvMs: Double?)
    {
        self.dateISO = dateISO
        self.stepCount = stepCount
        self.sleepDurationMinutes = sleepDurationMinutes
        self.restingHeartRateBpm = restingHeartRateBpm
        self.hrvMs = hrvMs
    }
}

/// Aggregates only; raw HealthKit samples never leave the device. Any field is
/// nil when its metric has no data in the period (or that one query failed);
/// a field that is present may legitimately be 0. Whole-request failures are
/// reported as errors instead: `HEALTH_DISABLED` (sharing switch off or
/// revoked mid-query), `HEALTH_LOCKED` (device locked), `HEALTH_UNAUTHORIZED`,
/// and `HEALTH_UNAVAILABLE` (Health data unavailable on this device).
public struct OpenClawHealthSummaryPayload: Codable, Sendable, Equatable {
    public var period: OpenClawHealthSummaryPeriod
    public var startISO: String
    public var endISO: String
    /// The calendar time zone every day boundary, `dateISO`, and sleep wake-day
    /// attribution in this payload was computed in.
    public var timeZoneIdentifier: String
    public var stepCount: Int?
    /// Total sleep for the nights that ended on a day inside the period
    /// (today = last night through this morning), awake segments subtracted.
    public var sleepDurationMinutes: Int?
    public var restingHeartRateBpm: Double?
    /// Merged workout sessions overlapping the period: overlapping records of
    /// the same workout from multiple sources count once, and duration is the
    /// merged, period-clipped union, so it is never double counted. Nil when
    /// no workout overlaps the period.
    public var workoutCount: Int?
    public var workoutDurationMinutes: Int?
    /// Average HRV (SDNN) over the period, in milliseconds.
    public var hrvMs: Double?
    /// Average blood oxygen (SpO2) over the period, as a percentage (0–100).
    public var oxygenSaturationPercent: Double?
    /// Sleep minutes keyed by stage: "inBed", "asleep", "awake", "asleepCore",
    /// "asleepDeep", "asleepREM", over the same wake-day window as
    /// `sleepDurationMinutes`. Unknown future stages are skipped, never
    /// reported under a synthesized key. Stages can overlap, so the shares may
    /// not sum to `sleepDurationMinutes`. Nil when no sleep data is attributed
    /// to the period.
    public var sleepStageMinutes: [String: Int]?
    /// Minutes spent in each heart-rate zone: "rest", "fatBurn", "cardio", "peak".
    /// Zone thresholds are anchored to the measured resting heart rate; see
    /// HealthSummaryService for the band definitions. Instantaneous samples are
    /// attributed the time until the next sample, capped per sample, with
    /// overlapping sources merged so no minute counts twice. Nil when there is
    /// no heart-rate data or no resting anchor; individual zones may be 0.
    public var heartRateZoneMinutes: [String: Int]?
    /// Where the heart-rate zone anchor came from; nil exactly when
    /// `heartRateZoneMinutes` is nil.
    public var heartRateZoneAnchorSource: OpenClawHealthHeartRateZoneAnchorSource?
    /// True when the sleep sample cap was hit and older sleep samples in
    /// the period were dropped, so `sleepDurationMinutes`,
    /// `sleepStageMinutes`, and daily sleep values may understate the
    /// period. False when the sleep query ran and nothing was dropped;
    /// nil when the sleep query itself failed and sleep fields are nil.
    public var sleepSamplesTruncated: Bool?
    /// True when the heart-rate sample cap was hit and older heart-rate
    /// samples in the period were dropped, so `heartRateZoneMinutes` may
    /// understate the period. False when the heart-rate query ran and
    /// nothing was dropped; nil when zones are nil.
    public var heartRateSamplesTruncated: Bool?
    /// Per-day series (stepCount / sleepDurationMinutes / restingHeartRateBpm /
    /// hrvMs) for the requested period. Today returns a single point.
    public var daily: [OpenClawHealthDailyPoint]?

    public init(
        period: OpenClawHealthSummaryPeriod,
        startISO: String,
        endISO: String,
        timeZoneIdentifier: String,
        stepCount: Int?,
        sleepDurationMinutes: Int?,
        restingHeartRateBpm: Double?,
        workoutCount: Int?,
        workoutDurationMinutes: Int?,
        hrvMs: Double? = nil,
        oxygenSaturationPercent: Double? = nil,
        sleepStageMinutes: [String: Int]? = nil,
        heartRateZoneMinutes: [String: Int]? = nil,
        heartRateZoneAnchorSource: OpenClawHealthHeartRateZoneAnchorSource? = nil,
        daily: [OpenClawHealthDailyPoint]? = nil,
        sleepSamplesTruncated: Bool? = nil,
        heartRateSamplesTruncated: Bool? = nil)
    {
        self.period = period
        self.startISO = startISO
        self.endISO = endISO
        self.timeZoneIdentifier = timeZoneIdentifier
        self.stepCount = stepCount
        self.sleepDurationMinutes = sleepDurationMinutes
        self.restingHeartRateBpm = restingHeartRateBpm
        self.workoutCount = workoutCount
        self.workoutDurationMinutes = workoutDurationMinutes
        self.hrvMs = hrvMs
        self.oxygenSaturationPercent = oxygenSaturationPercent
        self.sleepStageMinutes = sleepStageMinutes
        self.heartRateZoneMinutes = heartRateZoneMinutes
        self.heartRateZoneAnchorSource = heartRateZoneAnchorSource
        self.sleepSamplesTruncated = sleepSamplesTruncated
        self.heartRateSamplesTruncated = heartRateSamplesTruncated
        self.daily = daily
    }
}
