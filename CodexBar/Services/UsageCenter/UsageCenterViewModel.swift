import AppKit
import Combine
import Foundation

@MainActor
final class UsageCenterViewModel: ObservableObject {
    @Published private(set) var sources: [UsageSource] = [] {
        didSet {
            analytics.history.setSources(effectiveSources)
            remoteActivity.setSources(sources)
            updateLocalLiveReader()
            reconcileMenuScope()
            updateLocalGeminiQuotaPolling()
        }
    }

    @Published var activeSection = ControlCenterSection.usage {
        didSet {
            if activeSection != oldValue {
                reloadDashboard()
            }
        }
    }

    @Published var topologyMode: ControlCenterTopologyMode = {
        let raw = UserDefaults.standard.string(forKey: "ControlCenter.topologyMode") ?? ""
        return ControlCenterTopologyMode(rawValue: raw) ?? .localOnly
    }() {
        didSet {
            guard topologyMode != oldValue else { return }
            UserDefaults.standard.set(topologyMode.rawValue, forKey: "ControlCenter.topologyMode")
            filter.localOnly = (topologyMode == .localOnly)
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

    @Published private(set) var statuses: [String: UsageSourceStatus] = [:]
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
    @Published var filter = UsageFilter() {
        didSet {
            if filter != oldValue {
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
    private var localClaudeEvidence = GeminiValuationEvidence.empty
    private var hubClaudeEvidence = GeminiValuationEvidence.empty
    private var valuationTask: Task<Void, Never>?
    private var hubLiveRevision: Int64 = 0
    private var failures: [String: Int] = [:]
    private var nextAttempts: [String: Date] = [:]
    private var isRefreshAllowed = true
    private var isStarted = false

    init(refreshDefaults: UserDefaults = .standard) {
        self.refreshDefaults = refreshDefaults
        automaticRefresh = refreshDefaults.object(forKey: "UsageCenter.automaticRefresh") as? Bool ?? true
        localGeminiQuotaProbeEnabled = refreshDefaults.bool(forKey: Self.geminiProbePreference)
    }

    var effectiveSources: [UsageSource] {
        topologyMode == .localOnly ? sources.filter { $0.id == "local" } : sources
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

    var latestClaudeQuota: UsageQuotaObservation? {
        latestQuota(for: "claude", scope: .claude)
    }

    var latestGeminiQuota: UsageQuotaObservation? {
        latestQuota(for: "gemini", scope: .gemini)
    }

    private var currentLocalGeminiAccount: String? {
        guard effectiveSources.contains(where: { $0.id == "local" && UsageMenuScope.gemini.includes($0) }) else { return nil }
        return localLiveGeminiAccount ?? localGeminiEvidence.confirmedAccount
    }

    var latestGeminiPlan: String? {
        let active = currentLocalGeminiAccount ?? latestGeminiQuota?.accountKey
        for source in effectiveSources where UsageMenuScope.gemini.includes(source) {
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
        return effectiveSources.contains { $0.id != "local" && $0.isEnabled && $0.includesGemini && !$0.isOnline }
    }

    var hasOfflineClaudeNodes: Bool {
        guard topologyMode != .localOnly else { return false }
        return effectiveSources.contains { $0.id != "local" && $0.isEnabled && $0.includesClaude && !$0.isOnline }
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
                try await bootstrapInitialSources()
                for source in sources {
                    statuses[source.id] = try await store.status(for: source)
                }
                if let rawVal = try await store.hubValue(forKey: "geminiValuation"),
                   let decoded = try? JSONDecoder().decode(GeminiValuationEvidence.self, from: Data(rawVal.utf8)) {
                    hubGeminiEvidence = decoded
                }
                if let rawCVal = try await store.hubValue(forKey: "claudeValuation"),
                   let decodedC = try? JSONDecoder().decode(GeminiValuationEvidence.self, from: Data(rawCVal.utf8)) {
                    hubClaudeEvidence = decodedC
                }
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
        let agyBrainExists = FileManager.default.fileExists(
            atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/brain").path
        )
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
        hubEventTask?.cancel()
        updateLocalLiveReader()
        Task { await hubClient.stopLanHub() }
        analytics.stop()
    }

    func setConnectionAllowed(_ allowed: Bool, localAllowed: Bool) {
        remoteActivity.setConnectionAllowed(allowed, localAllowed: localAllowed)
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
        hubEventTask?.cancel()
        hubEventTask = nil
        Task { await hubClient.stopLanHub() }
        analytics.pauseForSleep()
    }

    func refresh(manual: Bool = true) {
        guard refreshTask == nil, !isRefreshing, isRefreshAllowed else { return }
        isRefreshing = true
        error = nil
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                isRefreshing = false
                refreshingSource = ""
                refreshTask = nil
                recalculateGeminiValuation()
                reloadDashboard()
                reloadMenuDashboards()
            }
            do {
                sources = try await store.sources()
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
        let candidates = effectiveSources.filter { $0.isEnabled && $0.transport != .probe }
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
            statuses[source.id] = try await store.status(for: source)
            statuses[source.id]?.currentCodexAuthentication = response.currentCodexAuthentication
            if source.transport == .local {
                if source.includesGemini, let val = try? await client.fetchLocalGeminiValuation(source: source, scan: false) {
                    localGeminiEvidence = val
                }
                if source.includesClaude, let cval = try? await client.fetchLocalClaudeValuation(source: source), cval.complete != false {
                    localClaudeEvidence = cval
                }
            }
            if !response.hasMore {
                if response.scanComplete != false || source.transport == .https || source.collectorCacheDirectory != nil {
                    return
                }
                scan = true
            } else {
                scan = false
            }
            if ContinuousClock.now >= deadline {
                break
            }
        }
        statuses[source.id]?.warnings.append("历史数据仍在回填, 下次刷新继续")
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
        do {
            guard let endpoint = try await activeHubEndpoint() else {
                hubHealthy = nil
                hubStatusText = topologyMode == .localOnly ? "未启用外部中枢" : "待填写中枢地址"
                return
            }
            refreshingSource = topologyMode == .lanDirect ? "局域网接收端" : "常驻中枢"
            var cursor = try await store.hubCursor()
            for _ in 0 ..< 25 {
                try Task.checkCancellation()
                let pulled = try await hubClient.pull(
                    hubURL: endpoint.url,
                    readToken: endpoint.token,
                    epoch: cursor.epoch,
                    cursor: cursor.revision,
                    allowHTTP: endpoint.allowHTTP,
                    geminiAccount: currentLocalGeminiAccount
                )
                hubLiveRevision = max(hubLiveRevision, pulled.liveRevision)
                try await applyPulledHubData(pulled)
                cursor = UsageCursor(epoch: pulled.epoch, revision: pulled.cursor)
                if !pulled.hasMore {
                    break
                }
            }
            hubHealthy = true
            hubStatusText = topologyMode == .lanDirect ? "本机接收端运行中 (:\(lanPort))" : "中枢已连接 · 实时同步"
        } catch is CancellationError {
            return
        } catch {
            hubHealthy = false
            hubStatusText = error.localizedDescription
            self.error = error.localizedDescription
        }
    }

    private func applyPulledHubData(_ pulled: HubPullResponse) async throws {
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
        if let gval = pulled.geminiValuation {
            hubGeminiEvidence = gval
            if let encoded = try? String(data: JSONEncoder().encode(gval), encoding: .utf8) {
                try? await store.saveHubValue(encoded, forKey: "geminiValuation")
            }
        }
        if let cval = pulled.claudeValuation {
            hubClaudeEvidence = cval
            if let encoded = try? String(data: JSONEncoder().encode(cval), encoding: .utf8) {
                try? await store.saveHubValue(encoded, forKey: "claudeValuation")
            }
        }
        sources = try await store.sources()
        for node in mappedNodes {
            statuses[node.id] = mappedStatuses[node.id]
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

    private func restartTopologyLoops() {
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

        hubEventTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    guard let endpoint = try await activeHubEndpoint() else {
                        try await Task.sleep(for: .seconds(5))
                        continue
                    }
                    let events = try await hubClient.waitEvents(
                        hubURL: endpoint.url,
                        readToken: endpoint.token,
                        revision: hubLiveRevision,
                        allowHTTP: endpoint.allowHTTP
                    )
                    guard !Task.isCancelled else { return }
                    if events.liveRevision > hubLiveRevision {
                        hubLiveRevision = events.liveRevision
                        applyLiveEventFrame(events)
                    }
                } catch is CancellationError {
                    return
                } catch {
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
                if q.isPreferred(over: existing, at: now, confirmedGeminiRead: confirmedGeminiRead), q != existing {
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

    private func applyLiveEventFrame(_ events: HubEventsResponse) {
        hubHealthy = true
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
            statuses[remote.id] = st
            if let idx = sources.firstIndex(where: { $0.id == remote.id }) {
                sources[idx].isOnline = remote.online
                sources[idx].lastSeenAt = remote.lastSeenAt
                sources[idx].detectedProviders = remote.detectedProviders
            }
            remoteActivity.applyProbeSnapshot(
                sourceID: remote.id,
                tasks: events.liveTasks[remote.id] ?? [],
                isOnline: remote.online,
                emitLiveNotifications: true
            )
        }
        if changedAccount || previous != liveValuationWindows {
            recalculateGeminiValuation()
        }
    }

    func saveHubSettings(mode: ControlCenterTopologyMode, hubURL: String, readToken: String, port: Int) async -> Bool {
        error = nil
        do {
            if !readToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await hubClient.saveSecret(readToken, account: "remote-hub", isNodeToken: false)
            }
            lanPort = port
            remoteHubURL = hubURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if topologyMode != mode {
                topologyMode = mode
            } else {
                restartTopologyLoops()
            }
            refresh(manual: true)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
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
            let ip = HubCrypto.localIPv4Addresses().first ?? "127.0.0.1"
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
        source.additionalDirectories = directories ?? source.additionalDirectories
        let command = try await installCommand(for: source)
        if let directories {
            try await store.setProbeDirectories(directories, nodeID: nodeID, windows: source.isWindowsProbe)
            sources = try await store.sources()
        }
        return command
    }

    func setChannel(_ provider: UsageMenuScope, enabled: Bool, for source: UsageSource) async {
        var updated = source
        switch provider {
        case .codex: updated.includesCodex = enabled
        case .claude: updated.includesClaude = enabled
        case .gemini: updated.includesGemini = enabled
        case .all: return
        }
        if updated.transport != .probe, !updated.includesCodex, !updated.includesClaude, !updated.includesGemini {
            error = "本机或传统来源至少保留一个开启的监控渠道; 若需停用可关闭节点总开关"
            return
        }
        await applySourceMutation(updated)
    }

    func setSourceEnabled(_ enabled: Bool, for source: UsageSource) async {
        var updated = source
        updated.isEnabled = enabled
        await applySourceMutation(updated)
    }

    func setBridgeStatusLine(_ enabled: Bool, for source: UsageSource) async {
        var updated = source
        updated.bridgeStatusLine = enabled
        await applySourceMutation(updated)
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
            if updated.transport == .local, updated.isEnabled {
                refresh(manual: true)
            }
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

    func configureClaude(source: UsageSource, install: Bool) async -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            try await client.configureClaude(source: source, install: install, includeHooks: false)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func save(_ source: UsageSource, token: String) async -> Bool {
        guard !isRefreshing else { return false }
        let previous = sources.first { $0.id == source.id }
        let directoriesChanged = previous?.additionalDirectories != source.additionalDirectories
        do {
            if let validation = source.validationError {
                throw UsageCenterError(message: validation)
            }
            try await client.saveToken(token, for: source.id)
            try await saveSourceConfiguration(source, updateDirectories: true)
            sources = try await store.sources()
            reloadDashboard()
            reloadMenuDashboards()
            if source.transport == .local, source.isEnabled, directoriesChanged {
                refresh(manual: true)
            }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func remove(_ source: UsageSource) async {
        guard !isRefreshing, source.id != "local" else { return }
        do {
            if source.transport == .probe, let endpoint = try? await activeHubEndpoint() {
                try? await hubClient.deleteNode(hubURL: endpoint.url, readToken: endpoint.token, nodeID: source.id, allowHTTP: endpoint.allowHTTP)
            }
            await hubClient.deleteSecret(account: source.id, isNodeToken: true)
            try await store.remove(source)
            remoteActivity.setEnabled(false, sourceID: source.id)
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

    private func latestQuota(for provider: String, scope: UsageMenuScope) -> UsageQuotaObservation? {
        var latest: UsageQuotaObservation?
        let now = Date().timeIntervalSince1970
        let geminiAccount = currentLocalGeminiAccount ?? (topologyMode == .localOnly ? nil : hubGeminiEvidence.confirmedAccount)
        for source in effectiveSources where scope.includes(source) {
            for quota in statuses[source.id]?.quotas ?? [] where quota.provider == provider {
                if provider == "gemini", let account = geminiAccount, quota.accountKey != account {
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
            claude: latestClaudeQuota?.windows.first { $0.name == "7d" }
        )
    }

    private func recalculateGeminiValuation() {
        valuationTask?.cancel()
        let localOnly = (topologyMode == .localOnly)
        let localSource = sources.first { $0.id == "local" }
        let gEvidences = (localSource?.isEnabled == true && localSource?.includesGemini == true ? [localGeminiEvidence] : [])
            + (localOnly ? [] : [hubGeminiEvidence])
        let cEvidences = (localSource?.isEnabled == true && localSource?.includesClaude == true ? [localClaudeEvidence] : [])
            + (localOnly ? [] : [hubClaudeEvidence])
        let liveG = latestGeminiQuota
        let geminiAccount = currentLocalGeminiAccount ?? liveG?.accountKey ?? (localOnly ? nil : hubGeminiEvidence.confirmedAccount)
        let liveC = latestClaudeQuota
        let book = geminiPriceBook

        valuationTask = Task { [weak self] in
            guard let self else { return }
            guard let claude = try? await store.claudeValuationPeriods(evidences: cEvidences, weekly: liveC, localOnly: localOnly, prices: book),
                  !Task.isCancelled else { return }
            geminiPeriods = GeminiValuationCalculator.computePeriods(
                provider: "gemini",
                evidences: gEvidences,
                liveWeeklyObservation: liveG,
                preferredGeminiAccount: geminiAccount,
                priceBook: book
            ) { _, _ in }
            claudePeriods = claude
        }
    }

    private func reloadDashboard() {
        dashboardTask?.cancel()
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
                guard !Task.isCancelled else { return }
                dashboard = result
                dashboardFilter = filter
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
                var results: [UsageMenuScope: UsageDashboard] = [:]
                for scope in UsageMenuScope.allCases {
                    try Task.checkCancellation()
                    results[scope] = try await store.dashboard(
                        filter: UsageFilter(provider: scope.rawValue, days: 210, grouping: .machine, localOnly: localOnly)
                    )
                }
                guard !Task.isCancelled else { return }
                menuDashboards = results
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
