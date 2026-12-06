# Antigravity provider — design + plan

Date: 2026-12-06. Status: Sam said "just dive in" (no design Q&A); every decision below is the lead's call.

## 1. Intent

Show Google Antigravity's quota in QuotaBar next to the Claude and OpenAI accounts, in the same
5-hour / weekly shape.

## 2. Spike facts (live, 2026-12-06, agy 1.5.25 via Homebrew cask, Antigravity.app 2.38.0)

- `agy usage --json` is Google's supported quota command (the forum answer for "how do I read my
  quota" is the CLI's `/usage`). It exits 0 in ~3 s and does not leave a process behind.
- `/opt/homebrew/bin/agy` is a symlink to a Homebrew command wrapper. The CLI keeps its own Google
  sign-in (`~/.gemini/antigravity-cli`), independent of QuotaBar.
- Output (abridged; `response` is the same data as TSV and is ignored):

```json
{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
  {"name":"Gemini Models","buckets":[
    {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.9901376962661743,"reset_time":"2026-12-13T01:12:03Z"},
    {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.9948601722717285,"reset_time":"2026-12-07T01:34:14Z"}]},
  {"name":"Claude and GPT models","buckets":[
    {"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
    {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
```

- An untouched bucket reports `remaining_fraction: 1` and the epoch as `reset_time`.
- Signed out (observed later the same day): `agy usage --json` exits 1 in ~1.4 s with empty
  stdout and stderr exactly
  `Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.` —
  no browser, no prompt.
- Not observed: a Starter (weekly-only) account, an exhausted bucket. The
  third-party CodexBar notes say Starter accounts can carry weekly buckets only.

## 3. Rejected approaches

- **Probe Antigravity.app's local language server** (`GetUserStatus` / `RetrieveUserQuotaSummary`
  over loopback HTTPS with a CSRF token read from the process). Undocumented, works only while the
  app runs, needs another process's arguments/environment. Rejected.
- **Google OAuth against `cloudcode-pa.googleapis.com/v1internal:*`.** Needs Antigravity's OAuth
  client extracted from its binary and a spoofed Hub User-Agent; Google shut third-party Gemini
  CLI OAuth down in June 2026. Rejected: ToS and breakage risk for a public repo.
- **Chosen: run `agy usage --json`.** Supported, structured, no secrets handled by QuotaBar.
  Ceiling: needs the CLI installed and signed in; no account email in the output.

## 4. Decisions

1. `Provider.antigravity` (raw value `"antigravity"`), `displayName` "Antigravity".
2. **Data mapping** (pure, fixture-tested, in `AntigravityUsageService`):
   - used % = `(1 - remaining_fraction) * 100`, clamped to 0…100.
   - A bucket's window is `window` (`"5h"` / `"weekly"`); buckets with any other window are ignored.
   - `reset_time` at or before 1970-01-01T00:00:01Z, missing, or unparseable → `""` (no reset).
   - `sevenDay` = the weekly bucket with the highest used % across groups (ties: first in order).
   - `fiveHour` = same over 5h buckets; `nil` when no group has one.
   - `limits` = one model-scoped line per group that has a weekly bucket, named by a short group
     label: "Gemini Models" → "Gemini", "Claude and GPT models" → "Claude + GPT", anything else →
     the group name unchanged. Percent = that group's weekly used %, resetsAt = its reset.
     Only emitted when there are ≥ 2 such lines (one line would just repeat the headline).
   - No weekly bucket anywhere, `status != "SUCCESS"`, or undecodable JSON →
     `AntigravityCLIError` (below), never `UsageAPIError.noToken`/`.tokenExpired`/401–403 (those
     would show a "Log in again" pill that cannot work for this provider).
3. **CLI runner** (`AntigravityCLI`, the only I/O):
   - Executable: first existing executable among `/opt/homebrew/bin/agy`, `/usr/local/bin/agy`,
     `~/.local/bin/agy`. No `PATH` search, no shell. Arguments exactly `["usage", "--json"]`.
   - Environment: inherited, with `PATH` prefixed by `/opt/homebrew/bin:/usr/local/bin` (a
     launchd-started app gets a minimal PATH and the wrapper may need it).
   - Async via `terminationHandler` + continuation (no `waitUntilExit` on the cooperative pool).
     stdout/stderr drained concurrently so a full pipe cannot deadlock. Timeout 30 s → terminate,
     throw `.timedOut`. stdin = `/dev/null`. cwd = temporary directory.
   - Errors (`AntigravityCLIError: LocalizedError, Equatable`):
     `.notInstalled` → "Antigravity CLI (agy) not found — install it with `brew install --cask antigravity-cli`";
     `.notSignedIn` (non-zero exit whose stderr contains "sign in", case-insensitive) →
     "Antigravity CLI isn't signed in — run agy in Terminal to sign in.";
     `.failed(String)` (any other non-zero exit, a spawn failure, or a non-`SUCCESS` status) →
     "agy usage failed: <first line, ≤ 120 chars, of: stderr (else stdout, else the exit
     status) minus a leading `Error: `; the spawn error; or the JSON `response`>";
     `.timedOut` → "agy usage timed out";
     `.unexpectedOutput` → "Couldn't read agy usage output".
   - Never logs stdout/stderr.
