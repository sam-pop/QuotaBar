import Testing
import Foundation

/// The runner tests spawn throwaway `#!/bin/sh` scripts from a temp directory — never `agy`.
@Suite("Antigravity CLI runner", .timeLimit(.minutes(1)))
struct AntigravityCLITests {

    /// Writes `body` as an executable script in a fresh temp directory and returns its path.
    private func script(_ body: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityCLITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("agy")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @Test("Runs the first existing candidate with exactly `usage --json` and returns stdout")
    func success() async throws {
        let path = try script(#"printf '{"args":"%s"}' "$*""#)
        let missing = "/nonexistent-\(UUID().uuidString)/agy"
        let data = try await AntigravityCLI(candidates: [missing, path]).run()
        #expect(String(decoding: data, as: UTF8.self) == #"{"args":"usage --json"}"#)
    }

    @Test("PATH is prefixed with the Homebrew directories; stdin is empty")
    func environment() async throws {
        let path = try script(#"printf '%s|' "$PATH"; cat"#)
        let output = String(decoding: try await AntigravityCLI(candidates: [path]).run(), as: UTF8.self)
        #expect(output.hasPrefix("/opt/homebrew/bin:/usr/local/bin"))
        #expect(output.hasSuffix("|"))
    }

    @Test("A non-zero exit is .failed with stderr's first line, trimmed, minus a leading \"Error: \"")
    func nonZeroExit() async throws {
        let path = try script("echo out; printf '  Error: Quota service down  \\nsecond\\n' >&2; exit 3")
        await #expect(throws: AntigravityCLIError.failed("Quota service down")) {
            try await AntigravityCLI(candidates: [path]).run()
        }
    }

    /// The exact output of a signed-out `agy usage --json` (spec §2).
    @Test("A signed-out agy is .notSignedIn")
    func notSignedIn() async throws {
        let path = try script("printf 'Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\\n' >&2; exit 1")
        await #expect(throws: AntigravityCLIError.notSignedIn) {
            try await AntigravityCLI(candidates: [path]).run()
        }
    }

    @Test("A non-zero exit with empty stderr falls back to stdout's first line, capped at 120 characters")
    func nonZeroExitStdout() async throws {
        let long = String(repeating: "x", count: 200)
        let path = try script("echo \(long); exit 1")
        await #expect(throws: AntigravityCLIError.failed(String(repeating: "x", count: 120))) {
            try await AntigravityCLI(candidates: [path]).run()
        }
    }

    @Test("A run past the timeout is terminated and throws .timedOut")
    func timeout() async throws {
        let path = try script("exec sleep 10")
        let start = Date()
        await #expect(throws: AntigravityCLIError.timedOut) {
            try await AntigravityCLI(candidates: [path], timeout: 0.5).run()
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test("A candidate that cannot be spawned is .failed, returned promptly")
    func spawnFails() async throws {
        // Executable bit set but no `#!` line and no Mach-O header: posix_spawn returns ENOEXEC
        // (it has no /bin/sh fallback), so `process.run()` itself throws.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityCLITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("agy")
        try Data("not a program\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)

        let start = Date()
        do {
            _ = try await AntigravityCLI(candidates: [url.path]).run()
            Issue.record("expected run() to throw")
        } catch let error as AntigravityCLIError {
            guard case .failed(let detail) = error else {
                Issue.record("expected .failed, got \(error)")
                return
            }
            // From the thrown spawn error, not a shell fallback's exit 127 / "command not found".
            #expect(!detail.isEmpty)
            #expect(!detail.hasPrefix("exit status"))
            #expect(!detail.contains("not found"))
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test("No existing candidate is .notInstalled")
    func notInstalled() async {
        await #expect(throws: AntigravityCLIError.notInstalled) {
            try await AntigravityCLI(candidates: ["/nonexistent-\(UUID().uuidString)/agy"]).run()
        }
    }
}

@Suite("Antigravity adapter")
struct AntigravityAdapterTests {
    private let weekly = Data(#"{"status":"SUCCESS","command":{"data":{"groups":[{"name":"G","buckets":[{"window":"weekly","remaining_fraction":0.25,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}"#.utf8)

    @Test("fetchUsage ignores its token and decodes the runner's output")
    func fetchUsage() async throws {
        let adapter = AntigravityProvider.adapter(run: { [weekly] in weekly })
        #expect(adapter.provider == .antigravity)
        #expect(adapter.supportsPaste == false)
        let response = try await adapter.fetchUsage("ignored")
        #expect(response.sevenDay.utilization == 75)
    }

    @Test("Runner errors pass through fetchUsage unchanged")
    func runnerErrorPassesThrough() async {
        let adapter = AntigravityProvider.adapter(run: { throw AntigravityCLIError.notInstalled })
        await #expect(throws: AntigravityCLIError.notInstalled) { try await adapter.fetchUsage("") }
    }

    @Test("Identity is the fixed CLI identity")
    func identity() async throws {
        let adapter = AntigravityProvider.adapter(run: { Data() })
        #expect(try await adapter.fetchIdentity("") == AccountIdentity(uuid: "antigravity-cli", email: nil, displayName: "Antigravity"))
    }

    @Test("Login, exchange and refresh are unavailable")
    func noLogin() async {
        let adapter = AntigravityProvider.adapter(run: { Data() })
        let unavailable = ProviderAdapterError.unavailable(.antigravity)
        await #expect(throws: unavailable) { _ = try await adapter.beginLogin(nil, false, nil) }
        await #expect(throws: unavailable) {
            _ = try await adapter.refreshToken(CachedCredentials(accessToken: "", refreshToken: nil, expiresAt: nil))
        }
        await #expect(throws: unavailable) {
            _ = try await adapter.exchange("code", PendingLogin(
                accountID: nil, mode: .paste, pkce: OAuthPKCE.generate(), redirectURI: "", startedAt: Date()))
        }
    }

    /// The default `.unavailable` adapter throws from `fetchIdentity`; the real one returns
    /// the fixed identity without running anything.
    @Test("The live dependencies use the real Antigravity adapter, not the unavailable default")
    @MainActor
    func liveWiring() async throws {
        let live = AccountsViewModel.Dependencies.live.adapters.adapter(for: .antigravity)
        #expect(try await live.fetchIdentity("").uuid == "antigravity-cli")
    }
}
