import SwiftUI

/// Multi-account comparison layout: usage windows are rows, accounts are columns, so the
/// same stat lines up horizontally and the highest account in each row is flagged "peak".
/// Used for 2+ accounts; a single account keeps the taller `AccountRowView` layout.
struct UsageMatrixView: View {
    @ObservedObject var viewModel: AccountsViewModel
    let columns: [AccountsViewModel.AccountView]

    static let labelWidth: CGFloat = 74
    static let columnWidth: CGFloat = 172

    @State private var editingID: UUID?
    @State private var draftLabel = ""
    @State private var draftShortCode = ""

    /// One row of the metric per account: effective percent + reset, or nil when the account
    /// has no snapshot / doesn't report that metric.
    private struct CellData {
        let percent: Int
        let resetsAt: Date?
        let window: TimeInterval
        let fetchedAt: Date
    }

    /// Same rule as the menu bar: name the provider only when there is more than one.
    private var mixedProviders: Bool {
        MultiAccountMenuBar.providerShapes(for: columns.map(\.account.provider))
    }

    var body: some View {
        // One tick keeps every window's effective percent (and the leader flags) rolling over
        // the instant a reset passes, matching the popover sections.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            // Leading so the collapsed Trend row (label only) sits under the label column;
            // every other row spans the full grid width, so this moves nothing else.
            VStack(alignment: .leading, spacing: 0) {
                headerRow(now: now)
                metricRow(title: "5-Hour", subtitle: "session", now: now) { snap in
                    snap.fiveHourEffectivePercent(now: now).map {
                        CellData(percent: $0, resetsAt: snap.fiveHourResetsAt,
                                 window: UsageForecast.fiveHourWindow, fetchedAt: snap.fetchedAt)
                    }
                }
                // Per-model limits are weekly windows, so they live inside this row's cells
                // rather than in rows of their own.
                metricRow(title: "7-Day", subtitle: "weekly", now: now, perModel: true) { snap in
                    CellData(percent: snap.sevenDayEffectivePercent(now: now),
                             resetsAt: snap.sevenDayResetsAt,
                             window: UsageForecast.sevenDayWindow, fetchedAt: snap.fetchedAt)
                }
                trendRow
            }
            .background(alignment: .topLeading) { providerTints }
        }
    }

    // MARK: - Header row

    private func headerRow(now: Date) -> some View {
        row {
            cornerCell
            // Keyed by account id, not position: reordering moves a cell's view identity with
            // its account, so the edit popover attached to it follows the account instead of
            // dismissing and re-presenting on whatever account slid into that slot. The index
            // is still what the position-based bits (identity color, divider) read.
            ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
                columnDivider(index)
                headerCell(column, index: index, now: now)
            }
        }
        .overlay(alignment: .bottom) { Divider() }
    }

    private var cornerCell: some View {
        Color.clear.frame(width: Self.labelWidth, height: 1)
    }

    private func headerCell(_ column: AccountsViewModel.AccountView, index: Int, now: Date) -> some View {
        let account = column.account
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle().fill(AccountColor.color(forIndex: index)).frame(width: 7, height: 7)
                Text(account.label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 2)
                Button {
                    draftLabel = account.label
                    draftShortCode = account.shortCode ?? ""
                    editingID = account.id
                } label: { Image(systemName: "pencil").font(.system(size: 9)) }
                    .buttonStyle(.borderless).foregroundStyle(.tertiary).help("Rename / set menu-bar code")
                Button(role: .destructive) {
                    Task { await viewModel.remove(account.id) }
                } label: { Image(systemName: "trash").font(.system(size: 9)) }
                    .buttonStyle(.borderless).foregroundStyle(.tertiary).help("Remove this account")
            }
            if let email = account.email, email != account.label {
                Text(email).font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
            }
            if mixedProviders {
                HStack(spacing: 3) {
                    // The same asset the menu bar draws, via `ProviderShape` so no asset name
                    // is spelled out here. Claude's mark in its brand orange; every other
                    // provider's mark (OpenAI, Antigravity) is drawn as a template in the
                    // label's tertiary style. Never the severity color.
                    if let mark = ProviderShape.mark(for: account.provider, mixed: true).image {
                        Image(nsImage: mark)
                            .renderingMode(.template)
                            .resizable().scaledToFit().frame(height: 10)
                            .foregroundStyle(account.provider == .anthropic
                                             ? AnyShapeStyle(Color(nsColor: ProviderShape.claudeBrand))
                                             : AnyShapeStyle(HierarchicalShapeStyle.tertiary))
                    }
                    Text(account.provider.displayName.uppercased()).font(.system(size: 8, weight: .semibold)).tracking(0.4)
                }
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
            }
            freshness(column, now: now)
            if let message = column.inlineErrorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9)).foregroundStyle(.orange).lineLimit(3)
            }
            // A separate line, not a replacement for the one above: staleness and the
            // per-account refresh button it carries stay visible for the entire 7-day
            // warning window, same as `AccountRowView`'s layout.
            loginExpiryLine(column, now: now)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(width: Self.columnWidth, alignment: .leading)
        .popover(isPresented: editBinding(for: account.id), arrowEdge: .bottom) { editForm(account) }
    }

    @ViewBuilder
    private func freshness(_ column: AccountsViewModel.AccountView, now: Date) -> some View {
        // A login that needs starting — or one already running — replaces the freshness line:
        // how stale the numbers are matters less than the fact that they've stopped updating.
        if viewModel.loginAffordance(for: column.account.id) != .none {
            LoginPill(viewModel: viewModel, accountID: column.account.id, layout: .compact)
        } else if let until = column.rateLimitedUntil {
            // Replaces both "Stale · …" and "Couldn't load": the cause, and when it clears.
            Button {
                Task { await viewModel.refresh(column.account.id) }
            } label: {
                pill(text: UsageFormatting.rateLimitedText(until: until, now: now),
                     systemImage: "arrow.clockwise", tint: .orange)
            }
            .buttonStyle(.plain)
            .help(UsageFormatting.rateLimitedHelp(provider: column.account.provider.displayName,
                                                  fetchedAt: column.snapshot?.fetchedAt, now: now))
        } else if let snapshot = column.snapshot {
            let stale = UsageSnapshot.isStale(fetchedAt: snapshot.fetchedAt, now: now)
            let ago = UsageFormatting.lastUpdatedText(since: snapshot.fetchedAt, now: now)
            if stale {
                Button {
                    Task { await viewModel.refresh(column.account.id) }
                } label: {
                    pill(text: "Stale · \(ago)", systemImage: "arrow.clockwise", tint: .orange)
                }
                .buttonStyle(.plain)
                .help(column.errorMessage.map { "\($0)\nClick to refresh now." } ?? "Refresh this account now")
            } else {
                Label("Updated \(ago)", systemImage: "circle.fill")
                    .font(.system(size: 9)).foregroundStyle(.secondary)
                    .labelStyle(DotLabelStyle())
            }
        } else if let message = column.errorMessage {
            Text("Couldn't load").font(.system(size: 9)).foregroundStyle(.orange).help(message)
        } else {
            Text("Loading…").font(.system(size: 9)).foregroundStyle(.tertiary)
        }
    }

    /// Gated on `loginAffordance == .none` — same as `freshness` above's `LoginPill`
    /// branch — so this never shows alongside the dead-login pill, which already speaks
    /// for the account. A plain `if` with no wrapping container, so it contributes nothing
    /// to the enclosing `VStack` when there's no warning to show.
    @ViewBuilder
    private func loginExpiryLine(_ column: AccountsViewModel.AccountView, now: Date) -> some View {
        if viewModel.loginAffordance(for: column.account.id) == .none,
           let warning = LoginExpiry.warning(refreshTokenExpiresAt: column.refreshTokenExpiresAt, now: now) {
            Button {
                Task { await viewModel.beginLogin(column.account.id) }
            } label: {
                pill(text: warning, systemImage: "clock.badge.exclamationmark", tint: .orange)
            }
            .buttonStyle(.plain).help(loginHelp(for: column.account.id))
        }
    }

    /// Provider-aware like `LoginPill`'s own help — this line starts the same login.
    private func loginHelp(for accountID: UUID) -> String {
        switch viewModel.loginProvider(for: accountID) {
        case .anthropic: return "Opens claude.ai in your browser to sign in"
        case .openai: return "Opens auth.openai.com in your browser to sign in"
        case .antigravity: return "Antigravity uses the agy CLI's own sign-in — run agy in Terminal"
        }
    }

    // MARK: - Metric rows

    /// `perModel` adds each account's per-model weekly limits inside its own cell — only the
    /// 7-Day row asks for them, since that is the window they measure.
    private func metricRow(title: String, subtitle: String, now: Date, perModel: Bool = false,
                           value: @escaping (UsageSnapshot) -> CellData?) -> some View {
        let data: [CellData?] = columns.map { $0.snapshot.flatMap(value) }
        let flags = UsageComparison.leaders(data.map { $0?.percent })
        return row {
            labelCell(title, subtitle)
            ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
                columnDivider(index)
                metricCell(data[index], leader: flags[index], now: now,
                           loginNeeded: viewModel.loginAffordance(for: column.account.id) != .none,
                           models: perModel ? (column.snapshot?.modelLimits ?? []) : [])
            }
        }
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
    }

    @ViewBuilder
    private func metricCell(_ data: CellData?, leader: Bool, now: Date, loginNeeded: Bool,
                            models: [ModelLimit]) -> some View {
        Group {
            if let data {
                let color: Color = UsageColor.level(data.percent)
                let dim = UsageSnapshot.isStale(fetchedAt: data.fetchedAt, now: now) ? 0.55 : 1
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(data.percent)%")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit().foregroundStyle(color).opacity(dim)
                        Spacer(minLength: 2)
                        if leader {
                            Text("PEAK").font(.system(size: 8, weight: .heavy))
                                .tracking(0.5).foregroundStyle(.orange)
                        }
                    }
                    ProgressBarView(percent: data.percent, color: color).opacity(dim)
                    resetsLine(data, now: now, loginNeeded: loginNeeded)
                    // Per-model lines, in the order the snapshot lists them. Secondary weight
                    // throughout: these are a breakdown of the row above, and PEAK stays on the
                    // shared rows. A column without model limits renders nothing at all.
                    ForEach(models) { limit in
                        modelLine(limit, now: now, dim: dim)
                    }
                }
            } else {
                Text("—").font(.system(size: 15)).foregroundStyle(.quaternary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(width: Self.columnWidth, alignment: .leading)
        .overlay(alignment: .leading) {
            if leader {
                Capsule().fill(Color.orange).frame(width: 2.5).padding(.vertical, 8)
            }
        }
    }

    /// "resets …" with the window's forecast right-aligned beside it; a long "projected 100%
    /// in …" doesn't fit a column beside the countdown, so it drops to its own line. No
    /// forecast while the header shows the "Stale" pill or a `LoginPill`.
    @ViewBuilder
    private func resetsLine(_ data: CellData, now: Date, loginNeeded: Bool) -> some View {
        let resets = Text("resets \(UsageFormatting.resetCountdown(until: data.resetsAt))")
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary).lineLimit(1)
        if !loginNeeded, !UsageSnapshot.isStale(fetchedAt: data.fetchedAt, now: now),
           let forecast = UsageForecast.outcome(percent: Double(data.percent), resetsAt: data.resetsAt,
                                                window: data.window, fetchedAt: data.fetchedAt, now: now) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    resets
                    Spacer(minLength: 4)
                    UsageForecastLabel(outcome: forecast)
                }
                VStack(alignment: .leading, spacing: 2) {
                    resets
                    UsageForecastLabel(outcome: forecast)
                }
            }
        } else {
            resets
        }
    }

    /// One per-model weekly limit, folded under the 7-Day numbers. Same rollover and
    /// "critical" rule as the single-account `AccountRowView` section.
    private func modelLine(_ limit: ModelLimit, now: Date, dim: Double) -> some View {
        let shown = UsageSnapshot.effectivePercent(limit.percent, resetsAt: limit.resetsAt, now: now)
        let color: Color = (limit.severity == "critical" && shown > 0) ? .red : UsageColor.level(shown)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(limit.modelName).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 2)
                Text("\(shown)%").font(.system(size: 10, weight: .semibold))
                    .monospacedDigit().foregroundStyle(color).opacity(dim)
            }
            ProgressBarView(percent: shown, color: color, height: 3).opacity(dim)
            Text("resets \(UsageFormatting.resetCountdown(until: limit.resetsAt))")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.tertiary).lineLimit(1)
        }
        .padding(.top, 2)
    }

    // MARK: - Trend row

    /// Collapsed, the row is just its label: the sparkline cells (and their dividers) go.
    private var trendRow: some View {
        row {
            trendLabel
            if viewModel.showTrend { trendCells }
        }
    }

    /// The Trend row's label doubles as its collapse toggle (persisted in
    /// `AccountsViewModel.showTrend`).
    private var trendLabel: some View {
        let shown = viewModel.showTrend
        return Button {
            withAnimation { viewModel.showTrend.toggle() }
        } label: {
            HStack(alignment: .top, spacing: 3) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Trend").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text("recent").font(.system(size: 9)).foregroundStyle(.tertiary)
                }
                Image(systemName: shown ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                    .padding(.top, 3)
            }
            .padding(.leading, 4).padding(.trailing, 6).padding(.top, 11)
            .frame(width: Self.labelWidth, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(shown ? "Hide trend" : "Show trend")
        .accessibilityLabel("Trend")
        .accessibilityValue(shown ? "expanded" : "collapsed")
    }

    private var trendCells: some View {
        ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
            columnDivider(index)
            Group {
                if column.history.count >= 2 {
                    SparklineView(dataPoints: column.history)
                } else {
                    Text("—").font(.system(size: 15)).foregroundStyle(.quaternary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .frame(width: Self.columnWidth, alignment: .leading)
        }
    }

    // MARK: - Shared cell scaffolding

    /// A full-height wash behind each account column in its provider's tint, laid out with
    /// the same widths as the rows (label column, then divider + column per account).
    private var providerTints: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: Self.labelWidth)
            ForEach(Array(columns.enumerated()), id: \.element.id) { index, column in
                if index > 0 { Color.clear.frame(width: 0.5) }
                Color(nsColor: ProviderShape.columnTint(for: column.account.provider))
                    .frame(width: Self.columnWidth)
            }
        }
        .allowsHitTesting(false)
    }

    private func labelCell(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Text(subtitle).font(.system(size: 9)).foregroundStyle(.tertiary)
        }
        .padding(.leading, 4).padding(.trailing, 6).padding(.top, 11)
        .frame(width: Self.labelWidth, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 0) { content() }
    }

    @ViewBuilder
    private func columnDivider(_ index: Int) -> some View {
        if index > 0 {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 0.5)
        }
    }

    // MARK: - Editing

    private func editBinding(for id: UUID) -> Binding<Bool> {
        Binding(get: { editingID == id }, set: { if !$0 { editingID = nil } })
    }

    private func editForm(_ account: Account) -> some View {
        VStack(spacing: 8) {
            TextField("Label", text: $draftLabel).textFieldStyle(.roundedBorder)
            TextField("Menu-bar code", text: $draftShortCode).textFieldStyle(.roundedBorder)
                .help("Menu-bar prefix (e.g. P, W, 🏠). Blank = auto from the label.")
            // The popover is bound to `editingID`, which a move doesn't touch, so it stays
            // open and several moves in a row work without reopening it.
            HStack {
                Button {
                    viewModel.moveAccount(account.id, by: -1)
                } label: { Label("Move left", systemImage: "arrow.left") }
                    .disabled(viewModel.accounts.first?.id == account.id)
                Button {
                    viewModel.moveAccount(account.id, by: 1)
                } label: { Label("Move right", systemImage: "arrow.right") }
                    .disabled(viewModel.accounts.last?.id == account.id)
                Spacer()
            }
            .controlSize(.small)
            HStack {
                Spacer()
                Button("Cancel") { editingID = nil }
                Button("Save") {
                    let trimmed = draftLabel.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { viewModel.relabel(account.id, to: trimmed) }
                    viewModel.setShortCode(account.id, to: draftShortCode)
                    editingID = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12).frame(width: 240)
    }

    // MARK: - Bits

    private func pill(text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: systemImage).font(.system(size: 8))
            Text(text).font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.14)))
        .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 0.5))
    }
}

/// A tiny leading status dot for the "Updated Ns ago" line, tinted by the label's foreground.
private struct DotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 5)).foregroundStyle(.green)
            configuration.title
        }
    }
}
