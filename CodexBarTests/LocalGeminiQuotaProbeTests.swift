import Foundation
import Testing

struct LocalGeminiQuotaProbeTests {
    private let profile = URL(fileURLWithPath: "/fixture/.gemini/antigravity-cli")
    private let nativeHome = "I1202 10:04:05.123456       1 common.go:215] CLI app data directory: /fixture/.gemini/antigravity-cli"
    private let login = "I1202 10:04:05.123456       1 server_oauth.go:725] OAuth: authenticated successfully as "
    private let apply = "I1202 10:04:05.123456       1 server_oauth.go:729] applyAuthResult: email="
    private let key = UsageAnalyticsIdentity.hash("gemini-account", "user@example.org")
    private let now = Date(timeIntervalSince1970: 1796169600)

    @Test func bindsToTheOAuthIdentityOfThisProcessAndProfile() throws {
        let log = [nativeHome, apply + "User@example.org, details", login + "user@example.org"].joined(separator: "\n")
        #expect(try LocalGeminiQuotaProbe.authenticatedAccount(in: log, profile: profile) == key)
        #expect(try LocalGeminiQuotaProbe.authenticatedAccount(in: log, profile: profile, expected: key) == key)
        #expect(throws: UsageCenterError.self) {
            try LocalGeminiQuotaProbe.authenticatedAccount(in: log, profile: profile, expected: String(repeating: "f", count: 64))
        }
        for invalid in [
            nativeHome,
            nativeHome + "\nOAuth: authenticated successfully as user@example.org",
            nativeHome + "\n" + apply + "user@example.org, details",
            log + "\n" + login + "other@example.org",
            log + "\n" + apply + "other@example.org, details",
            log.replacingOccurrences(of: "/fixture/", with: "/other/")
        ] {
            #expect(throws: UsageCenterError.self) { try LocalGeminiQuotaProbe.authenticatedAccount(in: invalid, profile: profile) }
        }
    }

    private func reply(_ buckets: [[String: Any]], status: String = "SUCCESS", name: String = "usage", turns: Int = 0) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "status": status,
            "num_turns": turns,
            "command": ["name": name, "data": ["groups": [["buckets": buckets]]]]
        ])
    }

    @Test func readsOnlyNamedGeminiWindowsFromTheLocalCommand() throws {
        let weekly: [String: Any] = [
            "id": "gemini-weekly",
            "window": "weekly",
            "remaining_fraction": 0.23523493111133575,
            "reset_time": "2026-12-08T06:23:13.123Z"
        ]
        let short: [String: Any] = ["id": "gemini-5h", "window": "5h", "remaining_fraction": 1, "reset_time": "2026-12-02T03:00:00Z"]
        let placeholder: [String: Any] = ["id": "3p-weekly", "window": "weekly", "remaining_fraction": 0, "reset_time": "1970-01-01T00:00:00Z"]
        let observation = try LocalGeminiQuotaProbe.observation(from: reply([placeholder, weekly, short]), account: key, now: now)
        #expect(observation.provider == "gemini" && observation.accountKey == key && observation.observedAt == now.timeIntervalSince1970)
        #expect(observation.windows.map(\.name) == ["5h", "7d"])
        #expect(observation.windows.map(\.usedPercent) == [0, 76.48])
        #expect(try abs(#require(observation.windows.last?.resetsAt) - 1796710993.123) < 0.000001)
        #expect(try LocalGeminiQuotaProbe.observation(from: reply([weekly]), account: key, now: now).windows.count == 1)
        for (field, value) in [("disabled", true as Any), ("reset_time", "1970-01-01T00:00:00Z"), ("remaining_fraction", "unknown")] {
            var unavailable = short
            unavailable[field] = value
            let partial = try LocalGeminiQuotaProbe.observation(from: reply([weekly, unavailable]), account: key, now: now)
            #expect(partial.windows.map(\.name) == ["7d"])
        }
        let unexpectedShape = ["id": "3p-weekly", "remaining_fraction": ["unrelated": 1]] as [String: Any]
        #expect(try LocalGeminiQuotaProbe.observation(from: reply([weekly, unexpectedShape]), account: key, now: now).windows.count == 1)
        for invalid in try [
            reply([short, placeholder]),
            reply([weekly, weekly]),
            reply([weekly], name: "other"),
            reply([weekly], status: "ERROR"),
            reply([weekly], turns: 1)
        ] {
            #expect(throws: UsageCenterError.self) { try LocalGeminiQuotaProbe.observation(from: invalid, account: key, now: now) }
        }
        for (field, value) in [
            ("disabled", true as Any), ("remaining_fraction", -1 as Any),
            ("remaining_fraction", true),
            ("window", "5h"),
            ("reset_time", "1970-01-01T00:00:00Z"),
            ("reset_time", "not-a-date")
        ] {
            var malformed = weekly
            malformed[field] = value
            #expect(throws: UsageCenterError.self) { try LocalGeminiQuotaProbe.observation(from: reply([malformed]), account: key, now: now) }
        }
    }
}
