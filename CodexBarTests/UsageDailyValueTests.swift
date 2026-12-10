import Foundation
import Testing

struct UsageDailyValueTests {
    @Test func dailyValuesKeepTheLargestCopyAndResolveLoginAcrossSources() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let store = UsageCenterStore(directory: directory.url)
        let probe = UsageSource(id: "mixed", name: "混合节点", transport: .probe, codexAuthentication: .oauth)
        let ssh = UsageSource(id: "api", name: "API 目录", address: "dev", codexAuthentication: .api)
        try await store.save(probe)
        try await store.save(ssh)
        let now = Date()
        let yesterday = now.addingTimeInterval(-86400)
        func record(_ id: String, auth: String, input: Int64, cached: Int64 = 40000, date: Date, model: String = "gpt-6.2-sol") -> UsageRecord {
            UsageRecord(
                id: String(repeating: id, count: 64), provider: "codex", auth: auth,
                day: String(ISO8601DateFormatter().string(from: date).prefix(10)),
                session: String(repeating: "s", count: 64), model: model, project: "project", kind: "usage", state: "",
                observedAt: date.timeIntervalSince1970, input: input, output: 1000, cacheRead: cached, cacheWrite: 0,
                reasoning: 0, turns: 0, tools: 0, permissions: 0, compactions: 0, subagents: 0, durationMs: 0
            )
        }
        func envelope(_ records: [UsageRecord]) -> UsageEnvelope {
            UsageEnvelope(
                protocol: 1, epoch: UUID().uuidString, cursor: Int64(records.count), reset: true, hasMore: false,
                generatedAt: now.timeIntervalSince1970, records: records, warnings: [], quotas: [], retentionDays: 210,
                scanComplete: true, currentCodexAuthentication: nil, geminiPlan: nil
            )
        }
        try await store.apply(envelope([
            record("a", auth: "oauth", input: 275000, cached: 230000, date: now),
            record("b", auth: "unknown", input: 50000, date: now, model: "unpriced-model")
        ]), source: probe)
        try await store.apply(envelope([
            record("a", auth: "unknown", input: 300000, date: now),
            record("c", auth: "unknown", input: 100000, date: yesterday)
        ]), source: ssh)
        let days = try await store.dailyValues(filter: .init())
        #expect(days.count == 2)
        #expect(days.map(\.day) == days.map(\.day).sorted(by: >))
        let oauth = try #require(days[0].rows.first { $0.auth == "oauth" })
        #expect(oauth.tokens == 301000)
        let amount = try #require(oauth.dollars)
        #expect(abs(amount.lowerBound - 0.534) < 1e-8)
        #expect(abs(amount.upperBound - 1.063) < 1e-8)
        let unknown = try #require(days[0].rows.first { $0.auth == "unknown" })
        #expect(unknown.model == "unpriced-model" && unknown.tokens == 51000 && unknown.dollars == nil)
        let api = try #require(days[1].rows.first)
        #expect(api.auth == "api" && api.tokens == 101000)
        let short = try #require(api.dollars)
        #expect(short.upperBound == short.lowerBound && abs(short.lowerBound - 0.134) < 1e-8)
        let filtered = try await store.dailyValues(filter: .init(authentication: "api"))
        #expect(filtered == [days[1]])
        let dashboard = try await store.dashboard(filter: .init(authentication: "oauth"))
        #expect(dashboard.totals.tokens == oauth.tokens && dashboard.hasCodexOAuthUsage)
        let apiDashboard = try await store.dashboard(filter: .init(sourceID: ssh.id))
        #expect(!apiDashboard.hasCodexOAuthUsage)
        let before = try await store.sources()
        #expect(before.first { $0.id == ssh.id }?.allowsCodexSubscriptionHistory == false)
        try await store.apply(envelope([record("d", auth: "oauth", input: 45000, date: now)]), source: ssh)
        let after = try await store.sources()
        #expect(after.first { $0.id == ssh.id }?.allowsCodexSubscriptionHistory == true)
        let local = try await store.dailyValues(filter: .init(localOnly: true))
        #expect(local.isEmpty)
        try await store.remove(ssh)
        let remaining = try await store.dailyValues(filter: .init())
        #expect(remaining.count == 1 && remaining[0].rows.first { $0.auth == "oauth" }?.tokens == 276000)
    }

    @Test func additionalDirectoriesContributeToDailyValueWithoutContributingToSubscription() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let store = UsageCenterStore(directory: directory.url)
        var local = UsageSource.local
        local.codexAuthentication = .oauth
        local.additionalDirectories = [.init(provider: .codex, path: "~/alternate")]
        let node = UsageSource(id: "probe", name: "Probe", transport: .probe, includesClaude: true)
        try await store.save(local)
        try await store.save(node)
        let now = Date()
        let main = roleRecord("a", provider: "claude", auth: "oauth", eligible: nil, now: now)
        let extra = roleRecord("b", provider: "claude", auth: "oauth", eligible: false, now: now)
        let codex = roleRecord("c", provider: "codex", auth: "unknown", eligible: false, now: now)
        try await store.apply(.init(
            protocol: 1,
            epoch: UUID().uuidString,
            cursor: 3,
            reset: true,
            hasMore: false,
            generatedAt: now.timeIntervalSince1970,
            records: [main, extra, codex],
            warnings: [],
            quotas: [],
            retentionDays: 210,
            scanComplete: true,
            currentCodexAuthentication: nil,
            geminiPlan: nil
        ), source: local)
        let remote = roleRecord("d", provider: "claude", auth: "oauth", eligible: false, now: now, nodeID: node.id)
        let duplicate = roleRecord("a", provider: "claude", auth: "oauth", eligible: false, now: now, nodeID: node.id)
        try await store.applyHubBatch(
            epoch: UUID().uuidString,
            cursor: 2,
            reset: false,
            generatedAt: now.timeIntervalSince1970,
            nodes: [node],
            nodeStatuses: [:],
            records: [remote, duplicate]
        )
        var legacyCopy = remote
        legacyCopy.subscriptionEligible = nil
        try await store.applyHubBatch(
            epoch: UUID().uuidString,
            cursor: 3,
            reset: false,
            generatedAt: now.timeIntervalSince1970,
            nodes: [],
            nodeStatuses: [:],
            records: [legacyCopy]
        )
        let days = try await store.dailyValues(filter: .init())
        let rows = try #require(days.first?.rows)
        #expect(rows.first { $0.provider == "claude" && $0.auth == "oauth" }?.tokens == 3300)
        #expect(rows.first { $0.provider == "codex" && $0.auth == "unknown" }?.tokens == 1100)
        #expect(rows.allSatisfy { $0.dollars != nil })
        #expect(try await store.claudeSubscriptionIDs() == [main.id])
        let dashboard = try await store.dashboard(filter: .init(sourceID: local.id))
        #expect(!dashboard.hasCodexOAuthUsage)
    }

    private func roleRecord(_ id: String, provider: String, auth: String, eligible: Bool?, now: Date, nodeID: String? = nil) -> UsageRecord {
        let day = String(ISO8601DateFormatter().string(from: now).prefix(10))
        return UsageRecord(
            id: String(repeating: id, count: 64),
            provider: provider,
            auth: auth,
            day: day,
            session: String(repeating: "a", count: 64),
            model: provider == "codex" ? "gpt-6.2-sol" : "claude-sonnet-5.5",
            project: "sample",
            kind: "usage",
            state: "",
            observedAt: now.timeIntervalSince1970,
            input: 1000,
            output: 100,
            cacheRead: 0,
            cacheWrite: 0,
            reasoning: 0,
            turns: 0,
            tools: 0,
            permissions: 0,
            compactions: 0,
            subagents: 0,
            durationMs: 0,
            nodeId: nodeID,
            subscriptionEligible: eligible
        )
    }

    @Test func partiallyPricedModelKeepsKnownAmountAndUnpricedTokens() throws {
        var valuation = UsageDailyValuation(prices: .init(bundle: Bundle(for: UsageCenterStore.self)))
        for cached: Int64 in [20000, 4000, 20000] {
            valuation.add(
                day: "2026-12-01", provider: "codex", model: "gpt-6.2-sol", auth: "api", at: 1796083200,
                tokens: .init(input: 10000, cached: cached, cacheWrite: 0, output: 1000)
            )
        }
        let row = try #require(valuation.days.first?.rows.first)
        #expect(row.tokens == 33000 && row.unpricedTokens == 22000)
        let cost = try #require(row.dollars)
        #expect(abs(cost.lowerBound - 0.0224) < 1e-8 && cost.lowerBound == cost.upperBound)
    }

    @Test func dailyPricingUsesRequestDateAndPreservesMissingCacheDuration() throws {
        var valuation = UsageDailyValuation(prices: .init(bundle: Bundle(for: UsageCenterStore.self)))
        let promotionEnds: Double = 1796083200
        let million = GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        valuation.add(day: "2026-11-30", provider: "gemini", model: "gemini-4-carbon", auth: "oauth", at: promotionEnds - 1, tokens: million)
        valuation.add(day: "2026-12-01", provider: "gemini", model: "gemini-4-carbon", auth: "oauth", at: promotionEnds, tokens: million)
        valuation.add(
            day: "2026-12-01", provider: "claude", model: "claude-sonnet-5.5", auth: "api", at: promotionEnds,
            tokens: .init(input: 0, cached: 0, cacheWrite: 1000000, output: 0)
        )
        valuation.add(
            day: "2026-12-01", provider: "claude", model: "claude-sonnet-5.5", auth: "oauth", at: promotionEnds,
            tokens: .init(input: 0, cached: 0, cacheWrite: 1000000, cacheWrite1h: 200000, output: 0)
        )
        let days = valuation.days
        #expect(days[1].rows[0].dollars == 2 ... 2)
        #expect(days[0].rows.first { $0.provider == "gemini" }?.dollars == 4 ... 4)
        let uncertain = try #require(days[0].rows.first { $0.auth == "api" })
        #expect(uncertain.tokens == 1000000 && uncertain.dollars == 2.5 ... 4)
        let known = try #require(days[0].rows.first { $0.provider == "claude" && $0.auth == "oauth" })
        #expect(known.dollars == 2.8 ... 2.8)
    }
}

private extension UsageCenterStore {
    func claudeSubscriptionIDs() throws -> [String] {
        var ids: [String] = []
        try forEachClaudeUsageRecord(since: 0, localOnly: false) { ids.append($0.id) }
        return ids
    }
}
