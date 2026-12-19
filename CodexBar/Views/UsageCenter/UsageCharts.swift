import Charts
import SwiftUI

@Observable
final class UsageChartSelection {
    var hovered: String?
    var pinned: String?
    var active: String? {
        hovered ?? pinned
    }

    func hover(_ id: @autoclosure () -> String?, scrolling: Bool) {
        let next = scrolling ? nil : id()
        if hovered != next {
            hovered = next
        }
    }

    func toggle(_ id: String?) {
        pinned = pinned == id ? nil : id
    }
}

/// 在子视图中读取选中项, 让图表标记与鼠标移动分开更新
struct UsageChartReadout<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        content()
    }
}

struct UsageChartOverlay: View {
    let proxy: ChartProxy
    let cursor: UsageChartSelection
    let tint: Color
    let identify: (Date) -> String?
    let point: (String) -> (Date, Double?)?
    @Environment(\.controlCenterScrollState) private var scrollState

    var body: some View {
        GeometryReader { geometry in
            if let anchor = proxy.plotFrame {
                let frame = geometry[anchor]
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if let id = cursor.active, let (date, value) = point(id),
                       let center = Calendar.current.date(byAdding: .hour, value: 12, to: date),
                       let position = proxy.position(forX: center) {
                        let x = frame.minX + position
                        Path { line in
                            line.move(to: CGPoint(x: x, y: frame.minY))
                            line.addLine(to: CGPoint(x: x, y: frame.maxY))
                        }
                        .stroke(tint.opacity(0.65), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
                        if let value, let y = proxy.position(forY: value) {
                            Circle().fill(tint).frame(width: 7, height: 7).position(x: x, y: frame.minY + y)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case let .active(location):
                        cursor.hover(day(at: location, in: frame), scrolling: scrollState?.isLiveScrolling == true)
                    case .ended:
                        cursor.hover(nil, scrolling: false)
                    }
                }
                .onTapGesture { cursor.toggle(day(at: $0, in: frame)) }
            }
        }
        .onDisappear { cursor.hovered = nil }
    }

    private func day(at location: CGPoint, in frame: CGRect) -> String? {
        guard frame.contains(location), let date = proxy.value(atX: location.x - frame.minX, as: Date.self) else { return nil }
        return identify(date)
    }
}

struct UsageDailyChart: View, Equatable {
    private struct Point: Identifiable, Equatable {
        let date: Date
        let day: UsageDay
        var id: String {
            day.day
        }
    }

    private let days: [UsageDay]
    private let points: [Point]
    private let pointsByID: [String: Point]
    let accentColor: Color
    @State private var cursor = UsageChartSelection()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.days == rhs.days && lhs.accentColor == rhs.accentColor
    }

    init(days: [UsageDay], accentColor: Color = ControlCenterPalette.codex) {
        self.days = days
        self.accentColor = accentColor
        let built = days.compactMap { day in
            CodexDateFormat.dayDate(from: day.day).map { Point(date: $0, day: day) }
        }
        points = built
        pointsByID = Dictionary(uniqueKeysWithValues: built.map { ($0.id, $0) })
    }

    private var selected: Point? {
        cursor.active.flatMap { pointsByID[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            UsageChartReadout { UsageDailyChartHeader(day: selected?.day, accentColor: accentColor) }
            if points.isEmpty {
                ContentUnavailableView("所选时间范围内暂无统计", systemImage: "chart.bar.xaxis")
                    .frame(height: 165)
            } else {
                chartContent
            }
        }
    }

    private var chartContent: some View {
        Chart(points) { point in
            BarMark(x: .value("日期", point.date, unit: .day), y: .value("Token", point.day.tokens))
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            accentColor.opacity(0.78),
                            accentColor.opacity(0.45)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, bottomLeadingRadius: 1, bottomTrailingRadius: 1, topTrailingRadius: 4))
                .accessibilityLabel(point.id)
                .accessibilityValue("\(point.day.tokens.formatted()) Token")
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: max(1, points.count / 6))) {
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
                    if let count = value.as(Double.self) {
                        Text(count.formatted(.number.notation(.compactName)))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            UsageChartOverlay(
                proxy: proxy, cursor: cursor, tint: accentColor,
                identify: { pointsByID[CodexDateFormat.dayString(from: $0)]?.id },
                point: { pointsByID[$0].map { ($0.date, nil) } }
            )
        }
        .frame(height: 165)
    }
}

