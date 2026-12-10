import AppKit
import Combine
import Foundation
import os
import UserNotifications

nonisolated enum AutoResetFailureNotice: String, Sendable {
    case expired
    case authentication
    case permanent
}

/// 集中式提醒服务: 订阅额度与实时活动, 负责触觉反馈; 阈值判定; 去重; 重置识别与本地通知发送
@MainActor
final class CodexNotificationService: NSObject {
    struct Delivery {
        var setDelegate: (any UNUserNotificationCenterDelegate) -> Void = {
            UNUserNotificationCenter.current().delegate = $0
        }

        var add: (UNNotificationRequest) async throws -> Void = {
            try await UNUserNotificationCenter.current().add($0)
        }

        var remove: ([String]) -> Void = {
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: $0)
            center.removePendingNotificationRequests(withIdentifiers: $0)
        }
    }

    private let settings: NotificationSettings
    private let statusViewModel: CodexStatusViewModel
    private let activityMonitor: CodexActivityMonitor
    private let defaults: UserDefaults
    private let delivery: Delivery
    private let remoteActivity: RemoteActivityController?
    private nonisolated let openMenuSurface: @MainActor @Sendable () -> Void

    private var cancellables = Set<AnyCancellable>()
    private var taskHapticFeedbackTask: Task<Void, Never>?
    private var taskWaitingNotifications: [UUID: String] = [:]
    private var remoteWaitingNotifications: [UUID: String] = [:]
    private var remoteWaitingTaskIDs = Set<UUID>()
    private let creditExpiryReminderScheduler = ReminderCheckScheduler()
    private var latestQuotaSnapshot: CodexQuotaSnapshot?

    /// 已发送去重键的内存镜像, 变更时才写回 UserDefaults
    private var sentDedupKeys: [String]
    private var submittingDedupKeys = Set<String>()

    /// 低额度判定依据的两个设置项
    /// 订阅回调跑在 @Published 的 willSet, 那时属性还是旧值, 只有回调参数是新的
    /// 所以由调用方给出而不是在判定处回读 settings
    private struct LowQuotaConditions {
        let isEnabled: Bool
        let thresholdPercent: Int
    }

    /// 额度刷新那条路径上设置没有在变, 现场取值就是最新的
    private var currentLowQuotaConditions: LowQuotaConditions {
        LowQuotaConditions(
            isEnabled: settings.isLowQuotaEnabled,
            thresholdPercent: settings.lowQuotaThresholdPercent
        )
    }

    /// 可信快照中每个额度窗口的重置观察状态; 窗口消失后重现会获得新的生命周期标记
    private var quotaWindowObservations: [String: QuotaWindowObservation] = [:]

    init(
        settings: NotificationSettings,
        statusViewModel: CodexStatusViewModel,
        activityMonitor: CodexActivityMonitor,
        defaults: UserDefaults = .standard,
        delivery: Delivery = Delivery(),
        remoteActivity: RemoteActivityController? = nil,
        openMenuSurface: @escaping @MainActor @Sendable () -> Void
    ) {
        self.settings = settings
        self.statusViewModel = statusViewModel
        self.activityMonitor = activityMonitor
        self.defaults = defaults
        self.delivery = delivery
        self.remoteActivity = remoteActivity
        self.openMenuSurface = openMenuSurface
        let storedDedupKeys = defaults.stringArray(forKey: Self.sentKeysKey) ?? []
        sentDedupKeys = storedDedupKeys.filter { !$0.hasPrefix(Self.legacyResetDedupKeyPrefix) }
        if sentDedupKeys.count != storedDedupKeys.count {
            defaults.set(sentDedupKeys, forKey: Self.sentKeysKey)
        }
        defaults.removeObject(forKey: Self.legacyPendingResetReminderKey)
        super.init()
    }

    func start() {
        delivery.setDelegate(self)
        settings.refreshAuthorizationStatus()

        statusViewModel.$snapshot
            .sink { [weak self] snapshot in
                self?.handleSnapshot(snapshot)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(
            settings.$isLowQuotaEnabled,
            settings.$lowQuotaThresholdPercent
        )
        .dropFirst()
        .sink { [weak self] isEnabled, thresholdPercent in
            self?.reevaluateLowQuota(
                LowQuotaConditions(isEnabled: isEnabled, thresholdPercent: thresholdPercent)
            )
        }
        .store(in: &cancellables)

        // 睡眠可能错过重置次数的临期检查, 唤醒时补检
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.deliverDueCreditExpiryReminders()
            }
            .store(in: &cancellables)

        activityMonitor.transitionPublisher
            .sink { [weak self] transition in
                self?.handleActivityTransition(transition)
            }
            .store(in: &cancellables)

        activityMonitor.$snapshot
            .sink { [weak self] snapshot in
                self?.reconcileTaskWaitingNotifications(with: snapshot)
            }
            .store(in: &cancellables)

        if let remoteActivity {
            Publishers.CombineLatest(remoteActivity.$tasks, remoteActivity.$states)
                .sink { [weak self] tasks, states in
                    self?.reconcileRemoteActivity(tasks: tasks, states: states)
                }
                .store(in: &cancellables)
        }
    }

    // MARK: - Hook 任务提醒

    @discardableResult
    func handleActivityTransition(_ transition: CodexActivityTransition) -> Task<Bool, Never>? {
        guard !transition.isAnonymous else {
            return nil
        }
        performTaskHapticFeedbackIfEnabled()

        guard settings.canDeliver else {
            return nil
        }

        switch transition {
        case let .waitingApproval(task):
            guard settings.isTaskWaitingEnabled, task.hasBlockingInputRequest != false else {
                return nil
            }
            let taskID = task.id
            // 每次等待独立标识, 迟到的投递或失败回调不能影响同一任务后续的等待
            let identifier = Self.taskWaitingNotificationIdentifier(for: taskID) + "|\(UUID().uuidString)"
            if let previous = taskWaitingNotifications.updateValue(identifier, forKey: taskID) {
                removeNotifications(withIdentifiers: [previous])
            }
            return send(
                .taskWaiting(project: task.projectName, toolName: task.toolName),
                sound: settings.taskWaitingSound,
                enabledWhen: \.isTaskWaitingEnabled,
                identifier: identifier,
                isStillRelevant: { [weak self] in
                    guard let self, taskWaitingNotifications[taskID] == identifier else { return false }
                    return activityMonitor.snapshot.waitingTasks.contains { $0.id == taskID && $0.hasBlockingInputRequest != false }
                },
                onSubmissionFailure: { [weak self] in
                    guard let self, taskWaitingNotifications[taskID] == identifier else { return }
                    taskWaitingNotifications[taskID] = nil
                }
            )
        case let .completed(completion):
            guard settings.isTaskCompletionEnabled,
                  let duration = completion.duration,
                  duration >= TimeInterval(settings.taskCompletionMinimumDurationSeconds) else {
                return nil
            }
            return send(
                .taskCompleted(project: completion.projectName, duration: duration),
                sound: settings.taskCompletionSound,
                enabledWhen: \.isTaskCompletionEnabled
            )
        }
    }

    @discardableResult
    func notifyRemoteActivity(_ task: RemoteActivityTask, sourceID: String, sourceName: String) -> Task<Bool, Never>? {
        guard task.state == "waiting" || task.state == "completed",
              task.state != "waiting" || task.hasBlockingInputRequest != false else { return nil }
        performTaskHapticFeedbackIfEnabled()
        guard settings.canDeliver else { return nil }
        let waiting = task.state == "waiting"
        let duration = task.updatedAt - task.startedAt
        guard waiting ? settings.isTaskWaitingEnabled
            : settings.isTaskCompletionEnabled && duration >= Double(settings.taskCompletionMinimumDurationSeconds) else { return nil }
        let provider = task.provider == "codex" ? "Codex" : "Claude Code"
        let identifier = UUID().uuidString
        let taskID = ActivityPresentationModel.taskID(source: sourceID, task: task.id, startedAt: task.startedAt)
        if waiting, let previous = remoteWaitingNotifications.updateValue(identifier, forKey: taskID) {
            removeNotifications(withIdentifiers: [previous])
        }
        let waitsForInput = task.stage == "waiting-input" || task.toolName == "AskUserQuestion"
        let title = waiting && waitsForInput ? String(localized: "activity.stage.waiting-input", defaultValue: "等待回应") : task.title
        return send(
            CodexNotificationContent(
                kind: waiting ? "remoteTaskWaiting" : "remoteTaskCompleted",
                title: "\(provider) · \(title)",
                body: task.project.isEmpty ? sourceName : "\(sourceName) · \(task.project)"
            ),
            sound: waiting ? settings.taskWaitingSound : settings.taskCompletionSound,
            enabledWhen: waiting ? \.isTaskWaitingEnabled : \.isTaskCompletionEnabled,
            identifier: identifier,
            isStillRelevant: { [weak self] in
                guard waiting else { return true }
                guard let self else { return false }
                return remoteWaitingNotifications[taskID] == identifier && remoteWaitingTaskIDs.contains(taskID)
            },
            onSubmissionFailure: { [weak self] in
                guard let self, remoteWaitingNotifications[taskID] == identifier else { return }
                remoteWaitingNotifications[taskID] = nil
            }
        )
    }

    private func reconcileTaskWaitingNotifications(with snapshot: CodexActivitySnapshot) {
        let active = Set(snapshot.waitingTasks.filter { $0.hasBlockingInputRequest != false }.map(\.id))
        let obsolete = taskWaitingNotifications.filter { !active.contains($0.key) }
        guard !obsolete.isEmpty else { return }
        removeNotifications(withIdentifiers: Array(obsolete.values))
        taskWaitingNotifications = taskWaitingNotifications.filter { active.contains($0.key) }
    }

    func reconcileRemoteActivity(tasks: [String: [RemoteActivityTask]], states: [String: String]) {
        remoteWaitingTaskIDs = Set(tasks.flatMap { sourceID, values in
            values.compactMap { task -> UUID? in
                let health = RemoteActivityController.taskConnectionState(sourceID: sourceID, provider: task.provider, states: states)
                guard health == "实时连接", task.state == "waiting", task.hasBlockingInputRequest != false else { return nil }
                return ActivityPresentationModel.taskID(source: sourceID, task: task.id, startedAt: task.startedAt)
            }
        })
        let obsolete = remoteWaitingNotifications.filter { !remoteWaitingTaskIDs.contains($0.key) }
        guard !obsolete.isEmpty else { return }
        removeNotifications(withIdentifiers: Array(obsolete.values))
        remoteWaitingNotifications = remoteWaitingNotifications.filter { remoteWaitingTaskIDs.contains($0.key) }
    }

    private func performTaskHapticFeedbackIfEnabled() {
        guard settings.canPerformTaskHapticFeedback else {
            return
        }

        taskHapticFeedbackTask?.cancel()
        taskHapticFeedbackTask = Task { @MainActor [weak self] in
            for pulse in 0 ..< Self.taskHapticPulseCount {
                guard let self,
                      !Task.isCancelled,
                      settings.canPerformTaskHapticFeedback else {
                    return
                }

                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                if pulse < Self.taskHapticPulseCount - 1 {
                    try? await Task.sleep(for: Self.taskHapticPulseInterval)
                }
            }

            self?.taskHapticFeedbackTask = nil
        }
    }

    // MARK: - 异常任务保护

    func notifyActivityProtection(_ notice: CodexActivityProtectionNotice) async -> Bool {
        guard settings.canDeliver else {
            return false
        }

        let identifier = Self.activityProtectionNotificationIdentifier(
            taskID: notice.taskID,
            attemptID: notice.attemptID
        )
        let deliveryTask = send(
            .activityProtection(
                project: notice.projectName,
                inactivityDurationText: notice.inactivityDurationText
            ),
            sound: .systemDefault,
            identifier: identifier,
            isStillRelevant: { [weak self] in
                self?.activityMonitor.isInactivityProtectionNoticeRelevant(
                    taskID: notice.taskID,
                    attemptID: notice.attemptID
                ) ?? false
            },
            retryCount: 0
        )
        return await deliveryTask?.value ?? false
    }

    func invalidateActivityProtectionNotification(taskID: UUID, attemptID: UUID) {
        let identifier = Self.activityProtectionNotificationIdentifier(
            taskID: taskID,
            attemptID: attemptID
        )
        removeNotifications(withIdentifiers: [identifier])
    }

    // MARK: - 快照处理

    func handleSnapshot(_ snapshot: CodexQuotaSnapshot?) {
        guard let snapshot else {
            latestQuotaSnapshot = nil
            quotaWindowObservations.removeAll()
            scheduleNextCreditExpiryCheck(dates: [])
            return
        }

        latestQuotaSnapshot = snapshot

        // stale 快照是旧缓存, 不参与额度判定, 避免误报
        if !snapshot.isRateLimitsStale {
            processQuotaWindows(snapshot, lowQuota: currentLowQuotaConditions)
        }

        guard settings.canDeliver else {
            scheduleNextCreditExpiryCheck(dates: [])
            return
        }

        processCreditExpirations(snapshot)
    }

    private func processQuotaWindows(
        _ snapshot: CodexQuotaSnapshot,
        lowQuota: LowQuotaConditions
    ) {
        var observedWindowKeys = Set<String>()
        forEachQuotaWindowWithData(in: snapshot) { window, limit, stateKey in
            observedWindowKeys.insert(stateKey)
            if quotaWindowObservations[stateKey] == nil {
                quotaWindowObservations[stateKey] = QuotaWindowObservation()
            }
            processQuotaWindow(window, limit: limit, stateKey: stateKey, lowQuota: lowQuota)
        }
        quotaWindowObservations = quotaWindowObservations.filter {
            observedWindowKeys.contains($0.key)
        }
    }

    /// 枚举可信快照中有数据的额度窗口, 窗口过滤与 stateKey 口径的唯一定义处
    private func forEachQuotaWindowWithData(
        in snapshot: CodexQuotaSnapshot,
        _ body: (QuotaWindow, CodexQuotaLimitSnapshot, String) -> Void
    ) {
        let accountKey = Self.accountKey(for: snapshot)
        for limit in snapshot.limits {
            for window in limit.windows where window.hasData {
                let stateKey = Self.quotaWindowStateKey(
                    accountKey: accountKey,
                    limitId: limit.limitId,
                    windowId: window.id
                )
                body(window, limit, stateKey)
            }
        }
    }

    /// 设置刚变就按新值重判一次, 不必等下一个刷新周期
    /// 清掉上一帧观察是为了让新阈值能立刻穿越, 所以这里必须用新值判断, 否则清了也白清
    private func reevaluateLowQuota(_ conditions: LowQuotaConditions) {
        guard settings.canDeliver,
              conditions.isEnabled,
              let snapshot = latestQuotaSnapshot,
              !snapshot.isRateLimitsStale else {
            return
        }

        resetLowQuotaObservation(for: snapshot)
        processQuotaWindows(snapshot, lowQuota: conditions)
    }

    private func resetLowQuotaObservation(for snapshot: CodexQuotaSnapshot) {
        forEachQuotaWindowWithData(in: snapshot) { _, _, stateKey in
            quotaWindowObservations[stateKey]?.lowQuota = LowQuotaObservation()
        }
    }

    private func processQuotaWindow(
        _ window: QuotaWindow,
        limit: CodexQuotaLimitSnapshot,
        stateKey: String,
        lowQuota: LowQuotaConditions
    ) {
        guard let usedPercent = window.usedPercent else {
            return
        }

        trackQuotaResetTransition(
            stateKey: stateKey,
            usedPercent: usedPercent,
            limit: limit,
            window: window
        )

        guard settings.canDeliver else {
            return
        }

        let crossedThreshold = quotaWindowObservations[stateKey]?.lowQuota.observe(
            remainingPercent: window.remainingPercent, resetsAt: window.resetsAt,
            thresholdPercent: lowQuota.thresholdPercent
        )

        guard let resetsAt = window.resetsAt,
              crossedThreshold == true,
              lowQuota.isEnabled else {
            return
        }

        // 阈值是用户设置值不是用量数据, 记它才能解释这条通知为什么会发出来
        let threshold = lowQuota.thresholdPercent
        let details = LogFields.joined(
            "kind=lowQuota",
            "threshold=\(threshold)",
            "direction=down"
        )
        AppLog.notification.notice("阈值已穿越: \(details, privacy: .public)")

        let dedupKey = lowQuotaDedupKey(stateKey: stateKey, resetsAt: resetsAt)
        let lifecycleToken = quotaWindowObservations[stateKey]?.lifecycleToken
        send(
            .lowQuota(
                limitTitle: limit.title,
                windowLabel: window.label,
                thresholdPercent: lowQuota.thresholdPercent
            ),
            sound: settings.lowQuotaSound,
            enabledWhen: \.isLowQuotaEnabled,
            dedupKey: dedupKey,
            onSubmissionFailure: { [weak self] in
                guard let self, quotaWindowObservations[stateKey]?.lifecycleToken == lifecycleToken,
                      quotaWindowObservations[stateKey]?.lowQuota.isSameCycle(as: resetsAt) == true else { return }
                quotaWindowObservations[stateKey]?.lowQuota = LowQuotaObservation()
            }
        )
    }

    // MARK: - 额度重置提醒

    private func trackQuotaResetTransition(
        stateKey: String,
        usedPercent: Int,
        limit: CodexQuotaLimitSnapshot,
        window: QuotaWindow
    ) {
        if usedPercent > 0 {
            quotaWindowObservations[stateKey]?.hasObservedConsumption = true
        } else if usedPercent == 0,
                  quotaWindowObservations[stateKey]?.hasObservedConsumption == true {
            // 归零即消费待重置状态; 开关或授权此刻不可用时不保留补发
            quotaWindowObservations[stateKey]?.hasObservedConsumption = false
            guard settings.canDeliver,
                  settings.isQuotaResetEnabled,
                  let lifecycleToken = quotaWindowObservations[stateKey]?.lifecycleToken else {
                return
            }

            AppLog.notification.notice("额度已重置: kind=quotaReset")

            let dedupKey = window.resetsAt.map { resetsAt in
                "quotaReset|\(stateKey)|\(Self.epoch(resetsAt))"
            }
            send(
                .quotaReset(
                    limitTitle: limit.title,
                    windowLabel: window.label
                ),
                sound: settings.quotaResetSound,
                enabledWhen: \.isQuotaResetEnabled,
                dedupKey: dedupKey,
                onSubmissionFailure: { [weak self] in
                    guard let self,
                          quotaWindowObservations[stateKey]?.lifecycleToken == lifecycleToken else {
                        return
                    }

                    quotaWindowObservations[stateKey]?.hasObservedConsumption = true
                }
            )
        }
    }

    // MARK: - 自动重置

    func notifyAutoResetSucceeded(
        remainingCount: Int?,
        dedupToken: String
    ) {
        guard settings.canDeliver, settings.isAutoResetEnabled else {
            return
        }

        send(
            .autoResetSucceeded(remainingCount: remainingCount),
            sound: settings.autoResetSound,
            enabledWhen: \.isAutoResetEnabled,
            dedupKey: "autoResetSucceeded|\(dedupToken)"
        )
    }

    func notifyAutoResetFailed(
        reason: AutoResetFailureNotice,
        dedupToken: String
    ) {
        guard settings.canDeliver, settings.isAutoResetEnabled else {
            return
        }

        send(
            .autoResetFailed(reason: reason),
            sound: settings.autoResetSound,
            enabledWhen: \.isAutoResetEnabled,
            dedupKey: "autoResetFailed|\(dedupToken)|\(reason.rawValue)"
        )
    }

    // MARK: - 低电量保护

    /// 由 KeepAliveController 在低电量导致睡眠恢复成功之后调用, 恢复失败不会走到这里
    /// 不做去重: 调用方自己保证同一轮低电量只发一次, 电量回到解除门槛以上才算下一轮
    /// 调用方在提交完成前保留空闲断言, 避免系统先进入空闲睡眠
    /// 返回是否真的发出去了: 调用方据此决定这一轮算不算已通知, 提交失败就不该占掉这一轮
    func notifyLowBatteryProtection(percent: Int) async -> Bool {
        guard settings.canDeliver, settings.isLowBatteryEnabled else {
            return false
        }

        return await send(
            .lowBattery(percent: percent),
            sound: settings.lowBatterySound,
            enabledWhen: \.isLowBatteryEnabled
        )?.value ?? false
    }

    // MARK: - 防睡眠时长上限

    /// 由 KeepAliveController 在达到时长上限且睡眠恢复成功之后调用
    /// 调用方在提交完成前保留空闲断言, 与低电量通知一致
    func notifyKeepAliveLimitReached(durationText: String) async -> Bool {
        guard settings.canDeliver, settings.isKeepAliveLimitEnabled else {
            return false
        }

        return await send(
            .keepAliveLimit(durationText: durationText),
            sound: settings.keepAliveLimitSound,
            enabledWhen: \.isKeepAliveLimitEnabled
        )?.value ?? false
    }

    // MARK: - 重置次数临期提醒

    private func processCreditExpirations(_ snapshot: CodexQuotaSnapshot) {
        guard !snapshot.isRateLimitsStale,
              settings.isCreditExpiryEnabled,
              let dates = snapshot.resetCreditExpirationDates else {
            scheduleNextCreditExpiryCheck(dates: [])
            return
        }

        let accountKey = Self.accountKey(for: snapshot)
        let now = Date()
        let dueDates = dates.filter {
            Self.creditExpiryReminderDay(expirationDate: $0, now: now) != nil
        }

        // 相同过期时间的机会合并成一条通知; 按秒分组与去重键口径保持一致
        for (epochSecond, groupedDates) in Dictionary(grouping: dueDates, by: { Self.epoch($0) }) {
            guard let date = groupedDates.first,
                  let reminderDay = Self.creditExpiryReminderDay(expirationDate: date, now: now) else {
                continue
            }

            let dedupKey = "credit|\(accountKey)|\(epochSecond)|\(reminderDay)d"
            send(
                .creditExpiry(count: groupedDates.count, expirationDate: date),
                sound: settings.creditExpirySound,
                enabledWhen: \.isCreditExpiryEnabled,
                dedupKey: dedupKey
            )
        }

        scheduleNextCreditExpiryCheck(dates: dates)
    }

    private func deliverDueCreditExpiryReminders() {
        guard let latestQuotaSnapshot, settings.canDeliver else {
            scheduleNextCreditExpiryCheck(dates: [])
            return
        }

        processCreditExpirations(latestQuotaSnapshot)
    }

    private func scheduleNextCreditExpiryCheck(dates: [Date]) {
        let now = Date()
        let nextDate = dates
            .flatMap(Self.creditExpiryReminderDates)
            .filter { $0 > now }
            .min()
        creditExpiryReminderScheduler.schedule(at: nextDate) { [weak self] in
            self?.deliverDueCreditExpiryReminders()
        }
    }

    // MARK: - 去重与持久化

    /// app-server 的重置时间可能在连接重建后出现秒级漂移, 误差不超过容差时复用旧 key
    private func lowQuotaDedupKey(stateKey: String, resetsAt: Date) -> String {
        let prefix = "low|\(stateKey)|"
        let resetEpoch = Self.epoch(resetsAt)
        let matchesReset: (String) -> Bool = { key in
            guard key.hasPrefix(prefix),
                  let existingEpoch = Int(key.dropFirst(prefix.count)) else {
                return false
            }

            return LowQuotaObservation.matchesReset(existingEpoch, resetEpoch)
        }

        if let existingKey = sentDedupKeys.first(where: matchesReset) {
            return existingKey
        }
        if let existingKey = submittingDedupKeys.first(where: matchesReset) {
            return existingKey
        }

        return "\(prefix)\(resetEpoch)"
    }

    private func rememberSentDedupKey(_ key: String) {
        sentDedupKeys.append(key)
        if sentDedupKeys.count > Self.sentKeysLimit {
            sentDedupKeys.removeFirst(sentDedupKeys.count - Self.sentKeysLimit)
        }

        defaults.set(sentDedupKeys, forKey: Self.sentKeysKey)
    }

    // MARK: - 发送与文案

    /// 通知的 title 与 body 含项目名和任务信息, 一律不进日志, 只记 kind
    /// 返回提交任务, 需要等通知真的发出去再做下一步的调用方 await 它的 value
    /// 只有这一个入口: 另开一条 async 通道会让它悄悄少掉去重 时效判定和失败回调三项能力
    /// 去重判定留在同步段, 这样连续两次 send 的第二次一定被挡下, 不依赖 Task 的调度顺序
    @discardableResult
    private func send(
        _ notification: CodexNotificationContent,
        sound: NotificationSoundOption,
        enabledWhen: KeyPath<NotificationSettings, Bool>? = nil,
        identifier: String = UUID().uuidString,
        dedupKey: String? = nil,
        isStillRelevant: (() -> Bool)? = nil,
        onSubmissionFailure: (() -> Void)? = nil,
        retryCount: Int = CodexNotificationService.notificationSubmissionRetryCount
    ) -> Task<Bool, Never>? {
        let kind = notification.kind
        if let dedupKey {
            guard !sentDedupKeys.contains(dedupKey),
                  submittingDedupKeys.insert(dedupKey).inserted else {
                let details = LogFields.joined(
                    "kind=\(kind)",
                    "reason=duplicate"
                )
                AppLog.notification.notice("通知已跳过: \(details, privacy: .public)")
                return nil
            }
        }

        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = sound.notificationSound

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        return Task { @MainActor [weak self] in
            await self?.deliver(
                request,
                kind: kind,
                enabledWhen: enabledWhen,
                dedupKey: dedupKey,
                isStillRelevant: isStillRelevant,
                onSubmissionFailure: onSubmissionFailure,
                retryCount: retryCount
            ) ?? false
        }
    }

    /// 返回值是"这条通知真的提交出去了", 调用方据此决定要不要记下已通知
    private func deliver(
        _ request: UNNotificationRequest,
        kind: String,
        enabledWhen: KeyPath<NotificationSettings, Bool>?,
        dedupKey: String?,
        isStillRelevant: (() -> Bool)?,
        onSubmissionFailure: (() -> Void)?,
        retryCount: Int
    ) async -> Bool {
        defer {
            if let dedupKey {
                submittingDedupKeys.remove(dedupKey)
            }
        }

        func isEnabled() -> Bool {
            settings.canDeliver && (enabledWhen.map { settings[keyPath: $0] } ?? true)
        }

        for _ in 0 ... max(0, retryCount) {
            guard isEnabled() else {
                onSubmissionFailure?()
                return false
            }
            guard isStillRelevant?() != false else {
                let details = LogFields.joined(
                    "kind=\(kind)",
                    "reason=obsolete"
                )
                AppLog.notification.notice("通知已跳过: \(details, privacy: .public)")
                return false
            }
            do {
                try await delivery.add(request)
                guard isEnabled(), isStillRelevant?() != false else {
                    // 投递后任务状态又变了, 撤回避免用户看到过期提醒
                    let details = LogFields.joined(
                        "kind=\(kind)",
                        "reason=obsolete"
                    )
                    AppLog.notification.notice("通知已撤回: \(details, privacy: .public)")
                    removeNotifications(withIdentifiers: [request.identifier])
                    return false
                }
                if let dedupKey {
                    rememberSentDedupKey(dedupKey)
                }
                AppLog.notification.notice("通知已发送: kind=\(kind, privacy: .public)")
                return true
            } catch {
                continue
            }
        }

        // 重试全部用尽才记, 循环内的单次失败会重试
        let details = LogFields.joined(
            "kind=\(kind)",
            "reason=retryExhausted"
        )
        AppLog.notification.error("通知发送失败: \(details, privacy: .public)")
        onSubmissionFailure?()
        return false
    }

    private func removeNotifications(withIdentifiers identifiers: [String]) {
        delivery.remove(identifiers)
    }

    private nonisolated static func accountKey(for snapshot: CodexQuotaSnapshot) -> String {
        snapshot.account.email ?? snapshot.account.type
    }

    private nonisolated static func epoch(_ date: Date) -> Int {
        Int(date.timeIntervalSince1970)
    }

    private nonisolated static func taskWaitingNotificationIdentifier(for taskID: UUID) -> String {
        "taskWaiting|\(taskID.uuidString)"
    }

    private nonisolated static func activityProtectionNotificationIdentifier(
        taskID: UUID,
        attemptID: UUID
    ) -> String {
        "activityProtection|\(taskID.uuidString)|\(attemptID.uuidString)"
    }

    private nonisolated static func quotaWindowStateKey(
        accountKey: String,
        limitId: String,
        windowId: String
    ) -> String {
        "\(accountKey)|\(limitId)|\(windowId)"
    }

    private nonisolated static func creditExpiryReminderDates(for expirationDate: Date) -> [Date] {
        creditExpiryReminderDays.map {
            expirationDate.addingTimeInterval(-TimeInterval($0) * day)
        }
    }

    private nonisolated static func creditExpiryReminderDay(
        expirationDate: Date,
        now: Date
    ) -> Int? {
        let remaining = expirationDate.timeIntervalSince(now)
        guard remaining > 0, remaining <= creditExpiryLeadTime else {
            return nil
        }

        for reminderDay in creditExpiryReminderDays where remaining > TimeInterval(reminderDay - 1) * day {
            return reminderDay
        }

        return 1
    }

    private nonisolated static let day: TimeInterval = 24 * 3600
    private nonisolated static let creditExpiryReminderDays = [7, 6, 5, 4, 3, 2, 1]
    private nonisolated static let creditExpiryLeadTime: TimeInterval = 7 * day
    private static let taskHapticPulseCount = 10
    private static let taskHapticPulseInterval = Duration.milliseconds(100)
    private static let notificationSubmissionRetryCount = 1
    private static let sentKeysLimit = 300
    private static let sentKeysKey = "Notification.sentKeys"
    private static let legacyResetDedupKeyPrefix = "reset|"
    private static let legacyPendingResetReminderKey = "Notification.pendingResetReminders"

    struct LowQuotaObservation {
        private var remainingPercent: Int?
        private var resetEpoch: Int?

        mutating func observe(remainingPercent: Int, resetsAt: Date?, thresholdPercent: Int) -> Bool {
            let newResetEpoch = resetsAt.map { Int($0.timeIntervalSince1970) }
            let isSameCycle = resetEpoch.flatMap { previous in
                newResetEpoch.map { Self.matchesReset(previous, $0) }
            } ?? false
            let previousRemaining = isSameCycle ? self.remainingPercent : nil
            // 使用固定锚点, 不能让多次小偏移累积成跨周期容差
            if !isSameCycle {
                resetEpoch = newResetEpoch
            }
            self.remainingPercent = remainingPercent
            return newResetEpoch != nil && remainingPercent <= thresholdPercent
                && (previousRemaining.map { $0 > thresholdPercent } ?? true)
        }

        func isSameCycle(as date: Date) -> Bool {
            resetEpoch.map { Self.matchesReset($0, Int(date.timeIntervalSince1970)) } ?? false
        }

        static func matchesReset(_ lhs: Int, _ rhs: Int) -> Bool {
            abs(TimeInterval(lhs) - TimeInterval(rhs)) <= 60
        }
    }

    /// 单个额度窗口的重置观察状态: 记录大于 0 的消耗, 归零时消费并发送
    private struct QuotaWindowObservation {
        /// 窗口生命周期标记, 迟到的发送失败回调据此丢弃
        let lifecycleToken = UUID()
        var lowQuota = LowQuotaObservation()
        var hasObservedConsumption = false
    }
}

