import Foundation

@main
struct UsageCenterSmoke {
    static func main() async throws {
        checkMenuScopesAndDates()
        checkQuotaSelection()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageCenterStore(directory: directory)
        var local = UsageSource.local
        local.codexAuthentication = .oauth
        let remote = UsageSource(id: "remote", name: "Remote", address: "example", includesClaude: true)
        try await store.save(local)
        try await store.save(remote)
        let now = Date().timeIntervalSince1970
        let formatter = ISO8601DateFormatter()
        let day = String(formatter.string(from: Date()).prefix(10))
        let epoch = UUID().uuidString
        func envelope(provider: String, output: Int, reset: Bool = true) throws -> UsageEnvelope {
            let record: [String: Any] = [
                "id": String(repeating: provider == "claude" ? "c" : "a", count: 64), "session": String(repeating: "s", count: 64),
                "provider": provider, "auth": provider == "claude" ? "oauth" : "unknown", "day": day,
                "model": "test", "project": "project", "kind": "usage", "state": "", "observedAt": now,
                "input": 10, "output": output, "cacheRead": 3, "cacheWrite": 4, "reasoning": 0,
                "turns": 0, "tools": 0, "permissions": 0, "compactions": 0, "subagents": 0, "durationMs": 0
            ]
            let value: [String: Any] = [
                "protocol": 1,
                "epoch": epoch,
                "cursor": 2,
                "reset": reset,
                "hasMore": false,
                "generatedAt": now,
                "records": [record],
                "warnings": [],
                "quotas": [],
                "retentionDays": 210
            ]
            return try JSONDecoder().decode(UsageEnvelope.self, from: JSONSerialization.data(withJSONObject: value))
        }
        try await store.apply(envelope(provider: "codex", output: 1), source: local)
        try await store.apply(envelope(provider: "codex", output: 5), source: remote)
        var dashboard = try await store.dashboard(filter: UsageFilter())
        precondition(dashboard.totals.tokens == 15, "跨设备重复请求必须保留完整计数且只计算一次")
        try await store.apply(envelope(provider: "claude", output: 2, reset: false), source: local)
        dashboard = try await store.dashboard(filter: UsageFilter())
        precondition(dashboard.totals.tokens == 34, "Codex 缓存不重复加总, Claude 缓存单独计入")
        var withGemini = local
        withGemini.includesGemini = true
        try await store.save(withGemini)
        let geminiEnvelope = try JSONDecoder().decode(
            UsageEnvelope.self,
            from: JSONSerialization.data(withJSONObject: [
                "protocol": 1, "epoch": epoch, "cursor": 3, "reset": false, "hasMore": false,
                "generatedAt": now, "warnings": [], "quotas": [], "retentionDays": 210, "geminiPlan": "Pro",
                "records": [[
                    "id": String(repeating: "g", count: 64), "session": String(repeating: "h", count: 64),
                    "provider": "gemini", "auth": "oauth", "day": day,
                    "model": "gemini-4-neon-xhigh", "project": "project", "kind": "usage", "state": "", "observedAt": now,
                    "input": 10, "output": 5, "cacheRead": 20, "cacheWrite": 0, "reasoning": 0,
                    "turns": 0, "tools": 0, "permissions": 0, "compactions": 0, "subagents": 0, "durationMs": 0
                ]]
            ])
        )
        try await store.apply(geminiEnvelope, source: withGemini)
        let geminiDash = try await store.dashboard(filter: UsageFilter(provider: "gemini"))
        precondition(geminiDash.totals.tokens == 35, "Gemini 未缓存输入与缓存读取必须分别累加")
        let savedStatus = try await store.status(for: withGemini)
        precondition(savedStatus.geminiPlan == "Pro", "Gemini 套餐档位应随状态持久化")
        withGemini.includesGemini = false
        try await store.save(withGemini)
        dashboard = try await store.dashboard(filter: UsageFilter())
        precondition(dashboard.totals.tokens == 34, "关闭 Gemini 渠道后不应混入统计")
        precondition(dashboard.days.first?.metrics?.tokens == 34, "每日详情应使用与总量相同的去重规则")
        precondition(dashboard.days.first?.topModel == "test", "每日主要模型从已有 usage 记录计算")
        precondition(dashboard.days.first?.modelTokens["test"] == 34, "周模型汇总复用与每日总量一致的完整模型计数")
        precondition(dashboard.days.first?.longestTurnMs == nil, "缺少单轮时长不能伪造为零")
        let filtered = try await store.dashboard(filter: UsageFilter(sourceID: "local"))
        precondition(filtered.totals.tokens == 30, "单机筛选仅计算该机器可见记录")
        var invalid = remote
        invalid.address = "host; touch /tmp/should-not-exist"
        precondition(invalid.validationError != nil, "SSH 别名必须限制为数据")
        try await store.remove(remote)
        dashboard = try await store.dashboard(filter: UsageFilter())
        precondition(dashboard.totals.tokens == 30, "移除来源应同步清理本机贡献")
        print("UsageCenter store smoke tests passed")
    }

