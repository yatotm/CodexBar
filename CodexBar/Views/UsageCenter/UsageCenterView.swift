import Charts
import Combine
import SwiftUI

@MainActor
final class ControlCenterSheetState: ObservableObject {
    @Published var editingSource: UsageSource?
    @Published var deletingSource: UsageSource?
    @Published var showAddProbeSheet = false
}

/// 隔离高频设备心跳与状态更新, 仅在画布真正需要重绘的字段发生变化时发布变更
@MainActor
final class ControlCenterCanvasState: ObservableObject {
    struct ScopeFlags: Equatable {
        var activeProviders: [UsageMenuScope]
        var selectedSourceName: String?
        var hasOfflineClaudeNodes: Bool
        var hasOfflineGeminiNodes: Bool
        var showsCodexSubscription: Bool
        var showsClaudeValuation: Bool
        var showsGeminiValuation: Bool
    }

    @Published private(set) var activeSection: ControlCenterSection
    @Published private(set) var filter: UsageFilter
    @Published private(set) var dashboard: UsageDashboard
    @Published private(set) var dashboardFilter: UsageFilter?
    @Published private(set) var centerVisible: Bool
    @Published private(set) var dailyValueRevision: Int
    @Published private(set) var error: String?
    @Published private(set) var isRefreshing: Bool
    @Published private(set) var topologyMode: ControlCenterTopologyMode
    @Published private(set) var claudePeriods: [GeminiValuationPeriod]
    @Published private(set) var geminiPeriods: [GeminiValuationPeriod]
    @Published private(set) var scopeFlags: ScopeFlags

    private var cancellables = Set<AnyCancellable>()

    init(viewModel: UsageCenterViewModel) {
        activeSection = viewModel.activeSection
        filter = viewModel.filter
        dashboard = viewModel.dashboard
        dashboardFilter = viewModel.dashboardFilter
        centerVisible = viewModel.centerVisible
        dailyValueRevision = viewModel.dailyValueRevision
        error = viewModel.error
        isRefreshing = viewModel.isRefreshing
        topologyMode = viewModel.topologyMode
        claudePeriods = viewModel.claudePeriods
        geminiPeriods = viewModel.geminiPeriods
        scopeFlags = Self.computeScopeFlags(
            sources: viewModel.sources,
            topologyMode: viewModel.topologyMode,
            filter: viewModel.filter,
            dashboard: viewModel.dashboard
        )

        viewModel.$activeSection.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.activeSection = value
        }.store(in: &cancellables)

        viewModel.$filter.removeDuplicates().dropFirst().sink { [weak self, weak viewModel] value in
            guard let self, let viewModel else { return }
            filter = value
            refreshScopeFlags(sources: viewModel.sources, topologyMode: topologyMode, filter: value, dashboard: dashboard)
        }.store(in: &cancellables)

        viewModel.$dashboard.removeDuplicates().dropFirst().sink { [weak self, weak viewModel] value in
            guard let self, let viewModel else { return }
            dashboard = value
            refreshScopeFlags(sources: viewModel.sources, topologyMode: topologyMode, filter: filter, dashboard: value)
        }.store(in: &cancellables)

        viewModel.$dashboardFilter.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.dashboardFilter = value
        }.store(in: &cancellables)

        viewModel.$centerVisible.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.centerVisible = value
        }.store(in: &cancellables)

        viewModel.$dailyValueRevision.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.dailyValueRevision = value
        }.store(in: &cancellables)

        viewModel.$error.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.error = value
        }.store(in: &cancellables)

        viewModel.$isRefreshing.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.isRefreshing = value
        }.store(in: &cancellables)

        viewModel.$topologyMode.removeDuplicates().dropFirst().sink { [weak self, weak viewModel] value in
            guard let self, let viewModel else { return }
            topologyMode = value
            refreshScopeFlags(sources: viewModel.sources, topologyMode: value, filter: filter, dashboard: dashboard)
        }.store(in: &cancellables)

        viewModel.$claudePeriods.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.claudePeriods = value
        }.store(in: &cancellables)

        viewModel.$geminiPeriods.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.geminiPeriods = value
        }.store(in: &cancellables)

        viewModel.$sources.dropFirst().sink { [weak self] sources in
            guard let self else { return }
            refreshScopeFlags(sources: sources, topologyMode: topologyMode, filter: filter, dashboard: dashboard)
        }.store(in: &cancellables)
    }

    private func refreshScopeFlags(
        sources: [UsageSource],
        topologyMode: ControlCenterTopologyMode,
        filter: UsageFilter,
        dashboard: UsageDashboard
    ) {
        let next = Self.computeScopeFlags(sources: sources, topologyMode: topologyMode, filter: filter, dashboard: dashboard)
        if scopeFlags != next {
            scopeFlags = next
        }
    }

    private static func computeScopeFlags(
        sources: [UsageSource],
        topologyMode: ControlCenterTopologyMode,
        filter: UsageFilter,
        dashboard: UsageDashboard
    ) -> ScopeFlags {
        let effective = topologyMode == .localOnly ? sources.filter { $0.id == "local" } : sources
        let providers: [UsageMenuScope] = [.codex, .claude, .gemini].filter { scope in
            effective.contains { scope.includes($0) }
        }
        let selectedName = filter.sourceID.isEmpty ? nil : effective.first { $0.id == filter.sourceID }?.name
        let hasOfflineClaude = topologyMode != .localOnly
            && effective.contains { $0.transport != .ssh && $0.id != "local" && $0.isEnabled && $0.includesClaude && !$0.isOnline }
        let hasOfflineGemini = topologyMode != .localOnly
            && effective.contains { $0.transport != .ssh && $0.id != "local" && $0.isEnabled && $0.includesGemini && !$0.isOnline }
        let showsCodex = if !filter.sourceID.isEmpty {
            dashboard.hasCodexOAuthUsage
        } else {
            effective.contains { $0.isEnabled && $0.includesCodex && $0.allowsCodexSubscriptionHistory }
        }
        let showsClaude = effective.contains { (filter.sourceID.isEmpty || filter.sourceID == $0.id) && UsageMenuScope.claude.includes($0) }
        let showsGemini = effective.contains { (filter.sourceID.isEmpty || filter.sourceID == $0.id) && UsageMenuScope.gemini.includes($0) }
        return ScopeFlags(
            activeProviders: providers,
            selectedSourceName: selectedName,
            hasOfflineClaudeNodes: hasOfflineClaude,
            hasOfflineGeminiNodes: hasOfflineGemini,
            showsCodexSubscription: showsCodex,
            showsClaudeValuation: showsClaude,
            showsGeminiValuation: showsGemini
        )
    }
}

