import Foundation

public enum OpenClawHealthCommand: String, Codable, Sendable {
    case summary = "health.summary"
}

public enum OpenClawHealthSummaryPeriod: String, Codable, Sendable, CaseIterable {
    case today
    case week
    case month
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
/// series with calendar dates.
public struct OpenClawHealthDailyPoint: Codable, Sendable, Equatable {
    public var dateISO: String
    public var stepCount: Int?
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

public struct OpenClawHealthSummaryPayload: Codable, Sendable, Equatable {
    public var period: OpenClawHealthSummaryPeriod
    public var startISO: String
    public var endISO: String
    public var timeZoneIdentifier: String
    public var stepCount: Int?
    public var sleepDurationMinutes: Int?
    public var restingHeartRateBpm: Double?
    public var workoutCount: Int?
    public var workoutDurationMinutes: Int?
    /// Average HRV (SDNN) over the period, in milliseconds.
    public var hrvMs: Double?
    /// Average blood oxygen (SpO2) over the period, as a percentage (0–100).
    public var oxygenSaturationPercent: Double?
    /// Sleep minutes keyed by stage: "inBed", "asleep", "awake", "asleepCore",
    /// "asleepDeep", "asleepREM". Stages can overlap, so the shares may not sum to
    /// `sleepDurationMinutes`.
    public var sleepStageMinutes: [String: Int]?
    /// Minutes spent in each heart-rate zone: "rest", "fatBurn", "cardio", "peak".
    /// Zone thresholds are anchored to the measured resting heart rate; see
    /// HealthSummaryService for the band definitions.
    public var heartRateZoneMinutes: [String: Int]?
    /// Where the heart-rate zone anchor came from: "period" when the period's
    /// own resting heart rate anchored the zones, "recent7Days" when the
    /// trailing 7-day resting average was used because the period had none.
    public var heartRateZoneAnchorSource: String?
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
        heartRateZoneAnchorSource: String? = nil,
        daily: [OpenClawHealthDailyPoint]? = nil)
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
        self.daily = daily
    }
}
