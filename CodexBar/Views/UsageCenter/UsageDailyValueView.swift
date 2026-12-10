import SwiftUI

struct UsageDailyValueView: View {
    let filter: UsageFilter
    let revision: Int
    let load: (UsageFilter) async throws -> [UsageValueDay]

    @State private var loadedFilter: UsageFilter?
    @State private var days: [UsageValueDay] = []
    @State private var models: [String] = []
    @State private var selectedModel = ""
    @State private var report = DailyValueReport(days: [], model: "")
    @State private var expandedDays = Set<String>()
    @State private var error: String?
    @Environment(\.colorScheme) private var colorScheme

    private struct Query: Equatable {
        let filter: UsageFilter
        let revision: Int
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                if loadedFilter == filter {
                    if days.isEmpty {
                        ContentUnavailableView("所选范围内暂无用量", systemImage: "calendar")
                            .frame(maxWidth: .infinity, minHeight: 220)
                    } else {
                        summaryCard
                        HStack {
                            Text("按日明细").font(.headline)
                                .help("色条按每日已定价金额上限缩放, 颜色表示登录方式")
                            Spacer()
                            Picker("模型", selection: $selectedModel) {
                                Text("全部模型").tag("")
                                ForEach(models, id: \.self) { model in
                                    Text(model).tag(model)
                                }
                            }
                            .controlSize(.small)
                            .frame(maxWidth: 260)
                        }
                        .padding(.top, 5)
                        ForEach(report.days) { day in
                            dayCard(day)
                        }
                    }
                } else if error == nil {
                    ProgressView("正在计算每日价值…")
                        .frame(maxWidth: .infinity, minHeight: 220)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 18)
        }
        .onChange(of: selectedModel) {
            report = DailyValueReport(days: days, model: selectedModel)
        }
        .task(id: Query(filter: filter, revision: revision)) {
            error = nil
            do {
                let result = try await load(filter)
                try Task.checkCancellation()
                let available = Set(result.flatMap { $0.rows.map(\.model) })
                let selection = available.contains(selectedModel) ? selectedModel : ""
                if loadedFilter != filter {
                    expandedDays = Set(result.prefix(1).map(\.day))
                }
                selectedModel = selection
                models = available.sorted()
                days = result
                report = DailyValueReport(days: result, model: selection)
                loadedFilter = filter
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    private var summaryCard: some View {
        let total = report.total
        return VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("已定价用量估值 · USD", systemImage: "dollarsign.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(total.amount)
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    Text("\(report.days.count) 个用量日").font(.subheadline.weight(.medium))
                    Text(total.tokenText).font(.caption).foregroundStyle(.secondary)
                    if total.unpriced > 0 {
                        Text("其中 \(total.unpriced.formatted(.number.notation(.compactName))) Token 未定价")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack(spacing: 20) {
                ForEach(report.methods, id: \.self) { method in
                    HStack(spacing: 6) {
                        Circle().fill(color(for: method)).frame(width: 7, height: 7)
                        Text(method.title).foregroundStyle(.secondary)
                        Text(report.byMethod[method]?.amount ?? "未定价").fontWeight(.semibold)
                    }
                }
            }
            .font(.caption)
            .monospacedDigit()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(LinearGradient(
                    colors: [Color.teal.opacity(colorScheme == .dark ? 0.14 : 0.09), .clear],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
        }
        .usageCenterCard()
        .help("按标准 API 价格折算, 实际扣款以服务商账单为准. 缺少长上下文或缓存时长证据时显示区间")
    }

    private func dayCard(_ day: DailyValueReport.Day) -> some View {
        let expanded = expandedDays.contains(day.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if expanded {
                    expandedDays.remove(day.id)
                } else {
                    expandedDays.insert(day.id)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 12)
                    Text(day.id).font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    if report.peak > 0 {
                        GeometryReader { geometry in
                            HStack(spacing: 0) {
                                ForEach(report.methods, id: \.self) { method in
                                    Rectangle()
                                        .fill(color(for: method))
                                        .frame(width: geometry.size.width * (day.upperBounds[method] ?? 0) / report.peak)
                                }
                            }
                        }
                        .frame(maxWidth: 100)
                        .frame(height: 5)
                        .background(.primary.opacity(0.055))
                        .clipShape(Capsule())
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                    }
                    Spacer()
                    Text(day.total.tokenText).font(.caption).foregroundStyle(.secondary)
                    if day.total.unpriced > 0, day.total.priced {
                        Text("部分已定价").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(day.total.amount)
                        .font(.system(.body, design: .rounded).weight(.semibold))
                        .monospacedDigit()
                }
                .padding(.horizontal, 15)
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                Divider().padding(.horizontal, 15)
                detailRows(day.rows)
            }
        }
        .usageCenterCard()
    }

    private func detailRows(_ rows: [UsageValueRow]) -> some View {
        VStack(spacing: 8) {
            HStack {
                Text("模型").frame(maxWidth: .infinity, alignment: .leading)
                Text("登录方式").frame(width: 75, alignment: .leading)
                Text("Token").frame(width: 100, alignment: .trailing)
                Text("API 等值 (USD)").frame(width: 164, alignment: .trailing)
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(rows) { row in
                let method = UsageAuthentication(rawValue: row.auth) ?? .unknown
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.model).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(UsageMenuScope(rawValue: row.provider)?.title ?? row.provider)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        Circle().fill(color(for: method)).frame(width: 6, height: 6)
                        Text(method.title)
                    }
                    .frame(width: 75, alignment: .leading)
                    Text(row.tokens.formatted()).frame(width: 100, alignment: .trailing)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(ValueSubtotal.format(row.dollars))
                        if row.dollars != nil, row.unpricedTokens > 0 {
                            Text("另有 \(row.unpricedTokens.formatted()) Token 未定价")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 164, alignment: .trailing)
                }
                .font(.caption).monospacedDigit()
                .accessibilityElement(children: .combine)
            }
        }
        .padding(15)
    }

    private func color(for method: UsageAuthentication) -> Color {
        switch method {
        case .oauth: .indigo
        case .api: .teal
        case .unknown: .secondary
        }
    }
}

private struct DailyValueReport {
    struct Day: Identifiable {
        let id: String
        let rows: [UsageValueRow]
        let total: ValueSubtotal
        let upperBounds: [UsageAuthentication: Double]
    }

    var days: [Day] = []
    var total = ValueSubtotal()
    var byMethod: [UsageAuthentication: ValueSubtotal] = [:]
    var peak = 0.0
    var methods: [UsageAuthentication] {
        [.oauth, .api, .unknown].filter { byMethod[$0] != nil }
    }

    init(days: [UsageValueDay], model: String) {
        for day in days {
            let rows = model.isEmpty ? day.rows : day.rows.filter { $0.model == model }
            guard !rows.isEmpty else { continue }
            var daily = ValueSubtotal()
            var upperBounds: [UsageAuthentication: Double] = [:]
            for row in rows {
                daily.add(row)
                total.add(row)
                let auth = UsageAuthentication(rawValue: row.auth) ?? .unknown
                byMethod[auth, default: ValueSubtotal()].add(row)
                upperBounds[auth, default: 0] += row.dollars?.upperBound ?? 0
            }
            peak = max(peak, daily.high)
            self.days.append(Day(id: day.day, rows: rows, total: daily, upperBounds: upperBounds))
        }
    }
}

private struct ValueSubtotal {
    var tokens: Int64 = 0
    var unpriced: Int64 = 0
    var priced = false
    var low = 0.0
    var high = 0.0
    var tokenText: String {
        tokens.formatted(.number.notation(.compactName)) + " Token"
    }

    var amount: String {
        Self.format(priced ? low ... high : nil)
    }

    mutating func add(_ row: UsageValueRow) {
        tokens += row.tokens
        unpriced += row.unpricedTokens
        if let dollars = row.dollars {
            priced = true
            low += dollars.lowerBound
            high += dollars.upperBound
        }
    }

    static func format(_ range: ClosedRange<Double>?) -> String {
        guard let range else { return "未定价" }
        let style = FloatingPointFormatStyle<Double>.Currency(code: "USD").precision(.fractionLength(2))
        func amount(_ value: Double) -> String {
            value > 0 && value < 0.01 ? "<" + 0.01.formatted(style) : value.formatted(style)
        }
        let low = amount(range.lowerBound)
        let high = amount(range.upperBound)
        return low == high ? low : low + " – " + high
    }
}