struct UsageCenterView: View {
    let viewModel: UsageCenterViewModel
    @StateObject private var sheetState = ControlCenterSheetState()
    @StateObject private var canvasState: ControlCenterCanvasState
    @Environment(\.colorScheme) private var colorScheme

    init(viewModel: UsageCenterViewModel) {
        self.viewModel = viewModel
        _canvasState = StateObject(wrappedValue: ControlCenterCanvasState(viewModel: viewModel))
    }

    var body: some View {
        HStack(spacing: 0) {
            ControlCenterSidebarView(viewModel: viewModel, sheetState: sheetState)
                .frame(width: 234)
                .background(ControlCenterVibrancySidebar())
            Rectangle()
                .fill(ControlCenterPalette.cardBorder(colorScheme))
                .frame(width: 1)
            VStack(spacing: 0) {
                ControlCenterHeaderView(viewModel: viewModel, canvasState: canvasState, sheetState: sheetState)
                Rectangle()
                    .fill(ControlCenterPalette.subtleBorder(colorScheme))
                    .frame(height: 1)
                ControlCenterDetailHostView(viewModel: viewModel, canvasState: canvasState, sheetState: sheetState)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ControlCenterPalette.canvasBackground(colorScheme))
        }
        .ignoresSafeArea(.container, edges: .top)
    }
}

// MARK: - 侧边栏导航

private struct SidebarDeviceSnapshot: Identifiable, Equatable {
    let source: UsageSource
    let errorText: String?
    let hasLastSuccess: Bool
    let lastSuccessTimeText: String?

    var id: String {
        source.id
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.collectionConfiguration == rhs.source.collectionConfiguration
            && lhs.source.isOnline == rhs.source.isOnline
            && lhs.source.platformName == rhs.source.platformName
            && lhs.errorText == rhs.errorText
            && lhs.hasLastSuccess == rhs.hasLastSuccess
            && lhs.lastSuccessTimeText == rhs.lastSuccessTimeText
    }

    static func make(source: UsageSource, status: UsageSourceStatus?) -> Self {
        Self(
            source: source,
            errorText: status?.error,
            hasLastSuccess: status?.lastSuccess != nil,
            lastSuccessTimeText: source.transport == .probe || source.transport == .local ? nil : status?.lastSuccess.map { $0.formatted(date: .omitted, time: .shortened) }
        )
    }
}

/// 隔离侧边栏订阅, 避免后台 3s 轮询与秒级探针心跳反复触发 NSVisualEffectView 重绘
@MainActor
private final class ControlCenterSidebarState: ObservableObject {
    @Published private(set) var activeSection: ControlCenterSection
    @Published private(set) var selectedSourceID: String
    @Published private(set) var topologyMode: ControlCenterTopologyMode
    @Published private(set) var hubStatusText: String
    @Published private(set) var hubHealthy: Bool?
    @Published private(set) var automaticRefresh: Bool
    @Published private(set) var isRefreshing: Bool
    @Published private(set) var onlineNodesBadge: String
    @Published private(set) var devices: [SidebarDeviceSnapshot]

    private var cancellables = Set<AnyCancellable>()

