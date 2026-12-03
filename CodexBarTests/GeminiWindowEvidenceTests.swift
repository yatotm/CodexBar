import Foundation
import Testing

struct GeminiWindowEvidenceTests {
    private let start = 1800000000.0
    private let account = String(repeating: "e", count: 64)

    private func window(offset: Double, points: [(Double, Double)]) -> UsageObservedWindow {
        let observations = points.map { UsageQuotaPoint(at: start + $0.0, used: $0.1) }
        return .init(
            resetsAt: start + 604800 + offset,
            firstAt: observations[0].at, firstUsed: observations[0].used,
            lastAt: observations[observations.count - 1].at, lastUsed: observations[observations.count - 1].used,
            maxUsed: observations.map(\.used).max()!, decreased: false, observations: observations
        )
    }

    private func evidence(_ window: UsageObservedWindow, records: [GeminiStepUsageRecord] = [], otherAccount: Bool = false) -> GeminiValuationEvidence {
        .init(accountKey: otherAccount ? String(repeating: "f", count: 64) : account, accountScoped: true, windows: [window], records: records)
    }

    private func periods(_ evidence: [GeminiValuationEvidence], live: UsageQuotaObservation? = nil, now: Double) -> [GeminiValuationPeriod] {
        GeminiValuationCalculator.computePeriods(
            evidences: evidence, liveWeeklyObservation: live, preferredGeminiAccount: account,
            priceBook: .fallback, now: Date(timeIntervalSince1970: start + now)
        ) { _, _ in Issue.record("Gemini 估值必须限于已选账号的设备日志") }
    }

    @Test func repeatedFallbackAcrossDevicesCannotSplitTheRealPeriodAgain() {
        let real = window(offset: 0, points: [(100, 5), (29000, 30), (31000, 40), (35000, 50), (150000, 82.19)])
        let fallback = window(offset: 13609, points: [(30000, 6.76), (34500, 6.76), (149000, 6.76)])
        let current = UsageQuotaObservation(
            provider: "gemini", observedAt: start + 154000,
            windows: [.init(name: "7d", usedPercent: 6.76, resetsAt: fallback.resetsAt)], accountKey: account
        )
        let records = [12000.0, 100000.0, 153000.0].map { offset in
            GeminiStepUsageRecord(
                id: String(offset),
                at: start + offset,
                model: "gemini-4-neon",
                tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
            )
        }
        let expected = periods([evidence(real, records: records)], now: 155000)
        #expect(expected.count == 1 && expected[0].usedPercent == 82.19 && expected[0].dollars == 9)
        let sources = [evidence(real, records: records), evidence(fallback)]
        #expect(periods(sources, now: 155000) == expected)
        #expect(periods(sources.reversed(), live: current, now: 155000) == expected)
    }

    @Test func lateReceiptsAndOtherAccountsCannotDisproveANewReset() {
        // 旧值重绘和孤立迟到的高值都不能把新的截止时间抹掉
        let old = window(offset: 0, points: [(100, 50), (18000, 70), (42000, 75), (54000, 75)])
        let new = window(offset: 13000, points: [(20000, 3), (20500, 3)])
        let foreignAdvance = window(offset: 0, points: [(44000, 76), (55000, 80)])
        let result = periods([evidence(old), evidence(new), evidence(foreignAdvance, otherAccount: true)], now: 60000)
        #expect(result.map(\.id) == [new.resetsAt, old.resetsAt])
        #expect(result[1].end == result[0].start && result[0].usedPercent == 3)
    }

    @Test func increasingNewWindowRemainsEvenWhenOldReadingsArrive() {
        let old = window(offset: 0, points: [(100, 10), (60000, 40), (61000, 41), (62500, 42)])
        let new = window(offset: 54000, points: [(60500, 1), (60559, 1.1)])
        let result = periods([evidence(old), evidence(new)], now: 64000)
        #expect(result.map(\.id) == [new.resetsAt, old.resetsAt])
        #expect(result[0].usedPercent == 1.1)
    }

    @Test func concurrentOrExpiredOldReadingsCannotDisproveTheNewWindow() {
        let new = window(offset: 3600, points: [(4000, 4)])
        let old = window(offset: 0, points: [(100, 10), (9000, 11), (9000, 12), (605000, 13)])
        #expect(periods([evidence(old), evidence(new)], now: 606000).map(\.id) == [new.resetsAt, old.resetsAt])
    }