4. **Adapter** (`AntigravityProvider.adapter`): `supportsPaste false`; `beginLogin`/`exchange`
   throw `ProviderAdapterError.unavailable(.antigravity)`; `fetchIdentity` returns the fixed
   identity; `fetchUsage` ignores its token and runs the CLI; `refreshToken` throws
   `ProviderAdapterError.unavailable(.antigravity)`. The runner is injected (closure) so tests
   never spawn processes.
5. **Account**: no login. A placeholder credential
   `CachedCredentials(accessToken: "", refreshToken: nil, expiresAt: nil, provider: .antigravity)`
   is stored so `AccountRuntime` runs unchanged (no expiry → no refresh, no expiry warning) and
   `AccountMigration`'s rebuild still finds the account. Fixed identity
   `AccountIdentity(uuid: "antigravity-cli", email: nil, displayName: "Antigravity")` → existing
   per-provider dedupe makes it one account; a second add says it's already tracked.
6. **Add flow**: `AccountsViewModel.addCLIAccount(provider:)` — refuses while a login is running
   (same gate as `beginAddAccountLogin`), runs `adapter.fetchUsage("")` once; on failure shows the
   error through the existing add-account error text; on success goes through
   `completeAddAccount`. The menu gets a third item "Antigravity" with the mark and help
   "Reads quota from the Antigravity CLI (agy) — no sign-in here".
   Footer copy becomes "One account at a time." (no longer always a browser sign-in).
7. **Mark**: Google Gemini sparkle from simple-icons (CC0), asset `ProviderMarkAntigravity`,
   `ProviderShape.antigravityMark`, drawn in the label color like OpenAI (no new brand tint).
   Credited in the README alongside the others.
8. Every exhaustive switch gets a case; login-help strings for `.antigravity` say
   "Antigravity uses the agy CLI's own sign-in — run `agy` in Terminal". `ProviderAdapters` gets
   `var antigravity: ProviderAdapter = .unavailable(.antigravity)` so existing test call sites
   compile unchanged; `Dependencies.live` passes the real one.
9. Accepted ceilings: no account email; a downgrade to an older QuotaBar reads the account as
   Claude (`Provider.lenient`); threshold notifications keep their "5-hour"/"7-day" wording,
   which matches Antigravity's windows; non-`UsageAPIError` errors are not retried (next 60 s
   tick retries).

## 5. Security notes (lead)

Fixed absolute executable paths and fixed arguments; no shell, no user input reaches the
process. Output parsed as JSON with `JSONDecoder`, values clamped. Nothing from the CLI is logged.
No credentials are read or stored (the placeholder token is empty).

## 6. Plan (TDD; `make test` is the only arbiter)

- **T1 — model + decode + runner + adapter.** `Provider.antigravity` and every exhaustive switch
  (compile-only copy for UI sites), `ProviderAdapters.antigravity`,
  `QuotaBar/Services/AntigravityUsageService.swift` (DTOs, pure `decode(_ data:) throws ->
  UsageResponse`, `AntigravityCLIError`), `QuotaBar/Services/AntigravityCLI.swift` (runner),
  `AntigravityProvider.adapter`. Tests: decode fixture from §2 (headline = max used; epoch →
  no reset; group lines), weekly-only, single-group (no lines), exhausted (0 → 100%), clamp,
  non-SUCCESS, no weekly bucket, garbage JSON; runner tests against a temp shell script
  executable (success, non-zero exit with stderr, timeout with a short injected timeout,
  missing executable); provider persistence round-trip for `"antigravity"`.
- **T2 — add flow + UI.** `addCLIAccount`, menu item, mark asset + `ProviderShape` case, help
  copy, footer. Tests: add succeeds with stub adapter → account with label "Antigravity",
  provider `.antigravity`, placeholder credential stored, runtime attached; second add →
  dedupe notice, still one account; failing probe → error shown, no account; refused while a
  login is running; `ProviderShape.mark(for: .antigravity, mixed: true)` image loads.
- **T3 — README**: Antigravity section (requirements: `agy` installed + signed in; what's shown;
  no email), Gemini mark credit.
- Reviews: Opus fresh-context per task; Fable whole-branch (Codex seat unavailable: no Codex
  terminal on this repo). Lead: security pass, final QA incl. a live `make run` only with Sam's OK.
