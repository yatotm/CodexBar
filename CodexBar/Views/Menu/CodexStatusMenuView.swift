import Combine
import SwiftUI

extension EnvironmentValues {
    // 持续动画需要显式停用, 不能只依赖 transaction 的动画禁用
    @Entry var mainPanelAnimationsEnabled: Bool = false
    @Entry var mainPanelEntranceAnimationsEnabled: Bool = true
    // 每次打开都重播热力图, 不用更换整个用量区的视图身份
    @Entry var menuPresentationID: UInt?

    var isMenuHostPresented: Bool {
        menuPresentationID != nil
    }
}

/// 菜单面板展示状态, 可见性控制逐秒更新, 展示代次区分快速重开
@MainActor
final class MenuSurfaceVisibilityState: ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var presentationGeneration: UInt = 0

    func beginPresentation() {
        presentationGeneration &+= 1
        isVisible = true
    }

    func endPresentation() {
        isVisible = false
    }
}

/// 每个宿主独立控制动画, 淡出完成前仍保留可见内容的过渡
@MainActor
final class MenuSurfaceAnimationState: ObservableObject {
    @Published var allowsAnimations = false
}

/// 菜单栏弹出面板根视图, 汇总账号; 实时活动; 额度; token; 同步状态和更新时间
struct CodexStatusMenuView: View {
    static let menuWidth: CGFloat = Metrics.padding * 2 + MenuMetrics.panelPadding * 2 + UsageHeatmap.Metrics.totalWidth

    @ObservedObject var viewModel: CodexStatusViewModel
    @ObservedObject var usageCenterViewModel: UsageCenterViewModel
    @ObservedObject var workflowViewModel: WorkflowViewModel
    let serviceStatusMonitor: CodexServiceStatusMonitor
    @ObservedObject var mainPanelSettings: MainPanelSettings
    /// 活动状态与逐秒时间只被活动卡片消费, 由卡片自行观察, 避免 1Hz tick 让整个菜单树每秒重算
    let activityPresentation: ActivityPresentationModel
    // 同 activityPresentation, 交给活动卡片自行观察, 不让 helper 状态变化重算整个菜单树
    let keepAliveController: KeepAliveController
    @ObservedObject var menuSurfaceVisibility: MenuSurfaceVisibilityState
    @ObservedObject var animationState: MenuSurfaceAnimationState
    let activityCenterPresentationState: CodexActivityCenterPresentationState
    let onUsageHeatmapHoverChange: (UsageHeatmapHoverContext?) -> Void
    let onResetCreditsTap: (ScreenFrameProvider) -> Void
    let onActivityCenterTap: (CodexActivityCenterPanelContext) -> Void
    let onScopeChange: () -> Void
    let onOpenUsageDetails: () -> Void
    @EnvironmentObject private var appUpdater: AppUpdater

