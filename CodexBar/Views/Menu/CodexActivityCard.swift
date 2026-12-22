import SwiftUI

/// 本机和远程活动摘要, 使用主面板共享的时间
/// 活动和防睡眠状态由卡片自行观察, 避免刷新整个菜单树
struct CodexActivityCard: View {
    @ObservedObject var activityPresentation: ActivityPresentationModel
    @ObservedObject var presentationState: CodexActivityCenterPresentationState
    @ObservedObject var keepAliveController: KeepAliveController
    let showsUnavailableState: Bool
    let onTaskCenterTap: (ScreenFrameProvider) -> Void
    @Environment(\.mainPanelAnimationsEnabled) private var allowsAnimations
    @Environment(\.isMenuHostPresented) private var isMenuHostPresented
    @State private var frameProvider = ScreenFrameProvider()
    @State private var isHovered = false
    @State private var outgoingContent: ActivityCardContent?

    private var snapshot: CodexActivitySnapshot {
        showsUnavailableState ? .empty : activityPresentation.snapshot
    }

    private var timelineDate: Date {
        presentationState.timelineDate
    }

    private var isTaskCenterPresented: Bool {
        presentationState.isPresented
    }

    /// 卡片显示"暂无数据"时一并隐藏防睡眠徽标, 保持状态一致
    private var showsKeepAliveBadge: Bool {
        keepAliveController.isActivelyPreventingSleep && !showsUnavailableState
    }

    private var keepAliveHelp: String {
        switch keepAliveController.sleepPreventionSource {
        case .external:
            String(localized: "keep-alive.status.disabled-by-other-source")
        case .codexBar, .none:
            if keepAliveController.taskDelay == nil {
                String(localized: "keep-alive.status.active")
            } else {
                String(localized: "keep-alive.status.completion-delay")
            }
        }
    }

    // MARK: - 卡片布局

    var body: some View {
        let content = content(at: timelineDate)
        // 保留同一张卡片的视图身份, 空闲时只禁用交互, 避免打断内容和高度过渡
        Button {
            onTaskCenterTap(frameProvider)
        } label: {
            card(content)
        }
        .buttonStyle(ActivityCardButtonStyle())
        .disabled(!snapshot.hasTaskCenterContent)
        .contentShape(Rectangle())
        .background {
            ScreenFrameReader(provider: frameProvider)
        }
        .onHover { isHovered = $0 }
        .onChange(of: content) { previous, current in
            guard isMenuHostPresented, allowsAnimations, previous.taskID != nil, previous.taskID != current.taskID else { return }
            outgoingContent = previous
        }
        .onChange(of: isMenuHostPresented) { _, visible in
            if !visible {
                outgoingContent = nil
            }
        }
        .task(id: outgoingContent?.taskID) {
            guard outgoingContent != nil else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            // 只在切换任务时短暂交接内容, 每秒时间和 Token 更新不触发整行动画
            withAnimation(allowsAnimations ? .easeInOut(duration: 0.2) : nil) {
                outgoingContent = nil
            }
        }
    }

    private func card(_ content: ActivityCardContent) -> some View {
        cardContent(content)
            .opacity(outgoingContent == nil ? 1 : 0)
            .overlay(alignment: .topLeading) {
                if let outgoingContent {
                    cardContent(outgoingContent)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: content.tokenUsage == nil ? Metrics.height : Metrics.usageHeight, alignment: .top)
            .clipped()
            .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
            .overlay {
                RoundedRectangle(cornerRadius: MenuMetrics.panelCornerRadius, style: .continuous)
                    .strokeBorder(
                        isTaskCenterPresented
                            ? Color.accentColor.opacity(0.55)
                            : Color.primary.opacity(isHovered && snapshot.hasTaskCenterContent ? 0.14 : 0),
                        lineWidth: 1
                    )
                    .animation(.codexStatus, value: isHovered)
                    .animation(.codexStatus, value: isTaskCenterPresented)
            }
    }

    private func cardContent(_ content: ActivityCardContent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            statusRow(content)
                .frame(height: Metrics.height, alignment: .top)

            if let usage = content.tokenUsage {
                VStack(spacing: 8) {
                    LiquidGlassDivider()
                    tokenUsageMetrics(usage)
                }
                .frame(height: Metrics.usageHeight - Metrics.height, alignment: .top)
                .transition(.identity)
            }
        }
        .padding(.horizontal, MenuMetrics.panelPadding)
        .frame(maxWidth: .infinity)
        .id(content.taskID)
        .transaction { $0.animation = nil }
    }

