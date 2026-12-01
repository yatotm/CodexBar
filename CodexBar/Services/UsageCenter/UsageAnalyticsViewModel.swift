import Combine
import Foundation

@MainActor
final class UsageAnalyticsViewModel: ObservableObject {
    @Published private(set) var snapshot: UsageAnalyticsSnapshot?
    @Published private(set) var periods: [UsageAnalyticsPeriod] = []
    @Published private(set) var prices: UsagePriceBook?
    @Published private(set) var isRefreshing = false
    @Published private(set) var error: String?
    let history = UsageQuotaHistoryController()
    var isImportingHistory: Bool {
        history.isRefreshing
    }

    init() {
        history.onUpdate = { [weak self] in
            self?.objectWillChange.send()
            self?.recalculate()
        }
    }

    @Published private(set) var planHistory = UsagePlanHistory()
    @Published var quotaReference = UsageQuotaReference.disabled {
        didSet {
            guard !restoringConsent, let activeAccountKey else { return }
            UserDefaults.standard.set(quotaReference.rawValue, forKey: "UsageAnalytics.quotaReference." + activeAccountKey)
        }
    }

    @Published var includesLocalHistory = false {
        didSet {
            guard !restoringConsent, let activeAccountKey else { return }
            UserDefaults.standard.set(includesLocalHistory, forKey: "UsageAnalytics.import." + activeAccountKey)
            history.setAccount(activeAccountKey, localEnabled: includesLocalHistory)
            history.refresh()
        }
    }

    private var activeAccountKey: String?
    private var restoringConsent = false
    private let client = UsageAnalyticsClient()
    private var timer: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var calculation: Task<Void, Never>?
    private var pendingQuota: CodexQuotaSnapshot?
    private var isSleeping = false

    func start() {
        guard !isSleeping, timer == nil else { return }
        refresh()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
                self?.refresh()
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        refreshTask?.cancel()
        history.stop()
        calculation?.cancel()
    }

    func pauseForSleep() {
        isSleeping = true
        stop()
        history.setPaused(true)
    }

    func resumeAfterWake() {
        guard isSleeping else { return }
        isSleeping = false
        history.setPaused(false)
        start()
    }

