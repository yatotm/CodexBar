import AppKit
import Foundation
import SwiftUI
import Testing

struct UsageDailyValueTests {
    @Test func mixedFastAndStandardRequestsKeepTheirOwnPricesInBothViews() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let store = UsageCenterStore(directory: directory.url)
        let now = Date()
        let at = now.timeIntervalSince1970
        let node = UsageSource(id: "probe", name: "Probe", transport: .probe, includesClaude: true)
        try await store.save(node)
        func opus(_ id: String, speed: String?) -> UsageRecord {
            var record = evidenceRecord(
                id, provider: "claude", auth: "oauth", model: "claude-opus-5-6",
                input: 100000, output: 50000, cacheRead: 800000, cacheWrite: 100000, cacheWrite1h: 60000, now: now
            )
            record.speed = speed
            return record
        }
        var codex = evidenceRecord("c", provider: "codex", auth: "oauth", model: "gpt-6.2-sol", input: 100000, now: now)
        codex.speed = "fast"
        let rows = [opus("a", speed: "fast"), opus("b", speed: "standard"), opus("d", speed: nil), codex]
        try await store.apply(makeEvidenceEnvelope(rows, now: now), source: node)
        var legacy = opus("a", speed: nil)
        legacy.nodeId = node.id
        try await store.applyHubBatch(epoch: UUID().uuidString, cursor: 1, reset: false, generatedAt: at, nodes: [node], nodeStatuses: [:], records: [legacy])
        let daily = try await store.dailyValues(filter: .init())
        let items = try #require(daily.first?.rows)
        let claude = try #require(items.first { $0.provider == "claude" }?.dollars)
        #expect(abs(claude.lowerBound - 8.96) < 1e-8 && claude.upperBound == claude.lowerBound)
        let accelerated = try #require(items.first { $0.provider == "codex" }?.dollars)
        #expect(abs(accelerated.lowerBound - 0.4) < 1e-8)
        let weekly = UsageQuotaObservation(provider: "claude", observedAt: at, windows: [.init(name: "7d", usedPercent: 50, resetsAt: at + 86400)])
        let periods = try await store.claudeValuationPeriods(evidences: [], weekly: weekly, localOnly: false, prices: .fallback, now: now)
        let period = try #require(periods.first)
        #expect(period.models.first?.hasFastUsage == true)
        #expect(abs(period.dollars - 8.96) < 1e-8)
        #expect(abs((period.projectedDollars ?? 0) - 17.92) < 1e-8)
        #expect(!opus("x", speed: "custom").isValid)
    }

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

    @Test func astraCacheWritesCountTowardTheContextThreshold() throws {
        func estimate(input: Int64, requestInput: Int64?) throws -> ClosedRange<Double> {
            var valuation = UsageDailyValuation(prices: .init(bundle: Bundle(for: UsageCenterStore.self)))
            valuation.add(
                day: "2026-12-12", provider: "codex", model: "gpt-6.3-astra", auth: "api", at: 1797033600,
                tokens: .init(input: input, cached: 100000, cacheWrite: 100000, output: 10000),
                requestInputTokens: requestInput
            )
            return try #require(valuation.days.first?.rows.first?.dollars)
        }

        let short = try estimate(input: 272000, requestInput: 272000)
        #expect(abs(short.lowerBound - 2.016) < 1e-8 && abs(short.upperBound - 3.016) < 1e-8)
        let long = try estimate(input: 300000, requestInput: 300000)
        #expect(abs(long.lowerBound - 4.28) < 1e-8 && abs(long.upperBound - 6.28) < 1e-8)
        let cumulative = try estimate(input: 300000, requestInput: nil)
        #expect(abs(cumulative.lowerBound - 2.24) < 1e-8 && cumulative.upperBound == long.upperBound)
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

    @Test func dailyValuationTracksRequestAndTokenBreakdownForReportCharts() throws {
        var valuation = UsageDailyValuation(prices: .init(bundle: Bundle(for: UsageCenterStore.self)))
        let ts: Double = 1796083200
        valuation.add(
            day: "2026-12-01", provider: "codex", model: "gpt-6.2-sol", auth: "oauth", at: ts,
            tokens: .init(input: 100000, cached: 80000, cacheWrite: 0, output: 5000)
        )
        valuation.add(
            day: "2026-12-01", provider: "codex", model: "gpt-6.2-sol", auth: "oauth", at: ts + 60,
            tokens: .init(input: 50000, cached: 40000, cacheWrite: 0, output: 2000)
        )
        valuation.add(
            day: "2026-12-02", provider: "claude", model: "claude-sonnet-5.5", auth: "api", at: ts + 86400,
            tokens: .init(input: 10000, cached: 90000, cacheWrite: 20000, cacheWrite1h: 5000, output: 3000)
        )
        let days = valuation.days
        let codexRow = try #require(days[1].rows.first)
        #expect(codexRow.requests == 2)
        #expect(codexRow.inputTokens == 30000)
        #expect(codexRow.cacheReadTokens == 120000)
        #expect(codexRow.outputTokens == 7000)
        #expect(codexRow.tokens == 157000)

        let claudeRow = try #require(days[0].rows.first)
        #expect(claudeRow.requests == 1)
        #expect(claudeRow.inputTokens == 10000)
        #expect(claudeRow.cacheReadTokens == 90000)
        #expect(claudeRow.cacheWriteTokens == 20000)
        #expect(claudeRow.outputTokens == 3000)
        #expect(claudeRow.tokens == 123000)

        let report = DailyValueReport(days: days, model: "")
        #expect(report.days.count == 2)
        #expect(report.chronologicalDays.map(\.id) == ["2026-12-01", "2026-12-02"])
        #expect(report.cumulativePoints.count == 2)
        #expect(report.cumulativePoints[1].cumLow >= report.cumulativePoints[0].cumLow)
        #expect(report.modelSlices.count == 2)
        #expect(report.providerSlices.count == 2)
        #expect(report.total.requests == 3)
    }

    @Test func optionAPricingEvidenceEliminatesCodexLongContextAndClaudeFiveMinuteRange() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let store = UsageCenterStore(directory: directory.url)
        let probe = UsageSource(id: "p1", name: "探针", transport: .probe, includesClaude: true)
        let legacy = UsageSource(id: "p2", name: "旧节点", transport: .probe, includesClaude: true)
        try await store.save(probe)
        try await store.save(legacy)

        let now = Date()
        let codexConfirmed = evidenceRecord(
            "1", provider: "codex", auth: "oauth", model: "gpt-6.2-sol",
            input: 300000, output: 1000, cacheRead: 40000, requestInput: 300000, now: now
        )
        let codexLegacyCopy = evidenceRecord("1", provider: "codex", auth: "oauth", model: "gpt-6.2-sol", input: 300000, output: 1000, cacheRead: 40000, now: now)
        let codexUnknown = evidenceRecord("2", provider: "codex", auth: "api", model: "gpt-6.2-sol", input: 300000, output: 1000, cacheRead: 40000, now: now)
        let claudeConfirmed5m = evidenceRecord("3", provider: "claude", auth: "oauth", model: "claude-sonnet-5.5", cacheWrite: 1000000, cacheWrite1h: 0, now: now)
        let claudeLegacyCopy = evidenceRecord("3", provider: "claude", auth: "oauth", model: "claude-sonnet-5.5", cacheWrite: 1000000, now: now)
        let claudeUnknownTTL = evidenceRecord("4", provider: "claude", auth: "api", model: "claude-sonnet-5.5", cacheWrite: 1000000, now: now)

        try await store.apply(makeEvidenceEnvelope([codexConfirmed, codexUnknown, claudeConfirmed5m, claudeUnknownTTL], now: now), source: probe)
        // 旧版副本不能覆盖已有证据字段
        try await store.apply(makeEvidenceEnvelope([codexLegacyCopy, claudeLegacyCopy], now: now), source: legacy)

        let days = try await store.dailyValues(filter: .init())
        let rows = try #require(days.first?.rows)

        let codexExact = try #require(rows.first { $0.provider == "codex" && $0.auth == "oauth" }?.dollars)
        #expect(codexExact.lowerBound == codexExact.upperBound && abs(codexExact.lowerBound - 1.063) < 1e-8)

        let codexRange = try #require(rows.first { $0.provider == "codex" && $0.auth == "api" }?.dollars)
        #expect(codexRange.lowerBound < codexRange.upperBound && abs(codexRange.lowerBound - 0.534) < 1e-8 && abs(codexRange.upperBound - 1.063) < 1e-8)

        let claudeExact = try #require(rows.first { $0.provider == "claude" && $0.auth == "oauth" }?.dollars)
        #expect(claudeExact.lowerBound == claudeExact.upperBound && abs(claudeExact.lowerBound - 2.5) < 1e-8)

        let claudeRange = try #require(rows.first { $0.provider == "claude" && $0.auth == "api" }?.dollars)
        #expect(abs(claudeRange.lowerBound - 2.5) < 1e-8 && abs(claudeRange.upperBound - 4.0) < 1e-8)
    }

    private func evidenceRecord(
        _ id: String,
        provider: String,
        auth: String,
        model: String,
        input: Int64 = 0,
        output: Int64 = 0,
        cacheRead: Int64 = 0,
        cacheWrite: Int64 = 0,
        cacheWrite1h: Int64? = nil,
        requestInput: Int64? = nil,
        now: Date
    ) -> UsageRecord {
        UsageRecord(
            id: String(repeating: id, count: 64),
            provider: provider,
            auth: auth,
            day: String(ISO8601DateFormatter().string(from: now).prefix(10)),
            session: String(repeating: "s", count: 64),
            model: model,
            project: "proj",
            kind: "usage",
            state: "",
            observedAt: now.timeIntervalSince1970,
            input: input,
            output: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            cacheWrite1h: cacheWrite1h,
            reasoning: 0,
            turns: 0,
            tools: 0,
            permissions: 0,
            compactions: 0,
            subagents: 0,
            durationMs: 0,
            requestInputTokens: requestInput
        )
    }

    private func makeEvidenceEnvelope(_ records: [UsageRecord], now: Date) -> UsageEnvelope {
        UsageEnvelope(
            protocol: 1,
            epoch: UUID().uuidString,
            cursor: Int64(records.count),
            reset: true,
            hasMore: false,
            generatedAt: now.timeIntervalSince1970,
            records: records,
            warnings: [],
            quotas: [],
            retentionDays: 210,
            scanComplete: true,
            currentCodexAuthentication: nil,
            geminiPlan: nil
        )
    }

    @MainActor
    @Test func responsiveScrollViewEnablesAppKitResponsiveScrolling() {
        #expect(ControlCenterResponsiveScrollView.isCompatibleWithResponsiveScrolling)
        #expect(ControlCenterContainerHostingView.isCompatibleWithResponsiveScrolling)
        let scrollView = ControlCenterResponsiveScrollView(drawsOpaqueCanvas: true)
        #expect(scrollView.drawsBackground)
        #expect(scrollView.contentView.drawsBackground)
        let hiddenScroller = ControlCenterResponsiveScrollView(drawsOpaqueCanvas: false, showsVerticalScroller: false)
        #expect(!hiddenScroller.drawsBackground)
        #expect(!hiddenScroller.hasVerticalScroller)
    }
}

private extension UsageCenterStore {
    func claudeSubscriptionIDs() throws -> [String] {
        var ids: [String] = []
        try forEachClaudeUsageRecord(since: 0, localOnly: false) { ids.append($0.id) }
        return ids
    }
}