    init(viewModel: UsageCenterViewModel) {
        activeSection = viewModel.activeSection
        selectedSourceID = viewModel.filter.sourceID
        topologyMode = viewModel.topologyMode
        hubStatusText = viewModel.hubStatusText
        hubHealthy = viewModel.hubHealthy
        automaticRefresh = viewModel.automaticRefresh
        isRefreshing = viewModel.isRefreshing
        let initial = Self.buildDeviceState(sources: viewModel.effectiveSources, statuses: viewModel.statuses)
        onlineNodesBadge = initial.badge
        devices = initial.devices

        viewModel.$activeSection.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.activeSection = value
        }.store(in: &cancellables)

        viewModel.$filter.map(\.sourceID).removeDuplicates().dropFirst().sink { [weak self] value in
            self?.selectedSourceID = value
        }.store(in: &cancellables)

        viewModel.$topologyMode.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.topologyMode = value
        }.store(in: &cancellables)

        viewModel.$hubStatusText.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.hubStatusText = value
        }.store(in: &cancellables)

        viewModel.$hubHealthy.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.hubHealthy = value
        }.store(in: &cancellables)

        viewModel.$automaticRefresh.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.automaticRefresh = value
        }.store(in: &cancellables)

        viewModel.$isRefreshing.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.isRefreshing = value
        }.store(in: &cancellables)

        viewModel.nodeUpdates.dropFirst().sink { [weak self] sources, statuses in
            self?.refreshDevices(sources: sources, statuses: statuses)
        }.store(in: &cancellables)
    }

    private func refreshDevices(sources: [UsageSource], statuses: [String: UsageSourceStatus]) {
        let next = Self.buildDeviceState(sources: sources, statuses: statuses)
        if onlineNodesBadge != next.badge {
            onlineNodesBadge = next.badge
        }
        if devices != next.devices {
            devices = next.devices
        }
    }

    private static func buildDeviceState(
        sources: [UsageSource],
        statuses: [String: UsageSourceStatus]
    ) -> (badge: String, devices: [SidebarDeviceSnapshot]) {
        let enabled = sources.filter { $0.isEnabled && $0.transport != .ssh }
        let online = enabled.filter { src in
            if src.transport == .local {
                return true
            }
            if src.transport == .probe {
                return src.isOnline
            }
            return statuses[src.id]?.error == nil && statuses[src.id]?.lastSuccess != nil
        }.count
        let snapshots = sources.map { SidebarDeviceSnapshot.make(source: $0, status: statuses[$0.id]) }
        return ("\(online)/\(enabled.count)", snapshots)
    }
}

struct ControlCenterSidebarView: View {
    let viewModel: UsageCenterViewModel
    let sheetState: ControlCenterSheetState
    @StateObject private var state: ControlCenterSidebarState
    @Environment(\.colorScheme) private var colorScheme

