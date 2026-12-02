import Foundation

nonisolated struct GeminiPriceBook: Decodable {
    struct Promotion: Decodable {
        let endExclusive: Double
        let input: Double
        let cachedInput: Double
        let cacheWrite: Double
        let output: Double
    }

    struct UnitRates {
        let inRate: Double
        let crRate: Double
        let cwRate: Double
        let cw1hRate: Double
        let outRate: Double
    }

    struct Rate: Decodable {
        let id: String
        var provider: String?
        let match: [String]
        let input: Double
        let cachedInput: Double
        let cacheWrite: Double
        var cacheWrite1h: Double?
        let output: Double
        let longThreshold: Int64?
        let longInput: Double?
        let longCachedInput: Double?
        let longCacheWrite: Double?
        var longCacheWrite1h: Double?
        let longOutput: Double?
        let promo: Promotion?

        func unitRates(at timestamp: Double, promptTokens: Int64) -> UnitRates {
            if let promo, timestamp < promo.endExclusive {
                return UnitRates(
                    inRate: promo.input,
                    crRate: promo.cachedInput,
                    cwRate: promo.cacheWrite,
                    cw1hRate: promo.cacheWrite,
                    outRate: promo.output
                )
            }
            if let threshold = longThreshold, promptTokens > threshold {
                let cw = longCacheWrite ?? cacheWrite
                return UnitRates(
                    inRate: longInput ?? input,
                    crRate: longCachedInput ?? cachedInput,
                    cwRate: cw,
                    cw1hRate: longCacheWrite1h ?? cacheWrite1h ?? cw,
                    outRate: longOutput ?? output
                )
            }
            return UnitRates(
                inRate: input,
                crRate: cachedInput,
                cwRate: cacheWrite,
                cw1hRate: cacheWrite1h ?? cacheWrite,
                outRate: output
            )
        }
    }

    let schema: Int
    let asOf: String
    var geminiApiSource: String?
    var claudeApiSource: String?
    let rates: [Rate]

    static let fallback = GeminiPriceBook(
        schema: 1,
        asOf: "2026-11-26",
        geminiApiSource: "https://ai.google.dev/gemini-api/docs/pricing",
        claudeApiSource: "https://docs.anthropic.com/en/docs/about-claude/pricing",
        rates: [
            Rate(
                id: "gemini-4-neon", provider: "gemini", match: ["neon"],
                input: 3.0, cachedInput: 0.15, cacheWrite: 3.0, output: 15.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "gemini-4-hydrogen", provider: "gemini", match: ["hydrogen"],
                input: 1.5, cachedInput: 0.075, cacheWrite: 1.5, output: 7.5,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "gemini-4-carbon", provider: "gemini", match: ["carbon", "argon", "orchestrator"],
                input: 4.0, cachedInput: 0.2, cacheWrite: 4.0, output: 20.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil,
                promo: Promotion(endExclusive: 1796083200, input: 2.0, cachedInput: 0.1, cacheWrite: 2.0, output: 10.0)
            ),
            Rate(
                id: "gemini-3.8-flash", provider: "gemini", match: ["flash"],
                input: 1.5, cachedInput: 0.15, cacheWrite: 1.5, output: 7.5,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil,
                promo: Promotion(endExclusive: 1798761600, input: 0.75, cachedInput: 0.075, cacheWrite: 0.75, output: 3.75)
            ),
            Rate(
                id: "claude-mythos-5", provider: "claude", match: ["fable", "mythos"],
                input: 8.0, cachedInput: 0.2, cacheWrite: 10.0, cacheWrite1h: 16.0, output: 40.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "claude-opus-5.5", provider: "claude", match: ["opus-5-5", "opus-5.5"],
                input: 4.0, cachedInput: 0.2, cacheWrite: 5.0, cacheWrite1h: 8.0, output: 20.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "claude-opus-5", provider: "claude", match: ["opus-5", "opus 5"],
                input: 5.0, cachedInput: 0.5, cacheWrite: 6.25, cacheWrite1h: 10.0, output: 25.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "claude-opus-legacy", provider: "claude", match: ["opus"],
                input: 5.0, cachedInput: 0.5, cacheWrite: 6.25, cacheWrite1h: 10.0, output: 25.0,
                longThreshold: 200000, longInput: 10.0, longCachedInput: 1.0, longCacheWrite: 12.5, longCacheWrite1h: 20.0, longOutput: 37.5, promo: nil
            ),
            Rate(
                id: "claude-sonnet-5.5", provider: "claude", match: ["sonnet-5", "sonnet 5"],
                input: 2.0, cachedInput: 0.1, cacheWrite: 2.5, cacheWrite1h: 4.0, output: 10.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "claude-sonnet-legacy", provider: "claude", match: ["sonnet"],
                input: 3.0, cachedInput: 0.3, cacheWrite: 3.75, cacheWrite1h: 6.0, output: 15.0,
                longThreshold: 200000, longInput: 6.0, longCachedInput: 0.6, longCacheWrite: 7.5, longCacheWrite1h: 12.0, longOutput: 22.5, promo: nil
            ),
            Rate(
                id: "claude-haiku-legacy", provider: "claude", match: ["haiku"],
                input: 1.0, cachedInput: 0.1, cacheWrite: 1.25, cacheWrite1h: 2.0, output: 5.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            )
        ]
    )

    static func loadBundled() -> Self {
        guard let url = Bundle.main.url(forResource: "GeminiPrices", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(Self.self, from: data),
              parsed.schema == 1 else {
            return .fallback
        }
        return parsed
    }

    func knownRate(for model: String, provider: String = "gemini") -> Rate? {
        let lower = model.lowercased()
        let candidates = rates.filter { $0.provider == nil || $0.provider == provider }
        return candidates.first { candidate in candidate.match.contains { lower.contains($0) } }
    }

    func rate(for model: String, provider: String = "gemini") -> Rate {
        if let hit = knownRate(for: model, provider: provider) {
            return hit
        }
        let candidates = rates.filter { $0.provider == nil || $0.provider == provider }
        if provider == "claude" {
            return candidates.first { $0.id.contains("sonnet") } ?? Self.fallback.rates.last!
        }
        return candidates.first { $0.id == "gemini-4-carbon" } ?? Self.fallback.rates[2]
    }
}

nonisolated struct GeminiValuationEvidence: Codable {
    var schema: Int?
    var ready: Bool?
    var complete: Bool?
    var generatedAt: Double?
    var scannedAt: Double?
    var accountKey: String?
    var accountScoped: Bool?
    var planTier: String?
    var truncated: Bool?
    var windows: [UsageObservedWindow]
    var plans: [UsagePlanObservation]?
    var records: [GeminiStepUsageRecord]

    static let empty = GeminiValuationEvidence(windows: [], records: [])

    var confirmedAccount: String? {
        guard accountScoped == true, let accountKey,
              accountKey.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { return nil }
        return accountKey
    }
}

nonisolated struct GeminiModelPeriodBreakdown: Identifiable, Equatable {
    let model: String
    var tokens: GeminiStepTokens
    var dollars: Double

    var id: String {
        model
    }
}

nonisolated struct GeminiValuationPeriod: Identifiable, Equatable {
    let start: Date
    let end: Date
    let scheduledEnd: Date
    let usedPercent: Double
    let valuedThrough: Date
    let recordedThrough: Date
    let tokens: GeminiStepTokens
    let dollars: Double
    let projectedDollars: Double?
    let models: [GeminiModelPeriodBreakdown]
    let unreliable: Bool
    let planTitle: String?
    var unknownModels: [String] = []

    var id: Double {
        scheduledEnd.timeIntervalSince1970
    }

    var earlyReset: Bool {
        end < scheduledEnd.addingTimeInterval(-2)
    }
}

nonisolated enum GeminiValuationCalculator {
    private static let geminiJitterTolerance = 3.0

    private static func reconcileGeminiWindow(_ supplied: UsageObservedWindow, asOf now: Double) -> UsageObservedWindow? {
        var window = supplied
        if window.lastAt > now || window.observations.contains(where: { $0.at > now }) {
            window.observations.removeAll { $0.at > now }
            guard !window.observations.isEmpty, let observed = UsageAnalyticsValuation.merge([window]).first else { return nil }
            window = observed
        }
        // 旧版远端探针可能未按恢复后峰值去抖, 终态与峰值差在容忍范围内时恢复单调曲线
        let points = window.observations.sorted { ($0.at, $0.used) < ($1.at, $1.used) }
        guard let lastPoint = points.last else { return window }
        let peak = max(window.maxUsed, points.map(\.used).max() ?? 0)
        guard peak - lastPoint.used <= geminiJitterTolerance else { return window }
        let peakAt = points.first { $0.used >= peak }?.at ?? lastPoint.at
        var runningHigh = -1.0
        var cleaned: [UsageQuotaPoint] = []
        for point in points {
            if point.used >= runningHigh {
                runningHigh = point.used
                cleaned.append(point)
            } else if point.at >= peakAt, runningHigh - point.used <= geminiJitterTolerance {
                cleaned.append(UsageQuotaPoint(at: point.at, used: runningHigh))
            }
        }
        guard let first = cleaned.first, let last = cleaned.last else { return window }
        var result = window
        result.firstAt = first.at
        result.firstUsed = first.used
        result.lastAt = last.at
        result.lastUsed = last.used
        result.maxUsed = runningHigh
        result.decreased = false
        result.observations = cleaned
        return result
    }

    private static func excludeSandwichedPhantomWindows(_ windows: [UsageObservedWindow]) -> [UsageObservedWindow] {
        // 真实周期被重置后不会继续累计新用量, 被原窗口前后包裹且原窗口继续推进的短暂跳变属于上游临时兜底桶
        windows.filter { candidate in
            guard candidate.lastAt - candidate.firstAt <= 300 else { return true }
            return !windows.contains { earlier in
                guard earlier.resetsAt + 60 < candidate.resetsAt,
                      candidate.resetsAt - earlier.resetsAt < 604800,
                      earlier.firstAt < candidate.firstAt,
                      earlier.lastAt > candidate.lastAt else { return false }
                let prePeak = earlier.observations.filter { $0.at <= candidate.firstAt }.map(\.used).max() ?? earlier.firstUsed
                let postPeak = earlier.observations.filter { $0.at > candidate.lastAt }.map(\.used).max() ?? -1
                let stagnantBrief = candidate.firstUsed == candidate.maxUsed && earlier.lastAt > candidate.lastAt + 300
                return postPeak > prePeak || stagnantBrief
            }
        }
    }

    static func computePeriods(
        provider: String = "gemini",
        evidences: [GeminiValuationEvidence],
        liveWeeklyObservation: UsageQuotaObservation?,
        preferredGeminiAccount: String? = nil,
        priceBook: GeminiPriceBook = .loadBundled(),
        now: Date = Date(),
        forEachStoredRecord: (Double, (GeminiStepUsageRecord) -> Void) throws -> Void
    ) rethrows -> [GeminiValuationPeriod] {
        let nowTs = now.timeIntervalSince1970
        let isGemini = provider == "gemini"
        let account = preferredGeminiAccount ?? evidences.compactMap(\.confirmedAccount).first ?? liveWeeklyObservation?.accountKey
        if isGemini, account == nil {
            return []
        }
        let selected = isGemini ? evidences.filter { $0.confirmedAccount == account } : evidences
        var rawWindows = selected.flatMap(\.windows)
        if isGemini {
            rawWindows = rawWindows.compactMap { reconcileGeminiWindow($0, asOf: nowTs) }
        }
        if let obs = liveWeeklyObservation,
           obs.provider == provider,
           !isGemini || (obs.accountKey == account && obs.observedAt <= nowTs),
           let win = obs.windows.first(where: { $0.name == "7d" }),
           let reset = win.resetsAt,
           reset > obs.observedAt - 60 {
            let matchingPeak = isGemini
                ? rawWindows.filter { abs($0.resetsAt - reset) <= 2 }.map(\.maxUsed).max() ?? 0
                : 0
            let liveDropped = isGemini && matchingPeak - win.usedPercent > geminiJitterTolerance
            let effectiveUsed = isGemini && !liveDropped ? max(win.usedPercent, matchingPeak) : win.usedPercent
            rawWindows.append(UsageObservedWindow(
                resetsAt: reset,
                firstAt: obs.observedAt,
                firstUsed: effectiveUsed,
                lastAt: obs.observedAt,
                lastUsed: effectiveUsed,
                maxUsed: max(win.usedPercent, matchingPeak),
                decreased: liveDropped,
                observations: [UsageQuotaPoint(at: obs.observedAt, used: effectiveUsed)]
            ))
        }
        guard !rawWindows.isEmpty else { return [] }
        let settledRaw = UsageAnalyticsValuation.settledWindows(rawWindows, acrossSources: true)
        let settled = isGemini ? excludeSandwichedPhantomWindows(settledRaw) : settledRaw
        var periods = settled.enumerated().compactMap { index, window in
            let nextStart = settled.indices.contains(index + 1) ? settled[index + 1].resetsAt - 604800 : window.resetsAt
            return PeriodTotals(window: window, nextStart: nextStart, now: nowTs, requiresInWindowSample: isGemini)
        }
        guard let firstStart = periods.first?.start else { return [] }
        var rates: [String: (rate: GeminiPriceBook.Rate, unknown: Bool)] = [:]
        func accumulate(_ record: GeminiStepUsageRecord) {
            guard record.tokens.input > 0 || record.tokens.cached > 0 || record.tokens.cw > 0 || record.tokens.output > 0 else { return }
            guard record.at <= nowTs, let index = periods.lastIndex(where: { $0.start <= record.at }),
                  record.at < periods[index].end, isGemini || record.at <= periods[index].quotaThrough else { return }
            let resolved: (rate: GeminiPriceBook.Rate, unknown: Bool) = if let cached = rates[record.model] {
                cached
            } else if let known = priceBook.knownRate(for: record.model, provider: provider) {
                (known, false)
            } else {
                (priceBook.rate(for: record.model, provider: provider), true)
            }
            rates[record.model] = resolved
            periods[index].add(record, rate: resolved.rate, unknownModel: resolved.unknown)
        }

        var evidenceRecords: [String: GeminiStepUsageRecord] = [:]
        for evidence in selected {
            for item in evidence.records where evidenceRecords[item.id] == nil {
                if isGemini, ["claude", "opus", "sonnet", "haiku", "fable", "mythos", "gpt"].contains(where: item.model.lowercased().contains) {
                    continue
                }
                evidenceRecords[item.id] = item
            }
        }
        if !isGemini {
            try forEachStoredRecord(firstStart) { record in
                evidenceRecords.removeValue(forKey: record.id)
                accumulate(record)
            }
        }
        for item in evidenceRecords.values.sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }) {
            accumulate(item)
        }
        let plan = selected.compactMap(\.planTier).first { !$0.isEmpty }
        return periods.reversed().map { $0.result(plan: plan) }
    }

    private struct PeriodTotals {
        let window: UsageObservedWindow
        let start: Double
        let end: Double
        let quotaThrough: Double
        var recordedThrough: Double
        var tokens = GeminiStepTokens.zero
        var dollars = 0.0
        var sampledDollars = 0.0
        var models: [String: GeminiModelPeriodBreakdown] = [:]
        var unknownModels: Set<String> = []

        init?(window: UsageObservedWindow, nextStart: Double, now: Double, requiresInWindowSample: Bool) {
            self.window = window
            start = window.resetsAt - 604800
            end = min(nextStart, window.resetsAt)
            guard start < now, start < end else { return nil }
            let observedEnd = min(end, now)
            quotaThrough = requiresInWindowSample || window.lastAt >= start ? min(observedEnd, window.lastAt) : observedEnd
            recordedThrough = quotaThrough
        }

        mutating func add(_ record: GeminiStepUsageRecord, rate: GeminiPriceBook.Rate, unknownModel: Bool) {
            let unit = rate.unitRates(at: record.at, promptTokens: record.tokens.promptTotal)
            let cost = (
                Double(record.tokens.input) * unit.inRate
                    + Double(record.tokens.cached) * unit.crRate
                    + Double(record.tokens.cw5m) * unit.cwRate
                    + Double(record.tokens.cw1h) * unit.cw1hRate
                    + Double(record.tokens.output) * unit.outRate
            ) / 1000000
            tokens += record.tokens
            dollars += cost
            // 额度采样之后的请求已发生, 新的同周期百分比返回后才进入外推分子
            if record.at <= quotaThrough {
                sampledDollars += cost
            } else {
                recordedThrough = max(recordedThrough, record.at)
            }
            var model = models[record.model] ?? GeminiModelPeriodBreakdown(model: record.model, tokens: .zero, dollars: 0)
            model.tokens += record.tokens
            model.dollars += cost
            models[record.model] = model
            if unknownModel {
                unknownModels.insert(record.model)
            }
        }

        func result(plan: String?) -> GeminiValuationPeriod {
            let used = max(window.lastUsed, window.maxUsed)
            return GeminiValuationPeriod(
                start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end),
                scheduledEnd: Date(timeIntervalSince1970: window.resetsAt), usedPercent: used,
                valuedThrough: Date(timeIntervalSince1970: quotaThrough), recordedThrough: Date(timeIntervalSince1970: recordedThrough),
                tokens: tokens, dollars: dollars,
                projectedDollars: !window.decreased && used >= 1 && sampledDollars >= 0.03 ? sampledDollars * 100 / used : nil,
                models: models.values.sorted { $0.dollars > $1.dollars }, unreliable: window.decreased, planTitle: plan,
                unknownModels: unknownModels.sorted()
            )
        }
    }
}

extension UsageCenterStore {
    func claudeValuationPeriods(
        evidences: [GeminiValuationEvidence], weekly: UsageQuotaObservation?, localOnly: Bool, prices: GeminiPriceBook, now: Date = Date()
    ) throws -> [GeminiValuationPeriod] {
        try Task.checkCancellation()
        return try GeminiValuationCalculator.computePeriods(
            provider: "claude", evidences: evidences, liveWeeklyObservation: weekly, priceBook: prices, now: now
        ) { start, visit in
            try forEachClaudeUsageRecord(since: start, localOnly: localOnly, visit: visit)
        }
    }
}
