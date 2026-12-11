import Charts
import SwiftUI

// MARK: - 每日价值聚合报表模型

struct DailyValueSubtotal: Equatable {
    var tokens: Int64 = 0
    var unpriced: Int64 = 0
    var requests = 0
    var inputTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var cacheReadTokens: Int64 = 0
    var cacheWriteTokens: Int64 = 0
    var priced = false
    var low = 0.0
    var high = 0.0

    var midpoint: Double {
        priced ? (low + high) / 2.0 : 0
    }

    var hasRange: Bool {
        priced && (high - low) >= 0.01
    }

    var range: ClosedRange<Double>? {
        priced ? low ... high : nil
    }

    var tokenText: String {
        tokens.formatted(.number.notation(.compactName)) + " Token"
    }

    var compactTokens: String {
        tokens.formatted(.number.notation(.compactName))
    }

    var cacheHitRatio: Double? {
        let promptTotal = inputTokens + cacheReadTokens + cacheWriteTokens
        guard promptTotal > 0 else { return nil }
        return Double(cacheReadTokens) / Double(promptTotal)
    }

    var costPerMillionRange: ClosedRange<Double>? {
        let pricedTokens = max(0, tokens - unpriced)
        guard priced, pricedTokens > 0 else { return nil }
        let millions = Double(pricedTokens) / 1000000.0
        return (low / millions) ... (high / millions)
    }

    var amount: String {
        Self.format(range)
    }

    var compactAmount: String {
        Self.formatCompact(range)
    }

    mutating func add(_ row: UsageValueRow) {
        tokens += row.tokens
        unpriced += row.unpricedTokens
        requests += row.requests
        inputTokens += row.inputTokens
        outputTokens += row.outputTokens
        cacheReadTokens += row.cacheReadTokens
        cacheWriteTokens += row.cacheWriteTokens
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

    static func formatCompact(_ range: ClosedRange<Double>?) -> String {
        guard let range else { return "未定价" }
        func compact(_ value: Double) -> String {
            if value >= 10000 {
                return "$" + (value / 1000).formatted(.number.precision(.fractionLength(1))) + "K"
            }
            if value >= 1000 {
                return "$" + value.formatted(.number.precision(.fractionLength(0)))
            }
            if value > 0, value < 0.01 {
                return "<$0.01"
            }
            return value.formatted(.currency(code: "USD").precision(.fractionLength(2)))
        }
        let low = compact(range.lowerBound)
        let high = compact(range.upperBound)
        return low == high ? low : low + " – " + high
    }

    static func formatSingle(_ value: Double) -> String {
        if value >= 10000 {
            return "$" + (value / 1000).formatted(.number.precision(.fractionLength(1))) + "K"
        }
        if value >= 1000 {
            return "$" + value.formatted(.number.precision(.fractionLength(0)))
        }
        if value > 0, value < 0.01 {
            return "<$0.01"
        }
        return value.formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }
}

enum DailyValueChartStyle: String, CaseIterable, Hashable {
    case stackedBar = "堆叠柱状"
    case cumulative = "累计曲线"
}

enum DailyValueColorDimension: String, CaseIterable, Hashable {
    case provider = "按渠道"
    case model = "按模型"
    case auth = "按凭据"
}

enum DailyValueDonutMode: String, CaseIterable, Hashable {
    case model = "按模型"
    case provider = "按渠道"
}

struct DailyValueReport: Equatable {
    struct Day: Identifiable, Equatable {
        let id: String
        let date: Date?
        let weekday: String
        let rows: [UsageValueRow]
        let total: DailyValueSubtotal
        let byProviderMidpoint: [String: Double]
        let byAuthMidpoint: [UsageAuthentication: Double]
        let byModelMidpoint: [String: Double]
    }

    struct CumulativePoint: Identifiable, Equatable {
        let id: String
        let date: Date
        let cumLow: Double
        let cumHigh: Double
        let cumMid: Double
        let day: Day
    }

    struct BreakdownSlice: Identifiable, Equatable {
        let id: String
        let title: String
        let provider: String?
        let total: DailyValueSubtotal
        let colorIndex: Int
        let share: Double
    }

    var days: [Day] = []
    var chronologicalDays: [Day] = []
    var cumulativePoints: [CumulativePoint] = []
    var total = DailyValueSubtotal()
    var byMethod: [UsageAuthentication: DailyValueSubtotal] = [:]
    var byProvider: [String: DailyValueSubtotal] = [:]
    var modelSlices: [BreakdownSlice] = []
    var providerSlices: [BreakdownSlice] = []
    var topModelNames: [String] = []
    var modelColorIndex: [String: Int] = [:]
    var peakDay: Day?
    var peakMidpoint = 0.0

