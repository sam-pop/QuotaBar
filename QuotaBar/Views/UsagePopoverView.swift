import SwiftUI

struct UsagePopoverView: View {
    @ObservedObject var viewModel: AccountsViewModel

    /// Horizontal padding wrapping the matrix (matches `matrix`'s `.padding(.horizontal, 12)`).
    private static let matrixHPadding: CGFloat = 24

    private var accountCount: Int { viewModel.accounts.count }

    /// The matrix's grid width: label column + one column per account + hairline separators.
    private var matrixGridWidth: CGFloat {
        UsageMatrixView.labelWidth
            + UsageMatrixView.columnWidth * CGFloat(accountCount)
            + CGFloat(max(accountCount - 1, 0)) * 0.5
    }

    /// Grid plus its surrounding padding — the width the matrix actually needs.
    private var matrixOuterWidth: CGFloat { matrixGridWidth + Self.matrixHPadding }

    /// Visible width of the screen the popover's window is on, reported by `WindowScreenReader`.
    /// `nil` until the window exists.
    @State private var windowScreenWidth: CGFloat?

    /// The popover's own screen, not `NSScreen.main` (the key window's screen), which on a
    /// multi-display setup can be a wider display and overflow the narrower one.
    /// The fallbacks cover the first layout pass before the window exists, and headless runs.
    private var visibleWidth: CGFloat {
        windowScreenWidth ?? NSScreen.main?.visibleFrame.width ?? 1440
    }

    /// Single account keeps the original 320-pt column; 2+ accounts widen to fit the matrix,
    /// up to what the screen can show.
    private var popoverWidth: CGFloat {
        PopoverLayout.width(accountCount: accountCount, matrixOuterWidth: matrixOuterWidth,
                            visibleWidth: visibleWidth)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if viewModel.accounts.isEmpty {
                emptyState
            } else if accountCount == 1 {
                // Single account keeps the taller, sparkline-forward layout.
                singleAccountList
            } else {
                matrix
            }

            // With accounts, adding another moves into the footer (see `footer`).
            if viewModel.accounts.isEmpty { addAccountControls }
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(width: popoverWidth)
        .background(WindowScreenReader { windowScreenWidth = $0 })
    }

