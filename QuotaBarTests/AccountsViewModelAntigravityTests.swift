import Testing
import Foundation
import UserNotifications

@Suite("AccountsViewModel Antigravity add", .timeLimit(.minutes(1)))
@MainActor
struct AccountsViewModelAntigravityTests {
    /// Drives the injected `agy` runner and records what the view model asked of it.
    private final class Script: @unchecked Sendable {
        var runCalls = 0
        var runError: Error?
        /// When set, the next run parks until `release` is resumed.
        var holdNextRun = false
        var release: CheckedContinuation<Void, Never>?
        var anthropicBeginCalls = 0
        var notifications: [UNNotificationRequest] = []
    }

    private nonisolated static let agyOutput = Data(#"""
    {"status":"SUCCESS","response":"","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.75,"reset_time":"2026-12-13T01:12:03Z"},{"window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-07T01:34:14Z"}]}]}}}
    """#.utf8)

    private func ephemeralDefaults() -> UserDefaults {
        let suite = "AccountsViewModelAntigravityTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeDeps(_ script: Script) -> AccountsViewModel.Dependencies {
        let antigravity = AntigravityProvider.adapter(run: {
            script.runCalls += 1
            if script.holdNextRun {
                script.holdNextRun = false
                await withCheckedContinuation { script.release = $0 }
            }
            if let error = script.runError { throw error }
            return Self.agyOutput
        })
        // A Claude login that parks in paste mode, holding the one pending-login slot.
        let pkce = OAuthPKCE.generate()
        let base = ProviderAdapter.unavailable(.anthropic)
        let anthropic = ProviderAdapter(
            provider: .anthropic, supportsPaste: true,
            beginLogin: { accountID, _, _ in
                script.anthropicBeginCalls += 1
                let pending = PendingLogin(accountID: accountID, mode: .paste, pkce: pkce,
                                           redirectURI: "https://example.invalid/callback",
                                           startedAt: Date(timeIntervalSince1970: 0))
                return (pending, URL(string: "https://example.invalid/authorize")!, nil, nil)
            },
            exchange: base.exchange, fetchIdentity: base.fetchIdentity,
            fetchUsage: base.fetchUsage, refreshToken: base.refreshToken)
        return AccountsViewModel.Dependencies(
            adapters: ProviderAdapters(anthropic: anthropic, openai: .unavailable(.openai),
                                       antigravity: antigravity),
            openURL: { _ in },
            now: { Date(timeIntervalSince1970: 0) },
            resolveLegacyCredentials: { nil },
            deleteLegacyArtifacts: {},
            requestNotificationAuthorization: { nil },
            addNotification: { script.notifications.append($0) })
    }

    private func makeVM(_ script: Script, store: InMemoryAccountCredentialStore) -> AccountsViewModel {
        let defaults = ephemeralDefaults()
        return AccountsViewModel(accountsStore: AccountsStore(defaults: defaults), credentialStore: store,
                                 defaults: defaults, startTimer: false, deps: makeDeps(script))
    }

    @Test("Adding Antigravity stores a placeholder credential, labels it Antigravity, and loads its usage")
    func addSucceeds() async throws {
        let script = Script()
        let store = InMemoryAccountCredentialStore()
        let vm = makeVM(script, store: store)

        await vm.addCLIAccount(provider: .antigravity)

        let account = try #require(vm.accounts.first)
        #expect(vm.accounts.count == 1)
        #expect(account.label == "Antigravity")
        #expect(account.provider == .antigravity)
        #expect(account.accountUUID == "antigravity-cli")
        let stored = try #require(try store.loadAll()[account.id])
        #expect(stored.accessToken == "")
        #expect(stored.refreshToken == nil)
        #expect(stored.expiresAt == nil)
        #expect(stored.provider == .antigravity)
        // The runtime is attached and fetched: probe + first refresh.
        #expect(vm.snapshots[account.id]?.sevenDayPercent == 25)
        #expect(script.runCalls == 2)
        #expect(vm.addAccountError == nil)
        #expect(vm.addLoginState == .idle)
        #expect(vm.pendingLogin == nil)
        #expect(script.notifications.last?.content.title == "Antigravity: added")
    }

    @Test("A second Antigravity add keeps one account and says it is already tracked")
    func secondAddDedupes() async {
        let script = Script()
        let vm = makeVM(script, store: InMemoryAccountCredentialStore())

        await vm.addCLIAccount(provider: .antigravity)
        await vm.addCLIAccount(provider: .antigravity)

        #expect(vm.accounts.count == 1)
        guard case .notice(let message) = vm.addLoginState else {
            Issue.record("expected a notice, got \(vm.addLoginState)")
            return
        }
        // No login to refresh for a CLI account, so the notice must not claim one.
        #expect(message == "“Antigravity” is already tracked.")
    }

    @Test("A failing probe shows the CLI's message and adds nothing")
    func failingProbe() async throws {
        let script = Script()
        script.runError = AntigravityCLIError.notInstalled
        let store = InMemoryAccountCredentialStore()
        let vm = makeVM(script, store: store)

        await vm.addCLIAccount(provider: .antigravity)

        let message = try #require(AntigravityCLIError.notInstalled.errorDescription)
        #expect(vm.addAccountError?.contains(message) == true)
        #expect(vm.accounts.isEmpty)
        #expect(try store.loadAll().isEmpty)
        #expect(store.saveCount == 0)

        // Once agy works, a retry succeeds and the stale error goes.
        script.runError = nil
        await vm.addCLIAccount(provider: .antigravity)
        #expect(vm.accounts.count == 1)
        #expect(vm.addAccountError == nil)
    }

    @Test("Adding Antigravity is refused while a browser login is pending")
    func refusedWhileLoginPending() async throws {
        let script = Script()
        let store = InMemoryAccountCredentialStore()
        let vm = makeVM(script, store: store)

        await vm.beginAddAccountLogin(provider: .anthropic)
        let pending = try #require(vm.pendingLogin)

        await vm.addCLIAccount(provider: .antigravity)

        #expect(script.runCalls == 0)
        #expect(vm.accounts.isEmpty)
        #expect(try store.loadAll().isEmpty)
        #expect(vm.pendingLogin == pending)
        #expect(vm.addLoginState == .awaitingPaste)
    }

    @Test("Two quick Antigravity clicks run one probe and add one account; no login starts meanwhile")
    func doubleClickRace() async {
        let script = Script()
        script.holdNextRun = true
        let vm = makeVM(script, store: InMemoryAccountCredentialStore())

        let first = Task { await vm.addCLIAccount(provider: .antigravity) }
        while script.release == nil { await Task.yield() }

        await vm.addCLIAccount(provider: .antigravity)      // second click, probe still running
        await vm.beginAddAccountLogin(provider: .anthropic)  // a browser login is refused too
        #expect(script.runCalls == 1)
        #expect(script.anthropicBeginCalls == 0)

        script.release?.resume()
        await first.value

        #expect(vm.accounts.count == 1)
        #expect(vm.addLoginState == .idle)
        // The gate reopens once the add is done.
        await vm.beginAddAccountLogin(provider: .anthropic)
        #expect(script.anthropicBeginCalls == 1)
    }

    @Test("A lost placeholder credential never offers a browser login for Antigravity")
    func noLogInPillForAntigravity() async throws {
        let script = Script()
        let store = InMemoryAccountCredentialStore()
        let vm = makeVM(script, store: store)
        await vm.addCLIAccount(provider: .antigravity)
        let account = try #require(vm.accounts.first)

        try store.save([:])           // the keychain item is gone → the runtime sees .noToken
        await vm.refresh(account.id)

        #expect(vm.needsReAuth[account.id] == false)
        #expect(vm.loginAffordance(for: account.id) == .none)
    }
}
