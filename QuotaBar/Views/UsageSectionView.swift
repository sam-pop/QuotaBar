import SwiftUI

struct UsageSectionView: View {
    let title: String
    let percent: Int
    let resetsAt: Date?
    /// The window's full length (`UsageForecast.fiveHourWindow` / `.sevenDayWindow`), for
    /// the projection beside the countdown.
    let window: TimeInterval
    /// The snapshot's fetch time: the projection is made as of then, and hidden once the
    /// data is stale (`UsageSnapshot.isStale`).
    let fetchedAt: Date
    /// True while the account needs a login (the `LoginPill` is showing); hides the projection.
    let loginNeeded: Bool

    var body: some View {
        // The whole section ticks every second so that, the instant `resetsAt` passes, the
        // window's percent/color/bar roll over to a fresh 0% instead of sticking at the last
        // value — matching the "Resets in now" countdown below it.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let shown = UsageSnapshot.effectivePercent(percent, resetsAt: resetsAt, now: context.date)
            let color = UsageColor.level(shown)
            let dim = UsageSnapshot.isStale(fetchedAt: fetchedAt, now: context.date) ? 0.55 : 1

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title)
                        .font(.system(.subheadline, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(shown)%")
                        .font(.system(.title3, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .opacity(dim)
                }

                ProgressBarView(percent: shown, color: color).opacity(dim)

                HStack(spacing: 4) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Text("Resets in")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(UsageFormatting.liveCountdown(until: resetsAt, now: context.date))
                        .font(.system(.caption, design: .monospaced, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if !loginNeeded, !UsageSnapshot.isStale(fetchedAt: fetchedAt, now: context.date),
                       let forecast = UsageForecast.outcome(percent: Double(shown), resetsAt: resetsAt,
                                                            window: window, fetchedAt: fetchedAt,
                                                            now: context.date) {
                        UsageForecastLabel(outcome: forecast)
                    }
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
        )
    }
}

/// The "projected 100% in …" / "lasts" note beside a window's reset countdown. Warning
/// triangle in the app's usual warning symbol and orange, muted so it stays secondary to the
/// severity-colored numbers; "lasts" sits in the tertiary style.
struct UsageForecastLabel: View {
    let outcome: UsageForecast.Outcome

    var body: some View {
        Group {
            switch outcome {
            case .runsOut:
                HStack(spacing: 2) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 7))
                    Text(outcome.text)
                }
                .foregroundStyle(Color.orange.opacity(0.75))
            case .lasts:
                Text(outcome.text).foregroundStyle(.tertiary)
            }
        }
        .font(.system(size: 9))
        .lineLimit(1)
        .help(outcome.help)
    }
}
