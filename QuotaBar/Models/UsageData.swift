import Foundation

// MARK: - API Response (Codable)

struct UsageResponse: Codable {
    /// Nil when the account has no 5-hour window (some ChatGPT and Claude plans).
    let fiveHour: UsagePeriod?
    let sevenDay: UsagePeriod
    /// Newer, richer limit list. Model-scoped entries (e.g. Fable) live here; absent on
    /// older API responses, so optional.
    let limits: [UsageLimitDTO]?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case limits
    }

    init(fiveHour: UsagePeriod?, sevenDay: UsagePeriod, limits: [UsageLimitDTO]? = nil) {
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
        self.limits = limits
    }
}

struct UsagePeriod: Codable {
    let utilization: Double
    /// Null for a 5-hour window whose session hasn't started yet.
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }
}

/// One entry of the API's `limits` array. Only model-scoped entries interest us here;
/// `scope.model.display_name` names the model (e.g. "Fable").
struct UsageLimitDTO: Codable {
    let percent: Double?
    let severity: String?
    let resetsAt: String?
    let scope: Scope?

    struct Scope: Codable {
        let model: Model?
        struct Model: Codable {
            let displayName: String?
            enum CodingKeys: String, CodingKey { case displayName = "display_name" }
        }
    }

    enum CodingKeys: String, CodingKey {
        case percent, severity, scope
        case resetsAt = "resets_at"
    }
}

/// View-ready per-model usage limit (e.g. Fable at 97%).
struct ModelLimit: Codable, Equatable, Identifiable {
    let modelName: String
    let percent: Int
    let resetsAt: Date?
    let severity: String?
    var id: String { modelName }
}

// MARK: - View-ready model

struct UsageSnapshot: Codable {
    /// Nil when the account has no 5-hour window.
    let fiveHourPercent: Int?
    let sevenDayPercent: Int
    let fiveHourResetsAt: Date?
    let sevenDayResetsAt: Date?
    let fetchedAt: Date
    /// Per-model limits (e.g. Fable). Optional so snapshots persisted before this field
    /// existed still decode.
    let modelLimits: [ModelLimit]?

    /// A usage window resets to 0 the instant its `resetsAt` passes. Until the next refresh
    /// reports the fresh window, the cached percent is stale — so once `now` reaches the
    /// reset, report 0 rather than the pre-reset value. Prevents the menu bar / popover from
    /// sticking at "100%" (or whatever it last was) after the countdown hits "now".
    static func effectivePercent(_ percent: Int, resetsAt: Date?, now: Date = Date()) -> Int {
        guard let resetsAt else { return percent }
        return now >= resetsAt ? 0 : percent
    }

    /// Over 5 minutes since the fetch: the popover's "Stale" pill, and the forecast is hidden.
    static func isStale(fetchedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(fetchedAt) > 300
    }

    func fiveHourEffectivePercent(now: Date = Date()) -> Int? {
        fiveHourPercent.map { Self.effectivePercent($0, resetsAt: fiveHourResetsAt, now: now) }
    }

    func sevenDayEffectivePercent(now: Date = Date()) -> Int {
        Self.effectivePercent(sevenDayPercent, resetsAt: sevenDayResetsAt, now: now)
    }

    init(fiveHourPercent: Int?, sevenDayPercent: Int, fiveHourResetsAt: Date?, sevenDayResetsAt: Date?, fetchedAt: Date, modelLimits: [ModelLimit]? = nil) {
        self.fiveHourPercent = fiveHourPercent
        self.sevenDayPercent = sevenDayPercent
        self.fiveHourResetsAt = fiveHourResetsAt
        self.sevenDayResetsAt = sevenDayResetsAt
        self.fetchedAt = fetchedAt
        self.modelLimits = modelLimits
    }

    init(from response: UsageResponse) {
        self.init(
            fiveHourPercent: response.fiveHour.map { Int($0.utilization.rounded()) },
            sevenDayPercent: Int(response.sevenDay.utilization.rounded()),
            fiveHourResetsAt: response.fiveHour?.resetsAt.flatMap(Self.parseISO8601),
            sevenDayResetsAt: response.sevenDay.resetsAt.flatMap(Self.parseISO8601),
            fetchedAt: Date(),
            modelLimits: Self.extractModelLimits(from: response.limits)
        )
    }

    /// Pulls model-scoped entries (those with a `scope.model.display_name`) out of the raw
    /// `limits` array into view-ready `ModelLimit`s. Returns nil when there are none.
    static func extractModelLimits(from limits: [UsageLimitDTO]?) -> [ModelLimit]? {
        guard let limits else { return nil }
        let modelLimits: [ModelLimit] = limits.compactMap { dto in
            guard let name = dto.scope?.model?.displayName else { return nil }
            return ModelLimit(
                modelName: name,
                percent: Int((dto.percent ?? 0).rounded()),
                resetsAt: dto.resetsAt.flatMap(Self.parseISO8601),
                severity: dto.severity
            )
        }
        return modelLimits.isEmpty ? nil : modelLimits
    }

    /// Parses an ISO8601 timestamp, tolerating both fractional-seconds
    /// (`…:00.000Z`) and plain (`…:00Z`) forms the API may return.
    private static func parseISO8601(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    func persist() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "lastSnapshot")
        }
    }

    static func loadCached() -> UsageSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: "lastSnapshot") else { return nil }
        return try? JSONDecoder().decode(UsageSnapshot.self, from: data)
    }
}

// MARK: - Menu bar display mode

enum MenuBarDisplayMode: String, Codable, CaseIterable {
    case auto = "auto"
    case fiveHour = "5h"
    case sevenDay = "7d"
    /// Compact stacked 5h/7d mini-bars (+percent) per account. Shows both windows at once,
    /// so it isn't a single-window selection like the others.
    case bars = "bars"

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .fiveHour: return "5h"
        case .sevenDay: return "7d"
        case .bars: return "Bars"
        }
    }
}

// MARK: - History data point

struct UsageDataPoint: Codable {
    let timestamp: Date
    let fiveHourPercent: Int?
    let sevenDayPercent: Int
}
