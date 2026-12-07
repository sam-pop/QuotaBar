import Foundation

/// Per-account usage runtime: owns one account's credential access, refresh loop, snapshot,
/// history, and threshold notifications. Plain (non-`ObservableObject`) — the coordinator
/// owns the published state and passes an `onChange` closure that this fires after any
/// state mutation, so SwiftUI re-renders without the nested-observation freeze.
///
/// Network operations are injected via `Dependencies` so the refresh orchestration is
/// testable without live calls. `@MainActor` so the load→mutate→save credential discipline
/// runs uninterrupted.
@MainActor
final class AccountRuntime {

    enum LoadingState: Equatable {
        case idle
        case loading
        case loaded(UsageSnapshot)
        case error(String)

        static func == (lhs: LoadingState, rhs: LoadingState) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.loading, .loading): return true
            case let (.loaded(a), .loaded(b)): return a.fetchedAt == b.fetchedAt
            case let (.error(a), .error(b)): return a == b
            default: return false
            }
        }
    }

    /// Injected network + clock seam.
    struct Dependencies {
        var fetchUsage: (String) async throws -> UsageResponse
        var refreshToken: (CachedCredentials) async throws -> CachedCredentials
        var now: () -> Date
        /// Fired for each newly-crossed usage threshold, so the coordinator can post a
        /// per-account notification. Optional so tests can omit it.
        var onThresholdCrossing: ((ThresholdTracker.Crossing) -> Void)?
        /// Fired at most once per `refresh()` for the most urgent newly-crossed
        /// login-expiry threshold, so the coordinator can post a per-account pre-expiry
        /// notification. `threshold` is the day-bucket (3 or 1) that fired, for a stable
        /// notification identifier; `daysRemaining` is the true remaining days, for the
        /// notification body — they can differ (e.g. a threshold re-fires at a smaller
        /// true remaining-days count than when it first fired). Optional so tests can
        /// omit it.
        var onLoginExpiryCrossing: ((_ threshold: Int, _ daysRemaining: Int) -> Void)?

        init(
            fetchUsage: @escaping (String) async throws -> UsageResponse,
            refreshToken: @escaping (CachedCredentials) async throws -> CachedCredentials,
            now: @escaping () -> Date,
            onThresholdCrossing: ((ThresholdTracker.Crossing) -> Void)? = nil,
            onLoginExpiryCrossing: ((_ threshold: Int, _ daysRemaining: Int) -> Void)? = nil
        ) {
            self.fetchUsage = fetchUsage
            self.refreshToken = refreshToken
            self.now = now
            self.onThresholdCrossing = onThresholdCrossing
            self.onLoginExpiryCrossing = onLoginExpiryCrossing
        }
    }

    let id: UUID
    private(set) var state: LoadingState = .idle
    private(set) var snapshot: UsageSnapshot?
    private(set) var history: [UsageDataPoint] = []
    private(set) var needsReAuth = false
    /// The stored credentials' refresh-token expiry, refreshed alongside every fetch —
    /// never read from the keychain on its own, so the coordinator can mirror it into a
    /// `@Published` property without per-render I/O.
    private(set) var refreshTokenExpiresAt: Date?
    /// Set while the last fetch failed with a 429: periodic refreshes before this instant
    /// are skipped without a network call. Cleared by a fetch that ends any other way and by
    /// `credentialsReplaced()`.
    private(set) var rateLimitedUntil: Date?
    /// 429s in a row since the last successful fetch, counting only those that arrive with no
    /// window active — a forced refresh's 429 inside a window keeps the current step. Drives
    /// the doubling backoff.
    private var consecutiveRateLimits = 0

    private let credentials: AccountCredentialManager
    private let persistence: AccountPersistence
    private let deps: Dependencies
    private let onChange: () -> Void
    private var breaker: RefreshCircuitBreaker
    private var thresholdTracker: ThresholdTracker
    private var loginExpiryNotifier = LoginExpiry.Notifier()
    private var refreshTask: Task<Void, Never>?
    /// Bumped by `credentialsReplaced()`. A `refresh()` call captures this at entry and
    /// checks it again after its awaited fetch returns; if it no longer matches, a newer
    /// `refresh()` (from `credentialsReplaced()`) has already run to completion, so this
    /// call's result is stale and must not overwrite `state`/`needsReAuth`/`snapshot`.
    private var epoch = 0

    private static let maxHistoryPoints = 288      // 24 hours at 5-min sampling
    private static let historySampleInterval: TimeInterval = 300

    init(
        id: UUID,
        credentials: AccountCredentialManager,
        persistence: AccountPersistence,
        deps: Dependencies,
        breaker: RefreshCircuitBreaker = RefreshCircuitBreaker(),
        thresholdTracker: ThresholdTracker = ThresholdTracker(),
        onChange: @escaping () -> Void = {}
    ) {
        self.id = id
        self.credentials = credentials
        self.persistence = persistence
        self.deps = deps
        self.breaker = breaker
        self.thresholdTracker = thresholdTracker
        self.onChange = onChange
        self.snapshot = persistence.loadSnapshot()
        self.history = persistence.loadHistory()
        if let snapshot { self.state = .loaded(snapshot) }
    }

    /// `force` is a user-initiated refresh: it fetches even inside a rate-limit window.
    func refresh(force: Bool = false) async {
        if !force, let until = rateLimitedUntil, deps.now() < until { return }
        let startEpoch = epoch
        if snapshot == nil { state = .loading }
        do {
            let snap = try await fetchWithRetry()
            guard startEpoch == epoch else { return }
            snapshot = snap
            state = .loaded(snap)
            needsReAuth = false
            rateLimitedUntil = nil
            consecutiveRateLimits = 0
            persistence.saveSnapshot(snap)
            recordHistory(snap)
            checkThresholds(snap)
        } catch let error as UsageAPIError {
            guard startEpoch == epoch else { return }
            state = .error(error.localizedDescription)
            needsReAuth = error.needsReLogin
            if case .rateLimited(let retryAfter) = error {
                let now = deps.now()
                if rateLimitedUntil.map({ now >= $0 }) ?? true { consecutiveRateLimits += 1 }
                let until = now.addingTimeInterval(
                    max(retryAfter ?? 0, Self.rateLimitBackoff(consecutive: consecutiveRateLimits)))
                rateLimitedUntil = max(rateLimitedUntil ?? until, until)
            } else {
                rateLimitedUntil = nil
            }
        } catch {
            guard startEpoch == epoch else { return }
            state = .error(error.localizedDescription)
            rateLimitedUntil = nil
        }
        onChange()
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    /// Called after new credentials have been stored for this account (e.g. a fresh
    /// browser login). Resets the circuit breaker to a fresh un-tripped state — the prior
    /// breaker may still be tripped from the dead-token era and would otherwise keep
    /// blocking refresh attempts for up to its re-arm window even though the new
    /// credentials are known-good — clears `needsReAuth`, bumps `epoch` so a `refresh()`
    /// already in flight (e.g. a timer tick that started against the old credentials)
    /// cannot clobber this call's result when it later resumes, and re-fetches.
    func credentialsReplaced() async {
        epoch += 1
        breaker.reset()
        needsReAuth = false
        rateLimitedUntil = nil
        consecutiveRateLimits = 0
        await refresh()
    }

    /// 120 s after the first 429, doubling per consecutive 429, capped at 15 minutes.
    private static func rateLimitBackoff(consecutive: Int) -> TimeInterval {
        min(120 * pow(2, Double(max(0, consecutive - 1))), 900)
    }

    // MARK: - Fetch with retry + OAuth refresh

    private func fetchWithRetry() async throws -> UsageSnapshot {
        guard var creds = try? credentials.credentials(for: id) else {
            throw UsageAPIError.noToken
        }

        // Proactive refresh when the token is near expiry, gated by the breaker so a dead
        // refresh token doesn't hammer the endpoint. `refreshTokenDead` is set only when the
        // token endpoint rejected the refresh token, or the breaker (which trips on
        // rejections alone) refused to try; it feeds the dead-login check below. Any other
        // failure (offline, timeout, 429, 5xx) falls through to the fetch, where the
        // reactive 401/403 path is the safety net.
        var refreshTokenDead = false
        if creds.needsRefresh(now: deps.now()) {
            if breaker.allowsAttempt(now: deps.now()) {
                let attempt = await tryTokenRefresh(creds)
                if let refreshed = attempt.refreshed { creds = refreshed }
                refreshTokenDead = attempt.failure == .rejected
            } else {
                refreshTokenDead = true
            }
        }

        // Checked after the proactive-refresh attempt above (not before) — that attempt is
        // gated on the ACCESS token's own `expiresAt`, never this one, but when it succeeds
        // it also re-arms the refresh token's ~28-day window, so reading `creds` here
        // (already reassigned above on success) reflects the new expiry, not the old one.
        refreshTokenExpiresAt = creds.refreshTokenExpiresAt
        checkLoginExpiry(creds.refreshTokenExpiresAt)

        // Known-dead login: the access token is past expiry and the refresh above was rejected
        // or refused by the breaker, whatever `refreshTokenExpiresAt` says (OpenAI never sets
        // it; a stored future date doesn't outrank the token endpoint's rejection). Don't
        // fetch — observed: Anthropic's usage endpoint answered an expired token with 429
        // rate_limit_error (2026-12-06), not 401, so the reactive path below never saw an
        // auth error and the account sat "Stale" instead of asking for a login.
        // A transient refresh failure leaves `refreshTokenDead` false and still fetches; a
        // nil `expiresAt` (legacy payloads) skips this check.
        let now = deps.now()
        if refreshTokenDead, let accessExpiry = creds.expiresAt, accessExpiry <= now {
            throw UsageAPIError.tokenExpired
        }

        let policy = RetryPolicy()
        var rng = SystemRandomNumberGenerator()
        var lastError: UsageAPIError?

        for attempt in 1...policy.maxAttempts {
            do {
                return UsageSnapshot(from: try await deps.fetchUsage(creds.accessToken))
            } catch let error as UsageAPIError where error.isAuthError {
                if breaker.allowsAttempt(now: deps.now()), let refreshed = await tryTokenRefresh(creds).refreshed {
                    return UsageSnapshot(from: try await deps.fetchUsage(refreshed.accessToken))
                }
                throw UsageAPIError.tokenExpired
            } catch let error as UsageAPIError where error.isTransient {
                lastError = error
                if attempt < policy.maxAttempts {
                    try? await Task.sleep(for: .seconds(policy.delay(forAttempt: attempt, using: &rng)))
                }
            }
        }
        throw lastError ?? UsageAPIError.invalidResponse(-1)
    }

    /// Attempts an OAuth token refresh, updating the breaker and the stored credentials.
    /// Returns the new credentials on success, or the classified failure.
    private func tryTokenRefresh(
        _ creds: CachedCredentials
    ) async -> (refreshed: CachedCredentials?, failure: OAuthRefreshOutcome?) {
        do {
            var refreshed = try await deps.refreshToken(creds)
            // A refresh response that omits refresh_token_expires_in must not be read as
            // "expiry unknown" — carry forward the prior value as a conservative floor:
            // under token rotation the true expiry can only be later, and nil would
            // silently disable the expiry warning entirely.
            if refreshed.refreshTokenExpiresAt == nil {
                refreshed.refreshTokenExpiresAt = creds.refreshTokenExpiresAt
            }
            refreshTokenExpiresAt = refreshed.refreshTokenExpiresAt
            breaker.recordSuccess()
            try? credentials.update(id: id, credentials: refreshed)
            return (refreshed, nil)
        } catch {
            let outcome = OAuthRefreshOutcome.classify(error)
            breaker.record(outcome, now: deps.now())
            return (nil, outcome)
        }
    }

    // MARK: - History + thresholds

    private func recordHistory(_ snapshot: UsageSnapshot) {
        let point = UsageDataPoint(
            timestamp: snapshot.fetchedAt,
            fiveHourPercent: snapshot.fiveHourPercent,
            sevenDayPercent: snapshot.sevenDayPercent
        )
        let updated = HistoryBuffer.appending(
            point, to: history,
            maxPoints: Self.maxHistoryPoints,
            minInterval: Self.historySampleInterval
        )
        guard updated.last?.timestamp != history.last?.timestamp else { return }
        history = updated
        persistence.saveHistory(history)
    }

    private func checkThresholds(_ snapshot: UsageSnapshot) {
        let crossings = thresholdTracker.record(
            fiveHour: snapshot.fiveHourPercent,
            sevenDay: snapshot.sevenDayPercent
        )
        for crossing in crossings { deps.onThresholdCrossing?(crossing) }
    }

    /// Run once credentials are available on every `refresh()`, regardless of whether the
    /// usage fetch afterward succeeds — the refresh token's expiry comes from the
    /// already-loaded credentials, not the network. Fires only the single most urgent
    /// threshold crossed this call (the smallest day-count), so a jump past both 3d and 1d
    /// at once posts one notification, not two.
    private func checkLoginExpiry(_ expiresAt: Date?) {
        let crossings = loginExpiryNotifier.check(refreshTokenExpiresAt: expiresAt, now: deps.now())
        guard let threshold = crossings.min(), let expiresAt else { return }
        deps.onLoginExpiryCrossing?(threshold, LoginExpiry.daysRemaining(until: expiresAt, now: deps.now()))
    }
}
