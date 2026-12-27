import AppKit
import Combine
import Foundation

@MainActor
final class UsageCenterViewModel: ObservableObject {
    @Published private(set) var sources: [UsageSource] = [] {
        didSet {
            // 心跳只更新展示状态, 不触发连接和历史来源的重新协调
            guard sources.map(\.collectionConfiguration) != oldValue.map(\.collectionConfiguration) else { return }
            updateClaudeQuotas(reset: true)
            analytics.history.setSources(effectiveSources)
            remoteActivity.setSources(sources)
            updateLocalLiveReader()
            reconcileMenuScope()
            updateLocalGeminiQuotaPolling()
        }
    }

    @Published private(set) var centerVisible = false

    func setCenterVisible(_ visible: Bool) {
        guard centerVisible != visible else { return }
        centerVisible = visible
        if visible {
            reloadDashboard()
            recalculateGeminiValuation()
        } else {
            dashboardTask?.cancel()
            valuationTask?.cancel()
        }
    }

    @Published var activeSection = ControlCenterSection.usage {
        didSet {
            if activeSection != oldValue {
                reloadDashboard()
                recalculateGeminiValuation()
            }
        }
    }

    @Published private(set) var topologyMode: ControlCenterTopologyMode = {
        let raw = UserDefaults.standard.string(forKey: "ControlCenter.topologyMode") ?? ""
        return ControlCenterTopologyMode(rawValue: raw) ?? .localOnly
    }() {
        didSet {
            guard topologyMode != oldValue else { return }
            UserDefaults.standard.set(topologyMode.rawValue, forKey: "ControlCenter.topologyMode")
            filter.localOnly = (topologyMode == .localOnly)
            updateClaudeQuotas(reset: true)
            analytics.history.setSources(effectiveSources)
            reconcileMenuScope()
            reloadDashboard()
            reloadMenuDashboards()
            restartTopologyLoops()
        }
    }

    @Published var remoteHubURL: String = UserDefaults.standard.string(forKey: "ControlCenter.remoteHubURL") ?? "" {
        didSet {
            UserDefaults.standard.set(remoteHubURL, forKey: "ControlCenter.remoteHubURL")
        }
    }

    @Published var lanPort: Int = {
        let saved = UserDefaults.standard.integer(forKey: "ControlCenter.lanPort")
        return (1024 ... 65535).contains(saved) ? saved : 18765
    }() {
        didSet {
            UserDefaults.standard.set(lanPort, forKey: "ControlCenter.lanPort")
        }
    }

    @Published private(set) var statuses: [String: UsageSourceStatus] = [:] {
        didSet {
            // 节点心跳不需要重新核对整周记录
            if effectiveSources.contains(where: { UsageMenuScope.claude.includes($0) && oldValue[$0.id]?.quotas != statuses[$0.id]?.quotas }) {
                updateClaudeQuotas()
            }
        }
    }

    @Published private(set) var latestClaudeQuota: UsageQuotaObservation?
    @Published private(set) var claudeWeeklyQuota: UsageQuotaObservation?
    @Published private(set) var dashboard = UsageDashboard()
    @Published private(set) var dashboardFilter: UsageFilter?
    @Published private(set) var dailyValueRevision = 0
    @Published private(set) var menuDashboards: [UsageMenuScope: UsageDashboard] = [:]
    @Published var menuScope = UsageMenuScope.all
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshingSource = ""
    @Published private(set) var hubHealthy: Bool?
    @Published private(set) var hubStatusText = "未启用外部中枢"
    @Published private(set) var geminiPeriods: [GeminiValuationPeriod] = []
    @Published private(set) var claudePeriods: [GeminiValuationPeriod] = []
    @Published var error: String?
    @Published private(set) var pendingNodes: Set<String> = []
    @Published private(set) var savingHub = false
    private var queuedEdits: [String: Task<Void, Never>] = [:]
    @Published var filter = UsageFilter() {
        didSet {
            if filter != oldValue, activeSection == .usage {
                reloadDashboard()
            }
        }
    }

    @Published var automaticRefresh: Bool {
        didSet {
            refreshDefaults.set(automaticRefresh, forKey: "UsageCenter.automaticRefresh")
            scheduleRefresh()
        }
    }

    @Published var localGeminiQuotaProbeEnabled: Bool {
        didSet {
            guard localGeminiQuotaProbeEnabled != oldValue else { return }
            refreshDefaults.set(localGeminiQuotaProbeEnabled, forKey: Self.geminiProbePreference)
            localGeminiQuotaProbeFailed = false
            updateLocalGeminiQuotaPolling()
        }
    }

    @Published private(set) var localGeminiQuotaProbeFailed = false
    private static let geminiProbePreference = "UsageCenter.localGeminiQuotaProbeEnabled"
    private let refreshDefaults: UserDefaults
    private let localQuotaPolling = LocalGeminiQuotaPolling()

    let analytics = UsageAnalyticsViewModel()
    let remoteActivity = RemoteActivityController()
    let geminiPriceBook = GeminiPriceBook.loadBundled()
    private let store = UsageCenterStore()
    private let client = UsageCollectorClient()
    private let hubClient = HubSyncClient()
    private var refreshTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var dashboardTask: Task<Void, Never>?
    private var menuDashboardTask: Task<Void, Never>?
    private var hubEventTask: Task<Void, Never>?
    private var localLiveTask: Task<Void, Never>?
    private var localLiveSource: UsageSource?
    private var claudeClearTime = 0.0
    private var claudeDisplayTask: Task<Void, Never>?
    private var lastClaudeDisplay: ClaudeQuotaDisplay?
    private var nextClaudePublish = Date.distantPast
    private var needsClaudeRevocation = false
    private var localGeminiEvidence = GeminiValuationEvidence.empty {
        didSet {
            if localGeminiEvidence.confirmedAccount != oldValue.confirmedAccount {
                updateLocalGeminiQuotaPolling()
            }
        }
    }

    private var localLiveGeminiAccount: String? {
        didSet {
            if localLiveGeminiAccount != oldValue {
                updateLocalGeminiQuotaPolling()
            }
        }
    }

    private var hubGeminiEvidence = GeminiValuationEvidence.empty
    private var localClaudeEvidence = GeminiValuationEvidence.empty {
        didSet { updateClaudeQuotas() }
    }

    private var hubClaudeEvidence = GeminiValuationEvidence.empty {
        didSet { updateClaudeQuotas() }
    }