    func refresh(force: Bool = false) {
        guard !isSleeping, refreshTask == nil else { return }
        isRefreshing = true
        error = nil
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer { isRefreshing = false
                refreshTask = nil
            }
            do {
                let key = try await client.accountKey()
                if activeAccountKey != key {
                    activeAccountKey = key
                    calculation?.cancel()
                    snapshot = nil
                    periods = []
                    restoringConsent = true
                    includesLocalHistory = UserDefaults.standard.bool(forKey: "UsageAnalytics.import." + key)
                    quotaReference = UsageQuotaReference(rawValue: UserDefaults.standard.string(forKey: "UsageAnalytics.quotaReference." + key) ?? "") ?? .disabled
                    planHistory = UserDefaults.standard.data(forKey: "UsageAnalytics.planHistory." + key)
                        .flatMap { try? JSONDecoder().decode(UsagePlanHistory.self, from: $0) } ?? UsagePlanHistory()
                    restoringConsent = false
                    history.setAccount(key, localEnabled: includesLocalHistory)
                    snapshot = try await client.restore()
                    periods = []
                }
                prices = try await client.prices()
                if !force, let snapshot, snapshot.readCreditReports == true, Date().timeIntervalSince(snapshot.fetchedAt) < 900 {
                    recalculate()
                } else {
                    var latest = try await client.fetch()
                    try Task.checkCancellation()
                    if let snapshot, snapshot.accountKey == latest.accountKey {
                        var previousWindows = snapshot.windows
                        if let incoming = latest.windows.first, latest.windows.count == 1, incoming.maxUsed == 0,
                           let last = previousWindows.last, last.maxUsed == 0,
                           incoming.resetsAt >= last.resetsAt - 2, incoming.resetsAt - last.resetsAt < 604800,
                           incoming.firstAt >= last.firstAt {
                            previousWindows.removeLast()
                        }
                        latest.windows = UsageAnalyticsValuation.merge(previousWindows + latest.windows)
                        latest.importedHistory = snapshot.importedHistory
                        latest.retainSettledCredits(from: snapshot)
                    }
                    snapshot = latest
                    try await client.save(latest)
                    recalculate()
                }
                if let pendingQuota {
                    observe(pendingQuota)
                }
            } catch {
                if !Task.isCancelled {
                    let currentKey = try? await client.accountKey()
                    if currentKey == nil || currentKey != activeAccountKey {
                        activeAccountKey = nil
                        snapshot = nil
                        calculation?.cancel()
                        periods = []
                        history.setAccount(nil, localEnabled: false)
                    } else {
                        recalculate()
                    }
                    self.error = (error as? UsageCenterError)?.message ?? "官方分析暂不可用或响应格式已变化, 保留上次有效数据"
                }
            }
            if !Task.isCancelled, let activeAccountKey, history.accountKey == activeAccountKey {
                history.refresh(force: force)
            }
        }
    }

    func observe(_ quota: CodexQuotaSnapshot) {
        pendingQuota = quota
        guard !quota.isRateLimitsStale, quota.account.type == "chatgpt", let email = quota.account.email,
              var current = snapshot,
              current.emailKey == UsageAnalyticsIdentity.hash("codex-email", email.lowercased()),
              let window = quota.codexLimit?.windows.first(where: { $0.windowDurationMins == 10080 }),
              let reset = window.resetsAt?.timeIntervalSince1970, let used = window.usedPercent else { return }
        let at = quota.generatedAt.timeIntervalSince1970
        let trailingZero = current.windows.last.flatMap { last -> UsageObservedWindow? in
            guard last.maxUsed == 0, reset >= last.resetsAt - 2, reset - last.resetsAt < 604800, at >= last.firstAt else { return nil }
            return last
        }
        if let plan = quota.planType ?? quota.account.planType, let activeAccountKey {
            var updated = planHistory
            updated.observe(plan: plan, at: at, resetsAt: reset, replacingReset: trailingZero?.resetsAt)
            if updated.observations != planHistory.observations, let data = try? JSONEncoder().encode(updated) {
                planHistory = updated
                UserDefaults.standard.set(data, forKey: "UsageAnalytics.planHistory." + activeAccountKey)
            }
        }
        if let previous = current.windows.last(where: { abs($0.resetsAt - reset) <= 2 }),
           previous.lastUsed == Double(used), Int(previous.lastAt / 86400) == Int(at / 86400) {
            return
        }
        let sample = UsageObservedWindow(
            resetsAt: reset,
            firstAt: at,
            firstUsed: Double(used),
            lastAt: at,
            lastUsed: Double(used),
            maxUsed: Double(used),
            decreased: false,
            observations: [UsageQuotaPoint(at: at, used: Double(used))]
        )
        var baseWindows = current.windows
        if Double(used) == 0, trailingZero != nil {
            // 空闲轮询期间零用量截止时间按分钟顺延, 原地推进末尾占位窗口避免缓存膨胀
            baseWindows.removeLast()
        }
        current.windows = UsageAnalyticsValuation.merge(baseWindows + [sample]).filter { $0.resetsAt > at - 210 * 86400 }
        snapshot = current
        Task { try? await client.save(current) }
        recalculate()
    }

    func reference(for period: UsageAnalyticsPeriod) -> UsageQuotaReference {
        planEntries(for: period).last?.reference ?? quotaReference
    }

    func planTitle(for period: UsageAnalyticsPeriod) -> String {
        let entries = planEntries(for: period)
        let names = entries.reduce(into: [String]()) { result, entry in
            if result.last != entry.title {
                result.append(entry.title)
            }
        }
        return names.joined(separator: " → ")
    }

    func projection(for period: UsageAnalyticsPeriod) -> ClosedRange<Double>? {
        let plans = Set(planEntries(for: period).map(\.plan))
        guard plans.count <= 1 else { return nil }
        if let credits = period.creditEstimate {
            return credits.projected
        }
        if snapshot?.readCreditReports == true {
            return nil
        }
        if let estimate = period.logEstimate {
            return estimate.projected
        }
        return period.projected.map { $0 ... $0 }
    }

    func planEntries(for period: UsageAnalyticsPeriod) -> [UsagePlanObservation] {
        let sourcePlans = history.accountKey == snapshot?.accountKey ? history.plans : []
        let entries = (planHistory.observations + sourcePlans).filter { abs($0.resetsAt - period.id) <= 2 }.sorted { $0.at < $1.at }
        return entries.reduce(into: []) { result, item in
            if result.last?.plan != item.plan {
                result.append(item)
            }
        }
    }

    private func recalculate() {
        calculation?.cancel()
        guard let activeAccountKey, let prices else { return }
        let sourceWindows = history.accountKey == activeAccountKey ? history.windows : []
        let tokenSources = history.accountKey == activeAccountKey ? history.tokenSources : []
        guard self.snapshot != nil || !sourceWindows.isEmpty else { return }
        // 首次联网失败时只采用已选账号的设备窗口, 临时快照不写入官方缓存
        let snapshot = snapshot ?? UsageAnalyticsSnapshot(
            schema: 1,
            accountKey: activeAccountKey,
            emailKey: "",
            fetchedAt: Date(),
            queryStart: "",
            queryEnd: "",
            days: [],
            windows: [],
            importedHistory: false,
            readCreditReports: true
        )
        let expectedSources = history.selectedSourceCount
        let plans = planHistory.observations + (history.accountKey == snapshot.accountKey ? history.plans : [])
        calculation = Task { [weak self] in
            let work = Task.detached(priority: .utility) {
                UsageAnalyticsValuation.periods(
                    snapshot: snapshot,
                    prices: prices,
                    sourceWindows: sourceWindows,
                    tokenSources: tokenSources,
                    expectedTokenSources: expectedSources, plans: plans
                )
            }
            let value = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            self?.periods = value
        }
    }
}