    private var singleAccountList: some View {
        VStack(spacing: 14) {
            ForEach(viewModel.accountViews) { view in
                AccountRowView(viewModel: viewModel, accountView: view)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var matrix: some View {
        let content = UsageMatrixView(viewModel: viewModel, columns: viewModel.accountViews)
            .padding(.horizontal, 12).padding(.vertical, 10)
        if PopoverLayout.scrolls(matrixOuterWidth: matrixOuterWidth, visibleWidth: visibleWidth) {
            ScrollView(.horizontal, showsIndicators: true) { content }
        } else {
            content
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            // The symbol takes the title's own font so it scales with it and sits on the
            // same cap height.
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.accentColor)
            Text("QuotaBar").font(.system(size: 14, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.title2).foregroundStyle(.secondary)
            Text("No accounts yet").font(.callout).fontWeight(.medium)
            Text("Add an account below to start tracking its usage.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 20).padding(.horizontal, 16)
    }

    /// A provider's own logo for a menu item. Sizing and tint both live in the `NSImage`
    /// (see `ProviderShape.menuImage`) because SwiftUI's `NSMenuItem` bridge drops `.frame`
    /// and `.foregroundStyle` on a non-SF image.
    @ViewBuilder
    private func providerMark(_ shape: ProviderShape) -> some View {
        if let image = shape.menuImage(pointSize: 14) { Image(nsImage: image) }
    }

    /// The add-account menu, shared by the 0-account block (`fullWidth`) and the footer row.
    private func addAccountMenu(fullWidth: Bool) -> some View {
        Menu {
            Button {
                Task { await viewModel.beginAddAccountLogin(provider: .anthropic) }
            } label: { Label { Text("Claude") } icon: { providerMark(.claudeMark) } }
                .help("Opens claude.ai in your browser to sign in")
            Button {
                Task { await viewModel.beginAddAccountLogin(provider: .openai) }
            } label: { Label { Text("OpenAI / Codex") } icon: { providerMark(.openAIMark) } }
                .help("Opens auth.openai.com in your browser to sign in with your ChatGPT account")
            Button {
                Task { await viewModel.addCLIAccount(provider: .antigravity) }
            } label: { Label { Text("Antigravity") } icon: { providerMark(.antigravityMark) } }
                .help("Reads quota from the Antigravity CLI (agy) — no sign-in here")
        } label: {
            // A CLI probe has no login state to show, so the menu itself says it's busy.
            Label(viewModel.checkingCLIProvider.map { "Checking \($0.displayName)…" } ?? "Add account…",
                  systemImage: "plus.circle")
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .foregroundStyle(fullWidth ? .primary : .secondary)
        }
        .controlSize(.small)
        .fixedSize(horizontal: !fullWidth, vertical: false)
        .disabled(viewModel.checkingCLIProvider != nil)
        .help("One account at a time.")
    }

    private func addAccountErrorText(_ error: String) -> some View {
        Text(error).font(.caption2).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).lineLimit(3)
    }

    /// The 0-account block: a full-width menu above the footer.
    private var addAccountControls: some View {
        VStack(spacing: 4) {
            // Once an add-account login is running, its own controls replace the button that
            // started it — starting a second one would be refused anyway.
            if viewModel.loginAffordance(for: nil) == .none {
                addAccountMenu(fullWidth: true)
            } else {
                LoginPill(viewModel: viewModel, accountID: nil)
            }

            if let error = viewModel.addAccountError {
                addAccountErrorText(error)
            } else {
                Text("One account at a time.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    // MARK: - Footer

    /// Which footer row carries the add-account menu (1+ accounts only).
    private enum AddSlot { case none, topRow, bottomRow }

    /// 0 accounts: the plain footer (adding lives in `addAccountControls`). 1+ accounts: the
    /// add-account menu joins the footer — on the Bar row when it fits, else on the Quit row,
    /// else also with a shorter "Login" toggle label. Widest variant first.
    @ViewBuilder
    private var footer: some View {
        if viewModel.accounts.isEmpty {
            footerLayout(addSlot: .none, shortLoginLabel: false)
        } else {
            ViewThatFits(in: .horizontal) {
                footerLayout(addSlot: .topRow, shortLoginLabel: false)
                footerLayout(addSlot: .bottomRow, shortLoginLabel: false)
                footerLayout(addSlot: .bottomRow, shortLoginLabel: true, compactPicker: true)
            }
        }
    }

    /// The add-account slot inside a footer row. A running add-account login is a full-width
    /// banner (paste field, multi-line status), so it goes in `addAccountStatus`, not the row.
    @ViewBuilder
    private var footerAddSlot: some View {
        if viewModel.loginAffordance(for: nil) == .none {
            Spacer(minLength: 8)
            addAccountMenu(fullWidth: false)
        }
    }

    /// Add-account login banner and/or error, full width under the row holding the slot.
    /// `idealWidth: 0` keeps long text from deciding which `ViewThatFits` variant is chosen.
    @ViewBuilder
    private var addAccountStatus: some View {
        let showsPill = viewModel.loginAffordance(for: nil) != .none
        if showsPill || viewModel.addAccountError != nil {
            VStack(spacing: 4) {
                if showsPill { LoginPill(viewModel: viewModel, accountID: nil) }
                if let error = viewModel.addAccountError { addAccountErrorText(error) }
            }
            .frame(idealWidth: 0, maxWidth: .infinity)
        }
    }

    /// `compactPicker` (the 320 pt single-account width): small segmented picker, no "Bar:"
    /// caption — the picker keeps it as its help and accessibility label.
    private func footerLayout(addSlot: AddSlot, shortLoginLabel: Bool, compactPicker: Bool = false) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 2) {
                if !compactPicker { Text("Bar:").font(.caption2).foregroundStyle(.secondary) }
                Picker("", selection: $viewModel.menuBarDisplayMode) {
                    ForEach(MenuBarDisplayMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).controlSize(compactPicker ? .small : .regular).fixedSize()
                .help("Menu bar shows").accessibilityLabel("Menu bar shows")
                if addSlot == .topRow { footerAddSlot }
                Spacer(minLength: 8)
                Toggle(shortLoginLabel ? "Login" : "Launch at login", isOn: Binding(
                    get: { viewModel.launchAtLogin },
                    set: { _ in viewModel.toggleLaunchAtLogin() }
                ))
                .toggleStyle(.switch).controlSize(.mini).font(.caption2)
                .help("Launch at login").accessibilityLabel("Launch at login")
            }
            if addSlot == .topRow { addAccountStatus }

            if viewModel.notificationsAuthorized == false {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bell.slash")
                        Text("Notifications off — enable in System Settings").lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }

            HStack {
                Button {
                    Task { await viewModel.refreshAll(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderless).help("Refresh all now")
                if addSlot == .bottomRow { footerAddSlot }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.borderless).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            if addSlot == .bottomRow { addAccountStatus }
        }
    }
}

/// Reports the visible width of the screen hosting this view's window: once when the view
/// joins a window, and again whenever that window moves to another screen.
private struct WindowScreenReader: NSViewRepresentable {
    let onChange: (CGFloat?) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(onChange: onChange) }
    func updateNSView(_ nsView: ReaderView, context: Context) { nsView.onChange = onChange }

    final class ReaderView: NSView {
        var onChange: (CGFloat?) -> Void

        init(onChange: @escaping (CGFloat?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification,
                                                      object: window)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(screenChanged),
                                                   name: NSWindow.didChangeScreenNotification,
                                                   object: window)
            screenChanged()
        }

        @objc private func screenChanged() {
            let width = window?.screen?.visibleFrame.width
            // Deferred: this can fire mid-layout, and SwiftUI state must not change during an update.
            DispatchQueue.main.async { [onChange] in onChange(width) }
        }
    }
}
