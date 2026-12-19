import SwiftUI

struct UsageSourceEditor: View {
    let viewModel: UsageCenterViewModel
    @State var source: UsageSource
    @State private var token = ""
    @State private var isSaving = false
    @State private var bridgeAction: Bool?
    @State private var bridgeMessage: String?
    @State private var saveError: String?
    @State private var currentCodexAuthTitle: String
    @Environment(\.dismiss) private var dismiss

    @State private var directoryDraft: UsageDirectoryDraft

    init(viewModel: UsageCenterViewModel, source: UsageSource) {
        self.viewModel = viewModel
        _source = State(initialValue: source)
        _directoryDraft = State(initialValue: UsageDirectoryDraft(source.additionalDirectories))
        _currentCodexAuthTitle = State(initialValue: viewModel.statuses[source.id]?.currentCodexAuthentication?.title ?? "尚未检测")
    }

    private var editedSource: UsageSource {
        var value = source
        value.additionalDirectories = directoryDraft.directories
        return value
    }

    var body: some View {
        let validation = editedSource.validationError
        return VStack(alignment: .leading, spacing: 14) {
            ControlCenterSectionHeader(
                title: source.id == "local" ? "本机目录与高级设置" : "传统统计来源设置",
                subtitle: source.id == "local" ? "自定义本机工具目录与状态栏桥接行为" : "外部多机推荐使用「节点与部署」中的零 Hooks 单向探针模式",
                symbol: source.id == "local" ? "laptopcomputer" : "server.rack",
                tint: .accentColor
            )
            ControlCenterFormScrollView(rowCount: directoryDraft.rows.count) {
                VStack(alignment: .leading, spacing: 14) {
                    basicGroup
                    channelsGroup
                    if source.includesCodex {
                        codexAuthGroup
                    }
                    if source.includesClaude, source.transport == .ssh {
                        remoteBridgeGroup
                    }
                    if source.transport != .https {
                        customPathsGroup
                    }
                    if source.transport == .local {
                        UsageDirectorySection(draft: $directoryDraft, isProbe: false)
                    }
                }
                .padding(.vertical, 2)
                .padding(.trailing, 4)
                .disabled(isSaving)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            statusMessages(validation)
            footerButtons(validation)
        }
        .padding(22)
        .frame(width: 580, height: 660)
        .confirmationDialog("调整此机器的 Claude 状态栏配置?", isPresented: Binding(
            get: { bridgeAction != nil },
            set: {
                if !$0 {
                    bridgeAction = nil
                }
            }
        )) {
            Button(bridgeAction == true ? "保留原状态栏并接入" : "恢复原状态栏并移除") {
                guard let install = bridgeAction else { return }
                bridgeAction = nil
                isSaving = true
                saveError = nil
                Task {
                    if await viewModel.configureClaude(source: source, install: install) {
                        bridgeMessage = install ? "已接入状态栏无感桥接, 下一次刷新开始记录" : "已移除接入"
                    } else {
                        saveError = viewModel.error
                    }
                    isSaving = false
                }
            }
        } message: {
            Text("接入仅包装现有 statusLine 命令, 不安装生命周期 Hooks; 原命令继续接收原始输入并显示原输出")
        }
    }

    private var basicGroup: some View {
        ControlCenterFormGroup("基本配置") {
            ControlCenterFormRow(label: "显示名称") {
                TextField("", text: $source.name)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            if source.id != "local" {
                Divider().opacity(0.45)
                ControlCenterFormRow(label: "连接方式") {
                    Picker("", selection: $source.transport) {
                        Text("SSH").tag(UsageTransport.ssh)
                        Text("HTTPS").tag(UsageTransport.https)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                }
            }
            if source.transport == .ssh {
                Divider().opacity(0.45)
                ControlCenterFormRow(label: "SSH 主机别名") {
                    TextField("", text: $source.address, prompt: Text("例如 dev-a"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                Text("复用系统 ~/.ssh/config 配置与已有密钥")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if source.transport == .https {
                Divider().opacity(0.45)
                ControlCenterFormRow(label: "服务地址") {
                    TextField("", text: $source.address, prompt: Text("https://stats.example.com:8443"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
                Divider().opacity(0.45)
                ControlCenterFormRow(label: "统计服务令牌") {
                    SecureField("", text: $token, prompt: Text("留空保留原令牌"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    private var channelsGroup: some View {
        ControlCenterFormGroup("启用状态与采集渠道") {
            ControlCenterFormToggleRow(title: "启用此节点", isOn: $source.isEnabled)
            Divider().opacity(0.45)
            ControlCenterFormToggleRow(title: "采集 Codex", isOn: $source.includesCodex)
            Divider().opacity(0.45)
            ControlCenterFormToggleRow(title: "采集 Claude Code", isOn: $source.includesClaude)
            Divider().opacity(0.45)
            ControlCenterFormToggleRow(title: "采集 Gemini (agy)", isOn: $source.includesGemini)
            if source.transport == .local {
                Divider().opacity(0.45)
                ControlCenterFormToggleRow(
                    title: "启用状态栏无感桥接 (Claude / agy 额度与实时状态)",
                    isOn: $source.bridgeStatusLine
                )
            }
        }
    }

    private var codexAuthGroup: some View {
        ControlCenterFormGroup("Codex 身份识别") {
            ControlCenterFormRow(label: "当前 Codex 凭据", labelWidth: 180) {
                Text(currentCodexAuthTitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            Divider().opacity(0.45)
            ControlCenterFormRow(
                label: source.transport == .local ? "主目录旧日志的身份补充标签" : "缺失身份的旧日志补充标签",
                labelWidth: 180
            ) {
                Picker("", selection: $source.codexAuthentication) {
                    ForEach(UsageAuthentication.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .frame(maxWidth: 210)
            }
        }
    }

    private var remoteBridgeGroup: some View {
        ControlCenterFormGroup("远端状态栏桥接") {
            HStack(spacing: 10) {
                Button("启用状态栏桥接") { bridgeAction = true }
                    .buttonStyle(.bordered)
                Button("移除状态栏桥接") { bridgeAction = false }
                    .buttonStyle(.bordered)
            }
            .disabled(isSaving || source.validationError != nil)
        }
    }

    private var customPathsGroup: some View {
        ControlCenterFormGroup("自定义目录路径 (留空采用默认路径)") {
            ControlCenterFormRow(label: "Codex 数据目录") {
                TextField("", text: $source.codexHome, prompt: Text("默认 CODEX_HOME 或 ~/.codex"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            Divider().opacity(0.45)
            ControlCenterFormRow(label: "Claude 数据目录") {
                TextField("", text: $source.claudeHome, prompt: Text("默认 CLAUDE_CONFIG_DIR 或 ~/.claude"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            Divider().opacity(0.45)
            ControlCenterFormRow(label: "Gemini 数据目录") {
                TextField("", text: $source.geminiHome, prompt: Text("默认 ~/.gemini/antigravity-cli"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
            }
            if source.transport == .ssh {
                Divider().opacity(0.45)
                ControlCenterFormRow(label: "远端统计缓存目录") {
                    TextField("", text: Binding(
                        get: { source.collectorCacheDirectory ?? "" },
                        set: { source.collectorCacheDirectory = $0.isEmpty ? nil : $0 }
                    ), prompt: Text("可选, 如 /srv/codexbar/data"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    @ViewBuilder
    private func statusMessages(_ validation: String?) -> some View {
        if let validation {
            Text(validation).font(.caption).foregroundStyle(.orange)
        }
        if let error = saveError {
            Text(error).font(.caption).foregroundStyle(.orange)
        }
        if let bridgeMessage {
            Text(bridgeMessage).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func footerButtons(_ validation: String?) -> some View {
        HStack {
            Spacer()
            Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isSaving)
            Button("保存更改") {
                isSaving = true
                saveError = nil
                Task {
                    if await viewModel.save(editedSource, token: token) {
                        dismiss()
                    } else {
                        saveError = viewModel.error
                    }
                    isSaving = false
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(validation != nil || isSaving)
        }
    }
}

struct UsageDirectoryDraft {
    struct Row: Identifiable {
        let id = UUID()
        var directory: UsageDataDirectory
    }

    var rows: [Row]
    var isSpecified: Bool

    init(_ entries: [UsageDataDirectory]?) {
        rows = (entries ?? []).map { Row(directory: $0) }
        isSpecified = entries != nil
    }

    var directories: [UsageDataDirectory]? {
        isSpecified ? rows.map(\.directory) : nil
    }
}

struct UsageDirectorySection: View {
    @Binding var draft: UsageDirectoryDraft
    let isProbe: Bool
    var windows = false

    var body: some View {
        ControlCenterFormGroup("额外数据目录") {
            LazyVStack(spacing: 10) {
                ForEach($draft.rows) { $row in
                    HStack(spacing: 8) {
                        Text(row.directory.provider.title)
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 52, alignment: .leading)
                        TextField("", text: $row.directory.path, prompt: Text(windows ? #"D:\Work\.codex 或 ~/ 开头的路径"# : "~/ 或绝对路径"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(row.directory.provider.title + " 额外目录")
                        if row.directory.provider == .codex {
                            Toggle("API 专用", isOn: $row.directory.isAPIOnly)
                                .toggleStyle(.checkbox)
                                .fixedSize()
                                .help("仅用于确定使用 API 凭据的目录, 为缺少登录证据的用量补充标签")
                        }
                        Button {
                            let id = row.id
                            draft.rows.removeAll { $0.id == id }
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("移除 " + row.directory.provider.title + " 额外目录")
                    }
                }
            }
            HStack(spacing: 10) {
                Menu("添加目录") {
                    ForEach([UsageMenuScope.codex, .claude, .gemini]) { provider in
                        Button(provider.title) {
                            draft.isSpecified = true
                            draft.rows.append(.init(directory: .init(provider: provider, path: "")))
                        }
                    }
                }
                .fixedSize()
                .disabled(draft.rows.count >= UsageDataDirectory.maximumCount)
                if isProbe, !draft.isSpecified {
                    Button("仅使用主目录") { draft.isSpecified = true }
                        .buttonStyle(.borderless)
                        .help("在目标机器重新安装后移除额外目录配置")
                }
            }
            if isProbe {
                Text(draft.isSpecified ? "在目标机器执行安装命令后, 此列表会替换已有的额外目录配置" : "当前安装命令沿用目标机器已有的额外目录设置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !draft.rows.isEmpty {
                Text(windows ? "额外目录仅统计用量, 账号额度与订阅区间使用主目录" : "额外目录参与用量和任务统计, 账号额度与订阅区间使用主目录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
