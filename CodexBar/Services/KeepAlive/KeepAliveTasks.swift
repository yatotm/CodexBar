import Combine
import Foundation

struct KeepAliveTasks: Equatable {
    private(set) var running = Set<UUID>()
    private(set) var waiting = Set<UUID>()

    init() {}

    init(codex: CodexActivitySnapshot?, probe: [RemoteActivityTask]?, inactivity: TimeInterval, now: Date = .now) {
        if let codex {
            running = KeepAliveController.keepAliveTaskIDs(in: codex.runningTasks)
            waiting = KeepAliveController.keepAliveTaskIDs(in: codex.waitingTasks)
        }
        let timestamp = now.timeIntervalSince1970
        for task in probe ?? [] where task.isActive && task.isHistoricalTerminal != true {
            guard task.id.count == 64, task.updatedAt <= timestamp + 60,
                  timestamp - task.updatedAt < CodexActivityRetention.window else { continue }
            let id = Self.probeID(task)
            if task.state == "waiting" || task.hasBlockingInputRequest == true {
                waiting.insert(id)
            } else if timestamp - (task.lastProgressAt ?? task.updatedAt) < inactivity {
                running.insert(id)
            }
        }
    }

    func qualifies(whileWaiting: Bool) -> Bool {
        !running.isEmpty || (whileWaiting && !waiting.isEmpty)
    }

    var isEmpty: Bool {
        running.isEmpty && waiting.isEmpty
    }

    private static func probeID(_ task: RemoteActivityTask) -> UUID {
        // agy 和缺少起点的会话可能用最近一次写入时间代替起点, 不能让刷新重置时长上限
        let start = task.provider == "gemini" || task.lifecycleComplete == false ? 0 : task.startedAt
        return ActivityPresentationModel.taskID(source: "local", task: task.id, startedAt: start)
    }

    static func probeTerminalIDs(_ tasks: [RemoteActivityTask], now: Date = .now) -> Set<UUID> {
        var ids = Set<UUID>()
        for task in tasks where task.state == "completed" || task.state == "ended" {
            guard task.isHistoricalTerminal != true, (0 ... 10).contains(now.timeIntervalSince1970 - task.updatedAt) else { continue }
            ids.insert(probeID(task))
        }
        return ids
    }
}

/// 只延续已开始的防睡眠, 任务消失或来源断线不能当作完成
@MainActor
final class KeepAliveTaskDelay {
    enum Source { case codex, probe }

    let source: Source
    let deadline: ContinuousClock.Instant
    private var timer: Task<Void, Never>?

    init?(
        after previous: KeepAliveTasks, current: KeepAliveTasks, whileWaiting: Bool,
        source: Source, terminalIDs: Set<UUID>, now: ContinuousClock.Instant = .now
    ) {
        guard !current.qualifies(whileWaiting: whileWaiting) else { return nil }
        let eligible = whileWaiting ? previous.running.union(previous.waiting) : previous.running
        guard !eligible.isEmpty, eligible.isSubset(of: terminalIDs) else { return nil }
        self.source = source
        deadline = now.advanced(by: .seconds(300))
    }

    func shouldCancel(current: KeepAliveTasks, whileWaiting: Bool, codexAvailable: Bool, probeAvailable: Bool) -> Bool {
        current.qualifies(whileWaiting: whileWaiting) || !(source == .codex ? codexAvailable : probeAvailable)
    }

    func schedule(_ expire: @escaping @MainActor (KeepAliveTaskDelay) -> Void) {
        timer?.cancel()
        timer = Task { [weak self, deadline] in
            // 默认容差会把单次 5 分钟的回调再推迟数十秒
            do { try await Task.sleep(until: deadline, tolerance: .zero, clock: ContinuousClock()) } catch { return }
            guard let self, !Task.isCancelled else { return }
            expire(self)
        }
    }

    deinit {
        timer?.cancel()
    }
}

extension CodexActivityMonitor {
    func observeKeepAliveTasks(
        storingIn observations: inout Set<AnyCancellable>,
        receive: @escaping (CodexActivitySnapshot?, TimeInterval, Set<UUID>) -> Void
    ) {
        // 本机监控器将实时终态和快照一起提交, 历史恢复只有快照
        presentationPublisher.sink { [weak self] update in
            guard let self, isMonitoringAvailable else { return }
            receive(update.snapshot, activityProtectionSettings.inactivityDuration.timeInterval, Set(update.terminalEvents.map(\.id)))
        }.store(in: &observations)
        $isMonitoringAvailable.combineLatest(activityProtectionSettings.$inactivityDuration)
            .sink { [weak self] available, duration in
                receive(available ? self?.snapshot : nil, duration.timeInterval, [])
            }
            .store(in: &observations)
    }
}
