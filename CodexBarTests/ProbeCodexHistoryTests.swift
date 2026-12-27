import Foundation
import Testing

@MainActor struct ProbeCodexHistoryTests {
    private let account = String(repeating: "a", count: 64)

    private func sample(for key: String) -> ProbeCodexHistory {
        let now = Date().timeIntervalSince1970
        let window = UsageObservedWindow(
            resetsAt: now + 3600, firstAt: now, firstUsed: 41, lastAt: now, lastUsed: 41, maxUsed: 41,
            decreased: false, observations: [.init(at: now, used: 41)]
        )
        let quota = UsageSourceQuotaEvidence(
            schema: 1, ready: true, complete: true, generatedAt: now, scannedAt: now,
            accountKey: key, windows: [window], plans: [.init(at: now, resetsAt: window.resetsAt, plan: "pro")]
        )
        let tokens = UsageSourceTokenEvidence(
            schema: 1, ready: true, complete: true, generatedAt: now, scannedAt: now,
            accountKey: key, truncated: false, unattributedCount: 0, records: [
                .init(
                    id: String(repeating: "d", count: 64),
                    at: now,
                    model: "gpt-6.3-astra",
                    speed: "fast",
                    tokens: .init(input: 200, cached: 500, output: 5),
                    requestInputTokens: 700
                )
            ], requestContextVersion: 2
        )
        return ProbeCodexHistory(quota: quota, tokens: tokens)
    }

