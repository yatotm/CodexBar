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

        func dollars(for tokens: GeminiStepTokens) -> Double {
            (Double(tokens.input) * inRate
                + Double(tokens.cached) * crRate
                + Double(tokens.cw5m) * cwRate
                + Double(tokens.cw1h) * cw1hRate
                + Double(tokens.output) * outRate) / 1000000
        }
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
        var fastMultiplier: Double?

        func unitRates(at timestamp: Double, promptTokens: Int64, speed: String? = nil) -> UnitRates {
            let base = standardRates(at: timestamp, promptTokens: promptTokens)
            guard speed == "fast", let factor = fastMultiplier else { return base }
            return UnitRates(
                inRate: base.inRate * factor, crRate: base.crRate * factor,
                cwRate: base.cwRate * factor, cw1hRate: base.cw1hRate * factor, outRate: base.outRate * factor
            )
        }

        private func standardRates(at timestamp: Double, promptTokens: Int64) -> UnitRates {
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
        asOf: "2026-12-21",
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
                id: "claude-mythos-5.2", provider: "claude", match: ["fable-5-2", "fable-5.2", "mythos-5-2", "mythos-5.2"],
                input: 8.0, cachedInput: 0.2, cacheWrite: 10.0, cacheWrite1h: 16.0, output: 40.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil, fastMultiplier: 2.0
            ),
            Rate(
                id: "claude-mythos-5", provider: "claude", match: ["fable", "mythos"],
                input: 8.0, cachedInput: 0.2, cacheWrite: 10.0, cacheWrite1h: 16.0, output: 40.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "claude-opus-5.6", provider: "claude", match: ["opus-5-6", "opus-5.6"],
                input: 4.0, cachedInput: 0.2, cacheWrite: 5.0, cacheWrite1h: 8.0, output: 20.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil, fastMultiplier: 2.0
            ),
            Rate(
                id: "claude-opus-5.5", provider: "claude", match: ["opus-5-5", "opus-5.5"],
                input: 4.0, cachedInput: 0.2, cacheWrite: 5.0, cacheWrite1h: 8.0, output: 20.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil, fastMultiplier: 2.0
            ),
            Rate(
                id: "claude-opus-5", provider: "claude", match: ["opus-5", "opus 5"],
                input: 5.0, cachedInput: 0.5, cacheWrite: 6.25, cacheWrite1h: 10.0, output: 25.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil, fastMultiplier: 2.0
            ),
            Rate(
                id: "claude-opus-legacy", provider: "claude", match: ["opus"],
                input: 5.0, cachedInput: 0.5, cacheWrite: 6.25, cacheWrite1h: 10.0, output: 25.0,
                longThreshold: 200000, longInput: 10.0, longCachedInput: 1.0, longCacheWrite: 12.5, longCacheWrite1h: 20.0, longOutput: 37.5, promo: nil
            ),
            Rate(
                id: "claude-sonnet-5.6", provider: "claude", match: ["sonnet-5-6", "sonnet-5.6"],
                input: 2.0, cachedInput: 0.1, cacheWrite: 2.5, cacheWrite1h: 4.0, output: 10.0,
                longThreshold: nil, longInput: nil, longCachedInput: nil, longCacheWrite: nil, longOutput: nil, promo: nil
            ),
            Rate(
                id: "claude-sonnet-5.5", provider: "claude", match: ["sonnet-5-5", "sonnet-5.5", "sonnet-5", "sonnet 5"],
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

    static func loadBundled(in bundle: Bundle = .main) -> Self {
        guard let url = bundle.url(forResource: "GeminiPrices", withExtension: "json"),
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
        // 新的次版本不能仅凭系列前缀套用旧单价
        if provider == "claude", let range = lower.range(of: #"\b(opus|sonnet)[- ]([5-9]|[1-9]\d+)\b([.-]\d{1,3}\b)?"#, options: .regularExpression) {
            let version = lower[range].replacingOccurrences(of: " ", with: "-")
            return candidates.first { $0.match.contains(version) }
        }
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

nonisolated struct GeminiValuationEvidence: Codable, Equatable {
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
    var hasFastUsage = false

    var id: String {
        model
    }
}

nonisolated struct GeminiValuationPeriod: Identifiable, Equatable {
    let id: Double
    let start: Date
    let end: Date
    let scheduledEnd: Date
    let usageRange: Range<Date>
    let quotaSample: UsageQuotaPoint?
    var usedPercent: Double? {
        quotaSample?.used
    }

    var valuedThrough: Date? {
        quotaSample.map { Date(timeIntervalSince1970: $0.at) }
    }

    let recordedThrough: Date
    let tokens: GeminiStepTokens
    let dollars: Double
    let projectedDollars: Double?
    let models: [GeminiModelPeriodBreakdown]
    let unreliable: Bool
    let earlyReset: Bool
    let planTitle: String?
    var unknownModels: [String] = []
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

    private enum WindowEvidence {
        case confirmed, provisional, fallback
    }

    private static func advancesTwice(_ window: UsageObservedWindow, after start: Double, through end: Double) -> Bool {
        var peak: Double?
        var firstAdvanceAt: Double?
        let limit = min(end, window.resetsAt)
        for point in window.observations where point.at >= window.resetsAt - 604800 && point.at <= limit {
            if point.at > start, let peak, point.used > peak {
                if let firstAdvanceAt, point.at > firstAdvanceAt {
                    return true
                }
                firstAdvanceAt = point.at
            }
            peak = max(peak ?? point.used, point.used)
        }
        return false
    }

    private static func evidence(for candidate: UsageObservedWindow, earlierWindows: [UsageObservedWindow]) -> WindowEvidence {
        guard !candidate.decreased, !candidate.observations.isEmpty,
              candidate.observations.allSatisfy({ $0.used == candidate.firstUsed }) else { return .confirmed }
        var result = WindowEvidence.confirmed
        for earlier in earlierWindows where !earlier.decreased && earlier.resetsAt + 60 < candidate.resetsAt
            && candidate.resetsAt - earlier.resetsAt < 604800 && earlier.firstAt < candidate.firstAt {
            guard earlier.observations.contains(where: {
                $0.at >= earlier.resetsAt - 604800 && $0.at <= earlier.resetsAt && $0.at < candidate.firstAt
            }) else { continue }
            // 固定回执的重复上报不会重启判断, 单个迟到高值也不足以否定新周期
            if advancesTwice(earlier, after: candidate.firstAt, through: earlier.resetsAt) {
                return .fallback
            }
            // 倒推起点后旧窗口仍在推进, 首次出现的固定读数暂不足以给整段用量定价
            if advancesTwice(earlier, after: candidate.resetsAt - 604800, through: candidate.firstAt.nextDown) {
                result = .provisional
            }
        }
        return result
    }

    private static func sampleWindow(reset: Double, at: Double, used: Double, previousPeak: Double = 0) -> UsageObservedWindow {
        let peak = max(used, previousPeak)
        let dropped = peak - used > geminiJitterTolerance
        let effective = dropped ? used : peak
        return UsageObservedWindow(
            resetsAt: reset,
            firstAt: at,
            firstUsed: effective,
            lastAt: at,
            lastUsed: effective,
            maxUsed: peak,
            decreased: dropped,
            observations: [.init(at: at, used: effective)]
        )
    }

    private static func clippedWindow(
        _ window: UsageObservedWindow,
        to range: Range<Double>,
        sources: [UsageObservedWindow]
    ) -> UsageObservedWindow? {
        // 先截断每个来源再合并, 以免后到的旧回执挤掉边界内同百分比的末次记录
        let clipped = sources.compactMap { source -> UsageObservedWindow? in
            let delta = abs(window.resetsAt - source.resetsAt)
            guard delta <= 2 || (delta <= 60 && UsageAnalyticsValuation.merge([window, source], acrossSources: true).count == 1) else { return nil }
            let points = source.observations.filter { range.contains($0.at) }
            guard !points.isEmpty else { return nil }
            var part = source
            part.resetsAt = window.resetsAt
            part.decreased = source.decreased && points.count == source.observations.count
            part.observations = points
            guard let normalized = UsageAnalyticsValuation.merge([part]).first else { return nil }
            return reconcileGeminiWindow(normalized, asOf: range.upperBound)
        }
        return UsageAnalyticsValuation.merge(clipped, acrossSources: true).first
    }

    static func claudeWeeklyQuota(
        observations: [UsageQuotaObservation], history: [UsageObservedWindow], now: Double
    ) -> UsageQuotaObservation? {
        let week = 604800.0
        var fallback: UsageQuotaObservation?
        var live: [UsageObservedWindow] = []
        for observation in observations where observation.provider == "claude" && observation.isValid && observation.observedAt <= now {
            guard let window = observation.windows.first(where: { $0.name == "7d" }) else { continue }
            let at = window.observedAt ?? observation.observedAt
            guard let reset = window.resetsAt else {
                if now - at < week && at > (fallback?.observedAt ?? 0) {
                    fallback = observation
                }
                continue
            }
            live.append(sampleWindow(reset: reset, at: at, used: window.usedPercent))
        }
        let candidates = (live + history).filter {
            $0.lastAt > 0 && $0.lastAt <= now && $0.resetsAt - $0.lastAt <= week + 60 && (0 ... 100).contains($0.lastUsed)
        }
        // 重绘时间可以比真实采样晚, 同一周只用推进后的读数和它自己的采样时间
        let best = candidates.max { ($0.resetsAt, $0.lastUsed, $0.lastAt) < ($1.resetsAt, $1.lastUsed, $1.lastAt) }
        guard let best, best.resetsAt > now else {
            guard let fallback, fallback.observedAt >= (best?.resetsAt ?? 0) else { return nil }
            return fallback
        }
        let reset = best.resetsAt
        var point = UsageQuotaPoint(at: best.lastAt, used: best.lastUsed)
        if let changed = history.first(where: { $0.resetsAt == reset && $0.decreased }) {
            // 重置卡不改变周截止时间, 复用估值的跨设备清零判定
            let sources = history.filter { $0.resetsAt == reset }
            for source in sources where source.decreased {
                for sample in source.observations where sample.at >= reset - week && sample.at <= now && sample.used <= 100 && sample.used > point.used {
                    point = sample
                }
            }
            let period = PeriodTotals(
                start: reset - week, end: reset, reset: reset, sample: point,
                unreliable: false, provisional: false, recordedThrough: point.at
            )
            let segments = claudeSegments(period, window: changed, sources: sources, live: live, now: now)
            if let sample = segments.last?.sample {
                point = sample
            }
        }
        return UsageQuotaObservation(provider: "claude", observedAt: point.at, windows: [
            .init(name: "7d", usedPercent: point.used, resetsAt: reset)
        ])
    }

    static func claudeClearTime(history: [UsageObservedWindow], weekly: UsageQuotaObservation?) -> Double {
        guard let weekly, let reset = weekly.windows.first(where: { $0.name == "7d" })?.resetsAt else { return 0 }
        return history.filter { $0.resetsAt == reset && $0.decreased }.compactMap { source in
            let points = source.observations.filter { $0.at <= weekly.observedAt }.sorted { $0.at < $1.at }
            return claudeResets(points).last?.upperBound
        }.max() ?? 0
    }

    private static func claudeResets(_ points: [UsageQuotaPoint]) -> [ClosedRange<Double>] {
        var resets: [ClosedRange<Double>] = []
        var peak = UsageQuotaPoint(at: 0, used: 0)
        var i = 0
        while i < points.count {
            let point = points[i]
            i += 1
            if point.used > peak.used {
                peak = point
            }
            guard point.used == 0, peak.used > 0, point.at > peak.at else { continue }
            while i < points.count, points[i].used == 0 {
                i += 1
            }
            let sustained = points[i - 1].at - point.at >= 120
            let advanced = i < points.count && points[i].at > point.at && points[i].used < peak.used
            // 短暂归零后很快恢复原峰值的回执沿用抖动处理
            let recovered = points[i...].prefix { $0.at <= point.at + 120 }.contains { $0.used >= peak.used }
            if sustained || advanced, !recovered {
                resets.append(peak.at ... point.at)
                peak = point
            }
        }
        return resets
    }

    private static func claudeSegments(
        _ period: PeriodTotals, window: UsageObservedWindow, sources: [UsageObservedWindow], live: [UsageObservedWindow], now: Double
    ) -> [PeriodTotals] {
        guard window.decreased else { return [period] }
        let livePoints = live.compactMap { sample in
            abs(sample.resetsAt - window.resetsAt) <= 2 ? sample.observations.last : nil
        }.sorted { ($0.at, $0.used) < ($1.at, $1.used) }
        let samples = sources.compactMap { source -> (points: [UsageQuotaPoint], resets: [ClosedRange<Double>])? in
            let delta = abs(window.resetsAt - source.resetsAt)
            guard delta <= 2 || (delta <= 60 && source.firstAt <= window.lastAt && window.firstAt <= source.lastAt) else { return nil }
            let points = source.observations.filter {
                $0.at >= period.start && $0.at < period.end && $0.at <= now && (0 ... 100).contains($0.used)
            }.sorted { ($0.at, $0.used) < ($1.at, $1.used) }
            guard let last = points.last else { return nil }
            if last.used == 0, !livePoints.isEmpty {
                // 实时回执可以确认归零, 但必须通过下面的旧余额检查才能计入新一段
                let following = livePoints.filter { $0.at > last.at && $0.at <= now && $0.at < period.end }
                return (points, claudeResets(points + following))
            }
            return (points, claudeResets(points))
        }
        // 不同设备看到同一次归零的时间可能不同, 用清零前最后一档首次出现到归零的区间对齐
        var resets: [ClosedRange<Double>] = []
        for reset in samples.flatMap(\.resets).sorted(by: { $0.upperBound < $1.upperBound }) {
            if let previous = resets.last, previous.overlaps(reset) {
                continue
            }
            resets.append(reset)
        }
        guard !resets.isEmpty else { return [period] }

        var result: [PeriodTotals] = []
        let bounds = [period.start] + resets.map(\.upperBound) + [period.end]
        for (index, start) in bounds.dropLast().enumerated() {
            let end = bounds[index + 1]
            let reset = index > 0 ? resets[index - 1] : nil
            var witnesses: [[UsageQuotaPoint]] = []
            var otherSources: [[UsageQuotaPoint]] = []
            for source in samples {
                let ownReset = reset.flatMap { boundary in
                    source.resets.first { $0.overlaps(boundary) && $0.upperBound < end }
                }
                let lower = ownReset?.upperBound ?? start
                let points = source.points.filter { $0.at >= lower && $0.at < end }
                if reset == nil || ownReset != nil {
                    witnesses.append(points)
                } else {
                    otherSources.append(points)
                }
            }
            let anchor = witnesses.compactMap { $0.map(\.used).max() }.max() ?? 0
            // 未见清零的设备可能仍在重绘前一段余额, 从能对齐的新读数或新一轮推进开始采用
            let previousPeak = result.last?.sample?.used ?? 0
            for points in otherSources {
                if let join = points.indices.first(where: { i in
                    points[i].used <= anchor + 1 || (i + 1 < points.count && points[i].used < previousPeak
                        && points[i + 1].at > points[i].at && points[i + 1].used > points[i].used && points[i + 1].used < previousPeak)
                }) {
                    witnesses.append(Array(points[join...]))
                }
            }
            let unreliable = witnesses.contains { points in
                zip(points, points.dropFirst()).contains { $1.used + 1 < $0.used }
            }
            guard var peak = witnesses.compactMap({ $0.max { ($0.used, $0.at) < ($1.used, $1.at) } })
                .max(by: { ($0.used, $0.at) < ($1.used, $1.at) }) else { return [period] }
            let closed = index < resets.count
            for latest in livePoints where !closed && latest.at >= peak.at && latest.at <= now && latest.at < end && latest.used >= peak.used {
                let oldBalance = samples.contains { $0.points.last(where: { $0.at < start })?.used == latest.used }
                if !oldBalance || latest.used <= peak.used + 1 {
                    peak = latest
                }
            }
            let sample = closed ? UsageQuotaPoint(at: end, used: peak.used) : peak
            result.append(PeriodTotals(
                start: start, end: end, reset: period.reset, sample: sample, unreliable: unreliable,
                provisional: false, displayRange: period.start ..< period.end, recordedThrough: sample.at
            ))
        }
        return result
    }

    private static func periodTotals(
        _ rawWindows: [UsageObservedWindow], originals: [UsageObservedWindow], isGemini: Bool, live: UsageObservedWindow?, now: Double
    ) -> [PeriodTotals] {
        let merged = UsageAnalyticsValuation.settledWindows(rawWindows, acrossSources: true)
        var windows: [UsageObservedWindow] = []
        var confirmed: [UsageObservedWindow] = []
        var provisional: Set<Double> = []
        for window in merged {
            switch isGemini ? evidence(for: window, earlierWindows: confirmed) : .confirmed {
            case .fallback: continue
            case .provisional: provisional.insert(window.resetsAt)
            case .confirmed: confirmed.append(window)
            }
            windows.append(window)
        }
        var coveredThrough = -Double.infinity
        var nextConfirmed = confirmed.startIndex
        return windows.flatMap { window -> [PeriodTotals] in
            let pending = provisional.contains(window.resetsAt)
            if !pending {
                nextConfirmed += 1
            }
            let nominalStart = window.resetsAt - 604800
            let start = pending ? max(nominalStart, coveredThrough) : nominalStart
            let nextStart = confirmed.indices.contains(nextConfirmed) ? confirmed[nextConfirmed].resetsAt - 604800 : window.resetsAt
            let end = min(nextStart, window.resetsAt)
            guard start < now, start < end else { return [] }
            // 只有可信窗口能提前结束上一期, 未确认窗口只接收已知周期以外的实录
            coveredThrough = end
            let early = isGemini && end < window.resetsAt
            let sampleWindow: UsageObservedWindow? = if pending {
                nil
            } else if early {
                clippedWindow(window, to: start ..< end, sources: originals)
            } else {
                window
            }
            let sample = sampleWindow.flatMap { source -> UsageQuotaPoint? in
                let limit = min(end, now)
                if isGemini && source.lastAt < start {
                    return nil
                }
                let through = source.lastAt >= start ? min(limit, source.lastAt) : limit
                return UsageQuotaPoint(at: through, used: early ? source.lastUsed : max(source.lastUsed, source.maxUsed))
            }
            let period = PeriodTotals(
                start: start,
                end: end,
                reset: window.resetsAt,
                sample: sample,
                unreliable: sampleWindow?.decreased ?? false,
                provisional: pending,
                recordedThrough: sample?.at ?? start
            )
            return isGemini ? [period] : claudeSegments(period, window: window, sources: originals, live: live.map { [$0] } ?? [], now: now)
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
        var originals = selected.flatMap(\.windows)
        var rawWindows = originals
        if isGemini {
            rawWindows = rawWindows.compactMap { reconcileGeminiWindow($0, asOf: nowTs) }
        } else {
            rawWindows = rawWindows.compactMap { source in
                guard source.lastAt > nowTs else { return source }
                var clipped = source
                clipped.observations.removeAll { $0.at > nowTs }
                clipped.decreased = false
                return clipped.observations.isEmpty ? nil : UsageAnalyticsValuation.merge([clipped]).first
            }
        }
        var live: UsageObservedWindow?
        if let obs = liveWeeklyObservation,
           obs.provider == provider, obs.observedAt <= nowTs,
           !isGemini || obs.accountKey == account,
           let win = obs.windows.first(where: { $0.name == "7d" }),
           let reset = win.resetsAt,
           reset > obs.observedAt - 60 {
            let matchingPeak = isGemini
                ? rawWindows.filter { abs($0.resetsAt - reset) <= 2 }.map(\.maxUsed).max() ?? 0
                : 0
            let raw = sampleWindow(reset: reset, at: obs.observedAt, used: win.usedPercent)
            live = raw
            originals.append(raw)
            rawWindows.append(matchingPeak <= win.usedPercent ? raw : sampleWindow(reset: reset, at: obs.observedAt, used: win.usedPercent, previousPeak: matchingPeak))
        }
        var periods = periodTotals(rawWindows, originals: originals, isGemini: isGemini, live: live, now: nowTs)
        guard let firstStart = periods.first?.start else { return [] }
        var rates: [String: (rate: GeminiPriceBook.Rate, unknown: Bool)] = [:]
        func accumulate(_ record: GeminiStepUsageRecord) {
            guard record.tokens.input > 0 || record.tokens.cached > 0 || record.tokens.cw > 0 || record.tokens.output > 0 else { return }
            guard record.at <= nowTs, let index = periods.lastIndex(where: { $0.start <= record.at }),
                  record.at < periods[index].end,
                  isGemini || periods[index].displayRange != nil || record.at <= (periods[index].sample?.at ?? -.infinity) else { return }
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
                if Task.isCancelled {
                    return []
                }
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
            if Task.isCancelled {
                return []
            }
            accumulate(item)
        }
        let plan = selected.compactMap(\.planTier).first { !$0.isEmpty }
        // Gemini 的窗口身份是原定截止时间, Claude 在同一周内按每份额度的实际起点区分
        return periods.reversed().compactMap { $0.result(plan: plan, id: isGemini ? $0.reset : $0.start) }
    }

    private struct PeriodTotals {
        let start: Double
        let end: Double
        let reset: Double
        let sample: UsageQuotaPoint?
        let unreliable: Bool
        let provisional: Bool
        var displayRange: Range<Double>?
        var recordedThrough: Double
        var tokens = GeminiStepTokens.zero
        var dollars = 0.0
        var sampledDollars = 0.0
        var models: [String: GeminiModelPeriodBreakdown] = [:]
        var unknownModels: Set<String> = []

        mutating func add(_ record: GeminiStepUsageRecord, rate: GeminiPriceBook.Rate, unknownModel: Bool) {
            let unit = rate.unitRates(at: record.at, promptTokens: record.tokens.promptTotal, speed: record.speed)
            let cost = unit.dollars(for: record.tokens)
            tokens += record.tokens
            dollars += cost
            // 额度采样之后的请求已发生, 新的同周期百分比返回后才进入外推分子
            if let sample, record.at <= sample.at {
                sampledDollars += cost
            } else {
                recordedThrough = max(recordedThrough, record.at)
            }
            var model = models[record.model] ?? GeminiModelPeriodBreakdown(model: record.model, tokens: .zero, dollars: 0)
            model.tokens += record.tokens
            model.dollars += cost
            if record.speed == "fast", rate.fastMultiplier != nil {
                model.hasFastUsage = true
            }
            models[record.model] = model
            if unknownModel {
                unknownModels.insert(record.model)
            }
        }

        func result(plan: String?, id: Double) -> GeminiValuationPeriod? {
            guard !provisional || !models.isEmpty else { return nil }
            let projected = sample.flatMap { point in
                !unreliable && point.used >= 1 && sampledDollars >= 0.03 ? sampledDollars * 100 / point.used : nil
            }
            let range = displayRange ?? start ..< end
            return GeminiValuationPeriod(
                id: id,
                start: Date(timeIntervalSince1970: range.lowerBound), end: Date(timeIntervalSince1970: range.upperBound), scheduledEnd: Date(timeIntervalSince1970: reset),
                usageRange: Date(timeIntervalSince1970: start) ..< Date(timeIntervalSince1970: end),
                quotaSample: sample, recordedThrough: Date(timeIntervalSince1970: recordedThrough), tokens: tokens, dollars: dollars,
                projectedDollars: projected, models: models.values.sorted { $0.dollars > $1.dollars }, unreliable: unreliable,
                earlyReset: end < range.upperBound || (!provisional && end < reset - 2), planTitle: plan,
                unknownModels: unknownModels.sorted()
            )
        }
    }
}
