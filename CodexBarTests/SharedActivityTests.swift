import Combine
import Foundation
import SwiftUI
import Testing

@MainActor
struct SharedActivityTests {
    @Test(arguments: ["claude", "codex", "gemini"])
    func fastUsesTheRunningSymbolWithoutChangingMetadata(_ provider: String) throws {
        let raw = #"{"id":"c","provider":"\#(provider)","state":"running","project":"p","updatedAt":120,"startedAt":90,"modelName":"m","effort":"high","fastMode":true}"#
        var task = try JSONDecoder().decode(RemoteActivityTask.self, from: Data(raw.utf8))
        let row = ActivityPresentationModel.taskSnapshot(task, id: UUID(), machine: "test")
        #expect(row.isFastMode == (provider != "gemini"))
        #expect(CodexActivityDisplayFormat.modelMetadata(modelName: row.modelName, effort: row.effort, machineName: row.machineName) == "m • high • test")
        task.fastMode = false
        #expect(!ActivityPresentationModel.taskSnapshot(task, id: UUID()).isFastMode)
        task.fastMode = nil
        #expect(!ActivityPresentationModel.taskSnapshot(task, id: UUID()).isFastMode)
    }

    @Test func fastBoltsFitTheExistingIconColumns() {
        for (size, width) in [(14.0, 20.0), (11.0, 16.0)] {
            let view = CodexActivityStatusIcon(symbolName: "bolt.fill", tint: .blue, fast: true, size: size)
            let fitting = NSHostingView(rootView: view).fittingSize
            #expect(fitting.width > 0 && fitting.width <= width)
        }
    }

