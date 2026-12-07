import Foundation

/// Straight-line projection of a usage window: at the average rate since the window
/// started, does it reach 100% before it resets? Pure; the views pass the snapshot's
/// `fetchedAt` and their ticking `now`.
enum UsageForecast {

    static let fiveHourWindow: TimeInterval = 18_000
    static let sevenDayWindow: TimeInterval = 604_800

    enum Outcome: Equatable {
        /// Hits 100% this many seconds from now, before the reset.
        case runsOut(in: TimeInterval)
        /// Stays under 100% until the reset.
        case lasts

        /// Formatted with `UsageFormatting.resetCountdown`, the style of the "resets …" line,
        /// except under a minute, where that would read "now".
        var text: String {
            switch self {
            case .runsOut(let seconds) where seconds < 60:
                return "projected 100% in <1m"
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

    /// Projected as of `fetchedAt`, when `percent` was measured, so between fetches the
    /// result only counts down with `now`. nil when there is nothing worth saying: no or past
    /// reset, 0% / 100%, or under 10% of the window elapsed at the fetch (too little to
    /// extrapolate; this also covers a reset further out than the window). A projected
    /// instant already past, with the reset still ahead, is `.runsOut(in: 0)`.
    static func outcome(percent: Double, resetsAt: Date?, window: TimeInterval, fetchedAt: Date, now: Date) -> Outcome? {
        guard let resetsAt, percent > 0, percent < 100, resetsAt > now else { return nil }
        let remainingAtFetch = resetsAt.timeIntervalSince(fetchedAt)
        let elapsed = window - remainingAtFetch
        guard elapsed >= window * 0.1 else { return nil }
        let toFull = elapsed * (100 / percent) - elapsed
        guard toFull < remainingAtFetch else { return .lasts }
        return .runsOut(in: max(0, fetchedAt.addingTimeInterval(toFull).timeIntervalSince(now)))
    }
}
