import Testing
@testable import OpenClaw

struct AppleHealthDisclosureTests {
    @Test func `native Apple Health consent names its source data and destination`() {
        let consent = IOSDeviceSettingsConsent.healthSummary

        #expect(consent.title.contains("Apple Health"))
        #expect(consent.detail.contains("steps, sleep stages, resting heart rate, HRV, blood oxygen"))
        #expect(consent.detail.contains("heart rate zones, and workouts from Apple Health"))
        #expect(consent.detail.contains("only when a summary is requested"))
        #expect(consent.detail.contains("up to the last 30 days as day-by-day trends"))
        #expect(consent.detail.contains("time zone identifier"))
        #expect(consent.detail.contains("request summaries on its own, including on a schedule"))
        #expect(consent.detail.contains("Only these day-by-day aggregates leave this device"))
        #expect(!consent.detail.contains("Only the aggregate leaves"))
        #expect(consent.detail.contains("through OpenClaw to your configured AI provider"))
        #expect(consent.detail.contains("raw samples stay on this device"))
        #expect(consent.detail.contains("results may remain in chat history"))
    }

    @Test func `health consent detail matches the i18n baseline source exactly`() {
        // This string is the `apps/.i18n/native-source.json` baseline entry
        // for the consent detail (regenerate with
        // `pnpm native:i18n:baseline` when it changes). Pinning it here
        // keeps the disclosure, its translations, and this test from
        // drifting apart silently.
        #expect(IOSDeviceSettingsConsent.healthSummary.detail == """
        OpenClaw reads steps, sleep stages, resting heart rate, HRV, blood oxygen, heart rate \
        zones, and workouts from Apple Health only when a summary is requested. A summary can \
        cover up to the last 30 days as day-by-day trends and includes this device's time zone \
        identifier. Your agent can request summaries on its own, including on a schedule, \
        without asking each time. Only these day-by-day aggregates leave this device through \
        OpenClaw to your configured AI provider; raw samples stay on this device and results \
        may remain in chat history.
        """)
    }

    @Test func `consent names whether the request came from this device or the web dashboard`() {
        let consent = IOSDeviceSettingsConsent.healthSummary

        #expect(consent.detail(source: .thisDevice).contains("Requested on this device."))
        #expect(consent.detail(source: .webDashboard).contains("Requested from the web dashboard."))
        #expect(!consent.detail(source: .webDashboard).contains("Requested on this device."))
    }

    @Test func `native footnote discloses the same sharing as consent`() {
        let footnote = IOSDeviceSettingsConsent.healthSummaryFootnote

        #expect(footnote.contains("day-by-day trends for up to the last 30 days"))
        #expect(footnote.contains("time zone identifier"))
        #expect(footnote.contains("request summaries on its own, including on a schedule"))
        #expect(footnote.contains("without asking each time"))
        #expect(footnote.contains("only these day-by-day aggregates"))
        #expect(footnote.contains("raw samples do not leave this device"))
        #expect(footnote.contains("configured AI provider"))
        #expect(footnote.contains("may remain in chat history"))
    }
}
