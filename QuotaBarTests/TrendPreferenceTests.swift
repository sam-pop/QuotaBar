import Testing
import Foundation

/// The Trend row's collapsed/expanded state is a persisted preference on the view model,
/// stored the same way as `menuBarDisplayMode`.
@Suite("Trend row preference", .timeLimit(.minutes(1)))
@MainActor
struct TrendPreferenceTests {

    private func ephemeralDefaults() -> UserDefaults {
        let suite = "TrendPreferenceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// No accounts and every adapter unavailable: nothing here may touch network or keychain.
    private func makeVM(_ defaults: UserDefaults) -> AccountsViewModel {
        AccountsViewModel(
            accountsStore: AccountsStore(defaults: defaults),
            credentialStore: InMemoryAccountCredentialStore(),
            defaults: defaults,
            startTimer: false,
            deps: AccountsViewModel.Dependencies(
                adapters: ProviderAdapters(anthropic: .unavailable(.anthropic), openai: .unavailable(.openai)),
                openURL: { _ in },
                now: { Date(timeIntervalSince1970: 0) },
                resolveLegacyCredentials: { nil },
                deleteLegacyArtifacts: {},
                requestNotificationAuthorization: { nil },
                addNotification: { _ in }))
    }

    @Test("The trend is shown by default, so existing users see no change")
    func defaultsToShown() {
        #expect(makeVM(ephemeralDefaults()).showTrend == true)
    }

    @Test("Hiding the trend survives a relaunch, and so does showing it again")
    func persistsAcrossRelaunch() {
        let defaults = ephemeralDefaults()
        makeVM(defaults).showTrend = false
        #expect(defaults.object(forKey: "showTrend") as? Bool == false)
        let relaunched = makeVM(defaults)
        #expect(relaunched.showTrend == false)

        relaunched.showTrend = true
        #expect(makeVM(defaults).showTrend == true)
    }
}