    var methods: [UsageAuthentication] {
        [.oauth, .api, .unknown].filter { byMethod[$0] != nil }
    }

    var averageDailyRange: ClosedRange<Double>? {
        guard total.priced, !days.isEmpty else { return nil }
        let count = Double(days.count)
        return (total.low / count) ... (total.high / count)
    }

    struct DominantAuthSummary: Equatable {
        let method: UsageAuthentication
        let share: Double
        let subtotal: DailyValueSubtotal
    }

    var dominantAuth: DominantAuthSummary? {
        let pricedTotal = methods.reduce(0.0) { $0 + (byMethod[$1]?.midpoint ?? 0) }
        let tokenTotal = max(Int64(1), total.tokens)
        return methods.compactMap { method -> DominantAuthSummary? in
            guard let sub = byMethod[method] else { return nil }
            let share = pricedTotal > 0 ? sub.midpoint / pricedTotal : Double(sub.tokens) / Double(tokenTotal)
            return DominantAuthSummary(method: method, share: share, subtotal: sub)
        }.max { $0.share < $1.share }
    }

    init(days rawDays: [UsageValueDay], model: String) {
        var modelTotals: [String: (provider: String, subtotal: DailyValueSubtotal)] = [:]
        var builtDays: [Day] = []

        for day in rawDays {
            let rows = model.isEmpty ? day.rows : day.rows.filter { $0.model == model }
            guard !rows.isEmpty else { continue }
            let item = buildDay(day: day.day, rows: rows, modelTotals: &modelTotals)
            if item.total.midpoint >= peakMidpoint {
                peakMidpoint = item.total.midpoint
                peakDay = item
            }
            builtDays.append(item)
        }

        days = builtDays
        chronologicalDays = builtDays.sorted { $0.id < $1.id }
        cumulativePoints = Self.buildCumulativePoints(from: chronologicalDays)
        populateSlices(modelTotals: modelTotals)
    }

    private mutating func buildDay(
        day: String,
        rows: [UsageValueRow],
        modelTotals: inout [String: (provider: String, subtotal: DailyValueSubtotal)]
    ) -> Day {
        var daily = DailyValueSubtotal()
        var provMid: [String: Double] = [:]
        var authMid: [UsageAuthentication: Double] = [:]
        var modMid: [String: Double] = [:]

        for row in rows {
            daily.add(row)
            total.add(row)
            let auth = UsageAuthentication(rawValue: row.auth) ?? .unknown
            byMethod[auth, default: DailyValueSubtotal()].add(row)
            byProvider[row.provider, default: DailyValueSubtotal()].add(row)
            var entry = modelTotals[row.model] ?? (provider: row.provider, subtotal: DailyValueSubtotal())
            entry.subtotal.add(row)
            modelTotals[row.model] = entry

            let mid = row.dollars.map { ($0.lowerBound + $0.upperBound) / 2.0 } ?? 0
            if mid > 0 {
                provMid[row.provider, default: 0] += mid
                authMid[auth, default: 0] += mid
                modMid[row.model, default: 0] += mid
            }
        }

        let date = CodexDateFormat.dayDate(from: day)
        return Day(
            id: day,
            date: date,
            weekday: date.map(Self.weekdayTitle) ?? "",
            rows: rows,
            total: daily,
            byProviderMidpoint: provMid,
            byAuthMidpoint: authMid,
            byModelMidpoint: modMid
        )
    }

    private static func buildCumulativePoints(from chronological: [Day]) -> [CumulativePoint] {
        var runLow = 0.0
        var runHigh = 0.0
        return chronological.compactMap { day in
            guard let date = day.date else { return nil }
            runLow += day.total.low
            runHigh += day.total.high
            return CumulativePoint(
                id: day.id,
                date: date,
                cumLow: runLow,
                cumHigh: runHigh,
                cumMid: (runLow + runHigh) / 2.0,
                day: day
            )
        }
    }

