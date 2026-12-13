import Foundation
import Testing
@testable import OpenClawKit

struct HealthCommandsTests {
    @Test func `health summary periods use the node command wire values`() throws {
        #expect(OpenClawHealthCommand.summary.rawValue == "health.summary")
        #expect(OpenClawHealthSummaryPeriod.allCases.map(\.rawValue) == ["today", "week", "month"])

        let params = OpenClawHealthSummaryParams(period: .today)
        let data = try JSONEncoder().encode(params)
        #expect(String(decoding: data, as: UTF8.self) == #"{"period":"today"}"#)
    }

    @Test func `health summary params default period to today`() throws {
        let empty = try JSONDecoder().decode(
            OpenClawHealthSummaryParams.self,
            from: Data("{}".utf8))
        #expect(empty.period == .today)
        #expect(OpenClawHealthSummaryParams().period == .today)

        let week = try JSONDecoder().decode(
            OpenClawHealthSummaryParams.self,
            from: Data(#"{"period":"week"}"#.utf8))
        #expect(week.period == .week)
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(
                OpenClawHealthSummaryParams.self,
                from: Data(#"{"period":"year"}"#.utf8))
        }
    }

    @Test func `anchor source enum keeps the plain string wire format`() throws {
        #expect(OpenClawHealthHeartRateZoneAnchorSource.allCases.map(\.rawValue)
            == ["period", "recent7Days"])
        let payload = OpenClawHealthSummaryPayload(
            period: .today,
            startISO: "2026-07-12T07:00:00Z",
            endISO: "2026-07-12T18:30:00Z",
            timeZoneIdentifier: "America/Los_Angeles",
            stepCount: 100,
            sleepDurationMinutes: 420,
            restingHeartRateBpm: nil,
            workoutCount: nil,
            workoutDurationMinutes: nil,
            heartRateZoneMinutes: ["rest": 10, "fatBurn": 0, "cardio": 0, "peak": 0],
            heartRateZoneAnchorSource: .recent7Days,
            daily: [OpenClawHealthDailyPoint(
                dateISO: "2026-07-12",
                stepCount: 100,
                sleepDurationMinutes: 420,
                restingHeartRateBpm: nil,
                hrvMs: nil)])
        let data = try JSONEncoder().encode(payload)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""heartRateZoneAnchorSource":"recent7Days""#))
        #expect(json.contains(#""dateISO":"2026-07-12""#))
        #expect(try JSONDecoder().decode(OpenClawHealthSummaryPayload.self, from: data) == payload)
    }
}