    private var valuationTask: Task<Void, Never>?
    private var hubLiveRevision: Int64 = 0
    private var hubGeneration: UInt = 0
    private var failures: [String: Int] = [:]
    private var nextAttempts: [String: Date] = [:]
    private var isRefreshAllowed = true
    private var isStarted = false

    init(refreshDefaults: UserDefaults = .standard) {
        self.refreshDefaults = refreshDefaults
        automaticRefresh = refreshDefaults.object(forKey: "UsageCenter.automaticRefresh") as? Bool ?? true
        localGeminiQuotaProbeEnabled = refreshDefaults.bool(forKey: Self.geminiProbePreference)
        analytics.history.fetchProbe = { [weak self] source, account in
            guard let self, isRefreshAllowed, !savingHub else { throw CancellationError() }
            let generation = hubGeneration
            guard let endpoint = try await activeHubEndpoint(), generation == hubGeneration else {
                throw UsageCenterError(message: "请先连接探针中枢")
            }
            let history = try await hubClient.fetchCodexHistory(
                nodeID: source.id, accountKey: account, hubURL: endpoint.url, readToken: endpoint.token, allowHTTP: endpoint.allowHTTP
            )
            guard generation == hubGeneration, isRefreshAllowed else { throw CancellationError() }
            return history
        }
    }

    var effectiveSources: [UsageSource] {
        topologyMode == .localOnly ? sources.filter { $0.id == "local" } : sources
    }

    /// @Published 在写入前发送, 订阅者必须使用这次事件携带的值
    var nodeUpdates: AnyPublisher<([UsageSource], [String: UsageSourceStatus]), Never> {
        Publishers.CombineLatest3($sources, $statuses, $topologyMode)
            .map { sources, statuses, mode in
                (mode == .localOnly ? sources.filter { $0.id == "local" } : sources, statuses)
            }
            .eraseToAnyPublisher()
    }

    func source(id: String) -> UsageSource? {
        sources.first { $0.id == id }
    }

    var activeProviders: [UsageMenuScope] {
        [.codex, .claude, .gemini].filter { scope in
            effectiveSources.contains { scope.includes($0) }
        }
    }

    var visibleMenuScopes: [UsageMenuScope] {
        let providers = activeProviders
        if providers.isEmpty {
            return [.codex]
        }
        if providers.count == 1, let single = providers.first {
            if single == .codex, effectiveSources.filter({ $0.isEnabled && $0.includesCodex }).count > 1 {
                return [.all, .codex]
            }
            return [single]
        }
        return [.all] + providers
    }

    var menuSources: [UsageSource] {
        effectiveSources.filter(menuScope.includes)
    }

    var menuDashboard: UsageDashboard? {
        menuDashboards[menuScope]
    }

    private var currentLocalGeminiAccount: String? {
        guard effectiveSources.contains(where: { $0.id == "local" && UsageMenuScope.gemini.includes($0) }) else { return nil }
        return localLiveGeminiAccount ?? localGeminiEvidence.confirmedAccount
    }

    var latestGeminiPlan: String? {
        let active = currentLocalGeminiAccount ?? latestGeminiQuota?.accountKey
        for source in effectiveSources where source.transport != .ssh && UsageMenuScope.gemini.includes(source) {
            if let active, statuses[source.id]?.quotas.contains(where: { $0.provider == "gemini" && $0.accountKey == active }) != true {
                continue
            }
            if let plan = statuses[source.id]?.geminiPlan, !plan.isEmpty {
                return plan
            }
        }
        return geminiPeriods.first?.planTitle
    }

    var hasOfflineGeminiNodes: Bool {
        guard topologyMode != .localOnly else { return false }
        return effectiveSources.contains { $0.transport != .ssh && $0.id != "local" && $0.isEnabled && $0.includesGemini && !$0.isOnline }
    }

    var hasOfflineClaudeNodes: Bool {
        guard topologyMode != .localOnly else { return false }
        return effectiveSources.contains { $0.transport != .ssh && $0.id != "local" && $0.isEnabled && $0.includesClaude && !$0.isOnline }
    }

    func isProviderEnabledAnywhere(_ scope: UsageMenuScope) -> Bool {
        activeProviders.contains(scope)
    }