    private mutating func populateSlices(modelTotals: [String: (provider: String, subtotal: DailyValueSubtotal)]) {
        let sortedModels = modelTotals.sorted { lhs, rhs in
            if lhs.value.subtotal.midpoint != rhs.value.subtotal.midpoint {
                return lhs.value.subtotal.midpoint > rhs.value.subtotal.midpoint
            }
            return lhs.value.subtotal.tokens > rhs.value.subtotal.tokens
        }
        let totalMid = max(total.midpoint, 0.000001)
        topModelNames = Array(sortedModels.prefix(6).map(\.key))
        for (idx, name) in topModelNames.enumerated() {
            modelColorIndex[name] = idx
        }
        modelSlices = sortedModels.enumerated().map { idx, pair in
            BreakdownSlice(
                id: pair.key,
                title: pair.key,
                provider: pair.value.provider,
                total: pair.value.subtotal,
                colorIndex: idx < 6 ? idx : 7,
                share: total.midpoint > 0 ? pair.value.subtotal.midpoint / totalMid : Double(pair.value.subtotal.tokens) / Double(max(Int64(1), total.tokens))
            )
        }

        let providerOrder = ["codex", "claude", "gemini"]
        let allProviders = providerOrder.filter { byProvider[$0] != nil }
            + byProvider.keys.filter { !providerOrder.contains($0) }.sorted()
        providerSlices = allProviders.compactMap { prov -> BreakdownSlice? in
            guard let sub = byProvider[prov] else { return nil }
            return BreakdownSlice(
                id: prov,
                title: Self.providerTitle(prov),
                provider: prov,
                total: sub,
                colorIndex: 0,
                share: total.midpoint > 0 ? sub.midpoint / totalMid : Double(sub.tokens) / Double(max(Int64(1), total.tokens))
            )
        }.sorted { $0.total.midpoint > $1.total.midpoint }
    }

    func colorForModel(_ model: String) -> Color {
        if let idx = modelColorIndex[model] {
            return ControlCenterPalette.seriesColor(at: idx)
        }
        return ControlCenterPalette.seriesPalette.last ?? .secondary
    }

    static func providerTitle(_ provider: String) -> String {
        switch provider.lowercased() {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "gemini": "Gemini (agy)"
        default: provider
        }
    }

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE"
        return formatter
    }()

    private static func weekdayTitle(for date: Date) -> String {
        weekdayFormatter.string(from: date)
    }
}

// MARK: - 每日价值主趋势图 (堆叠柱状 / 累计区间曲线)