    @Test func onlyLivePrimaryCompletionCanStartTheSleepDelay() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        var subscriptions = Set<AnyCancellable>()
        var current = KeepAliveTasks()
        var starts = 0
        monitor.observeKeepAliveTasks(storingIn: &subscriptions) { snapshot, inactivity, terminalIDs in
            let next = KeepAliveTasks(codex: snapshot, probe: nil, inactivity: inactivity)
            if let delay = KeepAliveTaskDelay(after: current, current: next, whileWaiting: false, source: .codex, terminalIDs: terminalIDs) {
                #expect(delay.shouldCancel(current: next, whileWaiting: false, codexAvailable: false, probeAvailable: true))
                starts += 1
            }
            current = next
        }
        let now = Date()
        let running = task(at: now)
        let completed = task(at: now, state: "completed")
        monitor.receiveSharedTasks([running], available: true, bootstrap: true, now: now)
        #expect(current.running.count == 1)
        monitor.receiveSharedTasks([], available: false, bootstrap: true, now: now)
        #expect(current.isEmpty && starts == 0)
        monitor.receiveSharedTasks([running], available: true, bootstrap: true, now: now)
        monitor.receiveSharedTasks([completed], available: true, bootstrap: false, now: now)
        #expect(current.isEmpty && starts == 1)
        monitor.receiveSharedTasks([completed], available: true, bootstrap: false, now: now)
        monitor.receiveSharedTasks([], available: false, bootstrap: true, now: now)
        monitor.receiveSharedTasks([completed], available: true, bootstrap: true, now: now)
        #expect(starts == 1)
    }

    @Test func recoveryDoesNotReplayCompletionAndLiveCompletionIsEmittedOnce() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        // 固定覆盖 Date 往返 Unix 秒后出现负误差的零间隔边界
        let now = Date(timeIntervalSinceReferenceDate: 800000000.0000004)
        let running = task(at: now)
        var received: [CodexActivityTransition] = []
        let observation = monitor.transitionPublisher.sink { received.append($0) }
        defer { observation.cancel() }
        monitor.receiveSharedTasks([running], available: true, bootstrap: true, now: now)
        #expect(monitor.snapshot.runningTasks.count == 1)
        var completed = task(at: now, state: "completed")
        completed.isHistoricalTerminal = false
        monitor.receiveSharedTasks([completed], available: true, bootstrap: false, now: now)
        monitor.receiveSharedTasks([completed], available: true, bootstrap: false, now: now)
        #expect(received.count == 1)
        #expect(monitor.snapshot.recentCompletions.count == 1)
        #expect(monitor.snapshot.runningTasks.isEmpty)

        monitor.receiveSharedTasks([], available: false, bootstrap: true, now: now)
        monitor.receiveSharedTasks([completed], available: true, bootstrap: true, now: now)
        #expect(received.count == 1)
    }

    @Test(arguments: [(0.0, true), (10.0, true), (10.001, false), (-1.0, false)])
    func waitingNotificationsRespectUnixTimeBoundary(age: Double, expected: Bool) throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date(timeIntervalSinceReferenceDate: 800000000.0000004)
        var received: [CodexActivityTransition] = []
        let observation = monitor.transitionPublisher.sink { received.append($0) }
        defer { observation.cancel() }
        monitor.receiveSharedTasks([task(at: now)], available: true, bootstrap: true, now: now)
        let timestamp = now.timeIntervalSince1970 - age
        let waiting = RemoteActivityTask(
            id: String(repeating: "a", count: 64), provider: "codex", state: "waiting", project: "project",
            updatedAt: timestamp, startedAt: now.timeIntervalSince1970 - 20, modelName: "gpt-6.1",
            stateChangedAt: timestamp, lifecycleComplete: true, lastProgressAt: timestamp
        )
        monitor.receiveSharedTasks([waiting], available: true, bootstrap: false, now: now)
        #expect(received.count == (expected ? 1 : 0))
    }

    @Test func disconnectPausesPowerAndProtectionWithoutInventingTermination() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        monitor.receiveSharedTasks([task(at: now)], available: true, bootstrap: true, now: now)
        monitor.receiveSharedTasks([], available: false, bootstrap: true, now: now)
        #expect(!monitor.isMonitoringAvailable)
        #expect(!monitor.isActivitySourceHealthy)
        #expect(monitor.inactivityCheckTask == nil)
        #expect(monitor.snapshot.runningTasks.isEmpty)
        #expect(monitor.snapshot.unconfirmedTasks.count == 1)
        #expect(monitor.snapshot.recentTerminations.isEmpty)
        monitor.receiveSharedTasks([task(at: now)], available: true, bootstrap: true, now: now)
        #expect(monitor.snapshot.unconfirmedTasks.isEmpty)
        #expect(monitor.snapshot.runningTasks.count == 1)
    }

    @Test func heartbeatDoesNotAdvanceProgressAndUsesExistingProtectionIdentity() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        var value = task(at: now)
        let oldKey = CodexActivityTaskKey.turn(session: "a", turn: "b")
        value.protectionIdentifier = oldKey.activityProtectionIdentifier
        monitor.receiveSharedTasks([value], available: true, bootstrap: true, now: now)
        let initial = try #require(monitor.tasks.values.first)
        monitor.receiveSharedTasks([value], available: true, bootstrap: false, now: now.addingTimeInterval(30))
        let heartbeat = try #require(monitor.tasks.values.first)
        #expect(heartbeat.key.activityProtectionIdentifier == oldKey.activityProtectionIdentifier)
        #expect(heartbeat.lastProgressAt == initial.lastProgressAt)
        #expect(heartbeat.progressGeneration == initial.progressGeneration)
        #expect(heartbeat.lifecycleCoverageCheckedAt == now.addingTimeInterval(30))
    }

    @Test func partialRecoveryDoesNotApplyProtectionUntilFullReconciliation() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        monitor.setActivityProtectionEnabled(true)
        var notices = 0
        monitor.onInactivityProtectionTriggered = { _ in notices += 1
            return true
        }
        monitor.receiveSharedTasks([], available: true, bootstrap: true, reconciliationComplete: false, now: now)
        #expect(monitor.isActivityProtectionRecoveryInProgress)
        #expect(!monitor.isMonitoringAvailable)
        var oldTask = task(at: now.addingTimeInterval(-7200))
        oldTask.protectionIdentifier = CodexActivityTaskKey.turn(session: "recovering", turn: "turn").activityProtectionIdentifier
        for offset in [0.0, 5] {
            monitor.receiveSharedTasks([oldTask], available: true, bootstrap: false, reconciliationComplete: false, now: now.addingTimeInterval(offset))
            #expect(monitor.snapshot.runningTasks.count == 1)
            #expect(!monitor.isMonitoringAvailable)
            #expect(monitor.inactivityCheckTask == nil)
            #expect(monitor.activityProtectionRecords.isEmpty)
        }
        monitor.receiveSharedTasks([oldTask], available: true, bootstrap: false, reconciliationComplete: true, now: now.addingTimeInterval(10))
        #expect(!monitor.isActivityProtectionRecoveryInProgress)
        #expect(monitor.isMonitoringAvailable)
        #expect(monitor.snapshot.runningTasks.isEmpty)
        #expect(monitor.tasks.values.first?.state == .suppressed)
        #expect(notices == 0)
        await monitor.activityProtectionPersistenceTask?.value
    }

    @Test(arguments: ["waiting", "completed"])
    func finishingPartialRecoveryDoesNotReplayTransitions(state: String) throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        var transitions: [CodexActivityTransition] = []
        let observation = monitor.transitionPublisher.sink { transitions.append($0) }
        defer { observation.cancel() }
        monitor.receiveSharedTasks([task(at: now)], available: true, bootstrap: true, reconciliationComplete: false, now: now)
        monitor.receiveSharedTasks([task(at: now, state: state)], available: true, bootstrap: false, reconciliationComplete: true, now: now)
        #expect(!monitor.isActivityProtectionRecoveryInProgress)
        #expect(transitions.isEmpty)
    }

    @Test func recoveryFieldIsOptionalForExistingFramesAndBlocksPartialRemoteNotifications() throws {
        let data = Data(#"{"schema":1,"epoch":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","revision":1,"sentAt":1000,"tasks":[]}"#.utf8)
        let old = try JSONDecoder().decode(RemoteActivityFrame.self, from: data)
        #expect(old.isValid)
        #expect(old.reconciliationComplete == nil)
        let now = Date()
        let previous = task(at: now)
        let completed = task(at: now, state: "completed")
        var frame = RemoteActivityFrame(schema: 1, epoch: old.epoch, revision: 2, sentAt: now.timeIntervalSince1970, tasks: [completed])
        #expect(RemoteActivityController.liveTransitions(previous: [previous], frame: frame, wasConnected: true).count == 1)
        frame.reconciliationComplete = false
        #expect(RemoteActivityController.liveTransitions(previous: [previous], frame: frame, wasConnected: true).isEmpty)
        #expect(RemoteActivityController.liveTerminals(previous: [previous], frame: frame, wasConnected: true).isEmpty)
    }

    @Test func disconnectedUnknownTasksExpireWithTheirRetainedState() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        monitor.receiveSharedTasks([task(at: now)], available: true, bootstrap: true, now: now)
        monitor.receiveSharedTasks([], available: false, bootstrap: true, now: now)
        #expect(monitor.snapshot.unconfirmedTasks.count == 1)
        monitor.refreshSnapshot(now: now.addingTimeInterval(CodexActivityRetention.window + 1))
        #expect(monitor.tasks.isEmpty)
        #expect(monitor.snapshot.unconfirmedTasks.isEmpty)
        #expect(monitor.snapshot.recentTerminations.isEmpty)
    }

    @Test(arguments: ["completed", "ended"])
    func terminalHistoryExpiresDespiteRepeatedSnapshots(state: String) throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let endedAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970)
        let terminal = task(at: endedAt, state: state)
        var source = UsageSource.local
        source.transport = .ssh
        source.address = "example"
        for age in [0.0, 599, 600, 660] {
            let now = endedAt.addingTimeInterval(age)
            monitor.receiveSharedTasks([terminal], available: true, bootstrap: age == 0, now: now)
            let local = monitor.snapshot
            let remote = ActivityPresentationModel.merge(
                local: .empty, tasks: [source.id: [terminal]], states: [source.id: "实时连接"],
                enabled: [source.id], sources: [source], scope: .all, now: now
            )
            let expectedCount = age < 600 ? 1 : 0
            for snapshot in [local, remote] {
                #expect(snapshot.recentCompletions.count + snapshot.recentTerminations.count == expectedCount)
                #expect(!snapshot.hasActiveTasks)
            }
        }
    }

    @Test func asynchronousQuestionAndSubagentRemainRunning() throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        var value = task(at: now)
        value.pendingInputCount = 1
        value.hasBlockingInputRequest = false
        value.activeSubagentCount = 2
        value.stage = "agent-waiting"
        monitor.receiveSharedTasks([value], available: true, bootstrap: true, now: now)
        #expect(monitor.snapshot.waitingTasks.isEmpty)
        #expect(monitor.snapshot.runningTasks.first?.activeSubagentCount == 2)
        #expect(monitor.snapshot.runningTasks.first?.pendingInputCount == 1)
    }

    @Test func remoteClaudeShellStaysInTheParentTask() {
        let source = UsageSource(id: "remote", name: "remote", address: "remote", includesClaude: true)
        let now = Date(timeIntervalSince1970: 1200)
        let task = RemoteActivityTask(
            id: String(repeating: "a", count: 64), provider: "claude", state: "running", project: "project",
            updatedAt: 1100, startedAt: 1000, modelName: "claude-model", eventName: "PreToolUse",
            toolName: "Bash", activeSubagentCount: 0, stage: "background-shell"
        )
        for scope in [UsageMenuScope.all, .claude, .codex] {
            let snapshot = ActivityPresentationModel.merge(
                local: .empty, tasks: [source.id: [task]], states: [source.id: "实时连接"],
                enabled: [source.id], sources: [source], scope: scope, now: now
            )
            #expect(snapshot.waitingTasks.isEmpty)
            #expect(snapshot.runningTasks.count == (scope == .codex ? 0 : 1))
            if let row = snapshot.runningTasks.first {
                #expect(row.machineName == source.name)
                #expect(row.activeSubagentCount == 0)
                #expect(row.stageTitle == String(localized: "activity.stage.background-shell", defaultValue: "后台 Shell 运行中"))
            }
        }
    }

    @Test func codexDisconnectDoesNotHideHealthyClaudeOnSameHost() {
        var source = UsageSource.local
        source.transport = .ssh
        source.address = "example"
        let now = Date()
        let codex = task(at: now)
        let claude = RemoteActivityTask(
            id: String(repeating: "b", count: 64),
            provider: "claude",
            state: "running",
            project: "project",
            updatedAt: now.timeIntervalSince1970,
            startedAt: now.timeIntervalSince1970 - 20,
            modelName: "claude"
        )
        let merged = ActivityPresentationModel.merge(
            local: .empty, tasks: [source.id: [codex, claude]],
            states: [source.id: "部分连接", source.id + ":codex": "已暂停", source.id + ":claude": "实时连接"],
            enabled: [source.id], sources: [source], scope: .all, now: now
        )
        #expect(merged.runningTasks.count == 1)
        #expect(merged.runningTasks.first?.modelName == "claude")
        #expect(merged.unconfirmedTasks.count == 1)
    }

    @Test func unconfirmedTaskKeepsSuppressionUntilActualProgressResumes() async throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        var value = task(at: now.addingTimeInterval(-7200))
        let identifier = try #require(CodexActivityTaskKey.turn(session: "a", turn: "b").activityProtectionIdentifier)
        value.protectionIdentifier = identifier
        monitor.activityProtectionRecords[identifier] = ActivityProtectionRecord(
            taskIdentifier: identifier, lastProgressAt: Date(timeIntervalSince1970: value.updatedAt),
            markedAt: now.addingTimeInterval(-60), expiresAt: now.addingTimeInterval(3600)
        )
        monitor.setActivityProtectionEnabled(true)
        var notices = 0
        monitor.onInactivityProtectionTriggered = { _ in notices += 1
            return true
        }
        monitor.receiveSharedTasks([value], available: true, bootstrap: true, now: now)
        let initial = try #require(monitor.tasks.values.first)
        #expect(initial.state == .suppressed)

        var unknown = task(at: now.addingTimeInterval(-7200), state: "unknown")
        unknown.protectionIdentifier = identifier
        unknown.lifecycleComplete = false
        unknown.lastProgressAt = now.timeIntervalSince1970
        monitor.receiveSharedTasks([unknown], available: true, bootstrap: false, now: now)
        #expect(monitor.tasks.values.first?.state == .suppressed)
        #expect(monitor.tasks.values.first?.lastProgressAt == initial.lastProgressAt)
        #expect(monitor.snapshot.unconfirmedTasks.isEmpty)

        monitor.receiveSharedTasks([value], available: true, bootstrap: false, now: now)
        #expect(monitor.tasks.values.first?.state == .suppressed)
        #expect(monitor.tasks.values.first?.displayID == initial.displayID)
        #expect(monitor.snapshot.runningTasks.isEmpty)
        #expect(monitor.activityProtectionRecords[identifier] != nil)
        #expect(monitor.inactivityCheckTask == nil)
        #expect(notices == 0)

        let progressed = RemoteActivityTask(
            id: value.id, provider: "codex", state: "running", project: value.project,
            updatedAt: now.timeIntervalSince1970, startedAt: value.startedAt, modelName: value.modelName,
            lifecycleComplete: true, lastProgressAt: now.timeIntervalSince1970, protectionIdentifier: identifier
        )
        monitor.receiveSharedTasks([progressed], available: true, bootstrap: false, now: now)
        #expect(monitor.snapshot.runningTasks.count == 1)
        #expect(monitor.snapshot.runningTasks.first?.id == initial.displayID)
        #expect(monitor.activityProtectionRecords[identifier] == nil)
        #expect(notices == 0)
        await monitor.activityProtectionPersistenceTask?.value
    }

    @Test(arguments: ["waiting", "completed"])
    func perTaskRecoveryDoesNotReplayNotifications(_ recoveredState: String) throws {
        let directory = try TestDirectory()
        defer { try? directory.remove() }
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let monitor = try makeMonitor(directory, preferences)
        defer { monitor.stop() }
        let now = Date()
        var transitions: [CodexActivityTransition] = []
        let observation = monitor.transitionPublisher.sink { transitions.append($0) }
        defer { observation.cancel() }
        monitor.receiveSharedTasks([task(at: now)], available: true, bootstrap: true, now: now)
        let identifier = try #require(monitor.tasks.values.first?.displayID)
        monitor.receiveSharedTasks([task(at: now, state: "unknown")], available: true, bootstrap: false, now: now)
        #expect(monitor.tasks.values.first?.state == .unconfirmed)
        #expect(monitor.snapshot.runningTasks.isEmpty)
        #expect(monitor.snapshot.unconfirmedTasks.first?.id == identifier)
        monitor.receiveSharedTasks([task(at: now, state: recoveredState)], available: true, bootstrap: false, now: now)
        #expect(transitions.isEmpty)
        #expect(monitor.snapshot.unconfirmedTasks.isEmpty)
    }

    private func task(at now: Date, state: String = "running") -> RemoteActivityTask {
        RemoteActivityTask(
            id: String(repeating: "a", count: 64),
            provider: "codex",
            state: state,
            project: "project",
            updatedAt: now.timeIntervalSince1970,
            startedAt: now.timeIntervalSince1970 - 20,
            modelName: "gpt-6.1",
            lifecycleComplete: true,
            lastProgressAt: now.timeIntervalSince1970
        )
    }

    private func makeMonitor(_ directory: TestDirectory, _ preferences: TestPreferences) throws -> CodexActivityMonitor {
        let suite = preferences.suite
        let service = try Self.service(suite: suite)
        let monitor = CodexActivityMonitor(
            codexHookSettings: CodexHookSettings(hooksURL: directory.url.appendingPathComponent("hooks.json"), codexStatusService: service),
            activityProtectionSettings: ActivityProtectionSettings(defaults: preferences.defaults),
            activityProtectionStateStore: ActivityProtectionStateStore(directoryURL: directory.url), usesSharedBackend: true
        )
        monitor.isStarted = true
        monitor.isActivityProtectionStateLoaded = true
        return monitor
    }

    private nonisolated static func service(suite: String) throws -> CodexStatusService {
        try CodexStatusService(defaults: #require(UserDefaults(suiteName: suite)))
    }
}
