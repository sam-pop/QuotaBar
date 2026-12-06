import Foundation

/// Straight-line projection of a usage window: at the average rate since the window
/// started, does it reach 100% before it resets? Pure; the views pass their ticking `now`.
enum UsageForecast {

    static let fiveHourWindow: TimeInterval = 18_000
    static let sevenDayWindow: TimeInterval = 604_800

    enum Outcome: Equatable {
        /// Hits 100% this many seconds from now, before the reset.
        case runsOut(in: TimeInterval)
        /// Stays under 100% until the reset.
        case lasts

        /// Formatted with `UsageFormatting.resetCountdown`, the style of the "resets …" line.
        var text: String {
            switch self {
            case .runsOut(let seconds):
                let now = Date()
                return "projected 100% in \(UsageFormatting.resetCountdown(until: now.addingTimeInterval(seconds), now: now))"
            case .lasts:
                return "lasts"
            }
        }

        var help: String {
            switch self {
            case .runsOut: return "At the current rate since this window started"
            case .lasts: return "At the current rate, this lasts until the reset"
            }
        }
    }

    /// nil when there is nothing worth saying: no or past reset, 0% / 100%, a reset further
    /// out than the window, or under 10% of the window elapsed (too little to extrapolate).
    static func outcome(percent: Double, resetsAt: Date?, window: TimeInterval, now: Date) -> Outcome? {
        guard let resetsAt, percent > 0, percent < 100 else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        let elapsed = window - remaining
        guard elapsed >= window * 0.1, elapsed <= window else { return nil }
        let toFull = elapsed * (100 / percent) - elapsed
        return toFull < remaining ? .runsOut(in: toFull) : .lasts
    }
}
