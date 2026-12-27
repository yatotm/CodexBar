import Combine
import SwiftUI

private struct DeploymentNodeSnapshot: Identifiable, Equatable {
    let source: UsageSource
    let metaSummary: String
    let errorText: String?
    let warnings: [String]

    var id: String {
        source.id
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.id == rhs.source.id
            && lhs.source.name == rhs.source.name
            && lhs.source.transport == rhs.source.transport
            && lhs.source.isEnabled == rhs.source.isEnabled
            && lhs.source.includesCodex == rhs.source.includesCodex
            && lhs.source.includesClaude == rhs.source.includesClaude
            && lhs.source.includesGemini == rhs.source.includesGemini
            && lhs.source.bridgeStatusLine == rhs.source.bridgeStatusLine
            && lhs.source.isOnline == rhs.source.isOnline
            && lhs.source.additionalDirectories == rhs.source.additionalDirectories
            && lhs.metaSummary == rhs.metaSummary
            && lhs.errorText == rhs.errorText
            && lhs.warnings == rhs.warnings
    }

    static func make(source: UsageSource, status: UsageSourceStatus?) -> Self {
        var parts: [String] = []
        if !source.platformName.isEmpty {
            parts.append(source.platformName)
        }
        if !source.probeVersion.isEmpty {
            parts.append("探针 v" + source.probeVersion)
        }
        if !source.detectedProviders.isEmpty {
            parts.append("已安装 " + source.detectedProviders.joined(separator: " / "))
        }
        if let seen = source.lastSeenAt {
            parts.append("最近心跳 " + Date(timeIntervalSince1970: seen).formatted(date: .abbreviated, time: .shortened))
        } else if let last = status?.lastSuccess {
            parts.append("同步于 " + last.formatted(date: .abbreviated, time: .shortened))
        }
        let summary = parts.isEmpty
            ? (source.transport == .local ? "本机原生目录与状态栏无感桥接" : "等待首次探针上报")
            : parts.joined(separator: " · ")
        return Self(
            source: source,
            metaSummary: source.transport == .ssh ? "SSH 采集已停用" : summary,
            errorText: status?.error,
            warnings: status?.warnings ?? []
        )
    }
}

/// 隔离节点与部署页的订阅范围, 过滤高频轮询与秒级心跳时间戳抖动, 保持 120Hz 滚动
@MainActor
private final class ControlCenterDeploymentState: ObservableObject {
    @Published private(set) var topologyMode: ControlCenterTopologyMode
    @Published private(set) var hubHealthy: Bool?
    @Published private(set) var hubStatusText: String
    @Published private(set) var error: String?
    @Published private(set) var remoteHubURL: String
    @Published private(set) var lanPort: Int
    @Published private(set) var localGeminiQuotaProbeEnabled: Bool
    @Published private(set) var localGeminiQuotaProbeFailed: Bool
    @Published private(set) var pendingNodes = Set<String>()
    @Published private(set) var savingHub = false
    @Published private(set) var nodes: [DeploymentNodeSnapshot]

    private var cancellables = Set<AnyCancellable>()

    init(viewModel: UsageCenterViewModel) {
        topologyMode = viewModel.topologyMode
        hubHealthy = viewModel.hubHealthy
        hubStatusText = viewModel.hubStatusText
        error = viewModel.error
        remoteHubURL = viewModel.remoteHubURL
        lanPort = viewModel.lanPort
        localGeminiQuotaProbeEnabled = viewModel.localGeminiQuotaProbeEnabled
        localGeminiQuotaProbeFailed = viewModel.localGeminiQuotaProbeFailed
        nodes = Self.buildNodes(sources: viewModel.effectiveSources, statuses: viewModel.statuses)

        viewModel.$topologyMode.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.topologyMode = value
        }.store(in: &cancellables)