struct UsageDailyValueTrendCard: View {
    let report: DailyValueReport
    @State private var chartStyle = DailyValueChartStyle.stackedBar
    @State private var dimension = DailyValueColorDimension.provider
    @State private var hoveredDayID: String?
    @State private var pinnedDayID: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlCenterScrollState) private var scrollState

    private struct StackedBarItem: Identifiable {
        let id: String
        let dayID: String
        let date: Date
        let series: String
        let color: Color
        let value: Double
    }

    private struct LegendEntry: Identifiable {
        let id: String
        let title: String
        let color: Color
        let amountText: String
        let shareText: String
    }

    private var daysByID: [String: DailyValueReport.Day] {
        Dictionary(uniqueKeysWithValues: report.chronologicalDays.map { ($0.id, $0) })
    }

    private var activeDay: DailyValueReport.Day? {
        (hoveredDayID ?? pinnedDayID).flatMap { daysByID[$0] }
    }

    private var styleOptions: [ControlCenterPillOption<DailyValueChartStyle>] {
        DailyValueChartStyle.allCases.map { ControlCenterPillOption(value: $0, title: $0.rawValue) }
    }

    private var dimensionOptions: [ControlCenterPillOption<DailyValueColorDimension>] {
        DailyValueColorDimension.allCases.map { ControlCenterPillOption(value: $0, title: $0.rawValue) }
    }

    var body: some View {
        let currentDay = activeDay
        VStack(alignment: .leading, spacing: 14) {
            headerSection(activeDay: currentDay)
            if report.chronologicalDays.isEmpty {
                ContentUnavailableView("暂无可绘制的估值数据", systemImage: "chart.xyaxis.line")
                    .frame(height: 220)
            } else if chartStyle == .stackedBar {
                stackedBarChart(activeDay: currentDay)
                inspectionStrip(activeDay: currentDay)
                legendStrip(entries: stackedLegendEntries)
            } else {
                cumulativeChart(activeDay: currentDay)
                inspectionStrip(activeDay: currentDay)
                cumulativeLegendStrip
            }
        }
        .padding(18)
        .usageCenterCard()
    }

    private func headerSection(activeDay: DailyValueReport.Day?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: chartStyle == .stackedBar ? "chart.bar.xaxis" : "chart.xyaxis.line")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x3B82F6))
                    .frame(width: 28, height: 28)
                    .background(Color(hex: 0x3B82F6).opacity(0.13), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(chartStyle == .stackedBar ? "每日折合价值趋势" : "累计折合价值曲线")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                    headerStatusLine(activeDay: activeDay)
                }
            }
            Spacer(minLength: 8)
            if chartStyle == .stackedBar {
                ControlCenterPillPicker(options: dimensionOptions, selection: $dimension)
            }
            ControlCenterPillPicker(options: styleOptions, selection: $chartStyle)
        }
    }

    private func headerStatusLine(activeDay: DailyValueReport.Day?) -> some View {
        Group {
            if let day = activeDay {
                HStack(spacing: 6) {
                    Text(day.id)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(hex: 0x3B82F6))
                    Text(day.total.amount)
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                    Text("· \(day.total.compactTokens) Token · \(day.total.requests.formatted()) 次请求")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .monospacedDigit()
            } else {
                Text(chartStyle == .stackedBar
                    ? "悬停柱体查看单日明细, 点击固定 · 存在区间时柱高按中值绘制"
                    : "实线为累计中值趋势 · 浅色带呈现完整低–高估值区间")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .frame(height: 16, alignment: .leading)
    }

    private func stackedBarChart(activeDay: DailyValueReport.Day?) -> some View {
        let items = buildStackedBarItems()
        let dayCount = max(1, report.chronologicalDays.count)
        return Chart(items) { item in
            let isDimmed = activeDay != nil && item.dayID != activeDay?.id
            BarMark(
                x: .value("日期", item.date, unit: .day),
                y: .value("金额", item.value)
            )
            .foregroundStyle(item.color.opacity(isDimmed ? 0.34 : 0.92))
            .cornerRadius(dayCount <= 14 ? 4 : 2.5)

            if let activeDay, let activeDate = activeDay.date, item.dayID == activeDay.id {
                RuleMark(x: .value("日期", activeDate, unit: .day))
                    .foregroundStyle(Color.primary.opacity(0.22))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: max(1, dayCount / 7))) {
                AxisValueLabel(format: .dateTime.month(.twoDigits).day(.twoDigits))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                    .foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel {
                    if let dollars = value.as(Double.self) {
                        Text(DailyValueSubtotal.formatSingle(dollars))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            hoverOverlay(proxy: proxy)
        }
        .frame(height: 224)
    }

    private func cumulativeChart(activeDay: DailyValueReport.Day?) -> some View {
        let points = report.cumulativePoints
        let activePoint = activeDay.flatMap { day in points.first { $0.id == day.id } }
        let bandGradient = LinearGradient(
            colors: [Color(hex: 0x6366F1).opacity(0.24), Color(hex: 0x14B8A6).opacity(0.14)],
            startPoint: .top,
            endPoint: .bottom
        )
        let fillGradient = LinearGradient(
            colors: [Color(hex: 0x3B82F6).opacity(0.20), Color(hex: 0x3B82F6).opacity(0.02)],
            startPoint: .top,
            endPoint: .bottom
        )
        let lineGradient = LinearGradient(
            colors: [Color(hex: 0x3B82F6), Color(hex: 0x8B5CF6), Color(hex: 0x14B8A6)],
            startPoint: .leading,
            endPoint: .trailing
        )
        return applyChartAxes(dayCount: max(1, points.count)) {
            Chart(points) { pt in
                if report.total.hasRange {
                    AreaMark(x: .value("日期", pt.date, unit: .day), yStart: .value("下限", pt.cumLow), yEnd: .value("上限", pt.cumHigh))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(bandGradient)
                }
                AreaMark(x: .value("日期", pt.date, unit: .day), yStart: .value("基准", 0), yEnd: .value("下限", pt.cumLow))
                    .interpolationMethod(.monotone)
                    .foregroundStyle(fillGradient)
                LineMark(x: .value("日期", pt.date, unit: .day), y: .value("累计中值", pt.cumMid))
                    .interpolationMethod(.monotone)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .foregroundStyle(lineGradient)
                if let activePoint, pt.id == activePoint.id {
                    RuleMark(x: .value("日期", pt.date, unit: .day))
                        .foregroundStyle(Color.primary.opacity(0.24))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    PointMark(x: .value("日期", pt.date, unit: .day), y: .value("累计中值", pt.cumMid))
                        .symbolSize(52)
                        .foregroundStyle(Color(hex: 0x3B82F6))
                }
            }
        }
    }

    private func applyChartAxes(dayCount: Int, @ViewBuilder chart: () -> some View) -> some View {
        chart()
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .day, count: max(1, dayCount / 7))) {
                    AxisValueLabel(format: .dateTime.month(.twoDigits).day(.twoDigits))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                        .foregroundStyle(Color.primary.opacity(0.08))
                    AxisValueLabel {
                        if let dollars = value.as(Double.self) {
                            Text(DailyValueSubtotal.formatSingle(dollars))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                hoverOverlay(proxy: proxy)
            }
            .frame(height: 224)
    }

    private func hoverOverlay(proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            Rectangle().fill(.clear).contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard scrollState?.isLiveScrolling != true else { return }
                    switch phase {
                    case let .active(point):
                        let next = hoveredDay(at: point, proxy: proxy, geometry: geometry)
                        if hoveredDayID != next {
                            hoveredDayID = next
                        }
                    case .ended:
                        if hoveredDayID != nil {
                            hoveredDayID = nil
                        }
                    }
                }
                .onTapGesture { point in
                    let value = hoveredDay(at: point, proxy: proxy, geometry: geometry)
                    pinnedDayID = pinnedDayID == value ? nil : value
                }
        }
    }

    private func hoveredDay(at point: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> String? {
        guard let anchor = proxy.plotFrame else { return nil }
        let frame = geometry[anchor]
        guard frame.contains(point), let date = proxy.value(atX: point.x - frame.minX, as: Date.self) else { return nil }
        let exact = CodexDateFormat.dayString(from: date)
        if daysByID[exact] != nil {
            return exact
        }
        return report.chronologicalDays.min { lhs, rhs in
            let ld = abs((lhs.date?.timeIntervalSince1970 ?? 0) - date.timeIntervalSince1970)
            let rd = abs((rhs.date?.timeIntervalSince1970 ?? 0) - date.timeIntervalSince1970)
            return ld < rd
        }?.id
    }

    /// 预留固定高度的单日详情栏, 悬停或固定时内容就地替换而不引起卡片高度跳动
    private func inspectionStrip(activeDay: DailyValueReport.Day?) -> some View {
        HStack(spacing: 10) {
            if let day = activeDay {
                if chartStyle == .cumulative,
                   let pt = report.cumulativePoints.first(where: { $0.id == day.id }) {
                    Text(pinnedDayID == day.id ? "已固定 \(day.id)" : "截至 \(day.id)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(hex: 0x3B82F6))
                        .fixedSize(horizontal: true, vertical: false)
                    Text("累计 \(DailyValueSubtotal.format(pt.cumLow ... pt.cumHigh))")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("· 当日 \(day.total.amount)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(pinnedDayID == day.id ? "已固定 \(day.id)" : day.id)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(hex: 0x3B82F6))
                        .fixedSize(horizontal: true, vertical: false)
                    ForEach(day.rows.prefix(3)) { row in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(dimension == .model ? report.colorForModel(row.model) : ControlCenterPalette.providerAccent(row.provider))
                                .frame(width: 6, height: 6)
                            Text(verbatim: row.model)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(DailyValueSubtotal.formatCompact(row.dollars))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                Spacer(minLength: 4)
                if pinnedDayID != nil {
                    Button("取消固定") { pinnedDayID = nil }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Text(chartStyle == .stackedBar
                    ? "移动指针到柱体查看当日模型拆解 · 点击可固定对比"
                    : "移动指针到曲线查看截至当日的累计折合估值 · 点击可固定")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 12)
        .frame(height: 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ControlCenterPalette.insetBackground(colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(ControlCenterPalette.subtleBorder(colorScheme), lineWidth: 0.7)
        }
    }

    private func legendStrip(entries: [LegendEntry]) -> some View {
        ControlCenterWrapLayout(horizontalSpacing: 14, verticalSpacing: 6) {
            ForEach(entries) { entry in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(entry.color)
                        .frame(width: 9, height: 9)
                    Text(entry.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(entry.amountText)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(entry.shareText)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var cumulativeLegendStrip: some View {
        let last = report.cumulativePoints.last
        return HStack(spacing: 16) {
            HStack(spacing: 6) {
                Capsule().fill(Color(hex: 0x3B82F6)).frame(width: 14, height: 3)
                Text("累计中值")
                    .font(.system(size: 11.5, weight: .medium))
                if let last {
                    Text(DailyValueSubtotal.formatSingle(last.cumMid))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            if report.total.hasRange {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(Color(hex: 0x6366F1).opacity(0.28)).frame(width: 12, height: 8)
                    Text("低–高估算带")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(report.total.amount)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
        }
    }

    private func buildStackedBarItems() -> [StackedBarItem] {
        switch dimension {
        case .provider:
            buildProviderBarItems()
        case .model:
            buildModelBarItems()
        case .auth:
            buildAuthBarItems()
        }
    }

    private func buildProviderBarItems() -> [StackedBarItem] {
        let order = ["codex", "claude", "gemini"]
        let keys = order + report.providerSlices.map(\.id).filter { !order.contains($0) }
        var result: [StackedBarItem] = []
        for day in report.chronologicalDays {
            guard let date = day.date else { continue }
            for key in keys {
                if let val = day.byProviderMidpoint[key], val > 0 {
                    result.append(StackedBarItem(
                        id: day.id + ":" + key,
                        dayID: day.id,
                        date: date,
                        series: DailyValueReport.providerTitle(key),
                        color: ControlCenterPalette.providerAccent(key),
                        value: val
                    ))
                }
            }
        }
        return result
    }

    private func buildModelBarItems() -> [StackedBarItem] {
        let topSet = Set(report.topModelNames)
        var result: [StackedBarItem] = []
        for day in report.chronologicalDays {
            guard let date = day.date else { continue }
            var otherTotal = 0.0
            for name in report.topModelNames {
                if let val = day.byModelMidpoint[name], val > 0 {
                    result.append(StackedBarItem(
                        id: day.id + ":" + name,
                        dayID: day.id,
                        date: date,
                        series: name,
                        color: report.colorForModel(name),
                        value: val
                    ))
                }
            }
            for (name, val) in day.byModelMidpoint where !topSet.contains(name) {
                otherTotal += val
            }
            if otherTotal > 0 {
                result.append(StackedBarItem(
                    id: day.id + ":other",
                    dayID: day.id,
                    date: date,
                    series: "其他模型",
                    color: ControlCenterPalette.seriesPalette.last ?? .secondary,
                    value: otherTotal
                ))
            }
        }
        return result
    }

    private func buildAuthBarItems() -> [StackedBarItem] {
        var result: [StackedBarItem] = []
        for day in report.chronologicalDays {
            guard let date = day.date else { continue }
            for method in [UsageAuthentication.oauth, .api, .unknown] {
                if let val = day.byAuthMidpoint[method], val > 0 {
                    result.append(StackedBarItem(
                        id: day.id + ":" + method.rawValue,
                        dayID: day.id,
                        date: date,
                        series: method.title,
                        color: ControlCenterPalette.authAccent(method),
                        value: val
                    ))
                }
            }
        }
        return result
    }

    private var stackedLegendEntries: [LegendEntry] {
        let totalMid = max(report.total.midpoint, 0.000001)
        switch dimension {
        case .provider:
            return report.providerSlices.map { slice in
                LegendEntry(
                    id: slice.id,
                    title: slice.title,
                    color: ControlCenterPalette.providerAccent(slice.id),
                    amountText: slice.total.compactAmount,
                    shareText: "\(Int((slice.share * 100).rounded()))%"
                )
            }
        case .model:
            let top = Array(report.modelSlices.prefix(6))
            let rest = report.modelSlices.dropFirst(6)
            var items = top.map { slice in
                LegendEntry(
                    id: slice.id,
                    title: slice.title,
                    color: report.colorForModel(slice.title),
                    amountText: slice.total.compactAmount,
                    shareText: "\(Int((slice.share * 100).rounded()))%"
                )
            }
            if !rest.isEmpty {
                let low = rest.reduce(0.0) { $0 + $1.total.low }
                let high = rest.reduce(0.0) { $0 + $1.total.high }
                let mid = (low + high) / 2.0
                items.append(LegendEntry(
                    id: "other-models",
                    title: "其他 (\(rest.count))",
                    color: ControlCenterPalette.seriesPalette.last ?? .secondary,
                    amountText: DailyValueSubtotal.formatCompact(low ... high),
                    shareText: "\(Int((mid / totalMid * 100).rounded()))%"
                ))
            }
            return items
        case .auth:
            return report.methods.compactMap { method in
                guard let sub = report.byMethod[method] else { return nil }
                let share = report.total.midpoint > 0 ? sub.midpoint / totalMid : 0
                return LegendEntry(
                    id: method.rawValue,
                    title: method.title,
                    color: ControlCenterPalette.authAccent(method),
                    amountText: sub.compactAmount,
                    shareText: "\(Int((share * 100).rounded()))%"
                )
            }
        }
    }
}

// MARK: - 价值构成环形图卡片

struct UsageDailyDonutCard: View {
    let report: DailyValueReport
    @State private var mode = DailyValueDonutMode.model
    @State private var hoveredID: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlCenterScrollState) private var scrollState

    private struct DonutSlice: Identifiable {
        let id: String
        let title: String
        let color: Color
        let value: Double
        let amountText: String
        let fullAmountText: String
        let share: Double
    }

    private var modeOptions: [ControlCenterPillOption<DailyValueDonutMode>] {
        DailyValueDonutMode.allCases.map { ControlCenterPillOption(value: $0, title: $0.rawValue) }
    }

    private var slices: [DonutSlice] {
        switch mode {
        case .provider:
            return report.providerSlices.filter { $0.total.midpoint > 0 }.map { slice in
                DonutSlice(
                    id: slice.id,
                    title: slice.title,
                    color: ControlCenterPalette.providerAccent(slice.id),
                    value: slice.total.midpoint,
                    amountText: slice.total.compactAmount,
                    fullAmountText: slice.total.amount,
                    share: slice.share
                )
            }
        case .model:
            let priced = report.modelSlices.filter { $0.total.midpoint > 0 }
            let top = Array(priced.prefix(6))
            let rest = priced.dropFirst(6)
            var result = top.map { slice in
                DonutSlice(
                    id: slice.id,
                    title: slice.title,
                    color: report.colorForModel(slice.title),
                    value: slice.total.midpoint,
                    amountText: slice.total.compactAmount,
                    fullAmountText: slice.total.amount,
                    share: slice.share
                )
            }
            if !rest.isEmpty {
                let low = rest.reduce(0.0) { $0 + $1.total.low }
                let high = rest.reduce(0.0) { $0 + $1.total.high }
                let mid = (low + high) / 2.0
                let share = report.total.midpoint > 0 ? mid / report.total.midpoint : 0
                result.append(DonutSlice(
                    id: "__other__",
                    title: "其他模型 (\(rest.count))",
                    color: ControlCenterPalette.seriesPalette.last ?? .secondary,
                    value: mid,
                    amountText: DailyValueSubtotal.formatCompact(low ... high),
                    fullAmountText: DailyValueSubtotal.format(low ... high),
                    share: share
                ))
            }
            return result
        }
    }

    var body: some View {
        let currentSlices = slices
        let highlighted = currentSlices.first { $0.id == hoveredID }
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "价值占比分布",
                subtitle: "悬停列表在环心查看对应估值",
                symbol: "chart.pie.fill",
                tint: Color(hex: 0x8B5CF6)
            ) {
                ControlCenterPillPicker(options: modeOptions, selection: $mode)
            }
            if currentSlices.isEmpty {
                Text("当前范围暂无已定价模型数据")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 168)
            } else {
                HStack(alignment: .center, spacing: 16) {
                    donutRing(slices: currentSlices, highlighted: highlighted)
                        .frame(width: 152, height: 152)
                    VStack(spacing: 4) {
                        ForEach(currentSlices) { slice in
                            sliceRow(slice, isHighlighted: hoveredID == slice.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .usageCenterCard()
    }

    private func donutRing(slices: [DonutSlice], highlighted: DonutSlice?) -> some View {
        ZStack {
            Chart(slices) { slice in
                let isDimmed = highlighted != nil && slice.id != highlighted?.id
                SectorMark(
                    angle: .value("金额", slice.value),
                    innerRadius: .ratio(0.66),
                    outerRadius: .ratio(highlighted?.id == slice.id ? 1.0 : 0.94),
                    angularInset: 1.8
                )
                .cornerRadius(4.5)
                .foregroundStyle(slice.color.opacity(isDimmed ? 0.30 : 0.95))
            }
            .chartLegend(.hidden)
            VStack(spacing: 2) {
                Text(highlighted?.title ?? (report.total.hasRange ? "区间中值" : "周期总计"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 88)
                Text(highlighted?.amountText ?? DailyValueSubtotal.formatSingle(report.total.midpoint))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.62)
                    .frame(maxWidth: 92)
                Text(highlighted.map { String(format: "%.1f%%", $0.share * 100) } ?? "\(report.modelSlices.count) 个模型")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(highlighted?.color ?? .secondary)
                    .lineLimit(1)
            }
            .allowsHitTesting(false)
        }
    }

    private func sliceRow(_ slice: DonutSlice, isHighlighted: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(slice.color)
                .frame(width: 8, height: 8)
            Text(verbatim: slice.title)
                .font(.system(size: 12, weight: isHighlighted ? .semibold : .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(String(format: "%.1f%%", slice.share * 100))
                .font(.system(size: 11, weight: isHighlighted ? .semibold : .medium, design: .monospaced))
                .foregroundStyle(isHighlighted ? slice.color : .secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .frame(height: 25)
        .background(
            isHighlighted ? ControlCenterPalette.pillTrack(colorScheme) : .clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .contentShape(Rectangle())
        .help("\(slice.title) · \(slice.fullAmountText) (\(String(format: "%.1f%%", slice.share * 100)))")
        .onHover { hovering in
            guard scrollState?.isLiveScrolling != true else { return }
            if hovering {
                if hoveredID != slice.id {
                    hoveredID = slice.id
                }
            } else if hoveredID == slice.id {
                hoveredID = nil
            }
        }
    }
}

// MARK: - 模型花费排行与 Token 效率卡片

struct UsageDailyModelRankingCard: View {
    let report: DailyValueReport
    @State private var showAllModels = false

    private static let collapsedLimit = 5

    var body: some View {
        let allSlices = report.modelSlices
        let visibleSlices = showAllModels ? allSlices : Array(allSlices.prefix(Self.collapsedLimit))
        let maxMid = max(allSlices.first?.total.midpoint ?? 0, 0.000001)

        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "模型花费排行与均价",
                subtitle: "按 API 折合价值排序 · 标注百万 Token 有效均价",
                symbol: "list.number",
                tint: Color(hex: 0x10B981)
            )
            if allSlices.isEmpty {
                Text("暂无模型明细")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 168)
            } else {
                VStack(spacing: 10) {
                    ForEach(visibleSlices) { slice in
                        modelRankRow(slice, maxMidpoint: maxMid)
                    }
                }
                if allSlices.count > Self.collapsedLimit {
                    Button(showAllModels ? "收起至前 \(Self.collapsedLimit) 个模型" : "查看全部 \(allSlices.count) 个模型") {
                        showAllModels.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
            }
            Spacer(minLength: 0)
            tokenCompositionFooter
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .usageCenterCard()
    }

    private func modelRankRow(_ slice: DailyValueReport.BreakdownSlice, maxMidpoint: Double) -> some View {
        let color = report.colorForModel(slice.title)
        let provColor = ControlCenterPalette.providerAccent(slice.provider ?? "")
        let ratio = slice.total.midpoint > 0 ? slice.total.midpoint / maxMidpoint : 0
        let unitRateText = slice.total.costPerMillionRange.map { range -> String in
            let mid = (range.lowerBound + range.upperBound) / 2.0
            return String(format: "$%.2f/1M", mid)
        } ?? "未定价"

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(verbatim: slice.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let provider = slice.provider {
                    Text(shortProviderLabel(provider))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(provColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(provColor.opacity(0.11), in: Capsule())
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 6)
                Text(slice.total.compactAmount)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
            }
            .frame(height: 18)
            HStack(spacing: 10) {
                ControlCenterProportionalBar(
                    segments: [.init(fraction: ratio, color: color)],
                    trackColor: Color.primary.opacity(0.06),
                    height: 5,
                    segmentGap: 0
                )
                Text("\(slice.total.compactTokens) · \(unitRateText)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .help("\(slice.title) · \(slice.total.amount) · \(slice.total.tokenText)")
    }

    private func shortProviderLabel(_ provider: String) -> String {
        switch provider.lowercased() {
        case "codex": "Codex"
        case "claude": "Claude"
        case "gemini": "Gemini"
        default: provider
        }
    }

    private struct TokenMixPart: Identifiable {
        let id: String
        let label: String
        let count: Int64
        let color: Color
    }

    private var tokenCompositionFooter: some View {
        let totalTokens = Double(max(Int64(1), report.total.tokens))
        let parts = [
            TokenMixPart(id: "in", label: "输入", count: report.total.inputTokens, color: UsageTokenBar.colors[0]),
            TokenMixPart(id: "out", label: "输出", count: report.total.outputTokens, color: UsageTokenBar.colors[1]),
            TokenMixPart(id: "cr", label: "缓读", count: report.total.cacheReadTokens, color: UsageTokenBar.colors[2]),
            TokenMixPart(id: "cw", label: "缓写", count: report.total.cacheWriteTokens, color: UsageTokenBar.colors[3])
        ]
        let segments = parts.map { ControlCenterProportionalBar.Segment(fraction: Double($0.count) / totalTokens, color: $0.color) }
        return VStack(alignment: .leading, spacing: 7) {
            Divider().opacity(0.45)
            ControlCenterProportionalBar(segments: segments, trackColor: Color.primary.opacity(0.06), height: 6, segmentGap: 1)
            HStack(spacing: 12) {
                ForEach(parts) { part in
                    HStack(spacing: 4) {
                        Circle().fill(part.color).frame(width: 6, height: 6)
                        Text(part.label)
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f%%", Double(part.count) / totalTokens * 100))
                            .foregroundStyle(.primary)
                            .fontWeight(.medium)
                    }
                }
                Spacer()
            }
            .font(.system(size: 10.5, design: .monospaced))
        }
    }
}

/// 轻量流式换行布局, 避免在主滚动区内部嵌套横向 SwiftUI ScrollView
struct ControlCenterWrapLayout: Layout {
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                y += rowHeight + verticalSpacing
                x = 0
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return CGSize(width: min(maxWidth, usedWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                y += rowHeight + verticalSpacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}