    init(viewModel: UsageCenterViewModel, sheetState: ControlCenterSheetState) {
        self.viewModel = viewModel
        self.sheetState = sheetState
        _state = StateObject(wrappedValue: ControlCenterSidebarState(viewModel: viewModel))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                sidebarSectionTitle("工作区")
                VStack(spacing: 3) {
                    SidebarNavRow(
                        title: "用量总览",
                        subtitle: "全设备汇总与估值",
                        symbol: "chart.bar.xaxis",
                        tint: .accentColor,
                        isSelected: state.activeSection == .usage && state.selectedSourceID.isEmpty,
                        badge: nil
                    ) {
                        viewModel.filter.sourceID = ""
                        viewModel.activeSection = .usage
                    }
                    SidebarNavRow(
                        title: "每日价值",
                        subtitle: "按模型与登录方式估价",
                        symbol: "calendar.badge.clock",
                        tint: .teal,
                        isSelected: state.activeSection == .dailyValue,
                        badge: nil
                    ) {
                        viewModel.activeSection = .dailyValue
                        viewModel.filter.sourceID = ""
                    }
                    SidebarNavRow(
                        title: "节点与部署",
                        subtitle: state.topologyMode.title,
                        symbol: "antenna.radiowaves.left.and.right",
                        tint: .indigo,
                        isSelected: state.activeSection == .deployment,
                        badge: state.onlineNodesBadge
                    ) {
                        viewModel.activeSection = .deployment
                    }
                }
                sidebarSectionTitle("监控设备")
            }
            .padding(.top, 44)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            ControlCenterScrollView(drawsBackground: false) {
                VStack(spacing: 3) {
                    ForEach(state.devices) { device in
                        let source = device.source
                        SidebarDeviceRow(
                            device: device,
                            isSelected: state.activeSection == .usage && state.selectedSourceID == source.id,
                            canEdit: !state.isRefreshing,
                            onSelect: {
                                viewModel.filter.sourceID = source.id
                                viewModel.activeSection = .usage
                            },
                            onConfigure: {
                                if source.transport == .probe || source.transport == .ssh {
                                    viewModel.activeSection = .deployment
                                } else {
                                    sheetState.editingSource = viewModel.source(id: source.id)
                                }
                            }
                        )
                        .contextMenu {
                            if source.transport == .probe || source.transport == .ssh {
                                Button("前往节点与部署管理") { viewModel.activeSection = .deployment }
                            } else {
                                Button("目录与高级设置") { sheetState.editingSource = viewModel.source(id: source.id) }
                                    .disabled(state.isRefreshing)
                            }
                            if source.id != "local" {
                                Divider()
                                Button("移除节点", role: .destructive) { sheetState.deletingSource = viewModel.source(id: source.id) }
                                    .disabled(state.isRefreshing)
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
            sidebarFooter
        }
    }

    private func sidebarSectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
    }

    private var sidebarFooter: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ControlCenterPalette.subtleBorder(colorScheme))
                .frame(height: 1)
            HStack(spacing: 8) {
                Circle()
                    .fill(hubIndicatorColor)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.topologyMode.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(state.hubStatusText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Menu {
                    Toggle("每 5 分钟自动刷新", isOn: Binding(
                        get: { state.automaticRefresh },
                        set: { viewModel.automaticRefresh = $0 }
                    ))
                    Divider()
                    Button("切换部署架构…") { viewModel.activeSection = .deployment }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24)
                .help("同步与刷新设置")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
    }

    private var hubIndicatorColor: Color {
        if state.topologyMode == .localOnly {
            return ControlCenterPalette.codex
        }
        guard let healthy = state.hubHealthy else { return .secondary }
        return healthy ? .green : .orange
    }
}

// MARK: - 顶部统一标题与操作栏

struct ControlCenterHeaderView: View {
    let viewModel: UsageCenterViewModel
    @ObservedObject var canvasState: ControlCenterCanvasState
    let sheetState: ControlCenterSheetState

    private var authSelection: Binding<String> {
        Binding(
            get: { canvasState.filter.authentication },
            set: { viewModel.filter.authentication = $0 }
        )
    }

    private var authOptions: [ControlCenterPillOption<String>] {
        [ControlCenterPillOption(value: "", title: "全部凭据")]
            + UsageAuthentication.allCases.map { ControlCenterPillOption(value: $0.rawValue, title: $0.title) }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(headerSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if canvasState.activeSection != .deployment {
                ControlCenterPillPicker(options: authOptions, selection: authSelection)
            } else if canvasState.topologyMode != .localOnly {
                Button {
                    sheetState.showAddProbeSheet = true
                } label: {
                    Label("添加探针节点", systemImage: "plus")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            refreshActionControl
        }
        .padding(.horizontal, 22)
        .frame(height: 56)
    }

    private var headerTitle: String {
        if canvasState.activeSection == .dailyValue {
            return "每日用量价值"
        }
        if canvasState.activeSection == .deployment {
            return "节点与部署架构"
        }
        if canvasState.filter.sourceID.isEmpty {
            return "全部节点 · 用量统计"
        }
        return (canvasState.scopeFlags.selectedSourceName ?? "监控设备") + " · 用量统计"
    }

    private var headerSubtitle: String {
        if canvasState.activeSection == .dailyValue {
            return "全部节点 · UTC 自然日 · 按标准 API 单价折算与多维构成分析"
        }
        if canvasState.activeSection == .deployment {
            return "零 Hooks 单向签名探针 · 支持按机器独立配置监控渠道"
        }
        return "UTC 自然日对齐 · 跨设备记录自动去重 · 订阅价值按当前登录账号独立核算"
    }

    @ViewBuilder
    private var refreshActionControl: some View {
        if canvasState.isRefreshing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Button("停止") { viewModel.cancelRefresh() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        } else {
            Button {
                viewModel.refresh(manual: true)
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut("r", modifiers: .command)
            .help("立即同步最新数据 (⌘R)")
        }
    }
}

// MARK: - 主内容区宿主

struct ControlCenterDetailHostView: View {
    let viewModel: UsageCenterViewModel
    @ObservedObject var canvasState: ControlCenterCanvasState
    @ObservedObject var sheetState: ControlCenterSheetState

    var body: some View {
        Group {
            switch canvasState.activeSection {
            case .deployment:
                ControlCenterDeploymentView(
                    viewModel: viewModel,
                    editingSource: $sheetState.editingSource,
                    deletingSource: $sheetState.deletingSource,
                    showAddProbeSheet: $sheetState.showAddProbeSheet
                )
            case .dailyValue:
                VStack(spacing: 0) {
                    ControlCenterFilterToolbar(
                        activeProviders: canvasState.scopeFlags.activeProviders,
                        provider: Binding(
                            get: { canvasState.filter.provider },
                            set: { viewModel.filter.provider = $0 }
                        ),
                        days: Binding(
                            get: { canvasState.filter.days },
                            set: { viewModel.filter.days = $0 }
                        )
                    )
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
                    if let error = canvasState.error {
                        ControlCenterErrorBanner(message: error)
                            .padding(.horizontal, 22)
                            .padding(.bottom, 8)
                    }
                    UsageDailyValueView(
                        filter: canvasState.filter.dailyValueFilter,
                        revision: canvasState.dailyValueRevision,
                        visible: canvasState.centerVisible,
                        load: { filter in try await viewModel.dailyValues(for: filter) }
                    )
                }
            case .usage:
                UsageOverviewCanvas(viewModel: viewModel, canvasState: canvasState)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $sheetState.editingSource) { source in
            UsageSourceEditor(viewModel: viewModel, source: source)
        }
        .alert("移除监控节点?", isPresented: Binding(
            get: { sheetState.deletingSource != nil },
            set: {
                if !$0 {
                    sheetState.deletingSource = nil
                }
            }
        ), presenting: sheetState.deletingSource) { source in
            Button("取消", role: .cancel) {}
            Button(source.transport == .probe ? "删除中枢节点及历史" : "移除本机来源", role: .destructive) {
                Task { await viewModel.remove(source) }
            }
        } message: { source in
            if source.transport == .probe {
                Text("将从当前中枢删除 \(source.name) (\(source.id)) 及其共享用量历史, 其他客户端也会受影响. 中枢确认后将清除本机缓存和密钥. 此操作无法撤销, 如需保留历史请改用停用开关")
            } else {
                Text("将移除 \(source.name) 在本机的统计缓存和关联密钥")
            }
        }
    }
}

// MARK: - 通用筛选与提示栏

private struct ControlCenterFilterToolbar: View {
    let activeProviders: [UsageMenuScope]
    @Binding var provider: String
    @Binding var days: Int

    private var providerOptions: [ControlCenterPillOption<String>] {
        let scopes: [UsageMenuScope] = activeProviders.count <= 1 ? (activeProviders.isEmpty ? [.codex] : activeProviders) : ([.all] + activeProviders)
        return scopes.map { scope in
            let dot: Color? = switch scope {
            case .all: nil
            case .codex: ControlCenterPalette.codex
            case .claude: ControlCenterPalette.claude
            case .gemini: ControlCenterPalette.gemini
            }
            return ControlCenterPillOption(value: scope.rawValue, title: scope.title, dotColor: dot)
        }
    }

    private var dayOptions: [ControlCenterPillOption<Int>] {
        [
            ControlCenterPillOption(value: 1, title: "今天"),
            ControlCenterPillOption(value: 7, title: "7 天"),
            ControlCenterPillOption(value: 30, title: "30 天"),
            ControlCenterPillOption(value: 90, title: "90 天"),
            ControlCenterPillOption(value: 210, title: "210 天")
        ]
    }

    var body: some View {
        HStack(spacing: 12) {
            if providerOptions.count > 1 {
                ControlCenterPillPicker(options: providerOptions, selection: $provider)
            }
            Spacer(minLength: 8)
            ControlCenterPillPicker(options: dayOptions, selection: $days)
        }
    }
}

private struct ControlCenterErrorBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.8)
        }
    }
}

// MARK: - 用量统计主画布

private struct UsageOverviewCanvas: View {
    let viewModel: UsageCenterViewModel
    @ObservedObject var canvasState: ControlCenterCanvasState

    private var activeChartAccent: Color {
        ControlCenterPalette.providerAccent(canvasState.filter.provider)
    }

    var body: some View {
        ControlCenterScrollView(tracksContentHeight: true, scrollResetKey: canvasState.filter.sourceID) {
            VStack(alignment: .leading, spacing: 16) {
                ControlCenterFilterToolbar(
                    activeProviders: canvasState.scopeFlags.activeProviders,
                    provider: Binding(
                        get: { canvasState.filter.provider },
                        set: { viewModel.filter.provider = $0 }
                    ),
                    days: Binding(
                        get: { canvasState.filter.days },
                        set: { viewModel.filter.days = $0 }
                    )
                )
                if let error = canvasState.error {
                    ControlCenterErrorBanner(message: error)
                }
                if canvasState.dashboardFilter == canvasState.filter {
                    bentoSummarySection
                    UsageDailyChart(days: canvasState.dashboard.days, accentColor: activeChartAccent)
                        .equatable()
                        .padding(16)
                        .usageCenterCard()
                    UsageBreakdownView(
                        groups: canvasState.dashboard.groups,
                        grouping: Binding(
                            get: { canvasState.filter.grouping },
                            set: { viewModel.filter.grouping = $0 }
                        )
                    )
                    .padding(16)
                    .usageCenterCard()
                    valuationSections
                    UsageQuotaSectionCard(viewModel: viewModel, filter: canvasState.filter)
                    recentActivityCard
                } else if canvasState.error == nil {
                    ProgressView("正在汇总统计数据…")
                        .frame(maxWidth: .infinity, minHeight: 220)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
        }
    }

    private var bentoSummarySection: some View {
        let metrics = canvasState.dashboard.totals
        let cachedTotal = metrics.cacheRead + metrics.cacheWrite
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ControlCenterBentoMetricCard(
                    title: "已采集 Token",
                    value: metrics.tokens.formatted(.number.notation(.compactName)),
                    detail: "输出 \(metrics.output.formatted(.number.notation(.compactName))) · 缓存 \(cachedTotal.formatted(.number.notation(.compactName)))",
                    symbol: "sparkles.rectangle.stack.fill",
                    tint: activeChartAccent
                )
                ControlCenterBentoMetricCard(
                    title: "活跃会话",
                    value: metrics.sessions.formatted(.number.notation(.compactName)),
                    detail: "子智能体 \(metrics.subagents.formatted(.number.notation(.compactName))) 次",
                    symbol: "bubble.left.and.bubble.right.fill",
                    tint: Color(hex: 0x10B981)
                )
                ControlCenterBentoMetricCard(
                    title: "对话总轮次",
                    value: metrics.turns.formatted(.number.notation(.compactName)),
                    detail: canvasState.dashboard.longestTurnMs.map { "最长单轮 \($0 / 1000)s" } ?? "自动剔除重复事件",
                    symbol: "arrow.triangle.2.circlepath.circle.fill",
                    tint: Color(hex: 0x8B5CF6)
                )
                ControlCenterBentoMetricCard(
                    title: "工具调用",
                    value: metrics.tools.formatted(.number.notation(.compactName)),
                    detail: "上下文压缩 \(metrics.compactions.formatted(.number.notation(.compactName))) 次",
                    symbol: "wrench.and.screwdriver.fill",
                    tint: Color(hex: 0xF59E0B)
                )
            }
            .fixedSize(horizontal: false, vertical: true)
            secondaryMetricsDrawer(metrics)
        }
    }

    private func secondaryMetricsDrawer(_ metrics: UsageMetrics) -> some View {
        UsageDisclosure(title: "展开详细 Token 构成与运行细分指标") {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    secondaryMetricItem("输入 Token", metrics.input)
                    secondaryMetricItem("输出 Token", metrics.output)
                    secondaryMetricItem("缓存读取", metrics.cacheRead)
                    secondaryMetricItem("缓存写入", metrics.cacheWrite)
                }
                GridRow {
                    secondaryMetricItem("子智能体启动", metrics.subagents)
                    secondaryMetricItem("上下文压缩", metrics.compactions)
                    secondaryMetricItem("权限审批请求", metrics.permissions > 0 ? metrics.permissions : nil)
                    secondaryMetricItem("最长单轮秒数", canvasState.dashboard.longestTurnMs.map { $0 / 1000 })
                }
            }
            .padding(.top, 10)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .usageCenterCard(cornerRadius: 10)
    }

    private func secondaryMetricItem(_ title: String, _ value: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(value?.formatted() ?? "未记录")
                .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var valuationSections: some View {
        if canvasState.filter.authentication.isEmpty || canvasState.filter.authentication == UsageAuthentication.oauth.rawValue {
            let selected = canvasState.filter.provider
            if selected.isEmpty || selected == "codex", canvasState.scopeFlags.showsCodexSubscription {
                UsageAnalyticsView(model: viewModel.analytics)
            }
            if selected.isEmpty || selected == "claude", canvasState.scopeFlags.showsClaudeValuation {
                ProviderValuationView(
                    provider: "claude",
                    title: "Claude 订阅区间价值",
                    subtitle: "跨节点会话去重 · Claude 7d 额度锚定 · API 标准单价外推",
                    pricingURL: URL(string: viewModel.geminiPriceBook.claudeApiSource ?? "https://docs.anthropic.com/en/docs/about-claude/pricing")!,
                    periods: canvasState.claudePeriods,
                    priceBook: viewModel.geminiPriceBook,
                    hasOfflineNodes: canvasState.scopeFlags.hasOfflineClaudeNodes,
                    isRefreshing: canvasState.isRefreshing,
                    onRefresh: { viewModel.refresh() }
                )
            }
            if selected.isEmpty || selected == "gemini", canvasState.scopeFlags.showsGeminiValuation {
                ProviderValuationView(
                    provider: "gemini",
                    title: "Gemini 订阅区间价值",
                    subtitle: "当前登录 Google 账号隔离 · Gemini 7d 额度锚定 · API 标准单价外推",
                    pricingURL: URL(string: viewModel.geminiPriceBook.geminiApiSource ?? "https://ai.google.dev/gemini-api/docs/pricing")!,
                    periods: canvasState.geminiPeriods,
                    priceBook: viewModel.geminiPriceBook,
                    hasOfflineNodes: canvasState.scopeFlags.hasOfflineGeminiNodes,
                    isRefreshing: canvasState.isRefreshing,
                    onRefresh: { viewModel.refresh() }
                )
            }
        }
    }

    private var recentActivityCard: some View {
        let items = Array(canvasState.dashboard.activities.prefix(10))
        return UsageDisclosure(title: "最近记录的任务动态 (\(items.count))") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items) { task in
                    recentActivityRow(task)
                }
                Text("超过 5 分钟没有进展的运行状态显示为待确认; 远程节点与 Claude / Gemini 任务不参与本机 Codex 防睡眠判定")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
            .padding(.top, 8)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(16)
        .usageCenterCard()
    }

    private func recentActivityRow(_ task: UsageActivity) -> some View {
        let accent = ControlCenterPalette.providerAccent(task.provider)
        let stateInfo = activityStateInfo(task)
        return HStack(spacing: 10) {
            Circle().fill(accent).frame(width: 7, height: 7)
            Text(controlCenterGroupName(task.provider))
                .font(.system(size: 11.5, weight: .semibold))
                .frame(width: 88, alignment: .leading)
            Text(task.project)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(task.machine)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.05), in: Capsule())
            Spacer()
            ControlCenterStatusBadge(title: stateInfo.0, color: stateInfo.1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .usageCenterInset(cornerRadius: 8)
    }

    private func activityStateInfo(_ activity: UsageActivity) -> (String, Color) {
        if ["running", "waiting"].contains(activity.state), Date().timeIntervalSince1970 - activity.observedAt > 300 {
            return ("状态待确认", .orange)
        }
        return switch activity.state {
        case "running": ("运行中", .green)
        case "waiting": ("等待批准", .orange)
        case "completed": ("本轮结束", .secondary)
        case "interrupted": ("已中断", .red)
        case "closed": ("会话已结束", .secondary)
        default: ("状态未知", .secondary)
        }
    }
}

// MARK: - 实时额度快照 (仅展开时订阅实时状态)

private struct UsageQuotaSectionCard: View {
    let viewModel: UsageCenterViewModel
    let filter: UsageFilter
    @State private var isQuotaExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { isQuotaExpanded.toggle() } label: {
                ControlCenterSectionHeader(
                    title: "实时额度快照",
                    subtitle: "优先采用最新带重置时间的记录, 跨机器同账号额度不相加",
                    symbol: "gauge.with.dots.needle.33percent",
                    tint: .teal
                ) {
                    Image(systemName: isQuotaExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .padding(16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("实时额度快照")
            .accessibilityValue(isQuotaExpanded ? "已展开" : "已收起")
            if isQuotaExpanded {
                UsageQuotaGridObserver(viewModel: viewModel, filter: filter)
                    .padding([.horizontal, .bottom], 16)
            }
        }
        .usageCenterCard()
    }
}

private struct UsageQuotaGridObserver: View {
    let viewModel: UsageCenterViewModel
    let filter: UsageFilter
    @State private var entries: [QuotaEntry] = []

    private struct QuotaEntry: Identifiable, Equatable {
        let id: String
        let sourceName: String
        let quota: UsageQuotaObservation
    }

    private func visibleQuotas(_ sources: [UsageSource], _ statuses: [String: UsageSourceStatus]) -> [QuotaEntry] {
        var entries: [QuotaEntry] = []
        for source in sources where source.isEnabled {
            guard filter.sourceID.isEmpty || filter.sourceID == source.id else { continue }
            for quota in statuses[source.id]?.quotas ?? [] {
                guard filter.provider.isEmpty || filter.provider == quota.provider else { continue }
                if source.includesProvider(quota.provider) {
                    entries.append(QuotaEntry(id: source.id + ":" + quota.provider, sourceName: source.name, quota: quota))
                }
            }
        }
        let now = Date().timeIntervalSince1970
        let newest = Dictionary(grouping: entries, by: { $0.quota.provider }).mapValues {
            $0.max { $1.quota.isPreferred(over: $0.quota, at: now) }?.id
        }
        return entries.sorted { lhs, rhs in
            let lhsLatest = newest[lhs.quota.provider] == lhs.id
            let rhsLatest = newest[rhs.quota.provider] == rhs.id
            if lhsLatest != rhsLatest {
                return lhsLatest
            }
            if lhs.quota.observedAt != rhs.quota.observedAt {
                return lhs.quota.observedAt > rhs.quota.observedAt
            }
            return lhs.id < rhs.id
        }
    }

    var body: some View {
        grid.onReceive(viewModel.nodeUpdates.map(visibleQuotas).removeDuplicates()) { updated in
            if entries != updated {
                entries = updated
            }
        }
    }

    @ViewBuilder private var grid: some View {
        if entries.isEmpty {
            Text("当前筛选范围内暂无额度观测记录")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        } else {
            let names = UsageQuotaTile.windowNames(for: entries.map(\.quota))
            let rows = stride(from: 0, to: entries.count, by: 2).map { index in
                Array(entries[index ..< min(index + 2, entries.count)])
            }
            VStack(spacing: 10) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, pair in
                    HStack(spacing: 10) {
                        ForEach(pair) { entry in
                            UsageQuotaTile(
                                providerTitle: controlCenterGroupName(entry.quota.provider),
                                sourceName: entry.sourceName,
                                quota: entry.quota,
                                windowNames: names,
                                isPrimary: entries.first { $0.quota.provider == entry.quota.provider }?.id == entry.id
                            )
                        }
                        if pair.count == 1 {
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }
}

private func controlCenterGroupName(_ name: String) -> String {
    switch name {
    case "codex": "Codex"
    case "claude": "Claude Code"
    case "gemini": "Gemini (agy)"
    case "oauth": "OAuth"
    case "api": "API"
    case "unknown", "": "未知"
    default: name
    }
}

struct UsageQuotaTile: View {
    let providerTitle: String
    let sourceName: String
    let quota: UsageQuotaObservation
    let windowNames: [String]
    let isPrimary: Bool

    static func windowNames(for quotas: [UsageQuotaObservation]) -> [String] {
        let standard = ["5h", "7d"]
        let observed = Set(quotas.flatMap { $0.windows.map(\.name) })
        return standard + observed.subtracting(standard).sorted()
    }

    private var accent: Color {
        ControlCenterPalette.providerAccent(quota.provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(providerTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                Text("· " + sourceName)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if isPrimary {
                    ControlCenterStatusBadge(title: "当前采用", color: accent)
                }
            }
            .frame(minHeight: 20)
            ForEach(windowNames, id: \.self) { name in
                let window = quota.windows.first { $0.name == name }
                if name == "5h", let reset = window?.resetsAt, quota.provider == "claude" || quota.provider == "gemini" {
                    TimelineView(.explicit([.distantPast, Date(timeIntervalSince1970: reset)])) { context in
                        windowRow(name: name, window: window, now: max(context.date, .now).timeIntervalSince1970)
                    }
                } else {
                    windowRow(name: name, window: window, now: Date().timeIntervalSince1970)
                }
            }
        }
        .lineLimit(1)
        .padding(12)
        .opacity(isPrimary ? 1.0 : 0.65)
        .usageCenterInset(cornerRadius: 10)
        .help(sourceName + " · 观测时间: " + Date(timeIntervalSince1970: quota.observedAt).formatted())
    }

    private func windowRow(name: String, window: UsageQuotaObservation.Window?, now: Double) -> some View {
        let restored = name == "5h" && quota.fiveHourQuotaRestored(at: now)
        let resetTime = window?.resetsAt.map { Date(timeIntervalSince1970: $0).formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) }
        return HStack(spacing: 8) {
            Text(name.uppercased())
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 26, alignment: .leading)
            if let window {
                let expired = !restored && window.resetsAt.map { $0 <= now } == true
                let remaining = restored ? 100 : max(0, min(100, Int((100 - window.usedPercent).rounded())))
                let barColor = remaining <= 15 ? Color.red : remaining <= 35 ? Color.orange : accent
                ControlCenterProportionalBar(
                    segments: expired ? [] : [.init(fraction: Double(remaining) / 100.0, color: barColor)],
                    trackColor: Color.primary.opacity(0.08),
                    height: 5,
                    segmentGap: 0
                )
                Text(expired ? "待刷新" : "剩 \(remaining)%")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(expired ? .secondary : .primary)
                    .frame(width: 54, alignment: .trailing)
            } else {
                Spacer(minLength: 0)
                Text(name == "5h" && (quota.provider == "claude" || quota.provider == "gemini") ? "--" : "—")
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("暂无额度数据")
            }
            Text(restored ? "—" : resetTime ?? "")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 86, alignment: .trailing)
        }
        .frame(minHeight: 16)
    }
}

// MARK: - 侧边栏条目组件

private struct SidebarNavRow: View {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let isSelected: Bool
    let badge: String?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isSelected ? .white : tint)
                    .frame(width: 26, height: 26)
                    .background(
                        isSelected ? tint : tint.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isSelected ? tint : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : isHovered ? Color.primary.opacity(0.05) : .clear,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct SidebarDeviceRow: View {
    let device: SidebarDeviceSnapshot
    let isSelected: Bool
    let canEdit: Bool
    let onSelect: () -> Void
    let onConfigure: () -> Void
    @State private var isHovered = false

    private var source: UsageSource {
        device.source
    }

    private var iconName: String {
        switch source.transport {
        case .local: "laptopcomputer"
        case .probe: "antenna.radiowaves.left.and.right"
        case .ssh, .https: "server.rack"
        }
    }

    private var dotColor: Color {
        if !source.isEnabled || source.transport == .ssh {
            return .secondary.opacity(0.5)
        }
        if device.errorText != nil {
            return .orange
        }
        if source.transport == .local {
            return .green
        }
        if source.transport == .probe {
            return source.isOnline ? .green : .orange
        }
        return device.hasLastSuccess ? .green : .secondary
    }

    private var subtitleText: String {
        if source.transport == .ssh {
            return "仅保留 SSH 历史"
        }
        if !source.isEnabled {
            return "已停用"
        }
        if let err = device.errorText, !err.isEmpty {
            return err
        }
        if source.transport == .local {
            return "本机实时直读"
        }
        if source.transport == .probe {
            let plat = source.platformName.isEmpty ? "" : " · \(source.platformName)"
            return (source.isOnline ? "探针在线" : "离线待连") + plat
        }
        if let lastTime = device.lastSuccessTimeText {
            return "更新于 " + lastTime
        }
        return "等待首次同步"
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 9) {
                    ZStack(alignment: .bottomTrailing) {
                        Image(systemName: iconName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6.5, height: 6.5)
                            .offset(x: 1.5, y: 1.5)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(source.name)
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitleText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(device.errorText != nil ? Color.orange : .secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered || isSelected {
                Button(action: onConfigure) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canEdit)
                .padding(.trailing, 6)
                .help("管理 \(source.name)")
            }
        }
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : isHovered ? Color.primary.opacity(0.05) : .clear,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .onHover { isHovered = $0 }
    }
}
