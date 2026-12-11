import Foundation

nonisolated struct UsageValueDay: Identifiable, Equatable {
    let day: String
    let rows: [UsageValueRow]
    var id: String {
        day
    }
}

nonisolated struct UsageValueRow: Identifiable, Equatable {
    let provider: String
    let model: String
    let auth: String
    var tokens: Int64 = 0
    var unpricedTokens: Int64 = 0
    var requests = 0
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var cacheReadTokens: Int64 = 0
    var cacheWriteTokens: Int64 = 0
    var dollars: ClosedRange<Double>?
    var id: String {
        provider + ":" + auth + ":" + model
    }

    fileprivate mutating func add(
        tokens count: Int64,
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheWrite: Int64,
        dollars amount: ClosedRange<Double>?
    ) {
        tokens += count
        requests += 1
        inputTokens += input
        outputTokens += output
        cacheReadTokens += cacheRead
        cacheWriteTokens += cacheWrite
        guard let amount else {
            unpricedTokens += count
            return
        }
        let previous = dollars ?? 0 ... 0
        dollars = (previous.lowerBound + amount.lowerBound) ... (previous.upperBound + amount.upperBound)
    }
}

nonisolated struct UsageDailyPrices {
    let codex: UsagePriceBook?
    let other: GeminiPriceBook

    init(bundle: Bundle) {
        codex = bundle.url(forResource: "UsagePrices", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(UsagePriceBook.self, from: $0) }
        other = .loadBundled(in: bundle)
    }
}

nonisolated struct UsageDailyValuation {
    let prices: UsageDailyPrices
    private var byDay: [String: [String: UsageValueRow]] = [:]
    private var rates: [String: Rate] = [:]

    init(prices: UsageDailyPrices) {
        self.prices = prices
    }

    var days: [UsageValueDay] {
        byDay.map { day, groups in
            let rows = groups.values.sorted {
                let left = $0.dollars?.upperBound ?? -1
                let right = $1.dollars?.upperBound ?? -1
                return left != right ? left > right : $0.id < $1.id
            }
            return UsageValueDay(day: day, rows: rows)
        }.sorted { $0.day > $1.day }
    }

    mutating func add(
        day: String,
        provider: String,
        model: String,
        auth: String,
        at: Double,
        tokens: GeminiStepTokens,
        requestInputTokens: Int64? = nil
    ) {
        let key = provider + ":" + model
        if rates[key] == nil {
            if provider == "codex" {
                rates[key] = prices.codex?.rate(for: model).map(Rate.codex) ?? .unpriced
            } else {
                rates[key] = prices.other.knownRate(for: model, provider: provider).map(Rate.other) ?? .unpriced
            }
        }
        let row = UsageValueRow(provider: provider, model: model, auth: auth)
        let amount = rates[key]?.dollars(at: at, tokens: tokens, requestInputTokens: requestInputTokens)
        let isCodex = provider == "codex"
        let count = tokens.input + tokens.output + (isCodex ? 0 : tokens.cached + tokens.cw)
        let uncachedInput = isCodex ? max(0, tokens.input - tokens.cached - tokens.cw) : tokens.input
        let cacheRead = isCodex ? min(tokens.cached, tokens.input) : tokens.cached
        let cacheWrite = isCodex ? min(tokens.cw, max(0, tokens.input - cacheRead)) : tokens.cw
        byDay[day, default: [:]][row.id, default: row].add(
            tokens: count,
            input: uncachedInput,
            output: tokens.output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            dollars: amount
        )
    }

    private enum Rate {
        case codex(UsagePriceBook.Rate)
        case other(GeminiPriceBook.Rate)
        case unpriced

        func dollars(at: Double, tokens: GeminiStepTokens, requestInputTokens: Int64?) -> ClosedRange<Double>? {
            switch self {
            case let .codex(rate):
                Self.codexDollars(rate: rate, at: at, tokens: tokens, requestInputTokens: requestInputTokens)
            case let .other(rate):
                Self.providerDollars(rate: rate, at: at, tokens: tokens)
            case .unpriced:
                nil
            }
        }

        private static func codexDollars(
            rate: UsagePriceBook.Rate,
            at: Double,
            tokens: GeminiStepTokens,
            requestInputTokens: Int64?
        ) -> ClosedRange<Double>? {
            // Codex 的缓存已计入 input. 携带单次请求输入证据时可按长上下文精确计价
            guard tokens.cached + tokens.cw <= tokens.input else { return nil }
            let record = UsageTokenRecord(
                id: "", at: at, model: rate.model, speed: "standard",
                tokens: .init(input: tokens.input - tokens.cached - tokens.cw, cached: tokens.cached, output: tokens.output),
                requestInputTokens: requestInputTokens == tokens.input ? tokens.input : nil
            )
            guard tokens.cw > 0 else { return rate.apiCost(for: record, plan: nil) }
            // 写入凭证没有缓存时长. 长上下文价格表缺少独立写入价格
            guard let write = rate.cacheWrite, rate.longThreshold.map({ tokens.input <= $0 }) ?? true else { return nil }
            let base = rate.shortContext.dollars(for: record.tokens)
            let written = Double(tokens.cw) / 1000000
            let extended = rate.cacheWrite12h ?? write
            return (base + written * min(write, extended)) ... (base + written * max(write, extended))
        }

        private static func providerDollars(rate: GeminiPriceBook.Rate, at: Double, tokens: GeminiStepTokens) -> ClosedRange<Double> {
            let unit = rate.unitRates(at: at, promptTokens: tokens.promptTotal)
            let amount = unit.dollars(for: tokens)
            // 旧账本没有单独保存零与缺失的 1h 写入量, 两者按已知费率给出边界
            let unknownDuration = tokens.cacheWrite1h == nil ? tokens.cw : 0
            let alternate = amount + Double(unknownDuration) * (unit.cw1hRate - unit.cwRate) / 1000000
            return min(amount, alternate) ... max(amount, alternate)
        }
    }
}