    var body: some View {
        let scopes = usageCenterViewModel.visibleMenuScopes
        VStack(alignment: .leading, spacing: Metrics.verticalSpacing) {
            if scopes.count > 1 {
                Picker("统计范围", selection: $usageCenterViewModel.menuScope) {
                    ForEach(scopes) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            content
            UsageMenuFooter(viewModel: usageCenterViewModel, onOpenDetails: onOpenUsageDetails)
                .id(usageCenterViewModel.menuScope)
                .id(menuSurfaceVisibility.presentationGeneration)
        }
        .environment(
            \.menuPresentationID,
            animationState.allowsAnimations && menuSurfaceVisibility.isVisible ? menuSurfaceVisibility.presentationGeneration : nil
        )
        .environment(
            \.mainPanelAnimationsEnabled,
            animationState.allowsAnimations && mainPanelSettings.areEntranceAnimationsEnabled
        )
        .environment(
            \.mainPanelEntranceAnimationsEnabled,
            mainPanelSettings.areEntranceAnimationsEnabled
        )
        .padding(Metrics.padding)
        .liquidGlassSurface(cornerRadius: Metrics.surfaceCornerRadius, isOuterSurface: true)
        .animation(Metrics.statusAnimation, value: viewModel.loadState)
        .animation(Metrics.statusAnimation, value: mainPanelSettings.layout)
        .onChange(of: usageCenterViewModel.menuScope) { _, _ in onScopeChange() }
        .transaction { transaction in
            // 已关闭的 NSPopover 仍可能绘制数字过渡, 让字体缓存逐轮增长
            guard !(animationState.allowsAnimations && mainPanelSettings.areEntranceAnimationsEnabled) else {
                return
            }
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

private extension CodexStatusMenuView {
    var isCodexLoading: Bool {
        (usageCenterViewModel.menuScope == .codex || usageCenterViewModel.menuScope == .all)
            && usageCenterViewModel.isProviderEnabledAnywhere(.codex)
            && viewModel.loadState == .loading && viewModel.snapshot == nil
    }

    enum Metrics {
        static let padding: CGFloat = 12
        static let surfaceCornerRadius: CGFloat = 14
        static let verticalSpacing: CGFloat = 10
        static let statusAnimation = Animation.codexStatus
    }

    @ViewBuilder
    var content: some View {
        let visibleSections = mainPanelSettings.layout.visibleSections
        let dataPlaceholderSection = dataPlaceholderSection(in: visibleSections)

        ForEach(visibleSections) { section in
            sectionView(section, dataPlaceholderSection: dataPlaceholderSection)
        }

        if !hasRenderableContent(
            in: visibleSections,
            dataPlaceholderSection: dataPlaceholderSection
        ) {
            EmptyDataPanel(isLoading: isCodexLoading)
        }
    }

    @ViewBuilder
    func sectionView(
        _ section: MainPanelSection,
        dataPlaceholderSection: MainPanelSection?
    ) -> some View {
        switch section {
        case .account:
            scopedAccountSection
        case .activity:
            activitySection
        case .quota:
            scopedQuotaSection(dataPlaceholderSection: dataPlaceholderSection)
        case .usage:
            if usageCenterViewModel.menuScope == .codex {
                usageSection(dataPlaceholderSection: dataPlaceholderSection)
            }
            if usageCenterViewModel.menuScope != .codex, let dashboard = usageCenterViewModel.menuDashboard {
                UsageMenuSummaryView(
                    dashboard: dashboard,
                    onHoverContextChange: onUsageHeatmapHoverChange
                )
                .id(usageCenterViewModel.menuScope)
            }
        case .status:
            if usageCenterViewModel.menuScope == .codex {
                statusSection
            }
        case .serviceStatus:
            if usageCenterViewModel.menuScope == .codex || usageCenterViewModel.menuScope == .all,
               usageCenterViewModel.isProviderEnabledAnywhere(.codex) {
                CodexServiceStatusRow(monitor: serviceStatusMonitor)
            }
        }
    }

    @ViewBuilder
    private var scopedAccountSection: some View {
        switch usageCenterViewModel.menuScope {
        case .claude:
            externalAccountCard(title: "Claude Code", plan: "OAuth")
        case .gemini:
            externalAccountCard(title: "Gemini (agy)", plan: usageCenterViewModel.latestGeminiPlan ?? "OAuth")
        case .all, .codex:
            if usageCenterViewModel.isProviderEnabledAnywhere(.codex) {
                accountSection
            } else if usageCenterViewModel.isProviderEnabledAnywhere(.gemini) {
                externalAccountCard(title: "Gemini (agy)", plan: usageCenterViewModel.latestGeminiPlan ?? "OAuth")
            } else {
                externalAccountCard(title: "Claude Code", plan: "OAuth")
            }
        }
    }

    private func externalAccountCard(title: String, plan: String) -> some View {
        AccountCard(
            title: title,
            isEmail: false,
            plan: plan,
            isRefreshing: usageCenterViewModel.isRefreshing,
            usesCodexIcon: false
        ) {
            usageCenterViewModel.refresh()
        }
    }

    @ViewBuilder
    private func scopedQuotaSection(dataPlaceholderSection: MainPanelSection?) -> some View {
        if usageCenterViewModel.menuScope == .codex || usageCenterViewModel.menuScope == .all,
           usageCenterViewModel.isProviderEnabledAnywhere(.codex) {
            quotaSection(dataPlaceholderSection: dataPlaceholderSection)
        }
        if usageCenterViewModel.menuScope == .claude || usageCenterViewModel.menuScope == .all,
           usageCenterViewModel.isProviderEnabledAnywhere(.claude) {
            ClaudeMenuQuotaView(
                title: "Claude 额度", observation: usageCenterViewModel.latestClaudeQuota,
                weeklyObservation: usageCenterViewModel.claudeWeeklyQuota
            )
            .id("claude-\(usageCenterViewModel.menuScope.rawValue)")
            .id(menuSurfaceVisibility.presentationGeneration)
        }
        if usageCenterViewModel.menuScope == .gemini || usageCenterViewModel.menuScope == .all,
           usageCenterViewModel.isProviderEnabledAnywhere(.gemini) {
            let gemini = usageCenterViewModel.latestGeminiQuota
            ClaudeMenuQuotaView(title: "Gemini 额度", observation: gemini, weeklyObservation: gemini)
                .id("gemini-\(usageCenterViewModel.menuScope.rawValue)")
                .id(menuSurfaceVisibility.presentationGeneration)
        }
    }

    @ViewBuilder
    var accountSection: some View {
        if let snapshot = viewModel.snapshot {
            AccountCard(
                title: snapshot.accountLabel,
                isEmail: snapshot.account.hasEmail,
                plan: snapshot.planLabel,
                isRefreshing: viewModel.isRefreshing,
                onRefresh: { viewModel.refresh(trigger: .manual) }
            )
        } else {
            // 展示用户可处理的账户主链路状态, 其余错误只进日志
            StatusAccountCard(
                loadState: viewModel.loadState,
                isRefreshing: viewModel.isRefreshing,
                onRefresh: { viewModel.refresh(trigger: .manual) }
            )
        }
    }

    @ViewBuilder
    var activitySection: some View {
        if mainPanelSettings.hasActivitySource {
            CodexActivityCard(
                activityPresentation: activityPresentation,
                presentationState: activityCenterPresentationState,
                keepAliveController: keepAliveController,
                showsUnavailableState: false,
                onTaskCenterTap: { anchorProvider in
                    onActivityCenterTap(
                        CodexActivityCenterPanelContext(
                            anchorProvider: anchorProvider,
                            preferredSide: .right
                        )
                    )
                }
            )
        }
    }

    @ViewBuilder
    func quotaSection(dataPlaceholderSection: MainPanelSection?) -> some View {
        if let snapshot = viewModel.snapshot, !snapshot.limits.isEmpty {
            QuotaLimitsSection(
                limits: snapshot.limits,
                credits: snapshot.credits,
                resetCreditsAvailableCount: snapshot.resetCreditsAvailableCount,
                isStale: snapshot.isRateLimitsStale,
                onResetCreditsTap: onResetCreditsTap,
                isOrdinaryUsageRestricted: snapshot.isOrdinaryUsageRestricted
            )
            .id(usageCenterViewModel.menuScope)
            .id(menuSurfaceVisibility.presentationGeneration)
        } else if dataPlaceholderSection == .quota {
            EmptyDataPanel(isLoading: isCodexLoading)
        }
    }

    @ViewBuilder
    func usageSection(dataPlaceholderSection: MainPanelSection?) -> some View {
        if let snapshot = viewModel.snapshot,
           snapshot.usage != nil || !workflowViewModel.snapshot.dailyMetrics.isEmpty {
            UsageSummaryView(
                usage: snapshot.usage,
                workflow: workflowViewModel.snapshot,
                showsWorkflow: !workflowViewModel.snapshot.dailyMetrics.isEmpty,
                isStale: snapshot.isUsageStale,
                recordedDays: usageCenterViewModel.menuDashboards[.codex]?.days ?? [],
                onHoverContextChange: onUsageHeatmapHoverChange
            )
        } else if let dashboard = usageCenterViewModel.menuDashboards[.codex] {
            UsageMenuSummaryView(dashboard: dashboard, onHoverContextChange: onUsageHeatmapHoverChange)
        } else if dataPlaceholderSection == .usage {
            EmptyDataPanel(isLoading: isCodexLoading)
        }
    }

    @ViewBuilder
    var statusSection: some View {
        if let snapshot = viewModel.snapshot {
            updatedAtRow(for: snapshot)
                .padding(.horizontal, MenuMetrics.panelPadding)
                .padding(.vertical, 7)
                .liquidGlassSurface(cornerRadius: MenuMetrics.panelCornerRadius)
        }
    }

    func dataPlaceholderSection(in visibleSections: [MainPanelSection]) -> MainPanelSection? {
        let visibleDataSections = visibleSections.filter { section in
            section == .quota || section == .usage
        }
        guard !visibleDataSections.isEmpty,
              !visibleDataSections.contains(where: hasData(for:)) else {
            return nil
        }

        return visibleDataSections.first
    }

    func hasData(for section: MainPanelSection) -> Bool {
        switch section {
        case .quota:
            viewModel.snapshot?.limits.isEmpty == false
        case .usage:
            viewModel.snapshot?.usage != nil
                || (viewModel.snapshot != nil && !workflowViewModel.snapshot.dailyMetrics.isEmpty)
        case .account, .activity, .status, .serviceStatus:
            false
        }
    }

    func hasRenderableContent(
        in visibleSections: [MainPanelSection],
        dataPlaceholderSection: MainPanelSection?
    ) -> Bool {
        visibleSections.contains { section in
            switch section {
            case .account:
                true
            case .activity:
                mainPanelSettings.hasActivitySource
            case .quota, .usage:
                hasData(for: section) || dataPlaceholderSection == section
            case .status:
                viewModel.snapshot != nil
            case .serviceStatus:
                (usageCenterViewModel.menuScope == .codex || usageCenterViewModel.menuScope == .all)
                    && usageCenterViewModel.isProviderEnabledAnywhere(.codex)
            }
        }
    }

    func updatedAtRow(for snapshot: CodexQuotaSnapshot) -> some View {
        UpdatedAtRow(
            snapshot: snapshot,
            countdownStartedAt: viewModel.autoRefreshCountdownStartedAt ?? snapshot.generatedAt,
            countdownInterval: viewModel.autoRefreshInterval,
            isCountdownActive: menuSurfaceVisibility.isVisible,
            updateMessage: appUpdater.availableUpdateMessage
        )
    }
}