        viewModel.$hubHealthy.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.hubHealthy = value
        }.store(in: &cancellables)

        viewModel.$hubStatusText.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.hubStatusText = value
        }.store(in: &cancellables)

        viewModel.$error.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.error = value
        }.store(in: &cancellables)

        viewModel.$remoteHubURL.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.remoteHubURL = value
        }.store(in: &cancellables)

        viewModel.$lanPort.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.lanPort = value
        }.store(in: &cancellables)

        viewModel.$localGeminiQuotaProbeEnabled.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.localGeminiQuotaProbeEnabled = value
        }.store(in: &cancellables)

        viewModel.$localGeminiQuotaProbeFailed.removeDuplicates().dropFirst().sink { [weak self] value in
            self?.localGeminiQuotaProbeFailed = value
        }.store(in: &cancellables)

        viewModel.$pendingNodes.removeDuplicates().sink { [weak self] in self?.pendingNodes = $0 }.store(in: &cancellables)
        viewModel.$savingHub.removeDuplicates().sink { [weak self] in self?.savingHub = $0 }.store(in: &cancellables)
        viewModel.nodeUpdates.dropFirst().sink { [weak self] sources, statuses in
            self?.refreshNodes(sources: sources, statuses: statuses)
        }.store(in: &cancellables)
    }

    private func refreshNodes(sources: [UsageSource], statuses: [String: UsageSourceStatus]) {
        let next = Self.buildNodes(sources: sources, statuses: statuses)
        if nodes != next {
            nodes = next
        }
    }

    private static func buildNodes(
        sources: [UsageSource],
        statuses: [String: UsageSourceStatus]
    ) -> [DeploymentNodeSnapshot] {
        sources.map { DeploymentNodeSnapshot.make(source: $0, status: statuses[$0.id]) }
    }
}

struct ControlCenterDeploymentView: View {
    let viewModel: UsageCenterViewModel
    @Binding var editingSource: UsageSource?
    @Binding var deletingSource: UsageSource?
    @Binding var showAddProbeSheet: Bool

    @StateObject private var state: ControlCenterDeploymentState
    @State private var hubURLDraft = ""
    @State private var readTokenDraft = ""
    @State private var lanPortDraft = "18765"
    @State private var hasSavedToken = false
    @State private var draftMode: ControlCenterTopologyMode?
    @State private var rotationTarget: UsageSource?
    private var selectedMode: ControlCenterTopologyMode {
        draftMode ?? state.topologyMode
    }

    private var isSavingHub: Bool {
        state.savingHub || !state.pendingNodes.isEmpty
    }

    @State private var localIPv4Addresses: [String] = []
    @State private var editingProbe: UsageSource?
    @State private var previewCommandTitle = ""
    @State private var previewCommandText: String?
    @State private var copiedBadgeID: String?

    init(
        viewModel: UsageCenterViewModel,
        editingSource: Binding<UsageSource?>,
        deletingSource: Binding<UsageSource?>,
        showAddProbeSheet: Binding<Bool>
    ) {
        self.viewModel = viewModel
        _editingSource = editingSource
        _deletingSource = deletingSource
        _showAddProbeSheet = showAddProbeSheet
        _state = StateObject(wrappedValue: ControlCenterDeploymentState(viewModel: viewModel))
    }

