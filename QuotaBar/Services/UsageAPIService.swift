import Foundation

enum UsageAPIError: LocalizedError {
    case noToken
    case tokenExpired
    case requestFailed(Error)
    case invalidResponse(Int)
    case rateLimited(retryAfter: TimeInterval?)
    case decodingFailed(Error)

    var errorDescription: String? {
        switch self {
        case .noToken:
            return "No login stored — log in again"
        case .tokenExpired:
            return "Login expired — log in again"
        case .requestFailed(let error):
            return "Request failed: \(error.localizedDescription)"
        case .invalidResponse(let code):
            return "HTTP \(code)"
        case .decodingFailed(let error):
            return "Decode error: \(error.localizedDescription)"
        case .rateLimited:
            return "Rate limited"
        }
    }

    /// Maps a non-2xx usage response. A 429 becomes `.rateLimited`, carrying `Retry-After`
    /// only when it is a positive number of seconds — observed 2026-12-06: Anthropic's usage
    /// endpoint sent `retry-after: 0` on every 429 for 10+ minutes, so 0 means "no hint".
    /// Non-finite values ("inf", "nan") are dropped and the rest capped at an hour, so a bogus
    /// header can't park an account for days. The HTTP-date form is ignored.
    static func forStatus(_ code: Int, retryAfter: String?) -> UsageAPIError {
        guard code == 429 else { return .invalidResponse(code) }
        let seconds = retryAfter.flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
        return .rateLimited(retryAfter: seconds.flatMap { $0.isFinite && $0 > 0 ? min($0, 3600) : nil })
    }

    var isAuthError: Bool {
        if case .invalidResponse(let code) = self { return (401...403).contains(code) }
        return false
    }

    var needsReLogin: Bool {
        switch self {
        case .noToken, .tokenExpired: return true
        default: return false
        }
    }

    var isTransient: Bool {
        switch self {
        case .requestFailed: return true
        case .invalidResponse(let code): return code >= 500
        default: return false
        }
    }
}

enum UsageAPIService {
    private static let endpoint = URL(string: "https://api.anthropic.com/oauth/usage")!

    static func fetch(token: String) async throws -> UsageResponse {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "accept")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        request.setValue(AppInfo.userAgent, forHTTPHeaderField: "user-agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw UsageAPIError.requestFailed(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw UsageAPIError.requestFailed(URLError(.badServerResponse))
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw UsageAPIError.forStatus(httpResponse.statusCode,
                                          retryAfter: httpResponse.value(forHTTPHeaderField: "retry-after"))
        }

        return try decode(data)
    }

    /// `five_hour` may be missing or null: some Claude plans no longer have a 5-hour window.
    static func decode(_ data: Data) throws -> UsageResponse {
        do {
            return try JSONDecoder().decode(UsageResponse.self, from: data)
        } catch {
            throw UsageAPIError.decodingFailed(error)
        }
    }
}