    func isProviderEnabledInSelection(_ scope: UsageMenuScope) -> Bool {
        effectiveSources.contains { (filter.sourceID.isEmpty || filter.sourceID == $0.id) && scope.includes($0) }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        filter.localOnly = (topologyMode == .localOnly)
        Task { [weak self] in
            guard let self else { return }
            do {
                hubClaudeEvidence = await store.restoreValuation("claudeValuation")
                try await bootstrapInitialSources()
                for source in sources {
                    statuses[source.id] = try await store.status(for: source)
                }
                hubGeminiEvidence = await store.restoreValuation("geminiValuation")
                recalculateGeminiValuation()
                reloadDashboard()
                reloadMenuDashboards()
                restartTopologyLoops()
                if automaticRefresh {
                    refresh(manual: false)
                }
                scheduleRefresh()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func bootstrapInitialSources() async throws {
        var loaded = try await store.sources()
        let agyBrainExists = await Task.detached(priority: .utility) { FileManager.default.fileExists(
            atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain").path
        ) }.value
        let migratedGeminiKey = "ControlCenter.didBootstrapLocalGemini"
        if loaded.isEmpty {
            var initialLocal = UsageSource.local
            initialLocal.includesGemini = agyBrainExists
            UserDefaults.standard.set(true, forKey: migratedGeminiKey)
            try await store.save(initialLocal)
            loaded = [initialLocal]
        } else if !UserDefaults.standard.bool(forKey: migratedGeminiKey) {
            UserDefaults.standard.set(true, forKey: migratedGeminiKey)
            if agyBrainExists, let idx = loaded.firstIndex(where: { $0.id == "local" }), !loaded[idx].includesGemini {
                loaded[idx].includesGemini = true
                try await store.save(loaded[idx])
            }
            if UserDefaults.standard.object(forKey: "ControlCenter.topologyMode") == nil,
               loaded.contains(where: { $0.id != "local" && $0.isEnabled }) {
                topologyMode = .remoteHub
            }
        }
        sources = loaded
        if let local = loaded.first(where: { $0.id == "local" }) {
            do {
                try await client.reconcileLocalBridges(for: local, previous: nil)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func stop() {
        isStarted = false
        localQuotaPolling.suspend()
        remoteActivity.stop()
        refreshTask?.cancel()
        timerTask?.cancel()
        dashboardTask?.cancel()
        menuDashboardTask?.cancel()
        valuationTask?.cancel()
        cancelClaudeDisplaySync()
        hubEventTask?.cancel()
        updateLocalLiveReader()
        Task { await hubClient.stopLanHub() }
        analytics.stop()
    }

    func setConnectionAllowed(_ allowed: Bool, localAllowed: Bool) {
        remoteActivity.setLocalReadAllowed(localAllowed)
        // 断网和合盖会暂停刷新, 本机任务管道有独立的开关
        updateLocalLiveReader()
        guard isRefreshAllowed != allowed else { return }
        isRefreshAllowed = allowed
        if allowed {
            restartTopologyLoops()
            refresh(manual: false)
            scheduleRefresh()
            analytics.resumeAfterWake()
            return
        }
        localQuotaPolling.suspend()
        cancelRefresh()
        timerTask?.cancel()
        timerTask = nil
        cancelClaudeDisplaySync()
        hubEventTask?.cancel()
        hubEventTask = nil
        Task { await hubClient.stopLanHub() }
        analytics.pauseForSleep()
    }

    func refresh(manual: Bool = true) {
        guard refreshTask == nil, !isRefreshing, isRefreshAllowed, !savingHub, pendingNodes.isEmpty else { return }
        isRefreshing = true
        error = nil
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                isRefreshing = false
                refreshingSource = ""
                refreshTask = nil
                if !Task.isCancelled {
                    recalculateGeminiValuation()
                    reloadDashboard()
                    reloadMenuDashboards()
                }
            }
            do {
                let loaded = try await store.sources()
                try Task.checkCancellation()
                if sources != loaded {
                    sources = loaded
                }
            } catch {
                self.error = error.localizedDescription
                return
            }
            if topologyMode != .localOnly {
                await refreshHubIfConfigured()
            }
            await refreshDirectSources(manual: manual)
        }
    }

    private func refreshDirectSources(manual: Bool) async {
        let candidates = effectiveSources.filter { $0.isEnabled && ($0.transport == .local || $0.transport == .https) }
        for source in candidates {
            if Task.isCancelled {
                break
            }
            if !manual, let next = nextAttempts[source.id], next > Date() {
                continue
            }
            refreshingSource = source.name
            do {
                try await refreshSingleSource(source)
                failures[source.id] = 0
                nextAttempts[source.id] = nil
            } catch is CancellationError {
                break
            } catch {
                var status = statuses[source.id] ?? UsageSourceStatus()
                status.error = error.localizedDescription
                statuses[source.id] = status
                let count = min(6, (failures[source.id] ?? 0) + 1)
                failures[source.id] = count
                nextAttempts[source.id] = Date().addingTimeInterval(min(3600, 300 * pow(2, Double(count - 1))))
            }
        }
    }

    private func refreshSingleSource(_ source: UsageSource) async throws {
        var cursor = try await store.cursor(for: source)
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        var scan = true
        var complete = false
        for _ in 0 ..< 40 {
            try Task.checkCancellation()
            let response = try await client.fetch(source: source, cursor: cursor, scan: scan)
            try Task.checkCancellation()
            try await store.apply(response, source: source)
            if source.codexAuthentication == .api,
               response.records.contains(where: { $0.provider == "codex" && $0.auth == "oauth" && $0.kind == "usage" && $0.subscriptionEligible != false }),
               let index = sources.firstIndex(where: { $0.id == source.id && !$0.hasRecordedCodexOAuth }) {
                sources[index].hasRecordedCodexOAuth = true
            }
            cursor = UsageCursor(epoch: response.epoch, revision: response.cursor)
            var status = try await store.status(for: source)
            status.currentCodexAuthentication = response.currentCodexAuthentication
            if statuses[source.id] != status {
                statuses[source.id] = status
            }
            if !response.hasMore {
                if response.scanComplete != false || source.transport == .https || source.collectorCacheDirectory != nil {
                    complete = true
                    break
                }
                scan = true
            } else {
                scan = false
            }
            if ContinuousClock.now >= deadline {
                break
            }
        }
        if !complete {
            statuses[source.id]?.warnings.append("历史数据仍在回填, 下次刷新继续")
        }
        try Task.checkCancellation()
        guard source.transport == .local else { return }
        if source.includesGemini, let val = try? await client.fetchLocalGeminiValuation(source: source, scan: false) {
            try Task.checkCancellation()
            localGeminiEvidence = val
        }
        if source.includesClaude, let val = try? await client.fetchLocalClaudeValuation(source: source), val.complete != false {
            try Task.checkCancellation()
            localClaudeEvidence = val
        }
    }

    private struct ActiveHubEndpoint {
        let url: String
        let token: String
        let allowHTTP: Bool
    }

    private func activeHubEndpoint() async throws -> ActiveHubEndpoint? {
        switch topologyMode {
        case .localOnly:
            return nil
        case .lanDirect:
            let token = try await hubClient.startLanHubIfNeeded(port: lanPort)
            return ActiveHubEndpoint(url: "http://127.0.0.1:\(lanPort)", token: token, allowHTTP: true)
        case .remoteHub:
            let trimmed = remoteHubURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard let token = await hubClient.loadSecret(account: "remote-hub", isNodeToken: false), !token.isEmpty else {
                throw UsageCenterError(message: "请在节点与部署页填写常驻中枢管理密钥")
            }
            return ActiveHubEndpoint(url: trimmed, token: token, allowHTTP: false)
        }
    }

    private func refreshHubIfConfigured() async {
        let generation = hubGeneration
        do {
            guard let endpoint = try await activeHubEndpoint() else {
                hubHealthy = nil
                hubStatusText = topologyMode == .localOnly ? "未启用外部中枢" : "待填写中枢地址"
                return
            }
            refreshingSource = topologyMode == .lanDirect ? "局域网接收端" : "常驻中枢"
            var cursor = try await store.hubCursor()
            for page in 1 ... 25 {
                try Task.checkCancellation()
                let pulled = try await hubClient.pull(
                    hubURL: endpoint.url,
                    readToken: endpoint.token,
                    epoch: cursor.epoch,
                    cursor: cursor.revision,
                    allowHTTP: endpoint.allowHTTP,
                    geminiAccount: currentLocalGeminiAccount
                )
                guard generation == hubGeneration, !Task.isCancelled else { return }
                try await applyPulledHubData(pulled, finalPage: !pulled.hasMore || page == 25)
                guard generation == hubGeneration, !Task.isCancelled else { return }
                hubLiveRevision = max(hubLiveRevision, pulled.liveRevision)
                cursor = UsageCursor(epoch: pulled.epoch, revision: pulled.cursor)
                if !pulled.hasMore {
                    break
                }
            }
            markHubConnected()
        } catch is CancellationError {
            return
        } catch {
            guard generation == hubGeneration, !Task.isCancelled else { return }
            hubHealthy = false
            hubStatusText = error.localizedDescription
            self.error = error.localizedDescription
        }
    }

    private func applyPulledHubData(_ pulled: HubPullResponse, finalPage: Bool) async throws {
        let existingByID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        var mappedNodes: [UsageSource] = []
        var mappedStatuses: [String: UsageSourceStatus] = [:]
        for remote in pulled.nodes where remote.id != "local" {
            var source = existingByID[remote.id] ?? UsageSource(id: remote.id, name: remote.name, transport: .probe)
            source.transport = .probe
            source.name = remote.name.isEmpty ? source.name : remote.name
            source.isEnabled = remote.enabled
            source.includesCodex = remote.enabledProviders.contains("codex")
            source.includesClaude = remote.enabledProviders.contains("claude")
            source.includesGemini = remote.enabledProviders.contains("gemini")
            source.bridgeStatusLine = remote.bridgeStatusLine
            source.detectedProviders = remote.detectedProviders
            source.probeVersion = remote.probeVersion
            // 首次心跳前保留创建节点时选择的部署平台
            if !remote.platform.isEmpty {
                source.platformName = remote.platform
            }
            source.lastSeenAt = remote.lastSeenAt
            source.isOnline = remote.online
            mappedNodes.append(source)
            mappedStatuses[remote.id] = UsageSourceStatus(
                lastSuccess: remote.lastSeenAt.map { Date(timeIntervalSince1970: $0) },
                warnings: remote.warnings,
                quotas: remote.quotas,
                currentCodexAuthentication: remote.currentCodexAuthentication,
                geminiPlan: remote.geminiPlan
            )
        }
        try await store.applyHubBatch(
            epoch: pulled.epoch,
            cursor: pulled.cursor,
            reset: pulled.reset,
            generatedAt: pulled.generatedAt,
            nodes: mappedNodes,
            nodeStatuses: mappedStatuses,
            records: pulled.records
        )
        try Task.checkCancellation()
        guard finalPage else { return }
        if let gval = pulled.geminiValuation, gval != hubGeminiEvidence {
            try await store.saveValuation(gval, forKey: "geminiValuation")
            try Task.checkCancellation()
            hubGeminiEvidence = gval
        }
        if let cval = pulled.claudeValuation, cval != hubClaudeEvidence {
            try await store.saveValuation(cval, forKey: "claudeValuation")
            try Task.checkCancellation()
            hubClaudeEvidence = cval
        }
        let loaded = try await store.sources()
        try Task.checkCancellation()
        if sources != loaded {
            sources = loaded
        }
        let combined = statuses.merging(mappedStatuses) { _, update in update }
        if statuses != combined {
            statuses = combined
        }
        for node in mappedNodes {
            let nodeTasks = pulled.liveTasks[node.id] ?? []
            remoteActivity.applyProbeSnapshot(
                sourceID: node.id,
                tasks: nodeTasks,
                isOnline: node.isOnline,
                emitLiveNotifications: true
            )
        }
        remoteActivity.clearProbeSnapshots(keeping: Set(mappedNodes.map(\.id)))
    }

    private func markHubConnected() {
        guard topologyMode != .localOnly else { return }
        let text = topologyMode == .lanDirect ? "本机接收端运行中 (:\(lanPort))" : "中枢已连接 · 实时同步"
        if hubHealthy != true {
            hubHealthy = true
        }
        if hubStatusText != text {
            hubStatusText = text
        }
    }

    private func restartTopologyLoops() {
        // 同一端点的监听器重启时保留进行中的分页请求
        cancelClaudeDisplaySync()
        hubEventTask?.cancel()
        hubEventTask = nil
        updateLocalLiveReader()
        guard isRefreshAllowed else { return }
        guard topologyMode != .localOnly else {
            Task { await hubClient.stopLanHub() }
            hubHealthy = nil
            hubStatusText = "未启用外部中枢"
            return
        }

        hubHealthy = nil
        hubStatusText = "正在连接中枢…"
        let generation = hubGeneration
        hubEventTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    guard let endpoint = try await activeHubEndpoint() else {
                        hubStatusText = "待填写中枢地址"
                        try await Task.sleep(for: .seconds(5))
                        continue
                    }
                    let events = try await hubClient.waitEvents(
                        hubURL: endpoint.url,
                        readToken: endpoint.token,
                        revision: hubLiveRevision,
                        allowHTTP: endpoint.allowHTTP
                    )
                    guard !Task.isCancelled, generation == hubGeneration else { return }
                    markHubConnected()
                    if events.liveRevision > hubLiveRevision {
                        hubLiveRevision = events.liveRevision
                        applyLiveEventFrame(events)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, generation == hubGeneration else { return }
                    hubHealthy = false
                    hubStatusText = "中枢连接中断, 正在重试"
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
            }
        }
    }

    private func updateLocalLiveReader() {
        let local = sources.first { source in
            source.id == "local" && source.transport == .local && source.isEnabled && source.validationError == nil
                && (source.includesClaude || source.includesGemini
                    || (source.includesCodex && source.additionalDirectories?.contains { $0.provider == .codex } == true))
        }
        let target = isStarted && remoteActivity.canReadLocal ? local : nil
        guard target != localLiveSource else { return }
        let previous = localLiveTask
        previous?.cancel()
        localLiveSource = target
        cancelClaudeDisplaySync()
        if !isStarted || remoteActivity.canReadLocal {
            remoteActivity.invalidateLocalProbe(clearTasks: true)
        }
        guard let target else { return }
        localLiveTask = Task { [weak self] in
            // 先等旧进程关闭套接字, 防止配置切换后同时订阅同一目录
            await previous?.value
            while !Task.isCancelled {
                guard let self, localLiveSource == target else { return }
                updateLocalGeminiQuotaPolling()
                var accountAtRead = localLiveGeminiAccount
                do {
                    try await client.streamLocalActivity(source: target) { [weak self] snapshot in
                        guard let self, !Task.isCancelled, localLiveSource == target else { return false }
                        applyLocalSnapshot(snapshot, accountAtRead: accountAtRead)
                        try await Task.sleep(for: .seconds(3))
                        try Task.checkCancellation()
                        updateLocalGeminiQuotaPolling()
                        accountAtRead = localLiveGeminiAccount
                        return true
                    }
                } catch {
                    guard !Task.isCancelled, localLiveSource == target else { return }
                    remoteActivity.invalidateLocalProbe(clearTasks: false)
                }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private func applyLocalSnapshot(_ snapshot: UsageCollectorClient.LocalActivitySnapshot, accountAtRead: String?) {
        remoteActivity.applyProbeSnapshot(sourceID: "local", tasks: snapshot.tasks, isOnline: true, emitLiveNotifications: true)
        guard isRefreshAllowed else { return }
        // 主动额度查询可能在读取快照期间切换账号
        let staleGemini = accountAtRead != localLiveGeminiAccount && snapshot.geminiAccountKey != localLiveGeminiAccount
        if !staleGemini, let account = snapshot.geminiAccountKey, account != localLiveGeminiAccount {
            localLiveGeminiAccount = account
            statuses["local"]?.quotas.removeAll { $0.provider == "gemini" && $0.accountKey != account }
            recalculateGeminiValuation()
        }
        applyLocalLiveQuotas(staleGemini ? snapshot.quotas.filter { $0.provider != "gemini" } : snapshot.quotas)
        syncClaudeDisplay(enabled: snapshot.claudeQuotaSync == true)
    }

    private func cancelClaudeDisplaySync() {
        claudeDisplayTask?.cancel()
        claudeDisplayTask = nil
        nextClaudePublish = .distantPast
    }

    private func syncClaudeDisplay(enabled: Bool) {
        guard let local = localLiveSource, claudeDisplayTask == nil, !savingHub else { return }
        let active = enabled && local.includesClaude
        guard active || lastClaudeDisplay != nil || needsClaudeRevocation else { return }
        let targets = active ? effectiveSources.filter {
            $0.transport == .probe && UsageMenuScope.claude.includes($0)
        }.map(\.id).sorted() : []
        let display = ClaudeQuotaDisplay(
            fiveHour: active ? .init(latestClaudeQuota, name: "5h") : nil,
            sevenDay: active ? .init(claudeWeeklyQuota, name: "7d") : nil,
            clearedAt: active ? Int64(claudeClearTime) : 0,
            targets: targets
        )
        guard (active ? display : nil) != lastClaudeDisplay || Date() >= nextClaudePublish else { return }
        // 单独发送展示数据, 中枢慢响应不能挡住本机实时任务管道
        let generation = hubGeneration
        claudeDisplayTask = Task {
            defer {
                if !Task.isCancelled {
                    claudeDisplayTask = nil
                }
            }
            guard !Task.isCancelled, generation == hubGeneration, isRefreshAllowed else { return }
            if targets.isEmpty, lastClaudeDisplay?.targets.isEmpty == false {
                needsClaudeRevocation = true
            }
            do {
                try await hubClient.writeClaudeDisplay(active ? display : nil, home: local.claudeHome)
                guard !Task.isCancelled, generation == hubGeneration else { return }
                lastClaudeDisplay = active ? display : nil
                nextClaudePublish = Date().addingTimeInterval(60)
                guard !targets.isEmpty || needsClaudeRevocation,
                      let endpoint = try await activeHubEndpoint(), !Task.isCancelled, generation == hubGeneration else { return }
                try await hubClient.publishClaudeDisplay(display, hubURL: endpoint.url, readToken: endpoint.token, allowHTTP: endpoint.allowHTTP)
                if !Task.isCancelled, generation == hubGeneration {
                    needsClaudeRevocation = false
                }
            } catch {
                // 旧中枢没有展示接口, 保留原有采集和本机显示
                if !Task.isCancelled {
                    nextClaudePublish = Date().addingTimeInterval(60)
                }
            }
        }
    }

    private func updateLocalGeminiQuotaPolling() {
        guard localGeminiQuotaProbeEnabled, isStarted, isRefreshAllowed else {
            localQuotaPolling.suspend()
            return
        }
        let local = sources.first { $0.id == "local" && $0.transport == .local }
        localQuotaPolling.update(source: local, account: currentLocalGeminiAccount) { [weak self] observation, account in
            guard let self, !Task.isCancelled, isStarted, isRefreshAllowed, localGeminiQuotaProbeEnabled else { return }
            if localGeminiQuotaProbeFailed {
                localGeminiQuotaProbeFailed = false
            }
            await acceptActiveGeminiQuota(observation, for: account)
        } failed: { [weak self] in
            if self?.localGeminiQuotaProbeFailed == false {
                self?.localGeminiQuotaProbeFailed = true
            }
        }
    }

    private func acceptActiveGeminiQuota(_ observation: UsageQuotaObservation, for account: String) async {
        guard localGeminiQuotaProbeEnabled, isRefreshAllowed, !Task.isCancelled, observation.accountKey == account,
              let local = sources.first(where: { $0.id == "local" && $0.transport == .local && UsageMenuScope.gemini.includes($0) }) else { return }
        do {
            guard try await client.recordLocalGeminiQuota(observation, source: local) else { return }
            try Task.checkCancellation()
            if localLiveGeminiAccount != account {
                statuses[local.id]?.quotas.removeAll { $0.provider == "gemini" && $0.accountKey != account }
                localLiveGeminiAccount = account
            }
            applyLocalLiveQuotas([observation], confirmedGeminiRead: true)
            let evidence = try await client.fetchLocalGeminiValuation(source: local, scan: false)
            try Task.checkCancellation()
            guard localLiveGeminiAccount == account, evidence.confirmedAccount == account else { return }
            localGeminiEvidence = evidence
            recalculateGeminiValuation()
        } catch {
            if !Task.isCancelled {
                localGeminiQuotaProbeFailed = true
            }
        }
    }

    private func applyLocalLiveQuotas(_ liveQuotas: [UsageQuotaObservation], confirmedGeminiRead: Bool = false) {
        guard !liveQuotas.isEmpty else { return }
        let previous = liveValuationWindows
        var st = statuses["local"] ?? UsageSourceStatus()
        var byProvider = Dictionary(uniqueKeysWithValues: st.quotas.map { ($0.provider, $0) })
        let now = Date().timeIntervalSince1970
        var changed = false
        for q in liveQuotas where q.isValid {
            if let existing = byProvider[q.provider] {
                // Claude 的短窗可能单独推进, 周窗缺失时也要送入分窗选择
                let shortAdvanced = q.provider == "claude" && q.observedAt >= existing.observedAt
                    && q.windows.contains { $0.name == "5h" && ($0.resetsAt ?? 0) > now }
                if q != existing, shortAdvanced || q.isPreferred(over: existing, at: now, confirmedGeminiRead: confirmedGeminiRead) {
                    byProvider[q.provider] = q
                    changed = true
                }
            } else {
                byProvider[q.provider] = q
                changed = true
            }
        }
        if changed {
            st.quotas = Array(byProvider.values)
            statuses["local"] = st
            if previous != liveValuationWindows {
                recalculateGeminiValuation()
            }
        }
    }

    func applyLiveEventFrame(_ events: HubEventsResponse) {
        var nextSources = sources
        var nextStatuses = statuses
        let previous = liveValuationWindows
        let changedAccount = currentLocalGeminiAccount == nil && events.geminiAccountKey != hubGeminiEvidence.confirmedAccount
        if changedAccount {
            hubGeminiEvidence = .empty
            if automaticRefresh, events.geminiAccountKey != nil {
                refresh(manual: false)
            }
        }
        for remote in events.nodes where remote.id != "local" {
            var st = statuses[remote.id] ?? UsageSourceStatus()
            st.lastSuccess = remote.lastSeenAt.map { Date(timeIntervalSince1970: $0) } ?? st.lastSuccess
            st.quotas = remote.quotas
            st.warnings = remote.warnings
            st.geminiPlan = remote.geminiPlan
            st.currentCodexAuthentication = remote.currentCodexAuthentication ?? st.currentCodexAuthentication
            nextStatuses[remote.id] = st
            if let idx = nextSources.firstIndex(where: { $0.id == remote.id }) {
                nextSources[idx].isOnline = remote.online
                nextSources[idx].lastSeenAt = remote.lastSeenAt
                nextSources[idx].detectedProviders = remote.detectedProviders
            }
            remoteActivity.applyProbeSnapshot(
                sourceID: remote.id,
                tasks: events.liveTasks[remote.id] ?? [],
                isOnline: remote.online,
                emitLiveNotifications: true
            )
        }
        if sources != nextSources {
            sources = nextSources
        }
        if statuses != nextStatuses {
            statuses = nextStatuses
        }
        if changedAccount || previous != liveValuationWindows {
            recalculateGeminiValuation()
        }
    }

    func saveHubSettings(mode: ControlCenterTopologyMode, hubURL: String, readToken: String, port: Int) async -> Bool {
        guard !savingHub, pendingNodes.isEmpty else {
            error = "请等待正在保存的配置完成"
            return false
        }
        guard isRefreshAllowed || mode == .localOnly else {
            error = "当前已暂停联网, 请恢复后再连接中枢"
            return false
        }
        savingHub = true
        error = nil
        let url = hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = readToken.trimmingCharacters(in: .whitespacesAndNewlines)
        hubGeneration &+= 1
        hubLiveRevision = 0
        cancelClaudeDisplaySync()
        hubEventTask?.cancel()
        refreshTask?.cancel()
        await refreshTask?.value
        do {
            try await hubClient.verifyHub(mode: mode, url: url, token: token, port: port, currentURL: remoteHubURL)
            if mode != .lanDirect {
                await hubClient.stopLanHub()
            }
            if mode == .lanDirect {
                lanPort = port
            }
            if mode == .remoteHub {
                remoteHubURL = url
            }
            if topologyMode != mode {
                topologyMode = mode
            } else {
                restartTopologyLoops()
            }
            savingHub = false
            if mode != .localOnly {
                hubHealthy = true
                hubStatusText = "已连接, 正在同步"
            }
            refresh(manual: true)
            return true
        } catch {
            if mode == .lanDirect, topologyMode != .lanDirect || port != lanPort {
                await hubClient.stopLanHub()
            }
            savingHub = false
            restartTopologyLoops()
            self.error = "配置未应用, " + error.localizedDescription
            return false
        }
    }

    private func beginEditing(_ id: String) throws {
        guard !savingHub, !isRefreshing, pendingNodes.insert(id).inserted else {
            throw UsageCenterError(message: "当前正在同步或保存配置, 请稍后重试")
        }
        error = nil
    }

    func upsertProbeNode(_ proposed: UsageSource, rotateToken: Bool) async throws -> String {
        var source = proposed
        source.id = source.id.trimmingCharacters(in: .whitespacesAndNewlines)
        source.name = source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let validation = source.validationError {
            throw UsageCenterError(message: validation)
        }
        guard source.transport == .probe, source.id != "local" else {
            throw UsageCenterError(message: "请指定独立的探针节点标识")
        }
        if !rotateToken, sources.contains(where: { $0.id == source.id }) {
            throw UsageCenterError(message: "节点标识已存在, 请在该节点的目录设置中更新安装命令")
        }
        try beginEditing(source.id)
        defer { pendingNodes.remove(source.id) }
        if rotateToken {
            guard let current = self.source(id: source.id), current.transport == .probe else {
                throw UsageCenterError(message: "探针节点已移除")
            }
            source = current
        }
        guard let endpoint = try await activeHubEndpoint() else {
            throw UsageCenterError(message: "请先切换到局域网直连或自建常驻中枢模式")
        }
        let rawWriteToken = HubCrypto.randomToken(prefix: "cbw_")
        try await hubClient.upsertNode(
            hubURL: endpoint.url,
            readToken: endpoint.token,
            source: source,
            signingKey: HubCrypto.deriveSigningKey(rawWriteToken: rawWriteToken),
            allowHTTP: endpoint.allowHTTP
        )
        try await hubClient.saveSecret(rawWriteToken, account: source.id, isNodeToken: true)
        try await store.save(source, updateDirectories: !rotateToken)
        sources = try await store.sources()
        reloadDashboard()
        reloadMenuDashboards()
        return try await installCommand(for: source)
    }

    func installCommand(for source: UsageSource) async throws -> String {
        guard source.transport == .probe else { throw UsageCenterError(message: "请先选择探针节点") }
        guard let rawToken = await hubClient.loadSecret(account: source.id, isNodeToken: true), !rawToken.isEmpty else {
            throw UsageCenterError(message: "本机缺少该节点的写入密钥, 可在节点菜单中选择轮换密钥后重新安装")
        }
        let externalURL: String
        switch topologyMode {
        case .remoteHub:
            externalURL = remoteHubURL
        case .lanDirect:
            let ip = await Task.detached { HubCrypto.localIPv4Addresses().first }.value ?? "127.0.0.1"
            externalURL = "http://\(ip):\(lanPort)"
        case .localOnly:
            throw UsageCenterError(message: "请先选择探针的中枢连接方式")
        }
        guard !externalURL.isEmpty else { throw UsageCenterError(message: "请先配置中枢地址") }
        return try HubCrypto.probeInstallCommand(
            hubURL: externalURL,
            nodeID: source.id,
            rawWriteToken: rawToken,
            providers: source.isEnabled ? source.enabledProviderNames : [],
            bridgeStatusLine: source.bridgeStatusLine,
            directoryArguments: source.additionalDirectoryArguments,
            windows: source.isWindowsProbe
        )
    }

    func updateProbeDirectories(_ directories: [UsageDataDirectory]?, nodeID: String) async throws -> String {
        guard var source = sources.first(where: { $0.id == nodeID && $0.transport == .probe }) else {
            throw UsageCenterError(message: "探针节点已移除")
        }
        try beginEditing(nodeID)
        defer { pendingNodes.remove(nodeID) }
        source.additionalDirectories = directories ?? source.additionalDirectories
        let command = try await installCommand(for: source)
        if let directories {
            try await store.setProbeDirectories(directories, nodeID: nodeID, windows: source.isWindowsProbe)
            sources = try await store.sources()
        }
        return command
    }

    func setChannel(_ provider: UsageMenuScope, enabled: Bool, for source: UsageSource) async {
        await editSource(source.id) { updated in
            switch provider {
            case .codex: updated.includesCodex = enabled
            case .claude: updated.includesClaude = enabled
            case .gemini: updated.includesGemini = enabled
            case .all: return
            }
        }
    }

    func setSourceEnabled(_ enabled: Bool, for source: UsageSource) async {
        await editSource(source.id) { $0.isEnabled = enabled }
    }

    func setBridgeStatusLine(_ enabled: Bool, for source: UsageSource) async {
        await editSource(source.id) { $0.bridgeStatusLine = enabled }
    }

    private func editSource(_ id: String, change: @escaping @MainActor (inout UsageSource) -> Void) async {
        let previous = queuedEdits[id]
        if previous == nil {
            do { try beginEditing(id) } catch {
                self.error = error.localizedDescription
                return
            }
        }
        // 同一节点的下一次修改基于前一次保存后的值, 避免旧快照覆盖其他渠道
        let task = Task { [weak self] in
            await previous?.value
            guard let self, let source = source(id: id), source.transport != .ssh else { return }
            var updated = source
            change(&updated)
            guard updated != source else { return }
            if let message = updated.validationError {
                error = message
                return
            }
            await applySourceMutation(updated)
        }
        queuedEdits[id] = task
        await task.value
        guard queuedEdits[id] == task else { return }
        queuedEdits[id] = nil
        pendingNodes.remove(id)
        if id == "local", source(id: id)?.isEnabled == true {
            refresh(manual: true)
        }
    }

    private func applySourceMutation(_ updated: UsageSource) async {
        do {
            if updated.transport == .probe {
                guard let endpoint = try await activeHubEndpoint() else {
                    throw UsageCenterError(message: "需要连接中枢才能修改探针配置")
                }
                try await hubClient.upsertNode(
                    hubURL: endpoint.url,
                    readToken: endpoint.token,
                    source: updated,
                    signingKey: nil,
                    allowHTTP: endpoint.allowHTTP
                )
            }
            try await saveSourceConfiguration(updated, updateDirectories: false)
            sources = try await store.sources()
            recalculateGeminiValuation()
            reloadDashboard()
            reloadMenuDashboards()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func saveSourceConfiguration(_ source: UsageSource, updateDirectories: Bool) async throws {
        guard source.transport == .local else {
            try await store.save(source, updateDirectories: updateDirectories)
            return
        }
        let previous = sources.first { $0.id == source.id }
        do {
            try await client.reconcileLocalBridges(for: source, previous: previous)
            try await store.save(source, updateDirectories: updateDirectories)
        } catch {
            if let previous {
                try? await client.reconcileLocalBridges(for: previous, previous: source)
            }
            throw error
        }
    }

    func cancelRefresh() {
        refreshTask?.cancel()
    }

    func save(_ source: UsageSource, token: String) async -> Bool {
        guard source.transport != .ssh else { return false }
        guard !isRefreshing else {
            error = "同步进行中, 请稍后重试"
            return false
        }
        let previous = sources.first { $0.id == source.id }
        let directoriesChanged = previous?.additionalDirectories != source.additionalDirectories
        do {
            try beginEditing(source.id)
            defer { pendingNodes.remove(source.id) }
            if let validation = source.validationError {
                throw UsageCenterError(message: validation)
            }
            try await client.saveToken(token, for: source.id)
            try await saveSourceConfiguration(source, updateDirectories: true)
            sources = try await store.sources()
            reloadDashboard()
            reloadMenuDashboards()
            if source.transport == .local, source.isEnabled, directoriesChanged {
                pendingNodes.remove(source.id)
                refresh(manual: true)
            }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func remove(_ source: UsageSource) async {
        guard source.id != "local" else { return }
        do {
            try beginEditing(source.id)
            defer { pendingNodes.remove(source.id) }
            guard let current = self.source(id: source.id), current.collectionConfiguration == source.collectionConfiguration else {
                throw UsageCenterError(message: "节点配置已变化, 请重新确认")
            }
            if source.transport == .probe {
                guard isRefreshAllowed, let endpoint = try await activeHubEndpoint() else {
                    throw UsageCenterError(message: "无法确认中枢状态, 已保留本机数据")
                }
                try await hubClient.deleteNode(hubURL: endpoint.url, readToken: endpoint.token, nodeID: source.id, allowHTTP: endpoint.allowHTTP)
            }
            try await store.remove(source)
            await hubClient.deleteSecret(account: source.id, isNodeToken: true)
            remoteActivity.clearProbeSnapshots(keeping: Set(sources.filter { $0.id != source.id }.map(\.id)))
            await client.deleteToken(for: source.id)
            sources = try await store.sources()
            statuses[source.id] = nil
            if filter.sourceID == source.id {
                filter.sourceID = ""
            }
            recalculateGeminiValuation()
            reloadDashboard()
            reloadMenuDashboards()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func reconcileMenuScope() {
        let allowed = visibleMenuScopes
        if !allowed.contains(menuScope) {
            menuScope = allowed.first ?? .codex
        }
        if !filter.provider.isEmpty,
           let filterScope = UsageMenuScope(rawValue: filter.provider),
           !activeProviders.contains(filterScope) {
            filter.provider = ""
        }
    }
}

extension UsageCenterViewModel {
    private func updateClaudeQuotas(reset: Bool = false) {
        let enabled = effectiveSources.filter { $0.transport != .ssh && UsageMenuScope.claude.includes($0) }
        let observations = enabled.flatMap { statuses[$0.id]?.quotas ?? [] }
        let now = Date().timeIntervalSince1970
        // 清零证据到达后只核对各设备与周账本, 上次显示的旧峰值不能充当独立回执
        let previousWeek = reset || claudeClearTime > 0 ? [] : claudeWeeklyQuota.map { [$0] } ?? []
        var history = enabled.contains { $0.id == "local" } ? localClaudeEvidence.windows : []
        if enabled.contains(where: { $0.transport == .probe }) {
            history += hubClaudeEvidence.windows
        }
        let selected = GeminiValuationCalculator.claudeWeeklyQuota(
            observations: observations + previousWeek, history: history, now: now
        )
        claudeClearTime = GeminiValuationCalculator.claudeClearTime(history: history, weekly: selected)
        let short = UsageQuotaObservation.claudeFiveHourQuota(
            observations: observations, previous: reset ? nil : latestClaudeQuota, weekly: selected, now: now, clearedAt: claudeClearTime
        )
        if short != latestClaudeQuota {
            latestClaudeQuota = short
        }
        if selected != claudeWeeklyQuota {
            claudeWeeklyQuota = selected
        }
    }

    var latestGeminiQuota: UsageQuotaObservation? {
        var latest: UsageQuotaObservation?
        let now = Date().timeIntervalSince1970
        let geminiAccount = currentLocalGeminiAccount ?? (topologyMode == .localOnly ? nil : hubGeminiEvidence.confirmedAccount)
        for source in effectiveSources where source.transport != .ssh && UsageMenuScope.gemini.includes(source) {
            for quota in statuses[source.id]?.quotas ?? [] where quota.provider == "gemini" {
                if let account = geminiAccount, quota.accountKey != account {
                    continue
                }
                if latest.map({ quota.isPreferred(over: $0, at: now) }) ?? true {
                    latest = quota
                }
            }
        }
        return latest
    }

    private struct LiveValuationWindows: Equatable {
        let geminiAccount: String?
        let gemini: UsageQuotaObservation.Window?
        let claude: UsageQuotaObservation.Window?
    }

    private var liveValuationWindows: LiveValuationWindows {
        let gemini = latestGeminiQuota
        return LiveValuationWindows(
            geminiAccount: gemini?.accountKey,
            gemini: gemini?.windows.first { $0.name == "7d" },
            claude: claudeWeeklyQuota?.windows.first { $0.name == "7d" }
        )
    }

    private func recalculateGeminiValuation() {
        valuationTask?.cancel()
        guard centerVisible, activeSection == .usage else { return }
        let localOnly = (topologyMode == .localOnly)
        let localSource = sources.first { $0.id == "local" }
        let gEvidences = (localSource?.isEnabled == true && localSource?.includesGemini == true ? [localGeminiEvidence] : [])
            + (localOnly ? [] : [hubGeminiEvidence])
        let cEvidences = (localSource?.isEnabled == true && localSource?.includesClaude == true ? [localClaudeEvidence] : [])
            + (localOnly ? [] : [hubClaudeEvidence])
        let liveG = latestGeminiQuota
        let geminiAccount = currentLocalGeminiAccount ?? liveG?.accountKey ?? (localOnly ? nil : hubGeminiEvidence.confirmedAccount)
        let liveC = claudeWeeklyQuota
        let book = geminiPriceBook

        valuationTask = Task { [weak self, store] in
            async let claude = store.claudeValuationPeriods(evidences: cEvidences, weekly: liveC, localOnly: localOnly, prices: book)
            let work = Task.detached(priority: .utility) {
                GeminiValuationCalculator.computePeriods(
                    provider: "gemini", evidences: gEvidences, liveWeeklyObservation: liveG,
                    preferredGeminiAccount: geminiAccount, priceBook: book
                ) { _, _ in }
            }
            let gemini = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled else { return }
            if geminiPeriods != gemini {
                geminiPeriods = gemini
            }
            guard let result = try? await claude, !Task.isCancelled else { return }
            if claudePeriods != result {
                claudePeriods = result
            }
        }
    }
}

extension UsageCenterViewModel {
    private func reloadDashboard() {
        dashboardTask?.cancel()
        guard centerVisible else { return }
        if activeSection == .dailyValue {
            dailyValueRevision += 1
            return
        }
        guard activeSection == .usage else { return }
        var requestedFilter = filter
        requestedFilter.localOnly = (topologyMode == .localOnly)
        dashboardTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await store.dashboard(filter: requestedFilter)
                guard !Task.isCancelled, centerVisible, activeSection == .usage else { return }
                if dashboard != result {
                    dashboard = result
                }
                if dashboardFilter != filter {
                    dashboardFilter = filter
                }
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func dailyValues(for filter: UsageFilter) async throws -> [UsageValueDay] {
        try await store.dailyValues(filter: filter)
    }

    /// 菜单摘要独立于详情窗口的筛选条件, 切换详情不会改变托盘内容
    private func reloadMenuDashboards() {
        menuDashboardTask?.cancel()
        let localOnly = (topologyMode == .localOnly)
        menuDashboardTask = Task { [weak self] in
            guard let self else { return }
            do {
                let results = try await store.menuDashboards(localOnly: localOnly)
                guard !Task.isCancelled else { return }
                if menuDashboards != results {
                    menuDashboards = results
                }
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func openMenuDetails(section: ControlCenterSection = .usage) {
        activeSection = section
        let targetProvider = visibleMenuScopes.contains(menuScope) ? menuScope.rawValue : ""
        filter = UsageFilter(provider: targetProvider, localOnly: topologyMode == .localOnly)
    }

    func hasSavedRemoteHubToken() async -> Bool {
        let val = await hubClient.loadSecret(account: "remote-hub", isNodeToken: false)
        return val?.isEmpty == false
    }

    private func scheduleRefresh() {
        timerTask?.cancel()
        guard automaticRefresh, isRefreshAllowed else { return }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                self?.refresh(manual: false)
            }
        }
    }
}
