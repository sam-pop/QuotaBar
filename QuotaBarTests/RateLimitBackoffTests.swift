import Testing
import Foundation

@Suite("Rate-limit backoff")
@MainActor
struct RateLimitBackoffTests {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// Mutable clock + call counters the stubbed deps close over.
    private final class Harness {
        var now: Date
        var fetchCalls = 0
        var refreshCalls = 0
        /// Results the fetch stub returns in order; the last one repeats.
        var results: [Result<UsageResponse, UsageAPIError>]
        init(now: Date, results: [Result<UsageResponse, UsageAPIError>]) {
            self.now = now
            self.results = results
        }
    }

    private static let ok = UsageResponse(
        fiveHour: UsagePeriod(utilization: 10, resetsAt: "2026-07-09T18:30:00Z"),
        sevenDay: UsagePeriod(utilization: 20, resetsAt: "2026-07-16T00:00:00Z")
    )

    private func makeRuntime(_ h: Harness, id: UUID = UUID()) -> AccountRuntime {
        let suite = "RateLimitBackoffTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = InMemoryAccountCredentialStore([
            id: CachedCredentials(accessToken: "sk-ant-oat01-tok", refreshToken: "r", expiresAt: nil)
        ])
        let deps = AccountRuntime.Dependencies(
            fetchUsage: { _ in
                h.fetchCalls += 1
                let result = h.results.count > 1 ? h.results.removeFirst() : h.results[0]
                return try result.get()
            },
            refreshToken: { creds in
                h.refreshCalls += 1
                return creds
            },
            now: { h.now }
        )
        return AccountRuntime(id: id, credentials: AccountCredentialManager(store: store),
                              persistence: AccountPersistence(defaults: defaults, accountID: id),
                              deps: deps)
    }

    @Test("A 429 backs off 120 s without a token refresh or a re-login prompt")
    func firstRateLimit() async {
        let h = Harness(now: t0, results: [.failure(.rateLimited(retryAfter: nil))])
        let runtime = makeRuntime(h)

        await runtime.refresh()

        #expect(runtime.rateLimitedUntil == t0.addingTimeInterval(120))
        #expect(h.refreshCalls == 0)
        #expect(runtime.needsReAuth == false)
        #expect(h.fetchCalls == 1)
    }

    @Test("Consecutive 429s double the backoff: 120, 240, 480, then a 900 s cap")
    func backoffDoublesAndCaps() async throws {
        let h = Harness(now: t0, results: [.failure(.rateLimited(retryAfter: nil))])
        let runtime = makeRuntime(h)

        var delays: [TimeInterval] = []
        for _ in 0..<5 {
            await runtime.refresh(force: true)
            delays.append(try #require(runtime.rateLimitedUntil).timeIntervalSince(h.now))
        }

        #expect(delays == [120, 240, 480, 900, 900])
        #expect(h.refreshCalls == 0)
    }

    @Test("A Retry-After longer than the backoff wins")
    func retryAfterHonored() async {
        let h = Harness(now: t0, results: [.failure(.rateLimited(retryAfter: 300))])
        let runtime = makeRuntime(h)

        await runtime.refresh()

        #expect(runtime.rateLimitedUntil == t0.addingTimeInterval(300))
    }

    @Test("A periodic refresh inside the window makes no fetch; a forced one does")
    func periodicSkipsForcedFetches() async {
        let h = Harness(now: t0, results: [.failure(.rateLimited(retryAfter: nil))])
        let runtime = makeRuntime(h)
        await runtime.refresh()
        #expect(h.fetchCalls == 1)

        h.now = t0.addingTimeInterval(60)
        await runtime.refresh()
        #expect(h.fetchCalls == 1)

        await runtime.refresh(force: true)
        #expect(h.fetchCalls == 2)

        // Past the (now 240 s) window, the periodic refresh fetches again.
        h.now = t0.addingTimeInterval(60 + 241)
        await runtime.refresh()
        #expect(h.fetchCalls == 3)
    }

    @Test("A successful fetch clears the backoff and resets its doubling")
    func successClears() async {
        let h = Harness(now: t0, results: [.failure(.rateLimited(retryAfter: nil)),
                                           .failure(.rateLimited(retryAfter: nil)),
                                           .success(Self.ok),
                                           .failure(.rateLimited(retryAfter: nil))])
        let runtime = makeRuntime(h)
        await runtime.refresh()
        await runtime.refresh(force: true)
        #expect(runtime.rateLimitedUntil == t0.addingTimeInterval(240))

        await runtime.refresh(force: true)
        #expect(runtime.rateLimitedUntil == nil)

        await runtime.refresh()
        #expect(runtime.rateLimitedUntil == t0.addingTimeInterval(120))
    }

    @Test("credentialsReplaced clears the backoff and fetches inside the window")
    func credentialsReplacedClears() async {
        let h = Harness(now: t0, results: [.failure(.rateLimited(retryAfter: nil)), .success(Self.ok)])
        let runtime = makeRuntime(h)
        await runtime.refresh()
        #expect(runtime.rateLimitedUntil != nil)

        await runtime.credentialsReplaced()

        #expect(h.fetchCalls == 2)
        #expect(runtime.rateLimitedUntil == nil)
        #expect(runtime.snapshot != nil)
    }

    // MARK: - Service response mapping

    @Test("Status 429 maps to .rateLimited, with Retry-After seconds only when > 0")
    func statusMapping() {
        func retryAfter(_ error: UsageAPIError) -> TimeInterval?? {
            if case .rateLimited(let value) = error { return .some(value) }
            return nil
        }
        #expect(retryAfter(UsageAPIError.forStatus(429, retryAfter: nil)) == .some(nil))
        #expect(retryAfter(UsageAPIError.forStatus(429, retryAfter: "0")) == .some(nil))
        #expect(retryAfter(UsageAPIError.forStatus(429, retryAfter: "300")) == .some(300))
        #expect(retryAfter(UsageAPIError.forStatus(429, retryAfter: "Wed, 21 Oct 2026 07:28:00 GMT")) == .some(nil))
        if case .invalidResponse(500) = UsageAPIError.forStatus(500, retryAfter: "30") {} else {
            Issue.record("500 must stay invalidResponse")
        }
        #expect(UsageAPIError.rateLimited(retryAfter: nil).needsReLogin == false)
        #expect(UsageAPIError.rateLimited(retryAfter: nil).isAuthError == false)
    }

    // MARK: - Pill text

    @Test("Rate-limited pill counts down to the retry, '<1m' under a minute")
    func pillText() {
        #expect(UsageFormatting.rateLimitedText(until: t0.addingTimeInterval(240), now: t0)
                == "Rate limited · retrying in 4m")
        #expect(UsageFormatting.rateLimitedText(until: t0.addingTimeInterval(59), now: t0)
                == "Rate limited · retrying in <1m")
        #expect(UsageFormatting.rateLimitedText(until: t0.addingTimeInterval(-5), now: t0)
                == "Rate limited · retrying in <1m")
    }

    @Test("Rate-limited help names the provider and the data's age")
    func pillHelp() {
        #expect(UsageFormatting.rateLimitedHelp(provider: "Anthropic",
                                                fetchedAt: t0.addingTimeInterval(-12 * 60), now: t0)
                == "Anthropic is rate-limiting usage requests for this account. Showing data from 12 min ago.")
        #expect(UsageFormatting.rateLimitedHelp(provider: "OpenAI", fetchedAt: nil, now: t0)
                == "OpenAI is rate-limiting usage requests for this account.")
    }
}
