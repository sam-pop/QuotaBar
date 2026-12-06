import Foundation

/// Why reading Antigravity's quota failed. Deliberately not a `UsageAPIError`: none of these
/// is fixed by a QuotaBar sign-in, so none may surface a "Log in again" pill.
enum AntigravityCLIError: LocalizedError, Equatable {
    case notInstalled
    /// `agy` exited non-zero asking for a sign-in (spec §2).
    case notSignedIn
    /// The first line of the CLI's error text (≤ 120 characters).
    case failed(String)
    case timedOut
    case unexpectedOutput

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            return "Antigravity CLI (agy) not found — install it with brew install --cask antigravity-cli"
        case .notSignedIn:
            return "Antigravity CLI isn't signed in — run agy in Terminal to sign in."
        case .failed(let detail):
            return "agy usage failed: \(detail)"
        case .timedOut:
            return "agy usage timed out"
        case .unexpectedOutput:
            return "Couldn't read agy usage output"
        }
    }

    /// The error for a non-zero exit: `.notSignedIn` when stderr asks for a sign-in, else
    /// `.failed` with stderr's first line (stdout's, then the status, when that is empty),
    /// minus the CLI's leading "Error: ".
    static func exited(_ status: Int32, stderr: String, stdout: String) -> AntigravityCLIError {
        if stderr.range(of: "sign in", options: .caseInsensitive) != nil { return .notSignedIn }
        var detail = firstLine(stderr)
        if detail.isEmpty { detail = firstLine(stdout) }
        if detail.isEmpty { detail = "exit status \(status)" }
        if detail.hasPrefix("Error: ") { detail = String(detail.dropFirst("Error: ".count)) }
        return .failed(detail)
    }

    /// The first line of `text`, trimmed and capped at 120 characters.
    static func firstLine(_ text: String) -> String {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        return String(line.trimmingCharacters(in: .whitespaces).prefix(120))
    }
}

/// The subset of `agy usage --json` the app consumes (spec §2). `response` is read only for
/// its error text; the rest of the payload is ignored.
struct AntigravityUsageOutput: Decodable {
    struct Bucket: Decodable {
        let window: String?
        let remainingFraction: Double?
        let resetTime: String?
        enum CodingKeys: String, CodingKey {
            case window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }
    struct Group: Decodable {
        let name: String
        let buckets: [Bucket]
    }
    struct Payload: Decodable { let groups: [Group] }
    struct Command: Decodable { let data: Payload? }

    let status: String
    let response: String?
    let command: Command?
}

/// Pure mapping from `agy usage --json` output to the `UsageResponse` the runtime consumes.
enum AntigravityUsageService {
    static func decode(_ data: Data) throws -> UsageResponse {
        guard let output = try? JSONDecoder().decode(AntigravityUsageOutput.self, from: data) else {
            throw AntigravityCLIError.unexpectedOutput
        }
        guard output.status == "SUCCESS" else {
            let detail = AntigravityCLIError.firstLine(output.response ?? "")
            throw AntigravityCLIError.failed(detail.isEmpty ? output.status : detail)
        }
        let groups = output.command?.data?.groups ?? []
        guard let sevenDay = busiest("weekly", in: groups) else {
            throw AntigravityCLIError.unexpectedOutput
        }
        let lines = groups.compactMap { group in
            busiest("weekly", in: [group]).map { period in
                UsageLimitDTO(percent: period.utilization, severity: nil, resetsAt: period.resetsAt,
                              scope: .init(model: .init(displayName: label(group.name))))
            }
        }
        // A single line would only repeat the weekly headline.
        return UsageResponse(fiveHour: busiest("5h", in: groups), sevenDay: sevenDay,
                             limits: lines.count < 2 ? nil : lines)
    }

    /// The `window` bucket with the highest used % across `groups`; ties keep the first.
    private static func busiest(_ window: String, in groups: [AntigravityUsageOutput.Group]) -> UsagePeriod? {
        var best: UsagePeriod?
        for bucket in groups.flatMap(\.buckets) where bucket.window == window {
            guard let remaining = bucket.remainingFraction else { continue }
            let used = min(max((1 - remaining) * 100, 0), 100)
            if best == nil || used > best!.utilization {
                best = UsagePeriod(utilization: used, resetsAt: reset(bucket.resetTime))
            }
        }
        return best
    }

    private static func label(_ group: String) -> String {
        switch group {
        case "Gemini Models": return "Gemini"
        case "Claude and GPT models": return "Claude + GPT"
        default: return group
        }
    }

    /// Re-emits a parseable reset as plain ISO-8601 (a form `UsageSnapshot` parses); `""` —
    /// no reset — when missing, unparseable, or at the epoch (an untouched bucket, spec §2).
    private static func reset(_ string: String?) -> String {
        guard let string else { return "" }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = ISO8601DateFormatter().date(from: string) ?? fractional.date(from: string),
              date > Date(timeIntervalSince1970: 1) else { return "" }
        return ISO8601DateFormatter().string(from: date)
    }
}