    private func statusRow(_ content: ActivityCardContent) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            CodexActivityStatusIcon(symbolName: content.symbolName, tint: content.tint, fast: content.isFastMode, size: 14)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                Text(content.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.codexLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let detail = content.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .help(content.help ?? content.detail ?? content.title)

            Spacer(minLength: 0)

            if content.isAnonymous {
                CodexActivityAnonymousIcon()
                    .transition(.opacity)
            }

            // 防睡眠只在任务运行期间生效, 所以状态挂在活动卡片上而不是单独占一行
            if showsKeepAliveBadge {
                // 隐藏或关闭动画效果时移除整个旋转视图, 避免保留持续渲染调度
                Group {
                    if allowsAnimations {
                        RotatingKeepAliveSun()
                    } else {
                        Image(systemName: "sun.max.fill")
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.teal)
                .transition(.opacity)
                .help(keepAliveHelp)
            }

            if content.otherTaskCount > 0 {
                Text(verbatim: "+\(content.otherTaskCount)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    // 必须是具体 Color, 层级样式在 numericText 的过渡层里会被重新解析成别的层级
                    .foregroundStyle(Color.codexSecondaryLabel)
                    .contentTransition(.numericText(value: Double(content.otherTaskCount)))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.secondary.opacity(0.12), in: Capsule())
                    .transition(.opacity)
                    .help(String(localized: "activity.summary.other-task-count", defaultValue: "\(content.otherTaskCount, specifier: "%lld")"))
            }
        }
        .padding(.top, 12)
        .animation(.codexStatus, value: showsKeepAliveBadge)
        .animation(.codexStatus, value: content.isAnonymous)
        // 任务数变化会让 +N 增删, 防睡眠徽标跟着横移; 动画只作用于状态行
        .animation(.codexStatus, value: content.otherTaskCount)
    }

    private func tokenUsageMetrics(_ usage: CodexTokenUsage) -> some View {
        HStack(alignment: .top, spacing: 0) {
            tokenMetric("activity.tokens.total", tokens: usage.totalTokens)
            tokenMetric("activity.tokens.input", tokens: usage.inputTokens)
            tokenMetric("activity.tokens.output", tokens: usage.outputTokens)
            tokenMetric("activity.tokens.cached-input", tokens: usage.cachedInputTokens)
            tokenMetric("activity.tokens.cache-write-input", tokens: usage.cacheWriteInputTokens)
            VStack(spacing: 3) {
                Text("activity.tokens.cache-hit-rate")
                    .font(.caption2)
                    .foregroundStyle(Color.codexSecondaryLabel)
                    .minimumScaleFactor(0.65)
                Text(usage.cacheHitRate.map { $0.formatted(.percent.precision(.fractionLength(0 ... 1))) } ?? "—")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.codexLabel)
                    .contentTransition(.numericText(value: usage.cacheHitRate ?? 0))
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            tokenMetric("activity.tokens.reasoning-output", tokens: usage.reasoningOutputTokens)
        }
        .lineLimit(1)
        .animation(.codexStatus, value: usage)
        .accessibilityElement(children: .combine)
        .help("已记录主任务及子 Agent 的用量; 输入包含缓存, 推理包含在输出中; 未提供的字段显示 —")
    }