struct UsageDailyChartHeader: View {
    let day: UsageDay?
    let accentColor: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ControlCenterSectionHeader(
            title: "每日 Token 趋势",
            subtitle: "悬停查看单日用量, 点击固定或取消",
            symbol: "chart.bar.fill",
            tint: accentColor
        ) {
            if let day {
                HStack(spacing: 8) {
                    Text(day.day)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(accentColor)
                    Text(day.tokens.formatted(.number.notation(.compactName)) + " Token")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    if let metrics = day.metrics {
                        let input = max(0, metrics.tokens - metrics.output - metrics.cacheRead - metrics.cacheWrite)
                        Text("入 \(input.formatted(.number.notation(.compactName))) · 出 \(metrics.output.formatted(.number.notation(.compactName))) · 缓存 \((metrics.cacheRead + metrics.cacheWrite).formatted(.number.notation(.compactName)))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(ControlCenterPalette.pillTrack(colorScheme), in: Capsule(style: .continuous))
            }
        }
        .lineLimit(1)
    }
}

struct UsageTokenBar: View {
    let metrics: UsageMetrics
    let maximum: Int64

    static let colors: [Color] = [
        Color(hex: 0x3B82F6),
        Color(hex: 0x10B981),
        Color(hex: 0x6366F1).opacity(0.75),
        Color(hex: 0xF59E0B).opacity(0.85)
    ]

    var body: some View {
        let denom = Double(max(1, maximum))
        let parts = [
            max(0, metrics.tokens - metrics.output - metrics.cacheRead - metrics.cacheWrite),
            metrics.output,
            metrics.cacheRead,
            metrics.cacheWrite
        ]
        let segments = parts.enumerated().compactMap { index, count -> ControlCenterProportionalBar.Segment? in
            guard count > 0 else { return nil }
            return ControlCenterProportionalBar.Segment(fraction: Double(count) / denom, color: Self.colors[index])
        }
        ControlCenterProportionalBar(segments: segments, trackColor: .primary.opacity(0.05), height: 8, segmentGap: 1)
    }
}

private struct UsageBreakdownRow: View {
    static let height: CGFloat = 33

    let title: String
    let metrics: UsageMetrics
    let maximum: Int64
    let totalSum: Int64

    private var sharePercent: Int {
        guard totalSum > 0 else { return 0 }
        return Int((Double(metrics.tokens) / Double(totalSum) * 100.0).rounded())
    }

    private var detail: String {
        let input = max(0, metrics.tokens - metrics.output - metrics.cacheRead - metrics.cacheWrite)
        return "\(title) · 合计 \(metrics.tokens.formatted()) Token\n输入 \(input.formatted()) · 输出 \(metrics.output.formatted())"
            + "\n缓存读取 \(metrics.cacheRead.formatted()) · 缓存写入 \(metrics.cacheWrite.formatted())"
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(width: 170, alignment: .leading)
            UsageTokenBar(metrics: metrics, maximum: maximum)
            HStack(spacing: 6) {
                Text(metrics.tokens.formatted(.number.notation(.compactName)))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                Text("\(sharePercent)%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)
            }
            .monospacedDigit()
            .frame(width: 102, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: Self.height)
        .contentShape(Rectangle())
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail)
    }
}

struct UsageBreakdownView: View {
    let groups: [UsageGroup]
    @Binding var grouping: UsageGrouping
    @State private var showAllRows = false

    private static let collapsedLimit = 12

    private var groupingOptions: [ControlCenterPillOption<UsageGrouping>] {
        UsageGrouping.allCases.map { ControlCenterPillOption(value: $0, title: $0.rawValue) }
    }

    var body: some View {
        let activeGroups = groups.filter { $0.metrics.tokens > 0 }
        let maximum = activeGroups.map(\.metrics.tokens).max() ?? 1
        let totalSum = activeGroups.reduce(Int64(0)) { $0 + $1.metrics.tokens }
        let visibleGroups = showAllRows ? activeGroups : Array(activeGroups.prefix(Self.collapsedLimit))
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "结构与用量分布",
                subtitle: "按维度拆解输入, 输出与缓存占比, 悬浮查看精确数值",
                symbol: "square.stack.3d.up.fill",
                tint: .indigo
            ) {
                ControlCenterPillPicker(options: groupingOptions, selection: $grouping)
            }
            legendRow
            if activeGroups.isEmpty {
                Text("当前筛选条件下暂无分组用量")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ControlCenterRows(items: visibleGroups, rowHeight: UsageBreakdownRow.height) { group in
                    UsageBreakdownRow(
                        title: displayName(group.name),
                        metrics: group.metrics,
                        maximum: maximum,
                        totalSum: totalSum
                    )
                }
                if activeGroups.count > Self.collapsedLimit {
                    Button(showAllRows ? "收起至前 \(Self.collapsedLimit) 项" : "展开其余 \(activeGroups.count - Self.collapsedLimit) 项") {
                        showAllRows.toggle()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 10)
                    .padding(.top, 2)
                }
            }
        }
        .onChange(of: grouping) {
            showAllRows = false
        }
    }

    private var legendRow: some View {
        HStack(spacing: 16) {
            ForEach(Array(["未缓存输入", "模型输出", "缓存读取", "缓存写入"].enumerated()), id: \.offset) { index, label in
                HStack(spacing: 5) {
                    Circle().fill(UsageTokenBar.colors[index]).frame(width: 7, height: 7)
                    Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private func displayName(_ name: String) -> String {
        switch name {
        case "codex": "Codex"
        case "claude": "Claude Code"
        case "gemini": "Gemini (agy)"
        case "oauth": "OAuth 订阅"
        case "api": "API 密钥"
        case "unknown", "": "未标记"
        default: name
        }
    }
}