    @Test func lateReceiptsCannotRepriceAnEndedPeriod() throws {
        let beforeReset = [(100.0, 10.0), (1200, 20), (12000, 20)]
        let old = window(offset: 0, points: beforeReset)
        let delayed = window(offset: 0, points: beforeReset + [(20000, 20), (21000, 82), (22000, 82.19)])
        let new = window(offset: 13000, points: [(13100, 1), (15000, 2)])
        let records = [11000, 12500, 13000].map { offset in
            GeminiStepUsageRecord(
                id: String(offset),
                at: start + Double(offset),
                model: "gemini-4-neon",
                tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
            )
        }
        let first = try #require(periods([evidence(old, records: records), evidence(new)], now: 23000).last)
        let replay = try #require(periods([evidence(delayed, records: records), evidence(new)], now: 23000).last)
        #expect(first.earlyReset && first.usedPercent == 20 && first.valuedThrough == Date(timeIntervalSince1970: start + 12000))
        #expect(first.dollars == 6 && first.projectedDollars == 15)
        #expect(first == replay)

        let onlyLate = window(offset: 0, points: [(13000, 70), (20000, 82)])
        let unpaired = try #require(periods([evidence(onlyLate, records: records), evidence(new)], now: 23000).last)
        #expect(unpaired.earlyReset && unpaired.dollars == 6 && unpaired.models.first?.dollars == 6)
        #expect(unpaired.usedPercent == nil && unpaired.valuedThrough == nil && unpaired.projectedDollars == nil)
    }

    @Test func pendingCutoffCannotSplitAnActivePeriod() {
        let old = window(offset: 0, points: [(100, 10), (15000, 11), (17000, 13)])
        let flat = window(offset: 13000, points: [(20800, 3), (21000, 3)])
        let confirmed = window(offset: 13000, points: [(20800, 3), (21000, 3), (22000, 5)])
        let records = [12000, 16000].map { offset in
            GeminiStepUsageRecord(
                id: String(offset),
                at: start + Double(offset),
                model: "gemini-4-neon",
                tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
            )
        }
        let pending = periods([evidence(old), evidence(flat, records: records)], now: 23000)
        #expect(pending == periods([evidence(old, records: records)], now: 23000))
        #expect(pending.count == 1 && pending[0].dollars == 6 && !pending[0].earlyReset)

        let active = periods([evidence(old), evidence(confirmed, records: records)], now: 23000)
        #expect(active.count == 2 && active[0].id == confirmed.resetsAt && active[1].earlyReset)
        #expect(active[0].dollars == 3 && active[0].usedPercent == 5 && active[0].projectedDollars == 60)
        #expect(active.reduce(0) { $0 + $1.dollars } == 6 && active.reduce(0) { $0 + $1.tokens.input } == 2000000)

        let oneOldReceipt = window(offset: 0, points: [(100, 10), (15000, 11), (17000, 11)])
        #expect(periods([evidence(oneOldReceipt), evidence(flat, records: records)], now: 23000).first?.projectedDollars == 100)
    }

    @Test func expiredPeriodLeavesOnlyUncoveredRecordedUsageForAPendingWindow() {
        let old = window(offset: 0, points: [(100, 10), (15000, 11), (17000, 13)])
        let flat = window(offset: 13000, points: [(20800, 3), (21000, 3)])
        func request(at offset: Double) -> GeminiStepUsageRecord {
            .init(id: String(offset), at: start + offset, model: "gemini-4-neon", tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0))
        }
        let before = request(at: 16000)
        let atExpiry = request(at: 604800)
        let later = request(at: 604900)
        let now = 605000.0
        let none = periods([evidence(old), evidence(flat, records: [before])], now: now)
        #expect(none.count == 1 && !none[0].earlyReset)
        let rows = periods([evidence(old, records: [before, atExpiry]), evidence(flat, records: [atExpiry, later])], now: now)
        #expect(rows.count == 2 && rows[0].start == rows[1].end && rows[0].start.timeIntervalSince1970 == old.resetsAt)
        #expect(!rows[0].earlyReset && !rows[1].earlyReset)
        #expect(rows[0].dollars == 6 && rows[1].dollars == 3 && rows[0].tokens.input == 2000000)
        #expect(rows[0].usedPercent == nil && rows[0].valuedThrough == nil && rows[0].projectedDollars == nil)

        let next = window(offset: 604860, points: [(604865, 1), (604890, 2)])
        let split = periods([evidence(old), evidence(flat), evidence(next, records: [before, atExpiry, later])], now: now)
        #expect(split.count == 3 && split.map(\.dollars) == [3, 3, 3])
        #expect(split[1].start == split[2].end && split[1].end == split[0].start && !split[1].earlyReset)
    }

    @Test func observationBeforeOldPeriodStartCannotConfirmAFallback() {
        let old = window(offset: 0, points: [(-100, 0), (1200, 10), (1300, 11), (1400, 12)])
        let new = window(offset: 100, points: [(1000, 1)])
        #expect(periods([evidence(old), evidence(new)], now: 2000).map(\.id) == [new.resetsAt, old.resetsAt])
    }
}