    private func tokenMetric(_ title: LocalizedStringKey, tokens: Int64?) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(Color.codexSecondaryLabel)
                .minimumScaleFactor(0.65)
            if let tokens {
                TokenCountText(tokens: Int(clamping: tokens), font: .caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.codexLabel)
            } else {
                Text("—").font(.caption2).foregroundStyle(Color.codexSecondaryLabel)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity)
    }

    // MARK: - 展示内容

    private func content(at now: Date) -> ActivityCardContent {
        switch snapshot.primaryActivity {
        case let .waiting(task):
            return activeContent(
                for: task,
                symbolName: "hand.raised.fill",
                tint: .orange,
                fallback: "activity.status.task-waiting-for-approval",
                now: now,
                isWaiting: true
            )
        case let .running(task):
            return activeContent(
                for: task,
                symbolName: "bolt.fill",
                tint: .blue,
                fallback: "common.codex",
                now: now,
                isWaiting: false
            )
        case let .completed(completion):
            let details = CodexActivityDisplayFormat.historyDetailComponents(
                duration: completion.duration,
                relativeText: CodexActivityDisplayFormat.completionRelativeText(completion.completedAt, now: now)
            )
            return ActivityCardContent(
                symbolName: "checkmark.circle.fill",
                tint: .green,
                title: activityTitle(
                    modelName: completion.modelName,
                    effort: completion.effort,
                    machineName: completion.machineName,
                    projectName: completion.projectName,
                    fallback: "activity.status.task-completed"
                ),
                detail: details.joined(separator: " • "),
                otherTaskCount: 0,
                isAnonymous: completion.isAnonymous,
                tokenUsage: completion.tokenUsage,
                taskID: completion.id
            )
        case let .terminated(termination):
            let details = CodexActivityDisplayFormat.historyDetailComponents(
                duration: termination.duration,
                relativeText: CodexActivityDisplayFormat.terminationRelativeText(termination.terminatedAt, now: now)
            )
            return ActivityCardContent(
                symbolName: "xmark.circle.fill",
                tint: .red,
                title: activityTitle(
                    modelName: termination.modelName,
                    effort: termination.effort,
                    machineName: termination.machineName,
                    projectName: termination.projectName,
                    fallback: "activity.status.task-stopped"
                ),
                detail: details.joined(separator: " • "),
                otherTaskCount: 0,
                isAnonymous: termination.isAnonymous,
                tokenUsage: termination.tokenUsage,
                taskID: termination.id
            )
        case .idle:
            return ActivityCardContent(
                symbolName: snapshot.unconfirmedTasks.isEmpty ? "moon.zzz.fill" : "questionmark.circle",
                tint: .secondary,
                title: showsUnavailableState
                    ? String(localized: "common.empty.no-data")
                    : snapshot.unconfirmedTasks.isEmpty ? String(localized: "activity.empty.no-tasks") : "任务状态待确认",
                detail: nil,
                otherTaskCount: 0,
                isAnonymous: false
            )
        }
    }

    private func activeContent(
        for task: CodexActivityTaskSnapshot,
        symbolName: String,
        tint: Color,
        fallback: LocalizedStringResource,
        now: Date,
        isWaiting: Bool
    ) -> ActivityCardContent {
        let details = CodexActivityTaskDetails.components(for: task, now: now, isWaiting: isWaiting)
        return ActivityCardContent(
            symbolName: symbolName,
            tint: tint,
            title: activityTitle(
                modelName: task.modelName,
                effort: task.effort,
                machineName: task.machineName,
                projectName: task.projectName,
                fallback: fallback
            ),
            detail: details.joined(separator: " • "),
            otherTaskCount: otherTaskCount,
            isAnonymous: task.isAnonymous,
            tokenUsage: task.tokenUsage,
            taskID: task.id,
            help: CodexActivityTaskDetails.help(for: task, now: now, isWaiting: isWaiting),
            isFastMode: !isWaiting && task.isFastMode
        )
    }

    private func activityTitle(
        modelName: String?,
        effort: String?,
        machineName: String?,
        projectName: String?,
        fallback: LocalizedStringResource
    ) -> String {
        [
            CodexActivityDisplayFormat.modelMetadata(
                modelName: modelName,
                effort: effort, machineName: machineName
            ),
            projectName ?? String(localized: fallback)
        ]
        .compactMap(\.self)
        .joined(separator: " • ")
    }

    private var otherTaskCount: Int {
        max(0, snapshot.activeCount - 1)
    }

    private enum Metrics {
        static let height: CGFloat = 58
        static let usageHeight: CGFloat = 108
    }
}

// MARK: - 动画

private struct RotatingKeepAliveSun: View {
    @State private var isRotating = false

    var body: some View {
        Image(systemName: "sun.max.fill")
            .rotationEffect(.degrees(isRotating ? 360 : 0))
            .animation(.linear(duration: 2), value: isRotating)
            .onAppear { isRotating = true }
    }
}

// MARK: - 辅助视图与展示模型

/// 悬停和选中效果由卡片绘制, 按钮样式保留原有颜色和透明度
private struct ActivityCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

private struct ActivityCardContent: Equatable {
    let symbolName: String
    let tint: Color
    let title: String
    let detail: String?
    let otherTaskCount: Int
    let isAnonymous: Bool
    var tokenUsage: CodexTokenUsage?
    var taskID: UUID?
    var help: String?
    var isFastMode = false
}

struct CodexActivityStatusIcon: View {
    let symbolName: String
    let tint: Color
    let fast: Bool
    let size: CGFloat

    private var bolt: some View {
        Image(systemName: "bolt.fill")
            .resizable()
            .scaledToFit()
            .frame(width: size * 0.65, height: size)
    }

    var body: some View {
        if fast {
            HStack(spacing: 0) {
                bolt
                bolt
            }
            .foregroundStyle(.orange)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Fast"))
        } else {
            Image(systemName: symbolName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint)
        }
    }
}

struct CodexActivityAnonymousIcon: View {
    var body: some View {
        Image(systemName: "person.crop.circle.dashed")
            // 虚线圆形 symbol 留白较多, 适当放大以接近相邻状态图标的视觉面积
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.orange)
            .help("activity.anonymous.keep-awake-exclusion")
    }
}