    private static func checkQuotaSelection() {
        let now: Double = 2000000000
        func gemini(_ time: Double, _ expiry: Double) -> UsageQuotaObservation {
            UsageQuotaObservation(provider: "gemini", observedAt: time, windows: [
                .init(name: "5h", usedPercent: 10, resetsAt: now + 3600),
                .init(name: "7d", usedPercent: 20, resetsAt: expiry)
            ], accountKey: String(repeating: "a", count: 64))
        }
        let alternate = gemini(now - 20, now + 50000)
        let restored = gemini(now, now + 30000)
        precondition(restored.isPreferred(over: alternate, at: now, confirmedGeminiRead: true))
        precondition(!alternate.isPreferred(over: restored, at: now, confirmedGeminiRead: true))
        func quota(_ observed: Double, reset: Double?, provider: String = "claude") -> UsageQuotaObservation {
            UsageQuotaObservation(provider: provider, observedAt: observed, windows: [.init(name: "5h", usedPercent: 23, resetsAt: reset)])
        }
        let native = quota(now - 20, reset: now + 3600)
        let cache = quota(now - 5, reset: nil)
        precondition(native.isPreferred(over: cache, at: now), "较新但不完整的机器缓存不得遮住已知重置时间")
        precondition(!cache.isPreferred(over: native, at: now))
        let next = quota(now - 1, reset: now + 18000)
        precondition(next.isPreferred(over: native, at: now), "新的完整窗口必须替换旧窗口")
        let redrawnOld = quota(now, reset: now + 3600)
        precondition(next.isPreferred(over: redrawnOld, at: now), "旧会话后来重绘不能覆盖重置后的窗口")
        precondition(!redrawnOld.isPreferred(over: next, at: now))
        precondition(quota(now, reset: now + 18000).isPreferred(over: next, at: now), "同一窗口仍按观察时间更新用量")
        let newWeek = UsageQuotaObservation(provider: "claude", observedAt: now - 20, windows: [
            .init(name: "5h", usedPercent: 3, resetsAt: now + 3600),
            .init(name: "7d", usedPercent: 0, resetsAt: now + 7 * 86400)
        ])
        let oldWeek = UsageQuotaObservation(provider: "claude", observedAt: now, windows: [
            .init(name: "5h", usedPercent: 3, resetsAt: now + 3600),
            .init(name: "7d", usedPercent: 98, resetsAt: now - 10)
        ])
        precondition(newWeek.isPreferred(over: oldWeek, at: now), "相同五小时窗口内也要保留新的周限窗口")
        precondition(!oldWeek.isPreferred(over: newWeek, at: now))
        let expired = quota(now - 20, reset: now - 1)
        precondition(expired.isPreferred(over: cache, at: now), "结束前的无时间缓存不能让过期用量重新出现")
        precondition(quota(now, reset: nil).isPreferred(over: expired, at: now), "过期后允许回退新观察")
        let stale = quota(now - 18001, reset: now + 3600)
        precondition(cache.isPreferred(over: stale, at: now), "陈旧记录不能凭未来截止时间永久占据优先级")
        precondition(quota(now, reset: nil, provider: "codex").isPreferred(
            over: quota(now - 20, reset: now + 3600, provider: "codex"), at: now
        ), "Codex 继续按观察时间选择")
    }

    private static func checkMenuScopesAndDates() {
        var codexOnly = UsageSource(id: "codex-only", name: "Codex only", includesClaude: false)
        precondition(UsageMenuScope.all.includes(codexOnly))
        precondition(UsageMenuScope.codex.includes(codexOnly))
        precondition(!UsageMenuScope.claude.includes(codexOnly))
        precondition(UsageMenuScope.claude.includes(.local))
        codexOnly.isEnabled = false
        precondition(!UsageMenuScope.all.includes(codexOnly))
        let now = ISO8601DateFormatter().date(from: "2026-01-01T23:30:00Z")!
        let dashboard = UsageDashboard(days: [
            UsageDay(day: "2025-12-25", tokens: 100), UsageDay(day: "2025-12-26", tokens: 10),
            UsageDay(day: "2026-01-01", tokens: 1), UsageDay(day: "2026-01-02", tokens: 1000)
        ])
        precondition(dashboard.tokenCount(lastDays: 1, now: now) == 1)
        precondition(dashboard.tokenCount(lastDays: 7, now: now) == 11)
        precondition(dashboard.tokenCount(lastDays: 30, now: now) == 111)
        precondition(dashboard.streaks(now: now).current == 1)
        precondition(dashboard.streaks(now: now).longest == 2)
        let durations = UsageDashboard(days: [
            UsageDay(day: "2026-01-01", tokens: 1, longestTurnMs: 12000),
            UsageDay(day: "2025-12-31", tokens: 1, longestTurnMs: 9000)
        ])
        precondition(durations.streaks(now: now).current == 2)
        precondition(durations.longestTurnMs == 12000, "最长单轮不能把多轮时长相加")
    }
}