    var body: some View {
        ControlCenterFormScrollView(rowCount: state.nodes.count, drawsBackground: true) {
            VStack(alignment: .leading, spacing: 16) {
                if let error = state.error {
                    errorBanner(error)
                }
                topologySelectorCard.disabled(isSavingHub)
                if selectedMode != .localOnly {
                    topologyConfigCard.disabled(isSavingHub)
                }
                nodesSectionCard.disabled(state.savingHub || selectedMode != state.topologyMode)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
        }
        .task { await syncDraftsFromModel() }
        .task(id: selectedMode) {
            if selectedMode == .lanDirect, localIPv4Addresses.isEmpty {
                let addresses = await Task.detached { HubCrypto.localIPv4Addresses() }.value
                if !Task.isCancelled {
                    localIPv4Addresses = addresses
                }
            }
        }
        .alert("轮换探针写入密钥?", isPresented: Binding(
            get: { rotationTarget != nil },
            set: {
                if !$0 {
                    rotationTarget = nil
                }
            }
        ), presenting: rotationTarget) { source in
            Button("取消", role: .cancel) {}
            Button("轮换密钥", role: .destructive) { previewInstallCommand(for: source, rotate: true) }
        } message: { source in
            Text("轮换后 \(source.name) 的旧密钥会立即失效, 需在该设备重新执行安装命令才能继续上报. 关闭命令预览不会撤销轮换")
        }
        .sheet(isPresented: $showAddProbeSheet) {
            ProbeInstallationSheet(viewModel: viewModel)
        }
        .sheet(item: $editingProbe) { source in
            ProbeInstallationSheet(viewModel: viewModel, source: source)
        }
        .sheet(isPresented: Binding(
            get: { previewCommandText != nil },
            set: {
                if !$0 {
                    previewCommandText = nil
                }
            }
        )) {
            if let cmd = previewCommandText {
                ProbeCommandPreviewSheet(title: previewCommandTitle, command: cmd)
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.system(size: 12)).foregroundStyle(.primary)
            Spacer()
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.8)
        }
    }

    private func syncDraftsFromModel() async {
        hubURLDraft = state.remoteHubURL
        lanPortDraft = String(state.lanPort)
        hasSavedToken = await viewModel.hasSavedRemoteHubToken()
    }

