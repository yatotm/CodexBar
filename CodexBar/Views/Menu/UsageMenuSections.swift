import SwiftUI

struct UsageMenuSummaryView: View {
    let dashboard: UsageDashboard
    let onHoverContextChange: (UsageHeatmapHoverContext?) -> Void
    private let days: [UsageHeatmapDay?]
    private let weeks: [UsageHeatmapPeriod?]
    private let peakTokens: Int
    private let peakWeeklyTokens: Int
    @State private var selection: UsageHeatmapSelection?
    @State private var screenFrame: CGRect?

    init(
        dashboard: UsageDashboard,
        onHoverContextChange: @escaping (UsageHeatmapHoverContext?) -> Void
    ) {
        self.dashboard = dashboard
        self.onHoverContextChange = onHoverContextChange
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let formatter = ISO8601DateFormatter()
        let counts = Dictionary(dashboard.days.map { ($0.day, $0.tokens) }, uniquingKeysWith: +)
        let days = CodexWeekGrid.dates(columnCount: UsageHeatmap.Metrics.columnCount, calendar: calendar).map { date -> UsageHeatmapDay? in
            guard let date else { return nil }
            let key = String(formatter.string(from: date).prefix(10))
            return UsageHeatmapDay(
                startDate: key,
                tokenState: .available(Int(clamping: counts[key] ?? 0)),
                workflow: .empty(startDate: key)
            )
        }
        self.days = days
        let weeks = UsageHeatmapPeriod.weeks(in: days)
        self.weeks = weeks
        peakTokens = max(1, days.compactMap { $0?.tokensForHeatmap }.max() ?? 0)
        peakWeeklyTokens = max(1, weeks.compactMap { $0?.tokensForHeatmap }.max() ?? 0)
    }

    private var hoverContext: UsageHeatmapHoverContext? {
        guard let selection,
              let column = selection.column(in: days),
              let period = selection.period(in: days, weeks: weeks) else { return nil }
        return UsageHeatmapHoverContext(
            period: period, showsWorkflow: false, alignmentScreenFrame: screenFrame,
            preferredSide: UsageHeatmap.Metrics.preferredDetailSide(for: column),
            peakTokens: selection.mode == .daily ? peakTokens : peakWeeklyTokens,
            recordedDay: period.recordedUsage(in: dashboard.days)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let streaks = dashboard.streaks()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                tokenMetric("已采集", value: dashboard.totals.tokens)
                tokenMetric("单日峰值", value: dashboard.days.map(\.tokens).max() ?? 0)
                textMetric("当前连胜", value: "\(streaks.current)天")
                textMetric("最长连胜", value: "\(streaks.longest)天")
                textMetric("最长单轮", value: dashboard.longestTurnMs.map {
                    CodexDurationFormat.activityText(for: Double($0) / 1000)
                } ?? "--")
            }
            .help("从最多 210 天的设备日志计算, 不代表账号全时累计; 最长单轮只采用日志明确记录的时长")
            UsageHeatmap(
                days: days, weeks: weeks, selection: $selection, peakTokens: peakTokens, peakWeeklyTokens: peakWeeklyTokens,
                onScreenFrameChange: { screenFrame = $0 }
            )
        }
        .padding(MenuMetrics.panelPadding)
        .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
        .onChange(of: hoverContext) { _, context in onHoverContextChange(context) }
        .onDisappear { onHoverContextChange(nil) }
    }

    private func tokenMetric(_ title: String, value: Int64) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            TokenCountText(tokens: Int(clamping: value))
        }.frame(maxWidth: .infinity)
    }

    private func textMetric(_ title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity)
    }
}

extension UsageQuotaObservation {
    /// 截止后只恢复展示, 不产生新观测或推算下一轮截止时间
    func fiveHourQuotaRestored(at now: Double) -> Bool {
        guard provider == "claude" || provider == "gemini",
              let short = windows.first(where: { $0.name == "5h" }),
              let reset = short.resetsAt, reset > 0, reset <= now else { return false }
        let at = short.observedAt ?? observedAt
        return at > 0 && at <= now && reset - at <= 5 * 3600 + 60
    }
}

struct ClaudeMenuQuotaView: View {
    let title: String
    let observation: UsageQuotaObservation?
    let weeklyObservation: UsageQuotaObservation?

    var body: some View {
        let deadlines = [
            observation?.windows.first { $0.name == "5h" }?.resetsAt,
            weeklyObservation?.windows.first { $0.name == "7d" }?.resetsAt
        ].compactMap(\.self).sorted().map { Date(timeIntervalSince1970: $0) }
        TimelineView(.explicit([.distantPast] + deadlines)) { context in
            rows(now: max(context.date, .now).timeIntervalSince1970)
        }
    }

    func fiveHourRow(now: Double) -> QuotaRow {
        if observation?.fiveHourQuotaRestored(at: now) == true {
            let available = QuotaWindow(kind: .primary, windowDurationMins: 300, usedPercent: 0, resetsAt: nil)
            return QuotaRow(window: available, missingResetText: "—")
        }
        return QuotaRow(window: window(in: observation, named: "5h", kind: .primary, minutes: 300, now: now))
    }

