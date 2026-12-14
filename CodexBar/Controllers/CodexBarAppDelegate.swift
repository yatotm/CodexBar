import AppKit
import Combine
import os

/// 应用级对象装配点, 持有共享服务和 ViewModel 生命周期
@MainActor
final class CodexBarAppDelegate: NSObject, NSApplicationDelegate {
    private let codexStatusService = CodexStatusService()
    lazy var proxySettings = CodexProxySettings(service: codexStatusService)
    lazy var viewModel = CodexStatusViewModel(service: codexStatusService)
    let workflowViewModel = WorkflowViewModel()
    let usageCenterViewModel = UsageCenterViewModel()
    lazy var codexHookSettings = CodexHookSettings(codexStatusService: codexStatusService)
    lazy var codexCLINotificationSettings = CodexCLINotificationSettings(
        codexStatusService: codexStatusService,
        connectionAvailability: viewModel.$codexConnectionInfo.map { $0 != nil }.eraseToAnyPublisher()
    )
    let taskGlowSettings = TaskGlowSettings()
    lazy var activityPresentation = ActivityPresentationModel(local: activityMonitor, usage: usageCenterViewModel)
    private lazy var taskGlowController = TaskGlowController(settings: taskGlowSettings, activityPresentation: activityPresentation)
    let activityProtectionSettings = ActivityProtectionSettings()
    lazy var activityMonitor = CodexActivityMonitor(
        codexHookSettings: codexHookSettings,
        activityProtectionSettings: activityProtectionSettings,
        usesSharedBackend: true
    )
    lazy var keepAliveController = KeepAliveController(
        activityMonitor: activityMonitor
    )
    let globalHotKeySettings = GlobalHotKeySettings()
    let menuBarQuotaSettings = MenuBarQuotaSettings()
    let mainPanelSettings = MainPanelSettings()
    let notificationSettings = NotificationSettings()
    let autoResetSettings = AutoResetSettings()
    let appUpdater = AppUpdater()

    private var analyticsObservation: AnyCancellable?
    private let connectionGate = SystemConnectionGate()
    private var statusItemController: StatusItemController?
    private var notificationService: CodexNotificationService?
    private var autoResetController: AutoResetController?
    private var terminationPreparationTask: Task<Void, Never>?
    private var hasPreparedForTermination = false
    private var hasRetiredLegacyHooks = false

