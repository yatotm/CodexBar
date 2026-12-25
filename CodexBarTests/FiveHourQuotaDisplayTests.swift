import Foundation
import Testing

struct FiveHourQuotaDisplayTests {
    @Test func claudeDisplayKeepsWindowTimesAndOnlySharesQuotaFields() throws {
        let now = Date().timeIntervalSince1970.rounded(.down)
        let sample = UsageQuotaObservation(provider: "claude", observedAt: now, windows: [
            .init(name: "5h", usedPercent: 35, resetsAt: now + 3600, observedAt: now - 50),
            .init(name: "7d", usedPercent: 5.5, resetsAt: now + 86400)
        ], accountKey: "private")
        let week = GeminiValuationCalculator.claudeWeeklyQuota(observations: [sample], history: [], now: now)
        let short = UsageQuotaObservation.claudeFiveHourQuota(observations: [sample], previous: nil, weekly: week, now: now)
        #expect(short?.observedAt == now - 50)
        #expect(week?.observedAt == now)
        let display = ClaudeQuotaDisplay(
            fiveHour: .init(short, name: "5h"), sevenDay: .init(week, name: "7d"), clearedAt: 0, targets: ["peer"]
        )
        let json = try display.data(local: true)
        let contents = try #require(String(data: json, encoding: .utf8))
        #expect(!contents.contains("peer"))
        #expect(!contents.contains("private"))
        let payload = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let five = try #require(payload["five_hour"] as? [String: Double])
        #expect(five["observed_at"] == now - 50)
        #expect(five["resets_at"] == now + 3600)
        #expect(five["used_percentage"] == 35)
        let upload = try display.data(local: false)
        #expect(String(data: upload, encoding: .utf8)?.contains("peer") == true)
    }

    @Test(arguments: ["claude", "gemini"])
    func fiveHourRowDistinguishesMissingExpiredAndRenewedWindows(provider: String) {
        let reset = 1800000000.0
        func view(_ observation: UsageQuotaObservation?) -> ClaudeMenuQuotaView {
            ClaudeMenuQuotaView(title: provider, observation: observation, weeklyObservation: observation)
        }
        let missing = view(nil).fiveHourRow(now: reset)
        #expect(!missing.window.hasData)
        #expect(missing.missingResetText == "--")

        let week = UsageQuotaObservation.Window(name: "7d", usedPercent: 18, resetsAt: reset + 200000)
        let old = UsageQuotaObservation(provider: provider, observedAt: reset - 60, windows: [
            .init(name: "5h", usedPercent: 100, resetsAt: reset), week
        ])
        let previous = view(old)
        #expect(previous.fiveHourRow(now: reset - 1).window.remainingPercent == 0)
        for now in [reset, reset + 28800] {
            let restored = previous.fiveHourRow(now: now)
            #expect(restored.window.hasData)
            #expect(restored.window.remainingPercent == 100)
            #expect(restored.window.resetsAt == nil)
            #expect(restored.missingResetText == "—")
        }
        #expect(previous.observation == old)

        let next = UsageQuotaObservation(provider: provider, observedAt: reset + 28800, windows: [
            .init(name: "5h", usedPercent: 35, resetsAt: reset + 46800), week
        ])
        let resumed = view(next).fiveHourRow(now: next.observedAt)
        #expect(resumed.window.remainingPercent == 65)
        #expect(resumed.window.resetsAt == Date(timeIntervalSince1970: reset + 46800))
        let partial = UsageQuotaObservation(provider: provider, observedAt: reset + 1, windows: [week])
        #expect(!view(partial).fiveHourRow(now: reset + 1).window.hasData)
        let noDeadline = UsageQuotaObservation(provider: provider, observedAt: reset + 1, windows: [
            .init(name: "5h", usedPercent: 93, resetsAt: nil, observedAt: reset - 18000), week
        ])
        #expect(!view(noDeadline).fiveHourRow(now: reset + 1).window.hasData)
        #expect(!UsageQuotaObservation(provider: "codex", observedAt: reset - 60, windows: old.windows).fiveHourQuotaRestored(at: reset))
    }
}
