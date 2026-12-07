import SwiftUI

/// One account's block in the popover: an editable header (label + menu-bar short code,
/// remove) plus its 5-hour / 7-day usage, sparkline, and last-updated line.
struct AccountRowView: View {
    @ObservedObject var viewModel: AccountsViewModel
    let accountView: AccountsViewModel.AccountView

    @State private var isEditing = false
    @State private var draftLabel = ""
    @State private var draftShortCode = ""

    private var account: Account { accountView.account }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow

            if isEditing { editor }

            // Above the snapshot check on purpose: a dead login usually leaves the last
            // snapshot in place, so gating this on `snapshot == nil` hid the only way back in
            // behind an "Updated 3h ago" line that looked healthy.
            LoginPill(viewModel: viewModel, accountID: account.id)

            // Only worth showing once the pill above has nothing to say: a dead or
            // recovering login already explains itself, and the countdown would just be
            // noise beside it.
            loginExpiryWarning

            if let snapshot = accountView.snapshot {
                usageSections(snapshot)
                if let limits = snapshot.modelLimits, !limits.isEmpty {
                    modelLimitsSection(limits, fetchedAt: snapshot.fetchedAt)
                }
                // Ignores `showTrend`: the toggle lives only in the matrix, so hiding it here would leave no way back.
                if accountView.history.count >= 2 { sparkline }
                updatedLine(snapshot.fetchedAt)
                if let message = accountView.inlineErrorMessage { errorBanner(message) }
            } else if let until = accountView.rateLimitedUntil {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    errorBanner(UsageFormatting.rateLimitedText(until: until, now: context.date))
                        .help(rateLimitedHelp(now: context.date))
                }
            } else if case .error(let message) = accountView.state {
                errorBanner(message)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 6) {
            Text(account.label).font(.system(.subheadline, weight: .semibold)).lineLimit(1)
            if let email = account.email, email != account.label {
                Text(email).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            Spacer()
            Button {
                draftLabel = account.label
                draftShortCode = account.shortCode ?? ""
                isEditing.toggle()
            } label: { Image(systemName: "pencil").font(.system(size: 10)) }
                .buttonStyle(.borderless).help("Rename / set menu-bar code")
            Button(role: .destructive) {
                Task { await viewModel.remove(account.id) }
            } label: { Image(systemName: "trash").font(.system(size: 10)) }
                .buttonStyle(.borderless).help("Remove this account")
        }
    }

    private var editor: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                TextField("Label", text: $draftLabel)
                    .textFieldStyle(.roundedBorder).controlSize(.small)
                TextField("Bar", text: $draftShortCode)
                    .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 44)
                    .help("Menu-bar prefix (e.g. P, W, 🏠). Blank = auto from the label.")
            }
            HStack {
                Spacer()
                Button("Cancel") { isEditing = false }.controlSize(.mini)
                Button("Save") {
                    let trimmed = draftLabel.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { viewModel.relabel(account.id, to: trimmed) }
                    viewModel.setShortCode(account.id, to: draftShortCode)
                    isEditing = false
                }
                .controlSize(.mini).buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Login expiry

    /// Gated on the warning already existing (not just on `loginAffordance == .none`, which
    /// is true for the vast majority of healthy accounts) so this contributes NOTHING to the
    /// enclosing `VStack` — not even an empty `TimelineView` — when there's nothing to show.
    /// A conditionally-mounted `TimelineView` still counts as a present child for spacing
    /// purposes even when its own content renders empty, so gating only the inner content
    /// left a permanent extra 8pt gap above the usage sections on every healthy account.
    @ViewBuilder
    private var loginExpiryWarning: some View {
        if viewModel.loginAffordance(for: account.id) == .none,
           LoginExpiry.warning(refreshTokenExpiresAt: accountView.refreshTokenExpiresAt, now: Date()) != nil {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if let warning = LoginExpiry.warning(
                    refreshTokenExpiresAt: accountView.refreshTokenExpiresAt, now: context.date
                ) {
                    Button {
                        Task { await viewModel.beginLogin(account.id) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "clock.badge.exclamationmark")
                                .font(.system(size: 9)).foregroundStyle(.orange)
                            Text(warning).font(.caption2).foregroundStyle(.orange)
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(loginHelp)
                }
            }
        }
    }

    /// Provider-aware like `LoginPill`'s own help — this line starts the same login.
    private var loginHelp: String {
        switch viewModel.loginProvider(for: account.id) {
        case .anthropic: return "Opens claude.ai in your browser to sign in"
        case .openai: return "Opens auth.openai.com in your browser to sign in"
        case .antigravity: return "Antigravity uses the agy CLI's own sign-in — run agy in Terminal"
        }
    }

    // MARK: - Usage

    private func usageSections(_ snapshot: UsageSnapshot) -> some View {
        // Same gate as `LoginPill` above: while it shows, the forecast is hidden.
        let loginNeeded = viewModel.loginAffordance(for: account.id) != .none
        return VStack(spacing: 10) {
            if let fiveHourPercent = snapshot.fiveHourPercent {
                UsageSectionView(title: "5-Hour Window", percent: fiveHourPercent,
                                 resetsAt: snapshot.fiveHourResetsAt,
                                 window: UsageForecast.fiveHourWindow,
                                 fetchedAt: snapshot.fetchedAt, loginNeeded: loginNeeded)
            }
            UsageSectionView(title: "7-Day Window", percent: snapshot.sevenDayPercent,
                             resetsAt: snapshot.sevenDayResetsAt,
                             window: UsageForecast.sevenDayWindow,
                             fetchedAt: snapshot.fetchedAt, loginNeeded: loginNeeded)
        }
    }

    private func modelLimitsSection(_ limits: [ModelLimit], fetchedAt: Date) -> some View {
        let dim = UsageSnapshot.isStale(fetchedAt: fetchedAt, now: Date()) ? 0.55 : 1
        return VStack(alignment: .leading, spacing: 8) {
            Text("Per-model (weekly)")
                .font(.caption).fontWeight(.medium).foregroundStyle(.secondary)
            ForEach(limits) { limit in
                // Once a limit's reset has passed the window has rolled over to 0%, so drop
                // the stale percent (and its "critical" red) rather than showing a stuck value.
                let shown = UsageSnapshot.effectivePercent(limit.percent, resetsAt: limit.resetsAt)
                let color: Color = (limit.severity == "critical" && shown > 0) ? .red : UsageColor.level(shown)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(limit.modelName)
                            .font(.system(.subheadline, weight: .semibold))
                            .lineLimit(1)
                        Spacer()
                        Text("\(shown)%")
                            .font(.system(.title3, design: .rounded, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(color)
                            .opacity(dim)
                    }
                    ProgressBarView(percent: shown, color: color).opacity(dim)
                    if let resetsAt = limit.resetsAt {
                        Text("Resets in \(UsageFormatting.resetCountdown(until: resetsAt))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    private var sparkline: some View {
        SparklineView(dataPoints: accountView.history)
            .frame(height: 32)
    }

    private func updatedLine(_ fetchedAt: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let until = accountView.rateLimitedUntil {
                Text(UsageFormatting.rateLimitedText(until: until, now: context.date))
                    .font(.caption2).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help(rateLimitedHelp(now: context.date))
            } else {
                Text("Updated \(UsageFormatting.lastUpdatedText(since: fetchedAt))")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func rateLimitedHelp(now: Date) -> String {
        UsageFormatting.rateLimitedHelp(provider: account.provider.displayName,
                                        fetchedAt: accountView.snapshot?.fetchedAt, now: now)
    }

    /// The refresh error only. Anything to do with logging back in is `LoginPill`'s, hoisted
    /// out of this banner so it shows whether or not there's a snapshot.
    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10)).foregroundStyle(.orange)
            Text(message).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
            Spacer(minLength: 4)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
    }
}