    private var topologySelectorCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "数据汇聚拓扑",
                subtitle: "外部机器均通过零 Hooks 单向签名探针上报; 切换架构只需重新执行安装命令覆盖配置",
                symbol: "point.3.connected.trianglepath.dotted",
                tint: .indigo
            ) {
                ControlCenterStatusBadge(title: state.hubStatusText, color: statusColor)
            }
            HStack(spacing: 12) {
                ForEach(ControlCenterTopologyMode.allCases) { mode in
                    topologyCardButton(mode)
                }
            }
            if state.savingHub {
                ProgressView("正在验证连接…").controlSize(.small)
            } else if selectedMode != state.topologyMode {
                HStack {
                    Text("当前仍使用 " + state.topologyMode.title + ", 应用后才切换").foregroundStyle(.secondary)
                    Spacer()
                    Button("取消切换") { draftMode = nil }
                    if selectedMode == .localOnly {
                        Button("应用仅本机模式") { Task { await saveHubConfig() } }
                            .buttonStyle(.borderedProminent)
                    }
                }.font(.caption)
            }
        }
        .padding(16)
        .usageCenterCard()
    }

    private var statusColor: Color {
        if state.topologyMode == .localOnly {
            return ControlCenterPalette.codex
        }
        guard let healthy = state.hubHealthy else { return .secondary }
        return healthy ? .green : .orange
    }

    private func topologyCardButton(_ mode: ControlCenterTopologyMode) -> some View {
        let selected = selectedMode == mode
        return Button {
            withAnimation(.easeOut(duration: 0.15)) {
                draftMode = mode == state.topologyMode ? nil : mode
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: iconName(for: mode))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? .white : .secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            selected ? Color.accentColor : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                    Text(mode.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.35))
                }
                Text(mode.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
            .background(
                selected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.025),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.07), lineWidth: selected ? 1.2 : 0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func iconName(for mode: ControlCenterTopologyMode) -> String {
        switch mode {
        case .localOnly: "laptopcomputer"
        case .lanDirect: "wifi.router.fill"
        case .remoteHub: "server.rack"
        }
    }

    @ViewBuilder
    private var topologyConfigCard: some View {
        if selectedMode == .lanDirect {
            lanConfigSection
        } else if selectedMode == .remoteHub {
            remoteHubConfigSection
        }
    }

    private var lanConfigSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "本机局域网 / 组网接收服务",
                subtitle: "Mac 离线或休眠期间探针自动缓存至本地 SQLite, 唤醒后无损补齐增量",
                symbol: "wifi.router.fill",
                tint: .teal
            )
            HStack(spacing: 10) {
                Text("监听端口")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("18765", text: $lanPortDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 96)
                Button("保存并启用直连") {
                    Task { await saveHubConfig() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isSavingHub)
                Spacer()
                ForEach(localIPv4Addresses.prefix(state.topologyMode == .lanDirect ? 3 : 0), id: \.self) { ip in
                    let endpoint = "http://\(ip):\(state.lanPort)"
                    Button {
                        copyText(endpoint, badgeID: "ip:" + ip)
                    } label: {
                        Label(copiedBadgeID == "ip:" + ip ? "已复制" : endpoint, systemImage: copiedBadgeID == "ip:" + ip ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
        .usageCenterCard()
    }

    private var remoteHubConfigSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "自建常驻中枢连接",
                subtitle: "管理密钥 (cbr_) 可以读取统计, 配置和删除节点. 每台探针使用自己的上报密钥 (cbw_)",
                symbol: "lock.shield.fill",
                tint: ControlCenterPalette.codex
            ) {
                Button {
                    let generated = HubCrypto.randomToken(prefix: "cbr_")
                    readTokenDraft = generated
                    copyText(generated, badgeID: "gen-cbr")
                } label: {
                    Label(copiedBadgeID == "gen-cbr" ? "已复制新密钥" : "生成新管理密钥", systemImage: "key.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            HStack(spacing: 10) {
                TextField("中枢 HTTPS 地址 (例如 https://hub.example.com:65120)", text: $hubURLDraft)
                    .textFieldStyle(.roundedBorder)
                SecureField(
                    hasSavedToken ? "管理密钥已保存, 留空沿用" : "粘贴中枢管理密钥 (cbr_...)",
                    text: $readTokenDraft
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                Button("保存并重连") {
                    Task { await saveHubConfig() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isSavingHub || hubURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HubBootstrapGuideView(hubURLDraft: hubURLDraft, readTokenDraft: readTokenDraft)
        }
        .padding(16)
        .usageCenterCard()
    }

    private func saveHubConfig() async {
        let port = Int(lanPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        if await viewModel.saveHubSettings(
            mode: selectedMode,
            hubURL: hubURLDraft,
            readToken: readTokenDraft,
            port: port
        ) {
            draftMode = nil
            readTokenDraft = ""
            hasSavedToken = await viewModel.hasSavedRemoteHubToken()
        }
    }

    private var nodesSectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: "监控节点与渠道控制台",
                subtitle: "点击胶囊随时开关对应机器的监控渠道; 若某渠道在全部活跃机器上均关闭, 托盘弹窗将自动隐藏该标签页",
                symbol: "cpu.fill",
                tint: .green
            ) {
                if state.topologyMode != .localOnly {
                    Menu {
                        Button("添加探针节点…") { showAddProbeSheet = true }
                        Divider()
                        Button("添加传统 HTTPS 来源…") { editingSource = UsageSource(transport: .https) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 28)
                }
            }
            LazyVStack(spacing: 10) {
                ForEach(state.nodes) { node in
                    let source = node.source
                    NodeConsoleRowView(
                        viewModel: viewModel,
                        node: node,
                        localGeminiQuotaProbeEnabled: state.localGeminiQuotaProbeEnabled,
                        localGeminiQuotaProbeFailed: state.localGeminiQuotaProbeFailed,
                        copiedBadgeID: copiedBadgeID,
                        onCopyCommand: { copyInstallCommand(for: source) },
                        onPreviewCommand: { previewInstallCommand(for: source, rotate: false) },
                        onRotateKey: { rotationTarget = source },
                        onEditDirectories: {
                            if source.transport == .probe {
                                editingProbe = viewModel.source(id: source.id)
                            } else {
                                editingSource = viewModel.source(id: source.id)
                            }
                        },
                        onDelete: { deletingSource = viewModel.source(id: source.id) }
                    )
                    .disabled(state.pendingNodes.contains(source.id))
                    .overlay(alignment: .topTrailing) {
                        if state.pendingNodes.contains(source.id) {
                            ProgressView().controlSize(.small).padding(4)
                        }
                    }
                }
            }
        }
        .padding(16)
        .usageCenterCard()
    }

    private func copyInstallCommand(for source: UsageSource) {
        Task {
            do {
                let command = try await viewModel.installCommand(for: source)
                copyText(command, badgeID: "cmd:" + source.id)
            } catch {
                viewModel.error = error.localizedDescription
            }
        }
    }

    private func previewInstallCommand(for source: UsageSource, rotate: Bool) {
        Task {
            do {
                let cmd: String = if rotate {
                    try await viewModel.upsertProbeNode(source, rotateToken: true)
                } else {
                    try await viewModel.installCommand(for: source)
                }
                previewCommandTitle = rotate ? "\(source.name) · 新密钥部署命令" : "\(source.name) · 探针安装与覆盖配置命令"
                previewCommandText = cmd
            } catch {
                viewModel.error = error.localizedDescription
            }
        }
    }

    private func copyText(_ text: String, badgeID: String) {
        PasteboardWriter.copy(text)
        copiedBadgeID = badgeID
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedBadgeID == badgeID {
                copiedBadgeID = nil
            }
        }
    }
}

// MARK: - 节点控制卡片与渠道胶囊开关

private struct NodeConsoleRowView: View {
    let viewModel: UsageCenterViewModel
    let node: DeploymentNodeSnapshot
    let localGeminiQuotaProbeEnabled: Bool
    let localGeminiQuotaProbeFailed: Bool
    let copiedBadgeID: String?
    let onCopyCommand: () -> Void
    let onPreviewCommand: () -> Void
    let onRotateKey: () -> Void
    let onEditDirectories: () -> Void
    let onDelete: () -> Void

    private var source: UsageSource {
        node.source
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            topRow
            Divider().opacity(0.45)
            if source.transport == .ssh {
                Text("此来源只保留已有历史, 如需继续采集请添加探针节点")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                channelPillBar
            }
            if source.id == "local", source.transport == .local, source.isEnabled, source.includesGemini,
               localGeminiQuotaProbeEnabled, localGeminiQuotaProbeFailed {
                Label("本机 Gemini 额度查询暂不可用, 15 分钟后重试", systemImage: "exclamationmark.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            if let error = node.errorText {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }
            ForEach(node.warnings, id: \.self) { warning in
                Text(warning).font(.system(size: 11.5)).foregroundStyle(.orange)
            }
        }
        .padding(14)
        .usageCenterInset(cornerRadius: 11)
    }

    private var topRow: some View {
        HStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(source.isEnabled ? Color.accentColor : .secondary)
                .frame(width: 32, height: 32)
                .background(
                    (source.isEnabled ? Color.accentColor : Color.secondary).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(source.name)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(source.id)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.055), in: Capsule())
                    onlineBadge
                }
                Text(node.metaSummary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if source.transport != .ssh {
                actionControls
            }
        }
    }

    private var symbolName: String {
        switch source.transport {
        case .local: "laptopcomputer"
        case .probe: "antenna.radiowaves.left.and.right"
        case .ssh, .https: "server.rack"
        }
    }

    @ViewBuilder
    private var onlineBadge: some View {
        if source.transport == .ssh {
            ControlCenterStatusBadge(title: "仅历史", color: .secondary)
        } else if !source.isEnabled {
            ControlCenterStatusBadge(title: "已停用", color: .secondary)
        } else if source.transport == .local {
            ControlCenterStatusBadge(title: "本机直读", color: .green)
        } else if source.transport == .probe {
            ControlCenterStatusBadge(
                title: source.isOnline ? "探针在线" : "离线待连",
                color: source.isOnline ? .green : .orange
            )
        } else {
            ControlCenterStatusBadge(title: source.transport.rawValue.uppercased(), color: ControlCenterPalette.codex)
        }
    }

    private var actionControls: some View {
        HStack(spacing: 8) {
            if source.transport == .probe {
                Button(action: onCopyCommand) {
                    Label(
                        copiedBadgeID == "cmd:" + source.id ? "已复制" : "安装命令",
                        systemImage: copiedBadgeID == "cmd:" + source.id ? "checkmark" : "terminal"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Menu {
                    Button("采集目录与安装命令…", action: onEditDirectories)
                    Button("查看完整部署命令…", action: onPreviewCommand)
                    Button("轮换节点写入密钥…", action: onRotateKey)
                    Divider()
                    Button("移除节点", role: .destructive, action: onDelete)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 26)
            } else {
                Button(action: onEditDirectories) {
                    Label("目录设置", systemImage: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                if source.id != "local" {
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            }
            Toggle("", isOn: Binding(
                get: { source.isEnabled },
                set: { enabled in Task { await viewModel.setSourceEnabled(enabled, for: source) } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .help("启用或暂停此节点")
        }
    }

    private var channelPillBar: some View {
        HStack(spacing: 6) {
            Text("监控渠道")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.trailing, 2)
            ChannelToggleChip(
                label: "Codex",
                tint: ControlCenterPalette.codex,
                isOn: source.includesCodex,
                isDisabled: !source.isEnabled
            ) {
                Task { await viewModel.setChannel(.codex, enabled: !source.includesCodex, for: source) }
            }
            ChannelToggleChip(
                label: "Claude",
                tint: ControlCenterPalette.claude,
                isOn: source.includesClaude,
                isDisabled: !source.isEnabled
            ) {
                Task { await viewModel.setChannel(.claude, enabled: !source.includesClaude, for: source) }
            }
            ChannelToggleChip(
                label: "Gemini (agy)",
                tint: ControlCenterPalette.gemini,
                isOn: source.includesGemini,
                isDisabled: !source.isEnabled
            ) {
                Task { await viewModel.setChannel(.gemini, enabled: !source.includesGemini, for: source) }
            }
            Spacer()
            if source.id == "local", source.transport == .local {
                ChannelToggleChip(
                    label: "额外主动探测",
                    tint: ControlCenterPalette.gemini,
                    isOn: localGeminiQuotaProbeEnabled,
                    isDisabled: !source.isEnabled || !source.includesGemini
                ) {
                    viewModel.localGeminiQuotaProbeEnabled.toggle()
                }
                .accessibilityLabel("额外主动探测")
                .accessibilityValue(localGeminiQuotaProbeEnabled ? "已开启" : "已关闭")
                .help("每 15 分钟通过本机 agy /usage 查询 Gemini 额度, 休眠时暂停")
            }
            if source.isWindowsProbe {
                Text("只读日志统计")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help("Windows 探针不接入实时任务或状态栏桥接")
            } else if source.transport == .local || source.transport == .probe {
                ChannelToggleChip(
                    label: "状态栏无感桥接",
                    tint: .teal,
                    isOn: source.bridgeStatusLine,
                    isDisabled: !source.isEnabled
                ) {
                    Task { await viewModel.setBridgeStatusLine(!source.bridgeStatusLine, for: source) }
                }
                .help("自动包装 Claude 与 agy 的 statusLine 以采集官方 5h/7d 额度与实时状态, 不注入生命周期 Hooks")
            }
        }
    }
}

private struct ChannelToggleChip: View {
    let label: String
    let tint: Color
    let isOn: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isOn ? tint : .secondary.opacity(0.5))
                Text(label)
                    .font(.system(size: 11.5, weight: isOn ? .medium : .regular))
                    .foregroundStyle(isOn ? .primary : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(
                isOn ? tint.opacity(0.12) : Color.primary.opacity(0.03),
                in: Capsule(style: .continuous)
            )
            .overlay {
                Capsule(style: .continuous)
                    .strokeBorder(isOn ? tint.opacity(0.45) : Color.primary.opacity(0.09), lineWidth: 0.8)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
    }
}

private struct HubBootstrapGuideView: View {
    let hubURLDraft: String
    let readTokenDraft: String
    @State private var copied = false

    private var sampleToken: String {
        let trimmed = readTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "<中枢管理密钥>" : trimmed
    }

    private var tokenHashNote: String {
        let trimmed = readTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "先点击「生成新管理密钥」, 下方命令会自动填入对应的 SHA-256 哈希"
        }
        return "已根据管理密钥计算 SHA-256 哈希, 服务端仅保存哈希值"
    }

    private var serverCommand: String {
        let trimmed = readTokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hashExpr = trimmed.isEmpty
            ? "$(printf 'codexbar-hub-read-v1:%s' '\(sampleToken)' | sha256sum | awk '{print $1}')"
            : HubCrypto.hashReadToken(rawReadToken: trimmed)
        return """
        sudo mkdir -p /opt/codexbar-hub /var/lib/codexbar-hub
        # 将 CodexBar/Resources 下的 CodexBarHub.py, CodexBarProbe.py, UsageCollector.py 和 SharedCodexCollector.py 上传至 /opt/codexbar-hub/
        python3 /opt/codexbar-hub/CodexBarHub.py serve \\
            --state-dir /var/lib/codexbar-hub \\
            --listen 127.0.0.1 --port 18765 \\
            --read-token-hash '\(hashExpr)'
        """
    }

    var body: some View {
        UsageDisclosure(title: "查看常驻中枢服务端部署说明 (无需安装 Codex / Claude / agy)") {
            VStack(alignment: .leading, spacing: 8) {
                Text("中枢机仅需 Python 3.9+ 与 Nginx TLS 反向代理 (关闭 /v1/events 的 proxy_buffering 以支持长轮询实时推送)")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                Text(tokenHashNote)
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                Text(serverCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .usageCenterInset(cornerRadius: 8)
                Button {
                    PasteboardWriter.copy(serverCommand)
                    copied = true
                } label: {
                    Label(copied ? "已复制启动命令" : "复制启动命令", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
    }
}

private struct ProbeInstallationSheet: View {
    let viewModel: UsageCenterViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var source: UsageSource
    @State private var directoryDraft: UsageDirectoryDraft
    @State private var isSubmitting = false
    @State private var localError: String?
    @State private var command: String?
    private let isNew: Bool

    init(viewModel: UsageCenterViewModel, source: UsageSource? = nil) {
        self.viewModel = viewModel
        _source = State(initialValue: source ?? UsageSource(id: "", transport: .probe, includesClaude: true, includesGemini: true))
        _directoryDraft = State(initialValue: UsageDirectoryDraft(source?.additionalDirectories))
        isNew = source == nil
    }

    var body: some View {
        if let command {
            ProbeCommandPreviewSheet(title: source.name + " · 探针安装与覆盖配置命令", command: command)
        } else {
            form
        }
    }

    private var form: some View {
        let directoryError = UsageDataDirectory.validationError(for: directoryDraft.directories, windows: source.isWindowsProbe)
        return VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: isNew ? "添加外部探针节点" : source.name + " · 采集目录",
                subtitle: isNew ? "生成独立单写密钥与一键安装命令, 无需配置 SSH 入站权限" : "路径在目标机器解析",
                symbol: "antenna.radiowaves.left.and.right",
                tint: .accentColor
            )
            ControlCenterFormScrollView(rowCount: directoryDraft.rows.count) {
                VStack(alignment: .leading, spacing: 14) {
                    if isNew {
                        ControlCenterFormGroup("节点信息") {
                            ControlCenterFormRow(label: "部署平台", labelWidth: 110) {
                                Picker("部署平台", selection: $source.platformName) {
                                    Text("macOS / Linux").tag("")
                                    Text("Windows").tag("Windows")
                                }
                                .labelsHidden()
                                .pickerStyle(.segmented)
                            }
                            Divider().opacity(0.45)
                            ControlCenterFormRow(label: "显示名称", labelWidth: 110) {
                                TextField("", text: $source.name, prompt: Text("节点名称"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: source.name) { previous, name in
                                        if source.id.isEmpty || source.id == sanitizedID(from: previous) {
                                            source.id = sanitizedID(from: name)
                                        }
                                    }
                            }
                            Divider().opacity(0.45)
                            ControlCenterFormRow(label: "节点唯一标识", labelWidth: 110) {
                                TextField("", text: $source.id, prompt: Text("字母, 数字, 点, - 或 _"))
                                    .labelsHidden()
                                    .textFieldStyle(.roundedBorder)
                            }
                        }
                        ControlCenterFormGroup("初始监控渠道 (后续可在控制台随时远程切换)") {
                            ControlCenterFormToggleRow(title: "采集 Codex", isOn: $source.includesCodex)
                            Divider().opacity(0.45)
                            ControlCenterFormToggleRow(title: "采集 Claude Code", isOn: $source.includesClaude)
                            Divider().opacity(0.45)
                            ControlCenterFormToggleRow(title: "采集 Gemini (agy)", isOn: $source.includesGemini)
                            Divider().opacity(0.45)
                            if source.isWindowsProbe {
                                Text("使用 PowerShell 安装, 登录后自动采集用量日志, 不接入实时任务和状态栏桥接")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ControlCenterFormToggleRow(
                                    title: "启用状态栏无感桥接 (采集 5h/7d 额度与实时状态, 零 Hooks)",
                                    isOn: $source.bridgeStatusLine
                                )
                            }
                        }
                    }
                    UsageDirectorySection(draft: $directoryDraft, isProbe: true, windows: source.isWindowsProbe)
                }
                .padding(.vertical, 2)
                .padding(.trailing, 4)
                .disabled(isSubmitting)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let message = directoryError ?? localError {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSubmitting)
                Button(isNew ? "注册并生成安装命令" : "保存并生成安装命令") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(isSubmitting || directoryError != nil || source.name.trimmingCharacters(in: .whitespaces).isEmpty || source.id.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 560, height: isNew ? 610 : 420)
    }

    private func sanitizedID(from raw: String) -> String {
        let allowed = raw.lowercased().map { ch -> Character in
            if ch.isASCII, ch.isLetter || ch.isNumber || ch == "-" || ch == "_" {
                return ch
            }
            return "-"
        }
        let collapsed = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(collapsed.prefix(32))
    }

    private func submit() {
        isSubmitting = true
        localError = nil
        Task {
            defer { isSubmitting = false }
            do {
                if isNew {
                    if source.isWindowsProbe {
                        source.bridgeStatusLine = false
                    }
                    source.additionalDirectories = directoryDraft.directories
                    command = try await viewModel.upsertProbeNode(source, rotateToken: false)
                } else {
                    command = try await viewModel.updateProbeDirectories(directoryDraft.directories, nodeID: source.id)
                }
            } catch {
                localError = error.localizedDescription
            }
        }
    }
}

private struct ProbeCommandPreviewSheet: View {
    let title: String
    let command: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: title,
                subtitle: "在目标机器终端执行以下单行命令即可完成下载, 鉴权配置写入与后台自启注册",
                symbol: "terminal.fill",
                tint: .accentColor
            )
            ControlCenterScrollView(drawsBackground: false) {
                Text(command)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 220)
            .usageCenterInset(cornerRadius: 10)
            Text("命令包含此节点的写入密钥, 请勿分享或保留在终端历史中. 后台进程只读取当前用户的本地配置")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            HStack {
                Button {
                    PasteboardWriter.copy(command)
                    copied = true
                } label: {
                    Label(copied ? "已复制到剪贴板" : "一键复制安装命令", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 600)
    }
}