    // MARK: - App 生命周期

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        // 菜单栏被其他图标挤满时, 从访达重新打开仍能进入同一个主面板
        statusItemController?.openMenuSurfaceFromNotification()
        return false
    }

    func applicationDidFinishLaunching(_: Notification) {
        AppearanceSettings().apply()
        // Hook 子进程模式绝不会走到这里, 干净退出标志因此不会被它改写
        AppProcessDiagnostics.install()
        activityMonitor.start()
        usageCenterViewModel.remoteActivity.onLocalCodexUpdate = { [weak self] tasks, available, bootstrap, reconciliationComplete in
            guard let self else { return }
            activityMonitor.receiveSharedTasks(tasks, available: available, bootstrap: bootstrap, reconciliationComplete: reconciliationComplete)
            if available, !hasRetiredLegacyHooks {
                hasRetiredLegacyHooks = true
                codexHookSettings.retireInstalledHooks()
            }
        }
        usageCenterViewModel.remoteActivity.onLocalProbeUpdate = { [weak self] tasks in
            self?.keepAliveController.receiveLocalProbeTasks(tasks)
        }
        observeRefreshSleepState()
        let controller = StatusItemController(
            viewModel: viewModel,
            usageCenterViewModel: usageCenterViewModel,
            workflowViewModel: workflowViewModel,
            codexHookSettings: codexHookSettings,
            codexCLINotificationSettings: codexCLINotificationSettings,
            activityMonitor: activityMonitor,
            activityPresentation: activityPresentation,
            taskGlowSettings: taskGlowSettings,
            globalHotKeySettings: globalHotKeySettings,
            menuBarQuotaSettings: menuBarQuotaSettings,
            mainPanelSettings: mainPanelSettings,
            notificationSettings: notificationSettings,
            autoResetSettings: autoResetSettings,
            keepAliveController: keepAliveController,
            appUpdater: appUpdater,
            proxySettings: proxySettings
        )
        controller.install()
        usageCenterViewModel.start()
        analyticsObservation = viewModel.$snapshot.compactMap(\.self).sink { [weak self] snapshot in
            self?.usageCenterViewModel.analytics.observe(snapshot)
        }
        statusItemController = controller

        let notificationService = CodexNotificationService(
            settings: notificationSettings,
            statusViewModel: viewModel,
            activityMonitor: activityMonitor,
            remoteActivity: usageCenterViewModel.remoteActivity
        ) { [weak self, weak controller] in
            self?.usageCenterViewModel.menuScope = .all
            controller?.openMenuSurfaceFromNotification()
        }
        notificationService.start()
        self.notificationService = notificationService
        usageCenterViewModel.remoteActivity.onTransition = { [weak self, weak notificationService] sourceID, task in
            guard let self, let source = usageCenterViewModel.sources.first(where: { $0.id == sourceID }) else { return }
            notificationService?.notifyRemoteActivity(task, sourceID: sourceID, sourceName: source.name)
        }

        let autoResetController = AutoResetController(
            settings: autoResetSettings,
            statusViewModel: viewModel,
            service: codexStatusService,
            notificationService: notificationService,
            keepAliveController: keepAliveController
        )
        autoResetController.start()
        self.autoResetController = autoResetController
        // 低电量触发会中断正在跑的任务, 得让用户知道是谁干的
        keepAliveController.onLowBatteryTriggered = { [weak notificationService] percent in
            await notificationService?.notifyLowBatteryProtection(percent: percent) ?? false
        }
        keepAliveController.onKeepAliveLimitTriggered = { [weak notificationService] duration in
            await notificationService?.notifyKeepAliveLimitReached(durationText: duration.title) ?? false
        }
        activityMonitor.onInactivityProtectionTriggered = { [weak notificationService] notice in
            await notificationService?.notifyActivityProtection(notice) ?? false
        }
        activityMonitor.onInactivityProtectionInvalidated = { [weak notificationService] taskID, attemptID in
            notificationService?.invalidateActivityProtectionNotification(taskID: taskID, attemptID: attemptID)
        }
        activityMonitor.start()
        taskGlowController.start()
        keepAliveController.start()
        logLaunchState()
    }

    func applicationWillTerminate(_: Notification) {
        connectionGate.stop()
        AppLog.app.notice("App 即将退出: reason=userQuit")
        terminationPreparationTask?.cancel()
        terminationPreparationTask = nil
        AppProcessDiagnostics.recordCleanExit()
        statusItemController?.uninstall()
        usageCenterViewModel.stop()
        autoResetController?.stop()
        keepAliveController.stop()
        taskGlowController.stop()
        activityMonitor.stop()
    }

    private func observeRefreshSleepState() {
        connectionGate.start(followsActiveTasks: keepAliveController.$followsActiveTasks.eraseToAnyPublisher()) { [weak self] allowed, localAllowed in
            guard let self else { return }
            usageCenterViewModel.setConnectionAllowed(allowed, localAllowed: localAllowed)
            if allowed {
                viewModel.resumeAfterWake()
            } else {
                viewModel.pauseForSleep()
            }
            statusItemController?.setWorkflowMaintenanceAllowed(allowed)
        }
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        if hasPreparedForTermination {
            return .terminateNow
        }
        if terminationPreparationTask != nil {
            return .terminateLater
        }

        terminationPreparationTask = Task { @MainActor [weak self] in
            guard let self else {
                NSApplication.shared.reply(toApplicationShouldTerminate: false)
                return
            }
            autoResetController?.prepareForTermination()
            let success = await keepAliveController.prepareForTermination()
            guard !Task.isCancelled else {
                return
            }
            terminationPreparationTask = nil
            hasPreparedForTermination = success
            if !success {
                autoResetController?.resumeAfterTerminationCancellation()
            }
            NSApplication.shared.reply(toApplicationShouldTerminate: success)
        }
        return .terminateLater
    }

    /// 启动时把各开关的初始值记成一条基线, 之后的变更日志都是相对这条基线的增量
    /// 排查时先看这条就知道当时的配置, 不必让用户逐项回忆
    private func logLaunchState() {
        // 先拼成普通字符串再交给 Logger, 避免在日志 autoclosure 中直接捕获属性
        let state = LogFields.joined(
            "version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-")",
            "build=\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-")",
            "hook=\(codexHookSettings.isEnabled ? 1 : 0)",
            "keepAlive=\(keepAliveController.isEnabled ? 1 : 0)",
            "keepAliveLimit=\(keepAliveController.maximumDuration.loggedHours)",
            "keepAliveBattery=\(keepAliveController.lowBatteryThreshold.rawValue)",
            "keepAliveWaiting=\(keepAliveController.keepsAwakeWhileWaiting ? 1 : 0)",
            "keepAliveDisplay=\(keepAliveController.keepsDisplayAwake ? 1 : 0)",
            "activityProtectionMinutes=\(activityProtectionSettings.inactivityDuration.loggedMinutes)",
            "notification=\(notificationSettings.isEnabled ? 1 : 0)",
            "autoReset=\(autoResetSettings.isEnabled ? 1 : 0)",
            "autoResetLeadTimeSeconds=\(autoResetSettings.leadTime.rawValue)",
            "menuBarQuota=\(menuBarQuotaSettings.selection.rawValue)",
            "mainPanel=\(mainPanelSettings.layout.visibleSections.map(\.rawValue).joined(separator: ","))",
            "hotKey=\(globalHotKeySettings.shortcut == nil ? 0 : 1)"
        )
        AppLog.app.notice("App 已启动: \(state, privacy: .public)")
    }

    func openSettingsFromCommand() {
        statusItemController?.openSettingsFromCommand()
    }
}