nonisolated struct CodexNotificationContent: Equatable {
    /// 只用于日志分类, 由各静态工厂带出, 保证与实际内容不会错位
    let kind: String
    let title: String
    let body: String

    static func lowQuota(
        limitTitle: String,
        windowLabel: String,
        thresholdPercent: Int
    ) -> CodexNotificationContent {
        let thresholdText = CodexPercentageFormat.string(from: thresholdPercent)
        return CodexNotificationContent(
            kind: "lowQuota",
            title: String(localized: "notification.low-quota.title"),
            body: String(
                localized: "notification.low-quota.body",
                defaultValue: "\(limitTitle)\(windowLabel)\(thresholdText)"
            )
        )
    }

    static func quotaReset(
        limitTitle: String,
        windowLabel: String
    ) -> CodexNotificationContent {
        CodexNotificationContent(
            kind: "quotaReset",
            title: String(localized: "notification.quota-reset.title"),
            body: String(
                localized: "notification.quota-reset.body",
                defaultValue: "\(limitTitle)\(windowLabel)"
            )
        )
    }

    static func autoResetSucceeded(remainingCount: Int?) -> CodexNotificationContent {
        let body = if let remainingCount {
            String(
                localized: "notification.auto-reset.body.count",
                defaultValue: "\(remainingCount)"
            )
        } else {
            ""
        }

        return CodexNotificationContent(
            kind: "autoResetSucceeded",
            title: String(localized: "notification.auto-reset.title"),
            body: body
        )
    }

    static func autoResetFailed(
        reason: AutoResetFailureNotice
    ) -> CodexNotificationContent {
        let body = switch reason {
        case .expired:
            String(localized: "notification.auto-reset-failed.body.expired")
        case .authentication:
            String(localized: "notification.auto-reset-failed.body.authentication")
        case .permanent:
            String(localized: "notification.auto-reset-failed.body.permanent")
        }

        return CodexNotificationContent(
            kind: "autoResetFailed",
            title: String(localized: "notification.auto-reset-failed.title"),
            body: body
        )
    }

    static func taskCompleted(project: String?, duration: TimeInterval) -> CodexNotificationContent {
        let durationText = CodexActivityDisplayFormat.elapsedDurationFragment(for: duration)
        let body = if let project {
            String(
                localized: "notification.task-completed.body.project",
                defaultValue: "\(project)\(durationText)"
            )
        } else {
            String(
                localized: "notification.task-completed.body.codex",
                defaultValue: "\(durationText)"
            )
        }

        return CodexNotificationContent(
            kind: "taskCompleted",
            title: String(localized: "notification.task-completed.title"),
            body: body
        )
    }

    static func taskWaiting(project: String?, toolName: String?) -> CodexNotificationContent {
        let body = switch (project, toolName) {
        case let (project?, toolName?):
            String(
                localized: "notification.task-waiting.body.project-tool",
                defaultValue: "\(project)\(toolName)"
            )
        case let (project?, nil):
            String(
                localized: "notification.task-waiting.body.project",
                defaultValue: "\(project)"
            )
        case let (nil, toolName?):
            String(
                localized: "notification.task-waiting.body.codex-tool",
                defaultValue: "\(toolName)"
            )
        case (nil, nil):
            String(localized: "notification.task-waiting.body.codex")
        }

        return CodexNotificationContent(
            kind: "taskWaiting",
            title: String(localized: "notification.task-waiting.title"),
            body: body
        )
    }

    static func activityProtection(
        project: String?,
        inactivityDurationText: String
    ) -> CodexNotificationContent {
        let body = if let project {
            String(
                localized: "notification.activity-protection.body.project",
                defaultValue: "\(project)\(inactivityDurationText)"
            )
        } else {
            String(
                localized: "notification.activity-protection.body.codex",
                defaultValue: "\(inactivityDurationText)"
            )
        }

        return CodexNotificationContent(
            kind: "activityProtection",
            title: String(localized: "notification.activity-protection.title"),
            body: body
        )
    }

    static func creditExpiry(count: Int, expirationDate: Date) -> CodexNotificationContent {
        let expirationText = CodexDateFormat.localDisplayString(from: expirationDate)
        return CodexNotificationContent(
            kind: "creditExpiry",
            title: String(localized: "notification.credit-expiry.title"),
            body: String(
                localized: "notification.credit-expiry.body",
                defaultValue: "\(count)\(expirationText)"
            )
        )
    }

    static func lowBattery(percent: Int) -> CodexNotificationContent {
        let percentText = CodexPercentageFormat.string(from: percent)
        return CodexNotificationContent(
            kind: "lowBattery",
            title: String(localized: "notification.keep-alive-ended.title"),
            body: String(
                localized: "notification.keep-alive-ended.low-battery",
                defaultValue: "\(percentText)"
            )
        )
    }

    static func keepAliveLimit(durationText: String) -> CodexNotificationContent {
        CodexNotificationContent(
            kind: "keepAliveLimit",
            title: String(localized: "notification.keep-alive-ended.title"),
            body: String(
                localized: "notification.keep-alive-ended.duration-limit",
                defaultValue: "\(durationText)"
            )
        )
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension CodexNotificationService: UNUserNotificationCenterDelegate {
    /// 菜单栏常驻应用处于前台时也要展示横幅并播放声音
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive _: UNNotificationResponse
    ) async {
        await openMenuSurface()
    }
}

/// 单一待办时刻的重检调度: 目标时刻未变化时不重建 Task, 避免每个快照 tick 都 cancel/respawn
@MainActor
private final class ReminderCheckScheduler {
    private var task: Task<Void, Never>?
    private var armedDate: Date?

    /// date 为 nil 时取消当前调度
    func schedule(at date: Date?, action: @escaping @MainActor () -> Void) {
        if let date, date == armedDate, task != nil {
            return
        }

        task?.cancel()
        task = nil
        armedDate = date
        guard let date else {
            return
        }

        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(date.timeIntervalSinceNow + 1))
            guard !Task.isCancelled else {
                return
            }

            self?.task = nil
            self?.armedDate = nil
            action()
        }
    }
}
