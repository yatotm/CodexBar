import SwiftUI

struct UsageHeatmapGrid: View {
    typealias Metrics = UsageHeatmap.Metrics

    let days: [UsageHeatmapDay?]
    let weeks: [UsageHeatmapPeriod?]
    let mode: UsageHeatmapMode
    @Binding var selection: UsageHeatmapSelection?
    let peakDailyTokens: Int
    let peakWeeklyTokens: Int
    @Environment(\.mainPanelEntranceAnimationsEnabled) private var animatesHeatmapTransitions
    @Environment(\.isMenuHostPresented) private var isMenuHostPresented
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playback = UsageHeatmapPlayback()
    @State private var hoverClearTask: Task<Void, Never>?
    @State private var pointedTile: Int?

    private var animatesTransitions: Bool {
        animatesHeatmapTransitions && !reduceMotion
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: playback.transition == nil || !isMenuHostPresented)) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            let sampleFrame = playback.frameSampler(at: now)
            let restingFrame = UsageHeatmapTransition.Frame.resting(mode)
            tiles(sampling: sampleFrame)
                .onChange(of: pointedTile.flatMap { index -> UsageHeatmapSelection? in
                    let frame = sampleFrame?(UsageHeatmapTransition.tileTimings[index]) ?? restingFrame
                    guard isMenuHostPresented, frame.isSettled, frame.mode == mode else { return nil }
                    return UsageHeatmapSelection.at(column: index / Metrics.rowCount, row: index % Metrics.rowCount, in: days, mode: mode)
                }) { _, target in
                    if let target {
                        activate(target)
                    } else {
                        scheduleDeactivate()
                    }
                }
                .onChange(of: playback.transition.flatMap { playback.pausedAt == nil && now >= $0.endsAt ? $0.startedAt : nil }, initial: true) { _, finished in
                    if let finished, playback.transition?.startedAt == finished {
                        playback.transition = nil
                    }
                }
        }
        .frame(width: Metrics.totalWidth, height: Metrics.gridHeight, alignment: .topLeading)
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard isMenuHostPresented else { return }
            switch phase {
            case let .active(point):
                pointedTile = Metrics.gridPosition(at: point).map { $0.column * Metrics.rowCount + $0.row }
            case .ended:
                pointedTile = nil
            }
        }
        .onChange(of: isMenuHostPresented, initial: true) { _, presented in
            playback.setPresented(presented, mode: mode, animated: animatesTransitions, at: ProcessInfo.processInfo.systemUptime)
            if !presented {
                pointedTile = nil
                cancelHoverClearTask()
                selection = nil
            }
        }
        .onChange(of: mode) { oldMode, _ in
            guard isMenuHostPresented else { return }
            cancelHoverClearTask()
            selection = nil
            playback.switchMode(from: oldMode, to: mode, animated: animatesTransitions, at: ProcessInfo.processInfo.systemUptime)
        }
        .onChange(of: animatesTransitions) { _, enabled in
            if !enabled {
                playback.transition = nil
            }
        }
        .onDisappear {
            pointedTile = nil
            cancelHoverClearTask()
            selection = nil
        }
    }

    func tiles(sampling sampleFrame: ((UsageHeatmapTransition.TileTiming) -> UsageHeatmapTransition.Frame)?) -> some View {
        let restingFrame = UsageHeatmapTransition.Frame.resting(mode)
        return HStack(alignment: .top, spacing: Metrics.squareSpacing) {
            ForEach(0 ..< Metrics.columnCount, id: \.self) { column in
                VStack(spacing: Metrics.squareSpacing) {
                    ForEach(0 ..< Metrics.rowCount, id: \.self) { row in
                        let timing = UsageHeatmapTransition.tileTimings[column * Metrics.rowCount + row]
                        HeatmapJellySquare(frame: sampleFrame?(timing) ?? restingFrame) { displayedMode, cornerRadius in
                            square(column: column, row: row, displayedMode: displayedMode, cornerRadius: cornerRadius)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func square(column: Int, row: Int, displayedMode: UsageHeatmapMode, cornerRadius: CGFloat) -> some View {
        let index = column * Metrics.rowCount + row
        let day = days.indices.contains(index) ? days[index] : nil
        let week = weeks.indices.contains(column) ? weeks[column] : nil
        let isWeekly = displayedMode == .weekly
        if let value = isWeekly ? week?.day : day {
            let target = UsageHeatmapSelection(dateID: value.id, mode: displayedMode)
            let filled = isWeekly && row >= Metrics.rowCount - (week?.filledRowCount(peakTokens: peakWeeklyTokens) ?? 0)
            let tokenState = isWeekly ? value.tokenCount.map { UsageHeatmapTokenState.available(filled ? $0 : 0) } ?? value.tokenState : value.tokenState
            let percent = isWeekly ? (filled ? 1.0 : 0.0) : Double(value.tokensForHeatmap) / Double(max(1, peakDailyTokens))
            let label = value.tokenCount.map { "\($0) Token" } ?? String(localized: "common.empty.no-data")
            UsageHeatmapSquare(tokenState: tokenState, percent: percent, isHovered: displayedMode == mode && selection == target, cornerRadius: cornerRadius)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(value.startDate)\(isWeekly ? " ~ " + (week?.endDate ?? value.startDate) : ""), \(label)")
                .accessibilityAddTraits(.isButton)
                .accessibilityHidden(displayedMode != mode || (isWeekly && row != 0))
                .accessibilityAction { select(target, column: column, row: row) }
                .onTapGesture { select(target, column: column, row: row) }
        }
    }

    private func select(_ target: UsageHeatmapSelection, column: Int, row: Int) {
        guard target.mode == mode, isSquareInteractive(column: column, row: row) else { return }
        activate(target)
    }

    private func isSquareInteractive(column: Int, row: Int) -> Bool {
        guard isMenuHostPresented else { return false }
        guard let sampleFrame = playback.frameSampler(at: ProcessInfo.processInfo.systemUptime) else { return true }
        let timing = UsageHeatmapTransition.tileTimings[column * Metrics.rowCount + row]
        let frame = sampleFrame(timing)
        return frame.isSettled && frame.mode == mode
    }

    private func activate(_ target: UsageHeatmapSelection) {
        cancelHoverClearTask()
        guard selection != target else { return }
        withAnimation(.easeInOut(duration: Metrics.hoverFadeDuration)) {
            selection = target
        }
    }

    private func scheduleDeactivate() {
        guard selection != nil, hoverClearTask == nil else { return }
        hoverClearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Metrics.hoverExitGraceMilliseconds))
            guard !Task.isCancelled else {
                return
            }

            hoverClearTask = nil
            withAnimation(.easeInOut(duration: Metrics.hoverFadeDuration)) {
                selection = nil
            }
        }
    }

    private func cancelHoverClearTask() {
        hoverClearTask?.cancel()
        hoverClearTask = nil
    }
}

struct UsageHeatmapPlayback {
    var transition: UsageHeatmapTransition?
    private(set) var pausedAt: TimeInterval?

    mutating func setPresented(_ presented: Bool, mode: UsageHeatmapMode, animated: Bool, at now: TimeInterval) {
        // 关闭时从当前帧淡出, 重开时从所选模式重新入场
        pausedAt = presented ? nil : now
        if presented {
            transition = animated ? UsageHeatmapTransition(to: mode, from: nil, interrupting: nil, at: now) : nil
        }
    }

    mutating func switchMode(from oldMode: UsageHeatmapMode, to mode: UsageHeatmapMode, animated: Bool, at now: TimeInterval) {
        transition = animated ? UsageHeatmapTransition(to: mode, from: oldMode, interrupting: transition, at: now) : nil
    }

    func frameSampler(at now: TimeInterval) -> ((UsageHeatmapTransition.TileTiming) -> UsageHeatmapTransition.Frame)? {
        transition?.frameSampler(at: pausedAt ?? now)
    }
}

struct UsageHeatmapTransition {
    struct TileTiming {
        let delay: TimeInterval
        let duration: TimeInterval
    }

    struct Frame: Equatable {
        let mode: UsageHeatmapMode
        let scale: Double
        let isSettled: Bool

        var cornerRadius: CGFloat {
            let roundness = UsageHeatmapTransition.ease((1 - scale) / 0.45)
            let circleRadius = UsageHeatmap.Metrics.squareSize / 2
            return 4 + (circleRadius - 4) * roundness
        }

        static func resting(_ mode: UsageHeatmapMode) -> Self {
            Self(mode: mode, scale: 1, isSettled: true)
        }

        fileprivate static func sample(from source: UsageHeatmapMode?, to destination: UsageHeatmapMode, progress: Double) -> Self {
            if progress >= 1 {
                return .resting(destination)
            }
            if let source, progress <= 0 {
                return .resting(source)
            }

            let mode = progress < 0.5 ? source ?? destination : destination
            let scale: Double
            if progress >= 0.8 {
                scale = 1 + 0.06 * UsageHeatmapTransition.ease((1 - progress) / 0.2)
            } else if source != nil, progress < 0.5 {
                scale = 1 - UsageHeatmapTransition.ease(progress / 0.46)
            } else {
                // 切换日周时在零尺寸换色, 首次入场直接展开
                let start = source == nil ? 0.0 : 0.54
                scale = 1.06 * UsageHeatmapTransition.ease((progress - start) / (0.8 - start))
            }
            return Self(mode: mode, scale: scale, isSettled: false)
        }
    }

    private static let baseDiagonalInterval: TimeInterval = 0.024
    private static let waveWidthInCells = 5.0

    /// 节奏按网格位置只抽取一次, 连续切换和重新开面板时仍沿用
    static let tileTimings: [TileTiming] = {
        let timings = (0 ..< UsageHeatmap.Metrics.columnCount).flatMap { column in
            (0 ..< UsageHeatmap.Metrics.rowCount).map { row in
                let diagonal = column + row
                let delay = Double(diagonal) * baseDiagonalInterval + (diagonal == 0 ? 0 : .random(in: -0.015 ... 0.055))
                let duration = waveWidthInCells * baseDiagonalInterval * Double.random(in: 0.8 ... 1.2)
                return TileTiming(delay: delay, duration: duration)
            }
        }
        guard let lastEnd = timings.map({ $0.delay + $0.duration }).max() else { return [] }
        let timeScale = MenuMetrics.contentEntranceDuration / lastEnd
        return timings.map { TileTiming(delay: $0.delay * timeScale, duration: $0.duration * timeScale) }
    }()

    let startedAt: TimeInterval
    private let target: UsageHeatmapMode
    private let sourceMode: UsageHeatmapMode?
    private let startOffset: TimeInterval

    private var targetOffset: TimeInterval {
        // 零点是原模式或空网格, 负方向展开日数据, 正方向展开周数据
        if target == sourceMode {
            return 0
        }
        return target == .daily ? -MenuMetrics.contentEntranceDuration : MenuMetrics.contentEntranceDuration
    }

    var endsAt: TimeInterval {
        startedAt + abs(targetOffset - startOffset)
    }

    init(to mode: UsageHeatmapMode, from oldMode: UsageHeatmapMode?, interrupting previous: Self?, at now: TimeInterval) {
        startedAt = now
        target = mode
        if oldMode != nil, let previous, now < previous.endsAt {
            // 反向播放原时间线, 每格的延迟和换色过程一起倒放
            sourceMode = previous.sourceMode
            startOffset = previous.playhead(at: now)
        } else {
            sourceMode = oldMode
            startOffset = 0
        }
    }

    func frameSampler(at now: TimeInterval) -> (TileTiming) -> Frame {
        guard now < endsAt else {
            let frame = Frame.resting(target)
            return { _ in frame }
        }
        let time = playhead(at: now)
        let destination: UsageHeatmapMode = time <= 0 ? .daily : .weekly
        let elapsed = abs(time)
        return { timing in
            Frame.sample(from: sourceMode, to: destination, progress: (elapsed - timing.delay) / timing.duration)
        }
    }

    fileprivate static func ease(_ fraction: Double) -> Double {
        let t = min(1, max(0, fraction))
        return t * t * (3 - 2 * t)
    }

    private func playhead(at now: TimeInterval) -> TimeInterval {
        let elapsed = max(0, now - startedAt)
        return targetOffset < startOffset ? max(targetOffset, startOffset - elapsed) : min(targetOffset, startOffset + elapsed)
    }
}

private struct HeatmapJellySquare<Content: View>: View {
    let frame: UsageHeatmapTransition.Frame
    @ViewBuilder let content: (UsageHeatmapMode, CGFloat) -> Content

    var body: some View {
        Color.clear
            .frame(width: UsageHeatmap.Metrics.squareSize, height: UsageHeatmap.Metrics.squareSize)
            .overlay {
                if frame.scale > 0 {
                    content(frame.mode, frame.cornerRadius)
                        .animation(nil) { square in
                            square
                                .scaleEffect(frame.scale)
                                .opacity(min(1, frame.scale))
                        }
                        .transition(.identity)
                }
            }
    }
}

/// 单个热力图方块, 蓝色透明度表示当天 token 强度, 中性色表示 token 数据不可用
private struct UsageHeatmapSquare: View {
    let tokenState: UsageHeatmapTokenState
    let percent: Double
    let isHovered: Bool
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(fillColor)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(borderColor, lineWidth: isHovered ? 1.2 : 0.7)
            }
            .shadow(color: shadowColor, radius: isHovered ? 5 : 0, y: isHovered ? 2 : 0)
            .scaleEffect(isHovered ? 1.08 : 1)
            .frame(width: UsageHeatmap.Metrics.squareSize, height: UsageHeatmap.Metrics.squareSize)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .animation(.snappy(duration: 0.14), value: isHovered)
    }

    private var clampedPercent: Double {
        min(max(percent, 0), 1)
    }

    private var fillColor: Color {
        guard tokenState.count != nil else {
            return Color.secondary.opacity(isHovered ? 0.12 : 0.05)
        }
        guard (tokenState.count ?? 0) > 0 else {
            return tint.opacity(isHovered ? 0.16 : 0.08)
        }

        let intensity = pow(clampedPercent, 0.62)
        let opacity = 0.18 + intensity * 0.68
        return tint.opacity(isHovered ? min(opacity + 0.10, 1.0) : opacity)
    }

    private var borderColor: Color {
        guard tokenState.count != nil else {
            return Color.secondary.opacity(isHovered ? 0.42 : 0.12)
        }
        if isHovered {
            return tint.opacity(0.78)
        }

        return tint.opacity((tokenState.count ?? 0) > 0 ? 0.18 : 0.10)
    }

    private var shadowColor: Color {
        tokenState.count == nil ? .clear : tint.opacity(0.22)
    }

    private var tint: Color {
        colorScheme == .dark ? CodexDarkPalette.heatmap : .blue
    }
}
