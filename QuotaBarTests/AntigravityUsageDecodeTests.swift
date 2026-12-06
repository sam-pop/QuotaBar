import Testing
import Foundation

@Suite("Antigravity usage decode")
struct AntigravityUsageDecodeTests {
    /// Verbatim `agy usage --json` output captured live (spec §2).
    private let fixture = #"""
    {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t99%\t2026-12-13T01:12:03Z\nGemini Models\tFive Hour Limit Remaining\t99%\t2026-12-07T01:34:14Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit. Quota is consumed proportionally to the cost of the tokens. Thus, limits will last longer with shorter tasks or using more cost-effective models. The 5-hour limit smooths out aggregate demand to fairly distribute global capacity across all users, while your weekly limit is tied directly to your individual tier.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit, it will fully refresh in 6 days, 4 hours.","window":"weekly","remaining_fraction":0.9901376962661743,"reset_time":"2026-12-13T01:12:03Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","description":"You have used some of your 5-hour limit, it will fully refresh in 4 hours, 54 minutes.","window":"5h","remaining_fraction":0.9948601722717285,"reset_time":"2026-12-07T01:34:14Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#

    /// Builds an `agy usage --json`-shaped payload around `groups` JSON.
    private func payload(_ groups: String, status: String = "SUCCESS") -> Data {
        Data(#"{"status":"\#(status)","response":"","command":{"name":"usage","data":{"groups":\#(groups)}}}"#.utf8)
    }

    private func bucket(_ window: String, _ remaining: Double, _ reset: String = "2026-12-13T01:12:03Z") -> String {
        #"{"window":"\#(window)","remaining_fraction":\#(remaining),"reset_time":"\#(reset)"}"#
    }

    private func date(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }

    @Test("The live fixture: headline is the busiest group, epoch resets are none, one line per group")
    func liveFixture() throws {
        let response = try AntigravityUsageService.decode(Data(fixture.utf8))
        #expect(abs(response.sevenDay.utilization - (1 - 0.9901376962661743) * 100) < 1e-9)
        #expect(abs((response.fiveHour?.utilization ?? -1) - (1 - 0.9948601722717285) * 100) < 1e-9)

        let snapshot = UsageSnapshot(from: response)
        #expect(snapshot.sevenDayPercent == 1)
        #expect(snapshot.fiveHourPercent == 1)
        #expect(snapshot.sevenDayResetsAt == date("2026-12-13T01:12:03Z"))
        #expect(snapshot.fiveHourResetsAt == date("2026-12-07T01:34:14Z"))
        let limits = try #require(snapshot.modelLimits)
        #expect(limits.map(\.modelName) == ["Gemini", "Claude + GPT"])
        #expect(limits.map(\.percent) == [1, 0])
        #expect(limits[0].resetsAt == date("2026-12-13T01:12:03Z"))
        #expect(limits[1].resetsAt == nil)
    }

    @Test("Headline takes the highest used % per window across groups; ties keep the first")
    func headlineIsMax() throws {
        let groups = """
        [{"name":"A","buckets":[\(bucket("weekly", 0.75, "2026-12-10T00:00:00Z")),\(bucket("5h", 0.5, "2026-12-07T00:00:00Z"))]},
         {"name":"B","buckets":[\(bucket("weekly", 0.25, "2026-12-11T00:00:00Z")),\(bucket("5h", 0.5, "2026-12-08T00:00:00Z"))]}]
        """
        let snapshot = UsageSnapshot(from: try AntigravityUsageService.decode(payload(groups)))
        #expect(snapshot.sevenDayPercent == 75)
        #expect(snapshot.sevenDayResetsAt == date("2026-12-11T00:00:00Z"))
        #expect(snapshot.fiveHourPercent == 50)
        #expect(snapshot.fiveHourResetsAt == date("2026-12-07T00:00:00Z"))
        #expect(snapshot.modelLimits?.map(\.modelName) == ["A", "B"])
        #expect(snapshot.modelLimits?.map(\.percent) == [25, 75])
    }

    @Test("A weekly-only account has no 5-hour window")
    func weeklyOnly() throws {
        let groups = #"[{"name":"Gemini Models","buckets":[\#(bucket("weekly", 0.6))]}]"#
        let snapshot = UsageSnapshot(from: try AntigravityUsageService.decode(payload(groups)))
        #expect(snapshot.fiveHourPercent == nil)
        #expect(snapshot.sevenDayPercent == 40)
    }

    @Test("A single group emits no per-group lines (they would repeat the headline)")
    func singleGroupHasNoLines() throws {
        let groups = #"[{"name":"Gemini Models","buckets":[\#(bucket("weekly", 0.6)),\#(bucket("5h", 0.9))]}]"#
        let response = try AntigravityUsageService.decode(payload(groups))
        #expect(UsageSnapshot(from: response).modelLimits == nil)
    }

    @Test("Two groups but only one weekly bucket emit no per-group lines")
    func oneWeeklyLineHasNoLines() throws {
        let groups = """
        [{"name":"A","buckets":[\(bucket("weekly", 0.6))]},{"name":"B","buckets":[\(bucket("5h", 0.9))]}]
        """
        #expect(try AntigravityUsageService.decode(payload(groups)).limits == nil)
    }

    @Test("A fractional-seconds reset decodes to the right instant")
    func fractionalReset() throws {
        let groups = #"[{"name":"G","buckets":[\#(bucket("weekly", 0.5, "2026-12-07T01:34:14.123Z"))]}]"#
        let snapshot = UsageSnapshot(from: try AntigravityUsageService.decode(payload(groups)))
        // The re-emitted ISO-8601 string keeps whole seconds and drops the fraction.
        #expect(snapshot.sevenDayResetsAt == date("2026-12-07T01:34:14Z"))
    }

    @Test("A reset at or before 1970-01-01T00:00:01Z is none; one second later is a reset")
    func epochBoundary() throws {
        let atBoundary = #"[{"name":"G","buckets":[\#(bucket("weekly", 0.5, "1970-01-01T00:00:01Z"))]}]"#
        #expect(UsageSnapshot(from: try AntigravityUsageService.decode(payload(atBoundary))).sevenDayResetsAt == nil)
        let after = #"[{"name":"G","buckets":[\#(bucket("weekly", 0.5, "1970-01-01T00:00:02Z"))]}]"#
        #expect(UsageSnapshot(from: try AntigravityUsageService.decode(payload(after))).sevenDayResetsAt
                == date("1970-01-01T00:00:02Z"))
    }

    @Test("An exhausted bucket (0 remaining) reads 100%")
    func exhausted() throws {
        let groups = #"[{"name":"G","buckets":[\#(bucket("weekly", 0))]}]"#
        #expect(UsageSnapshot(from: try AntigravityUsageService.decode(payload(groups))).sevenDayPercent == 100)
    }

    @Test("Used % is clamped to 0…100")
    func clamped() throws {
        let groups = #"[{"name":"G","buckets":[\#(bucket("weekly", -0.5)),\#(bucket("5h", 1.5))]}]"#
        let response = try AntigravityUsageService.decode(payload(groups))
        #expect(response.sevenDay.utilization == 100)
        #expect(response.fiveHour?.utilization == 0)
    }

    @Test("Unknown windows are ignored; a missing or unparseable reset reads as no reset")
    func unknownWindowAndBadReset() throws {
        let groups = """
        [{"name":"G","buckets":[\(bucket("daily", 0)),\(bucket("weekly", 0.5, "not a date")),
          {"window":"5h","remaining_fraction":0.5}]}]
        """
        let snapshot = UsageSnapshot(from: try AntigravityUsageService.decode(payload(groups)))
        #expect(snapshot.sevenDayPercent == 50)
        #expect(snapshot.sevenDayResetsAt == nil)
        #expect(snapshot.fiveHourPercent == 50)
        #expect(snapshot.fiveHourResetsAt == nil)
    }

    @Test("A non-SUCCESS status is a CLI failure carrying the response's first line")
    func nonSuccess() {
        let data = Data(#"{"status":"ERROR","response":"Not signed in\nmore"}"#.utf8)
        #expect(throws: AntigravityCLIError.failed("Not signed in")) {
            try AntigravityUsageService.decode(data)
        }
    }

    @Test("No weekly bucket anywhere is unexpected output")
    func noWeekly() {
        let groups = #"[{"name":"G","buckets":[\#(bucket("5h", 0.5))]}]"#
        #expect(throws: AntigravityCLIError.unexpectedOutput) {
            try AntigravityUsageService.decode(payload(groups))
        }
    }

    @Test("Undecodable output is unexpected output")
    func garbage() {
        #expect(throws: AntigravityCLIError.unexpectedOutput) {
            try AntigravityUsageService.decode(Data("Gemini Models\tWeekly\t99%".utf8))
        }
    }

    @Test("Error messages are the user-facing copy")
    func messages() {
        #expect(AntigravityCLIError.notInstalled.errorDescription
                == "Antigravity CLI (agy) not found — install it with brew install --cask antigravity-cli")
        #expect(AntigravityCLIError.failed("boom").errorDescription == "agy usage failed: boom")
        #expect(AntigravityCLIError.notSignedIn.errorDescription
                == "Antigravity CLI isn't signed in — run agy in Terminal to sign in.")
        #expect(AntigravityCLIError.timedOut.errorDescription == "agy usage timed out")
        #expect(AntigravityCLIError.unexpectedOutput.errorDescription == "Couldn't read agy usage output")
    }
}
