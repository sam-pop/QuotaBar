import Foundation

/// Runs `agy usage --json` and returns its stdout. The only I/O behind the Antigravity
/// provider: fixed executable paths, fixed arguments, no shell, and its output is never logged.
struct AntigravityCLI: Sendable {
    static let defaultCandidates = [
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
        NSHomeDirectory() + "/.local/bin/agy",
    ]

    /// Tried in order; the first executable one runs. No `PATH` search.
    var candidates: [String] = defaultCandidates
    var timeout: TimeInterval = 30

    func run() async throws -> Data {
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw AntigravityCLIError.notInstalled
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["usage", "--json"]
        var environment = ProcessInfo.processInfo.environment
        // An app launched outside a shell may get a minimal PATH; the Homebrew wrapper may need these.
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin" + (environment["PATH"].map { ":" + $0 } ?? "")
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let once = ResumeOnce()
        let output = Output()
        // Drain both pipes concurrently so neither can fill and stall the child.
        let drained = DispatchGroup()
        for (pipe, isStdout) in [(stdout, true), (stderr, false)] {
            drained.enter()
            DispatchQueue.global().async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                output.set(data, isStdout: isStdout)
                drained.leave()
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            once.continuation = continuation
            process.terminationHandler = { process in
                let status = process.terminationStatus
                drained.notify(queue: .global()) {
                    let (out, err) = output.get()
                    guard status == 0 else {
                        var detail = AntigravityCLIError.firstLine(String(decoding: err, as: UTF8.self))
                        if detail.isEmpty { detail = AntigravityCLIError.firstLine(String(decoding: out, as: UTF8.self)) }
                        if detail.isEmpty { detail = "exit status \(status)" }
                        once.resume(.failure(AntigravityCLIError.failed(detail)))
                        return
                    }
                    once.resume(.success(out))
                }
            }
            do {
                try process.run()
            } catch {
                // The pipes' write ends stay open in this process, so the drains would never
                // finish; close them so the reader threads exit.
                try? stdout.fileHandleForWriting.close()
                try? stderr.fileHandleForWriting.close()
                once.resume(.failure(AntigravityCLIError.failed(AntigravityCLIError.firstLine(error.localizedDescription))))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.resume(.failure(AntigravityCLIError.timedOut)) { process.terminate() }
            }
        }
    }
}

/// Resumes a continuation at most once, whichever of exit or timeout comes first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    var continuation: CheckedContinuation<Data, Error>?

    @discardableResult
    func resume(_ result: Result<Data, Error>) -> Bool {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
        return continuation != nil
    }
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data(), stderr = Data()

    func set(_ data: Data, isStdout: Bool) {
        lock.lock(); defer { lock.unlock() }
        if isStdout { stdout = data } else { stderr = data }
    }

    func get() -> (Data, Data) {
        lock.lock(); defer { lock.unlock() }
        return (stdout, stderr)
    }
}