    private func waitUntilIdle(_ history: UsageQuotaHistoryController) async throws {
        for _ in 0 ..< 300 where history.isRefreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!history.isRefreshing)
    }

    @Test func selectedProbeUsesItsOwnNodeAndKeepsVerifiedCacheOffline() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let prefs = try TestPreferences()
        defer { prefs.remove() }
        let history = UsageQuotaHistoryController(defaults: prefs.defaults, cacheRoot: temp.url)
        let legacy = UsageSource(id: "old", name: "old", transport: .ssh, address: "legacy")
        let probe = UsageSource(id: "windows", name: "Windows", transport: .probe)
        let other = UsageSource(id: "other", name: "Other", transport: .probe)
        let encoded = try #require(String(data: JSONEncoder().encode(legacy), encoding: .utf8))
        prefs.defaults.set(["windows": encoded], forKey: "UsageAnalytics.historyLinks." + account)
        prefs.defaults.set(["old"], forKey: "UsageAnalytics.historySources." + account)
        var calls = 0
        history.fetchProbe = { source, key in
            #expect(source.transport == .probe && source.id == "windows" && source.address.isEmpty)
            #expect(key == account)
            calls += 1
            return sample(for: key)
        }
        history.setSources([probe, other])
        history.setAccount(account, localEnabled: false)
        history.refresh()
        try await waitUntilIdle(history)
        #expect(calls == 1 && history.errors.isEmpty)
        #expect(history.windows.first?.lastUsed == 41)
        #expect(history.tokenSources.first?.evidence.records.first?.speed == "fast")
        #expect(history.plans.first?.plan == "pro")
        let cache = UsageQuotaHistoryController(defaults: prefs.defaults, cacheRoot: temp.url)
        cache.fetchProbe = { _, _ in throw UsageCenterError(message: "离线") }
        cache.setAccount(account, localEnabled: false)
        cache.setSources([probe])
        try await waitUntilIdle(cache)
        #expect(cache.errors[probe.id]?.contains("离线") == true)
        #expect(cache.windows.count == 1 && cache.tokenSources.count == 1)
        cache.setSelected(probe, enabled: false)
        #expect(cache.tokenSources.isEmpty && cache.windows.isEmpty)
        history.setSources([legacy])
        try await waitUntilIdle(history)
        #expect(calls == 1 && history.windows.count == 1)
    }

    @Test func staleResponseCannotCrossAccountsOrSelectionChanges() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let prefs = try TestPreferences()
        defer { prefs.remove() }
        let history = UsageQuotaHistoryController(defaults: prefs.defaults, cacheRoot: temp.url)
        let probe = UsageSource(id: "new", name: "new", transport: .probe)
        history.setAccount(account, localEnabled: false)
        history.setSources([probe])
        let other = String(repeating: "b", count: 64)
        history.fetchProbe = { _, _ in sample(for: other) }
        history.setSelected(probe, enabled: true)
        try await waitUntilIdle(history)
        #expect(history.errors[probe.id] != nil && history.tokenSources.isEmpty && history.windows.isEmpty)
        history.fetchProbe = { _, key in
            history.setAccount(other, localEnabled: false)
            return sample(for: key)
        }
        history.refresh(force: true)
        try await waitUntilIdle(history)
        #expect(history.accountKey == other && history.windows.isEmpty && history.tokenSources.isEmpty)
        history.fetchProbe = nil
    }

    @Test func noRemoteSourceCanLaunchALocalProcess() async {
        let client = UsageCollectorClient()
        for kind in [UsageTransport.ssh, .probe] {
            let source = UsageSource(id: "remote", name: "remote", transport: kind, address: "example")
            await #expect(throws: UsageCenterError.self) { try await client.fetchQuotaHistory(source: source, account: account, scan: true) }
            await #expect(throws: UsageCenterError.self) { try await client.fetchTokenHistory(source: source, account: account, scan: true) }
            await #expect(throws: UsageCenterError.self) { try await client.fetch(source: source, cursor: UsageCursor(epoch: "", revision: 0), scan: true) }
            await #expect(throws: UsageCenterError.self) { try await ActivityStreamClient.prepare(source: source, backend: .sharedCodex) }
            await #expect(throws: UsageCenterError.self) { try await ActivityStreamClient.run(source: source, backend: .sharedCodex) { _ in } }
        }
    }

    @Test func autoReviewKeepsPricedRequestsAndOfficialReconciliation() throws {
        let start = try #require(ISO8601DateFormatter().date(from: "2026-12-26T00:00:00Z")).timeIntervalSince1970
        let now = start + 90000
        let amount = AnalyticsTokens(input: 1000000, cached: 1000000, output: 100000)
        let window = UsageObservedWindow(
            resetsAt: start + 604800, firstAt: start, firstUsed: 0, lastAt: start + 80000,
            lastUsed: 41, maxUsed: 41, decreased: false,
            observations: [.init(at: start, used: 0), .init(at: start + 80000, used: 41)]
        )
        func row(_ id: String, model: String = "gpt-6.3-astra", speed: String = "standard") -> UsageTokenRecord {
            .init(id: UsageAnalyticsIdentity.hash("request", id), at: start + 30, model: model, speed: speed, tokens: amount)
        }
        let prices = try #require(Bundle(for: AppUpdater.self).url(forResource: "UsagePrices", withExtension: "json"))
        let book = try JSONDecoder().decode(UsagePriceBook.self, from: Data(contentsOf: prices))
        func value(_ rows: [UsageTokenRecord], report: AnalyticsDay? = nil) -> UsageAnalyticsPeriod {
            let snapshot = UsageAnalyticsSnapshot(
                schema: 1, accountKey: account, emailKey: "", fetchedAt: Date(timeIntervalSince1970: now),
                queryStart: "2026-12-26", queryEnd: "2026-12-27", days: report.map { [$0] } ?? [], windows: [window],
                importedHistory: true, readCreditReports: true
            )
            let source = UsageTokenSource(name: "Windows", evidence: .init(
                schema: 1, ready: true, complete: true, generatedAt: now, scannedAt: now, accountKey: account,
                truncated: false, unattributedCount: 0, records: rows
            ))
            return UsageAnalyticsValuation.periods(
                snapshot: snapshot, prices: book, now: snapshot.fetchedAt, tokenSources: [source], expectedTokenSources: 1
            )[0]
        }
        let reviews = (0 ..< 55).map { row("r-\($0)", model: "codex-auto-review") }
        let priced = [row("standard"), row("fast", speed: "fast")]
        let mixed = priced + reviews + [reviews[0]]
        let partial = AnalyticsDay(
            date: "2026-12-26", tokens: amount, models: [.init(model: "gpt-6.3-astra", speed: "standard", weight: 1)], reportedCredits: 310
        )
        let result = value(mixed, report: partial)
        #expect(result.deviceEstimate?.unpricedReviews == 55)
        #expect(result.creditEstimate?.hasDevice == true)
        #expect(result.creditEstimate?.recorded.credits == 930 ... 930)
        #expect(result.creditEstimate?.projected == value(priced, report: partial).creditEstimate?.projected)
        #expect(value(mixed).creditEstimate?.recorded.credits == 930 ... 930)
        #expect(value(reviews).creditEstimate == nil)
        #expect(value(mixed + [row("unknown", model: "future-model")]).creditEstimate == nil)
        #expect(value(mixed + [row("fast", speed: "standard")]).creditEstimate == nil)
        let complete = AnalyticsDay(date: partial.date, tokens: amount + amount, models: partial.models, reportedCredits: 950)
        let settled = value(mixed, report: complete)
        #expect(settled.creditEstimate?.hasOfficial == true)
        #expect(settled.creditEstimate?.hasDevice == false)
        #expect(settled.creditEstimate?.recorded.credits == 950 ... 950)
    }
}
