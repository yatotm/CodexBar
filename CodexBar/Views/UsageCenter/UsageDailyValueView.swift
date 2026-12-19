import SwiftUI

struct UsageDailyValueView: View {
    let filter: UsageFilter
    let revision: Int
    let visible: Bool
    let load: (UsageFilter) async throws -> [UsageValueDay]

    @State private var loadedFilter: UsageFilter?
    @State private var days: [UsageValueDay] = []
    @State private var models: [String] = []
    @State private var selectedModel = ""
    @State private var report = DailyValueReport(days: [], model: "")
    @State private var expandedDays = Set<String>()
    @State private var ledgerSort = LedgerSort.dateDescending
    @State private var visibleDayCount = 14
    @State private var showRangePopover = false
    @State private var error: String?
    @Environment(\.colorScheme) private var colorScheme

    private enum LedgerSort: String, CaseIterable, Hashable {
        case dateDescending = "按日期"
        case amountDescending = "按金额"
    }

    private struct Query: Equatable {
        let filter: UsageFilter
        let revision: Int
    }

    var body: some View {
        ControlCenterScrollView(tracksContentHeight: true, scrollResetKey: filter) {
            VStack(alignment: .leading, spacing: 16) {
                if let error {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if loadedFilter == filter {
                    if days.isEmpty {
                        ContentUnavailableView("所选范围内暂无用量", systemImage: "calendar")
                            .frame(maxWidth: .infinity, minHeight: 260)
                    } else {
                        scopeControlBar
                        heroBentoStrip
                        UsageDailyValueTrendCard(report: report)
                        HStack(alignment: .top, spacing: 16) {
                            UsageDailyDonutCard(report: report)
                            UsageDailyModelRankingCard(report: report)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        dailyLedgerCard
                    }
                } else if error == nil {
                    ProgressView("正在计算每日价值…")
                        .frame(maxWidth: .infinity, minHeight: 260)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 4)
            .padding(.bottom, 22)
        }
        .task(id: visible ? Query(filter: filter, revision: revision) : nil) {
            guard visible else { return }
            error = nil
            do {
                let result = try await load(filter)
                try Task.checkCancellation()
                guard loadedFilter != filter || result != days else { return }
                let available = Set(result.flatMap { $0.rows.map(\.model) })
                let selection = available.contains(selectedModel) ? selectedModel : ""
                let reset = loadedFilter != filter || selection != selectedModel
                models = available.sorted()
                days = result
                updateReport(model: selection, reset: reset)
                loadedFilter = filter
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    // MARK: - 顶部模型筛选与口径提示条

    private func updateReport(model: String, reset: Bool = true) {
        selectedModel = model
        report = DailyValueReport(days: days, model: model)
        if reset {
            visibleDayCount = 14
            expandedDays = Set(sortedDays.prefix(1).map(\.id))
        }
    }

    private var scopeControlBar: some View {
        HStack(spacing: 10) {
            Menu {
                Button {
                    updateReport(model: "")
                } label: {
                    HStack {
                        Text("全部模型 (\(models.count))")
                        if selectedModel.isEmpty {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                if !models.isEmpty {
                    Divider()
                }
                ForEach(models, id: \.self) { model in
                    Button {
                        updateReport(model: model)
                    } label: {
                        HStack {
                            Text(verbatim: model)
                            if selectedModel == model {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "cpu")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selectedModel.isEmpty ? Color.secondary : report.colorForModel(selectedModel))
                    Text(selectedModel.isEmpty ? "全部模型 (\(models.count))" : selectedModel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ControlCenterPalette.cardBackground(colorScheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ControlCenterPalette.cardBorder(colorScheme), lineWidth: 0.8)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            if !selectedModel.isEmpty {
                Button {
                    updateReport(model: "")
                } label: {
                    Label("清除筛选", systemImage: "xmark.circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 8)

            if report.total.unpriced > 0 {
                ControlCenterStatusBadge(
                    title: "\(report.total.unpriced.formatted(.number.notation(.compactName))) 未定价",
                    color: .orange
                )
            }

            if report.total.hasRange {
                Button {
                    showRangePopover.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 11, weight: .medium))
                        Text("为何存在区间")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(Color(hex: 0x6366F1))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color(hex: 0x6366F1).opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showRangePopover, arrowEdge: .bottom) {
                    rangeExplanationPopover
                }
            }
        }
    }

    private var rangeExplanationPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("估值区间说明")
                .font(.system(size: 13, weight: .semibold))
            Text("• Codex 长上下文阶梯: 新采集的逐请求记录已按单次输入长度精确计价; 历史累计差值或尚未回填的旧记录超过 272K 时保留短上下文 (1x) 至长上下文 (1.5x–2x) 区间")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text("• Claude 缓存写入时长: 含 cache_creation 明细的记录已按 5m / 1h 精确计价; 缺少该字段的旧日志保守展示 5m (1.25x) 至 1h (2.0x) 区间")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Text("• 所有金额均按各服务商公开 API 标准单价折算, 仅供等值参考")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .frame(width: 340, alignment: .leading)
    }

    // MARK: - 顶部四栏 Bento KPI 卡片

    private var heroBentoStrip: some View {
        let total = report.total
        let avgText = report.averageDailyRange.map { "日均 " + DailyValueSubtotal.formatCompact($0) } ?? "暂无已定价日"
        let peakDay = report.peakDay
        let peakTopModel = peakDay?.rows.first?.model ?? "—"
        let unitRateText: String = {
            if let rate = total.costPerMillionRange {
                return "均价 " + DailyValueSubtotal.formatCompact(rate) + "/1M"
            }
            return "按公开 API 单价"
        }()
        let cacheText = total.cacheHitRatio.map { String(format: " · 缓存命中 %.1f%%", $0 * 100) } ?? ""

        return HStack(spacing: 12) {
            ControlCenterBentoMetricCard(
                title: "已定价总估值 (USD)",
                value: total.compactAmount,
                detail: "\(avgText) · \(report.days.count) 个活跃日",
                symbol: "dollarsign.circle.fill",
                tint: Color(hex: 0x10B981)
            )
            ControlCenterBentoMetricCard(
                title: "单日峰值",
                value: peakDay?.total.compactAmount ?? "—",
                detail: peakDay.map { "\($0.id) · \(peakTopModel)" } ?? "暂无记录",
                symbol: "flame.fill",
                tint: Color(hex: 0xF59E0B)
            )
            ControlCenterBentoMetricCard(
                title: "累计 Token 与效率",
                value: total.compactTokens,
                detail: unitRateText + cacheText,
                symbol: "bolt.horizontal.circle.fill",
                tint: Color(hex: 0x8B5CF6)
            )
            authMixCard
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var authMixCard: some View {
        let dominant = report.dominantAuth
        let headline = if let dominant {
            "\(dominant.method.title) \(Int((dominant.share * 100).rounded()))%"
        } else {
            "—"
        }
        let totalMid = max(report.total.midpoint, 0.000001)
        let totalTokens = Double(max(Int64(1), report.total.tokens))
        let segments: [ControlCenterProportionalBar.Segment] = report.methods.compactMap { method in
            guard let sub = report.byMethod[method] else { return nil }
            let frac = report.total.midpoint > 0 ? sub.midpoint / totalMid : Double(sub.tokens) / totalTokens
            return ControlCenterProportionalBar.Segment(fraction: frac, color: ControlCenterPalette.authAccent(method))
        }
        let detailText = report.methods.compactMap { method -> String? in
            guard let sub = report.byMethod[method] else { return nil }
            return "\(method.title) \(sub.compactAmount)"
        }.joined(separator: " · ")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x14B8A6))
                    .frame(width: 24, height: 24)
                    .background(Color(hex: 0x14B8A6).opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text("凭据构成")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            Text(headline)
                .font(.system(size: 21, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            ControlCenterProportionalBar(segments: segments, trackColor: Color.primary.opacity(0.06), height: 5, segmentGap: 1.5)
            Text(detailText.isEmpty ? "暂无凭据数据" : detailText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .usageCenterCard(cornerRadius: 12)
    }

    // MARK: - 按日估值明细账本

    private var sortedDays: [DailyValueReport.Day] {
        switch ledgerSort {
        case .dateDescending:
            report.days
        case .amountDescending:
            report.days.sorted { lhs, rhs in
                if lhs.total.midpoint != rhs.total.midpoint {
                    return lhs.total.midpoint > rhs.total.midpoint
                }
                return lhs.id > rhs.id
            }
        }
    }

    private var sortOptions: [ControlCenterPillOption<LedgerSort>] {
        LedgerSort.allCases.map { ControlCenterPillOption(value: $0, title: $0.rawValue) }
    }

    private var dailyLedgerCard: some View {
        let ordered = sortedDays
        let displayed = Array(ordered.prefix(visibleDayCount))
        let hasExpanded = displayed.contains { expandedDays.contains($0.id) }

        return VStack(alignment: .leading, spacing: 0) {
            ControlCenterSectionHeader(
                title: "按日估值明细账本",
                subtitle: "共 \(ordered.count) 个用量日 · 彩色比例条按渠道价值占比缩放 · 点击展开模型明细",
                symbol: "tablecells.fill",
                tint: ControlCenterPalette.codex
            ) {
                HStack(spacing: 8) {
                    Button(hasExpanded ? "全部收起" : "展开首日") {
                        if hasExpanded {
                            expandedDays.removeAll()
                        } else if let first = displayed.first?.id {
                            expandedDays = [first]
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ControlCenterPalette.pillTrack(colorScheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    ControlCenterPillPicker(options: sortOptions, selection: $ledgerSort)
                }
            }
            .padding(16)

            Divider().opacity(0.45)

            ControlCenterRows(items: displayed, rowHeight: LedgerDayRow.headerHeight, expanded: expandedDays) { day in
                LedgerDayRow(
                    day: day, peak: report.peakMidpoint, colors: report.modelColorIndex,
                    expanded: expandedDays.contains(day.id)
                ) {
                    if expandedDays.contains(day.id) {
                        expandedDays.remove(day.id)
                    } else {
                        expandedDays.insert(day.id)
                    }
                }
                .equatable()
                .overlay(alignment: .top) {
                    if day.id != displayed.first?.id {
                        Divider().opacity(0.35).padding(.horizontal, 16)
                    }
                }
            }

            if ordered.count > visibleDayCount {
                Divider().opacity(0.45)
                HStack(spacing: 14) {
                    Spacer()
                    Button("加载更多 (+30 天 · 剩余 \(ordered.count - visibleDayCount) 天)") {
                        visibleDayCount += 30
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    Button("显示全部") {
                        visibleDayCount = ordered.count
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 12)
            }
        }
        .usageCenterCard()
    }
}

private struct LedgerDayRow: View, Equatable {
    static let headerHeight: CGFloat = 46

    let day: DailyValueReport.Day
    let peak: Double
    let colors: [String: Int]
    let expanded: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.expanded == rhs.expanded && lhs.day == rhs.day && lhs.peak == rhs.peak && lhs.colors == rhs.colors
    }

    private func color(_ model: String) -> Color {
        colors[model].map { ControlCenterPalette.seriesColor(at: $0) } ?? ControlCenterPalette.seriesPalette.last ?? .secondary
    }

    var body: some View {
        let providerOrder = ["codex", "claude", "gemini"]
        let extraProviders = day.byProviderMidpoint.keys.filter { !providerOrder.contains($0) }.sorted()
        let barSegments: [ControlCenterProportionalBar.Segment] = (providerOrder + extraProviders).compactMap { prov in
            guard let mid = day.byProviderMidpoint[prov], mid > 0 else { return nil }
            return ControlCenterProportionalBar.Segment(
                fraction: mid / max(peak, 0.000001),
                color: ControlCenterPalette.providerAccent(prov)
            )
        }

        return VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 12) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    HStack(spacing: 6) {
                        Text(day.id)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                        if !day.weekday.isEmpty {
                            Text(day.weekday)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                    }
                    .frame(width: 128, alignment: .leading)

                    if peak > 0 {
                        ControlCenterProportionalBar(
                            segments: barSegments,
                            trackColor: Color.primary.opacity(0.06),
                            height: 6,
                            segmentGap: 1
                        )
                        .frame(width: 120)
                    }

                    Spacer(minLength: 8)

                    Text("\(day.total.requests.formatted(.number.notation(.compactName))) 次")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .frame(width: 64, alignment: .trailing)

                    Text(day.total.compactTokens)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 72, alignment: .trailing)

                    if day.total.unpriced > 0, day.total.priced {
                        ControlCenterStatusBadge(title: "部分定价", color: .orange)
                    }

                    Text(day.total.amount)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .frame(minWidth: 136, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: Self.headerHeight)
                .background(expanded ? ControlCenterPalette.pillTrack(colorScheme).opacity(0.55) : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已收起")

            if expanded {
                detailDrawer(for: day)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
            }
        }
    }

    private func detailDrawer(for day: DailyValueReport.Day) -> some View {
        let dayMid = max(day.total.midpoint, 0.000001)
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text("模型与渠道").frame(maxWidth: .infinity, alignment: .leading)
                Text("凭据").frame(width: 68, alignment: .leading)
                Text("请求").frame(width: 54, alignment: .trailing)
                Text("Token 构成").frame(width: 146, alignment: .trailing)
                Text("日占比").frame(width: 68, alignment: .leading)
                Text("API 等值 (USD)").frame(width: 158, alignment: .trailing)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.bottom, 2)

            Divider().opacity(0.4)

            ForEach(day.rows) { row in
                detailRow(row, dayMidpoint: dayMid)
            }
        }
        .padding(14)
        .usageCenterInset(cornerRadius: 10)
    }

    private func detailRow(_ row: UsageValueRow, dayMidpoint: Double) -> some View {
        let method = UsageAuthentication(rawValue: row.auth) ?? .unknown
        let provColor = ControlCenterPalette.providerAccent(row.provider)
        let authColor = ControlCenterPalette.authAccent(method)
        let rowMid = row.dollars.map { ($0.lowerBound + $0.upperBound) / 2.0 } ?? 0
        let share = dayMidpoint > 0 ? rowMid / dayMidpoint : 0

        return HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle()
                    .fill(color(row.model))
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.model)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(DailyValueReport.providerTitle(row.provider))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(provColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ControlCenterStatusBadge(title: method.title, color: authColor)
                .frame(width: 68, alignment: .leading)

            Text(row.requests.formatted(.number.notation(.compactName)))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 1) {
                Text(row.tokens.formatted(.number.notation(.compactName)))
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
                Text("入\(row.inputTokens.formatted(.number.notation(.compactName))) · 出\(row.outputTokens.formatted(.number.notation(.compactName))) · 缓\((row.cacheReadTokens + row.cacheWriteTokens).formatted(.number.notation(.compactName)))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(width: 146, alignment: .trailing)

            ControlCenterProportionalBar(
                segments: [.init(fraction: share, color: color(row.model))],
                trackColor: Color.primary.opacity(0.06),
                height: 5,
                segmentGap: 0
            )
            .frame(width: 68)

            VStack(alignment: .trailing, spacing: 1) {
                Text(DailyValueSubtotal.format(row.dollars))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if row.dollars != nil, row.unpricedTokens > 0 {
                    Text("另有 \(row.unpricedTokens.formatted(.number.notation(.compactName))) 未定价")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.orange)
                }
            }
            .frame(width: 158, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}
