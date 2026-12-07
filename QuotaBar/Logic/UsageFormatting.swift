import Foundation

/// Pure, nonisolated formatting helpers shared by the menu bar and popover. Extracted from
/// `UsageViewModel` (which is `@MainActor`) so nonisolated presentation code can use them.
enum UsageFormatting {

    /// Coarse countdown to a reset ("2d 3h" / "4h 12m" / "18m" / "now" / "—"). Matches the
    /// historical `UsageViewModel.resetCountdown` output exactly.
    static func resetCountdown(until date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let seconds = max(0, date.timeIntervalSince(now))
        if seconds < 60 { return "now" }
        let totalMinutes = wholeSeconds(seconds) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let days = hours / 24
        let remainingHours = hours % 24

        if days > 0 {
            return "\(days)d \(remainingHours)h"
        } else if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else {
            return "\(minutes)m"
        }
    }

    /// "just now" / "Ns ago" / "Nm ago" since a fetch time.
    static func lastUpdatedText(since date: Date, now: Date = Date()) -> String {
        let seconds = wholeSeconds(now.timeIntervalSince(date))
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(seconds)s ago" }
        return "\(seconds / 60)m ago"
    }

    /// Fine-grained live countdown ("1h 2m" / "3m 4s" / "5s" / "now" / "—").
    static func liveCountdown(until date: Date?, now: Date = Date()) -> String {
        guard let date else { return "—" }
        let total = wholeSeconds(date.timeIntervalSince(now))
        if total == 0 { return "now" }
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }


    /// The status pill while an account's usage requests are rate-limited.
    static func rateLimitedText(until date: Date, now: Date) -> String {
        let wait = date.timeIntervalSince(now) < 60 ? "<1m" : resetCountdown(until: date, now: now)
        return "Rate limited · retrying in \(wait)"
    }

    /// The rate-limited pill's tooltip; the age sentence only when there is data on screen.
    static func rateLimitedHelp(provider: String, fetchedAt: Date?, now: Date) -> String {
        let lead = "\(provider) is rate-limiting usage requests for this account."
        guard let fetchedAt else { return lead }
        return lead + " Showing data from \(wholeSeconds(now.timeIntervalSince(fetchedAt)) / 60) min ago."
    }

    /// Whole non-negative seconds, clamped so a huge or infinite interval can't trap
    /// `Int(_:)`; NaN reads as 0.
    private static func wholeSeconds(_ interval: TimeInterval) -> Int {
        interval.isNaN ? 0 : Int(min(max(interval, 0), 1e15))
    }
}
