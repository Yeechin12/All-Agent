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
}