    private func rows(now: Double) -> some View {
        let short = fiveHourRow(now: now)
        let weekly = window(in: weeklyObservation, named: "7d", kind: .secondary, minutes: 10080, now: now)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer()
                Text(recordTime(short: short.window.hasData, weekly: weekly.hasData))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            short
            QuotaRow(window: weekly)
        }
        .padding(MenuMetrics.panelPadding)
        .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
        .help(weeklyObservation?.provider == "claude"
            ? "5h 到期后显示满额, 等待下次使用确认重置时间, 7d 按本周最近一次确认重置后的用量显示, 忽略旧会话重绘"
            : "优先显示带 5h 重置时间的完整记录, 到期后显示满额, 等待下次使用确认重置时间")
    }

    private func recordTime(short: Bool, weekly: Bool) -> String {
        func time(_ observation: UsageQuotaObservation, _ name: String) -> String {
            let at = observation.windows.first { $0.name == name }?.observedAt ?? observation.observedAt
            return Date(timeIntervalSince1970: at).formatted(date: .omitted, time: .shortened)
        }
        guard weekly, let weeklyObservation else { return observation.map { time($0, "5h") + " 记录" } ?? "未记录" }
        let weekTime = time(weeklyObservation, "7d")
        if short, let observation, time(observation, "5h") != weekTime {
            return "5h " + time(observation, "5h") + " · 7d " + weekTime + " 记录"
        }
        return weekTime + " 记录"
    }

    private func window(in observation: UsageQuotaObservation?, named name: String, kind: QuotaWindowKind, minutes: Int, now: Double) -> QuotaWindow {
        let recorded = observation?.windows.first { $0.name == name }
        let at = recorded?.observedAt ?? observation?.observedAt ?? 0
        let isFresh = at > 0 && now >= at
            && recorded.map { window in
                if let reset = window.resetsAt {
                    return reset > now
                }
                return now - at < Double(minutes * 60)
            } == true
        return QuotaWindow(
            kind: kind, windowDurationMins: minutes,
            usedPercent: isFresh ? recorded.map { Int($0.usedPercent.rounded()) } : nil,
            resetsAt: isFresh ? recorded?.resetsAt.map { Date(timeIntervalSince1970: $0) } : nil
        )
    }
}

struct UsageMenuFooter: View {
    @ObservedObject var viewModel: UsageCenterViewModel
    let onOpenDetails: () -> Void
    @State private var isExpanded = false

    private var needsAttention: Bool {
        viewModel.error != nil || viewModel.menuSources.contains { source in
            guard source.transport != .ssh else { return false }
            let status = viewModel.statuses[source.id]
            if status?.error != nil {
                return true
            }
            if source.transport == .probe {
                return source.lastSeenAt != nil && !source.isOnline
            }
            guard let lastSuccess = status?.lastSuccess else { return true }
            return Date().timeIntervalSince(lastSuccess) > 900
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Button { isExpanded.toggle() } label: {
                    Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起设备详情" : "展开设备详情")
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .frame(width: 10, height: 10)
                        .transaction { $0.animation = nil
                            $0.disablesAnimations = true
                        }
                        .allowsHitTesting(false)
                    Text(viewModel.isRefreshing ? "正在更新…" : "\(viewModel.menuSources.count) 台设备 · \(needsAttention ? "待更新" : "已更新")")
                        .foregroundStyle(needsAttention ? Color.orange : Color.secondary)
                        .allowsHitTesting(false)
                    Button { viewModel.refresh() } label: {
                        Image(systemName: "arrow.clockwise.circle").font(.system(size: 13))
                    }
                    .buttonStyle(.plain).disabled(viewModel.isRefreshing).help("刷新设备统计")
                    Spacer()
                    Button(action: onOpenDetails) {
                        HStack(spacing: 3) {
                            Text("控制中心")
                            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        }
                    }
                    .buttonStyle(.plain).help("打开控制中心")
                }
                .padding(.horizontal, MenuMetrics.panelPadding)
                .transaction { $0.animation = nil }
            }.frame(height: 28)
            UsageReveal(isExpanded: isExpanded, animatesContent: false) {
                VStack(spacing: 8) {
                    LiquidGlassDivider()
                    ForEach(viewModel.menuSources) { source in
                        HStack {
                            Image(systemName: sourceSymbol(for: source))
                            Text(source.name).lineLimit(1)
                            Spacer()
                            let tokens = viewModel.menuDashboard?.groups.first { $0.name == source.name }?.metrics.tokens
                            if let tokens {
                                TokenCountText(tokens: Int(clamping: tokens))
                            } else {
                                Text("--")
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("保留期内已采集 · 已去重").foregroundStyle(.tertiary)
                        Spacer()
                    }
                }.padding(.horizontal, MenuMetrics.panelPadding).padding(.bottom, 8)
            }
        }
        .font(.caption2)
        .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
    }

    private func sourceSymbol(for source: UsageSource) -> String {
        switch source.transport {
        case .local: "laptopcomputer"
        case .probe: "antenna.radiowaves.left.and.right"
        case .ssh, .https: "server.rack"
        }
    }
}
