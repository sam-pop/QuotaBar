import Testing
import Foundation

@Suite("Usage forecast")
struct UsageForecastTests {

    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let fiveHour = UsageForecast.fiveHourWindow
    private let sevenDay = UsageForecast.sevenDayWindow

    private func forecast(_ percent: Double, resetIn seconds: TimeInterval?, window: TimeInterval) -> UsageForecast.Outcome? {
        UsageForecast.outcome(percent: percent, resetsAt: seconds.map { now.addingTimeInterval($0) },
                              window: window, now: now)
    }

    @Test("Window lengths are 5 hours and 7 days")
    func windowLengths() {
        #expect(fiveHour == 18_000)
        #expect(sevenDay == 604_800)
    }

    @Test("Worked example: 7-day window, 61% used, reset in 76 h runs out in about 59 h")
    func sevenDayRunsOut() throws {
        let outcome = try #require(forecast(61, resetIn: 76 * 3600, window: sevenDay))
        guard case .runsOut(let seconds) = outcome else {
            Issue.record("expected runsOut, got \(outcome)"); return
        }
        // elapsed 92 h; 92 × 100/61 − 92 ≈ 58.82 h
        #expect(abs(seconds - 92 * 3600 * (100.0 / 61 - 1)) < 1)
        #expect((seconds / 3600).rounded() == 59)
    }

    @Test("Worked example: 5-hour window, 42% used, reset in 2h04m lasts")
    func fiveHourLasts() {
        #expect(forecast(42, resetIn: 124 * 60, window: fiveHour) == .lasts)
    }

    @Test("A 5-hour window burning fast runs out before its reset")
    func fiveHourRunsOut() throws {
        // elapsed 3 h at 90% → 100% after another 20 min, reset in 2 h.
        let outcome = try #require(forecast(90, resetIn: 2 * 3600, window: fiveHour))
        guard case .runsOut(let seconds) = outcome else {
            Issue.record("expected runsOut, got \(outcome)"); return
        }
        #expect(abs(seconds - 1200) < 0.001)
    }

    @Test("A 7-day window at a gentle rate lasts")
    func sevenDayLasts() {
        #expect(forecast(20, resetIn: 3 * 86400, window: sevenDay) == .lasts)
    }

    @Test("No reset time, or one already passed, shows nothing")
    func missingOrPastReset() {
        #expect(forecast(50, resetIn: nil, window: fiveHour) == nil)
        #expect(forecast(50, resetIn: nil, window: sevenDay) == nil)
        #expect(forecast(50, resetIn: -60, window: fiveHour) == nil)
        #expect(forecast(50, resetIn: 0, window: sevenDay) == nil)
    }

    @Test("0% and 100% show nothing")
    func emptyAndFull() {
        #expect(forecast(0, resetIn: 3600, window: fiveHour) == nil)
        #expect(forecast(100, resetIn: 3600, window: fiveHour) == nil)
        #expect(forecast(0, resetIn: 86400, window: sevenDay) == nil)
        #expect(forecast(100, resetIn: 86400, window: sevenDay) == nil)
        #expect(forecast(120, resetIn: 86400, window: sevenDay) == nil)
    }

    @Test("Under 10% of the window elapsed is too early to extrapolate")
    func tooEarly() {
        // 10% of 7 d = 60_480 s; 10% of 5 h = 1_800 s.
        #expect(forecast(50, resetIn: sevenDay - 60_479, window: sevenDay) == nil)
        #expect(forecast(50, resetIn: sevenDay - 60_480, window: sevenDay) != nil)
        #expect(forecast(50, resetIn: fiveHour - 1_799, window: fiveHour) == nil)
        #expect(forecast(50, resetIn: fiveHour - 1_800, window: fiveHour) != nil)
    }

    @Test("A reset further out than the window length shows nothing")
    func resetBeyondWindow() {
        #expect(forecast(50, resetIn: fiveHour + 1, window: fiveHour) == nil)
        #expect(forecast(50, resetIn: sevenDay + 1, window: sevenDay) == nil)
    }

    @Test("Projection exactly at the reset lasts; just past it runs out")
    func boundary() {
        // elapsed 2.5 h at 50% → 100% in exactly 2.5 h, the time left to the reset.
        #expect(forecast(50, resetIn: 9000, window: fiveHour) == .lasts)
        if case .runsOut = forecast(51, resetIn: 9000, window: fiveHour) {} else {
            Issue.record("51% should run out")
        }
    }

    @Test("Text uses the reset countdown style; tooltips explain the basis")
    func text() {
        let runsOut = UsageForecast.Outcome.runsOut(in: 2 * 86400 + 11 * 3600 + 20 * 60)
        #expect(runsOut.text == "projected 100% in 2d 11h")
        #expect(UsageForecast.Outcome.runsOut(in: 3 * 3600 + 5 * 60).text == "projected 100% in 3h 5m")
        #expect(runsOut.help == "At the current rate since this window started")
        #expect(UsageForecast.Outcome.lasts.text == "lasts")
        #expect(UsageForecast.Outcome.lasts.help == "At the current rate, this lasts until the reset")
    }
}
