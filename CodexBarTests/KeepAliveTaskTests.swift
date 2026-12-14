import Foundation
import Testing

@MainActor
struct KeepAliveTaskTests {
    private func task(_ provider: String, _ state: String = "running", progressAge: TimeInterval = 0) -> RemoteActivityTask {
        let now = TestFixtures.now.timeIntervalSince1970
        let id = String(repeating: provider == "codex" ? "a" : provider == "claude" ? "b" : "c", count: 64)
        return RemoteActivityTask(
            id: id, provider: provider, state: state, project: "test",
            updatedAt: now, startedAt: now - 7200, modelName: nil, lastProgressAt: now - progressAge
        )
    }

    private func activity(_ tasks: [RemoteActivityTask]?, codex: CodexActivitySnapshot? = nil) -> KeepAliveTasks {
        KeepAliveTasks(codex: codex, probe: tasks, inactivity: 3600, now: TestFixtures.now)
    }

    private func delay(
        from previous: [RemoteActivityTask], to next: [RemoteActivityTask], waiting: Bool = false, now: ContinuousClock.Instant = .now
    ) -> KeepAliveTaskDelay? {
        KeepAliveTaskDelay(
            after: activity(previous), current: activity(next), whileWaiting: waiting, source: .probe,
            terminalIDs: KeepAliveTasks.probeTerminalIDs(next, now: TestFixtures.now), now: now
        )
    }

    @Test func onlyTheLastVerifiedEndStartsOneFiveMinuteDelay() throws {
        let now = ContinuousClock.now
        let claude = task("claude"), gemini = task("gemini")
        let ended = task("claude", "completed")
        let bothDone = [ended, task("gemini", "completed")]
        #expect(delay(from: [claude, gemini], to: [ended, gemini]) == nil)
        let hold = try #require(delay(from: [ended, gemini], to: bothDone, now: now))
        #expect(now.duration(to: hold.deadline) == .seconds(300))
        #expect(delay(from: bothDone, to: bothDone) == nil)
        #expect(delay(from: [], to: bothDone) == nil)
        #expect(!hold.shouldCancel(current: activity([]), whileWaiting: false, codexAvailable: false, probeAvailable: true))
        #expect(hold.shouldCancel(current: activity([]), whileWaiting: false, codexAvailable: true, probeAvailable: false))
        #expect(hold.shouldCancel(current: activity([claude]), whileWaiting: false, codexAvailable: true, probeAvailable: true))
        let newEnd = now.advanced(by: .seconds(290))
        let replacement = try #require(delay(from: [claude], to: [ended], now: newEnd))
        #expect(now.duration(to: replacement.deadline) == .seconds(590))
    }

    @Test func unknownStalledWaitingAndHistoricalTasksCannotStartDelays() {
        let current = [task("claude")]
        var old = task("claude", "completed")
        old.isHistoricalTerminal = true
        for next in [[], [old], [task("claude", "unknown")], [task("claude", "waiting")], [task("claude", progressAge: 3600)], [task("gemini", "completed")]] {
            #expect(delay(from: current, to: next) == nil)
        }
        let waiting = [task("claude", "waiting")]
        let done = [task("claude", "completed")]
        #expect(delay(from: waiting, to: done) == nil)
        #expect(delay(from: waiting, to: done, waiting: true) != nil)
        #expect(KeepAliveTasks.probeTerminalIDs(done, now: TestFixtures.now.addingTimeInterval(11)).isEmpty)
    }

    @Test func cancelledDelayCannotFireAfterAnotherTaskTakesOver() async throws {
        let past = ContinuousClock.now.advanced(by: .seconds(-300))
        var cancelledFired = false
        var expired = false
        var cancelled = delay(from: [task("claude")], to: [task("claude", "completed")], now: past)
        cancelled?.schedule { _ in cancelledFired = true }
        cancelled = nil
        let current = try #require(delay(from: [task("gemini")], to: [task("gemini", "completed")], now: past))
        current.schedule { _ in expired = true }
        for _ in 0 ..< 100 where !expired {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(expired && !cancelledFired)
        withExtendedLifetime(current) {}
    }

    @Test(arguments: ["claude", "gemini", "codex"])
    func probeTasksQualifyIndependentlyOfPrimaryCodex(provider: String) {
        let running = activity([task(provider)])
        #expect(running.qualifies(whileWaiting: false))
        #expect(running == activity([task(provider, progressAge: 3599)]))
        #expect(!activity([task(provider, progressAge: 3600)]).qualifies(whileWaiting: true))
        let waiting = activity([task(provider, "waiting", progressAge: 3600)])
        #expect(!waiting.qualifies(whileWaiting: false))
        #expect(waiting.qualifies(whileWaiting: true))
        #expect(running.running == waiting.waiting)
        for state in ["unknown", "completed", "ended"] {
            #expect(!activity([task(provider, state)]).qualifies(whileWaiting: true))
        }
    }

    @Test func onlyBlockingInputCountsAsWaiting() {
        var value = task("gemini")
        value.pendingInputCount = 1
        value.hasBlockingInputRequest = false
        #expect(activity([value]).qualifies(whileWaiting: false))
        value.hasBlockingInputRequest = true
        #expect(!activity([value]).qualifies(whileWaiting: false))
        #expect(activity([value]).qualifies(whileWaiting: true))
    }

    @Test func estimatedStartChangesDoNotRestartTheDurationLimit() {
        let now = TestFixtures.now.timeIntervalSince1970
        for provider in ["claude", "gemini"] {
            func sample(_ offset: TimeInterval) -> KeepAliveTasks {
                activity([RemoteActivityTask(
                    id: String(repeating: "a", count: 64), provider: provider, state: "running", project: "test",
                    updatedAt: now, startedAt: now - offset, modelName: nil, lifecycleComplete: provider == "claude" ? false : nil
                )])
            }
            #expect(sample(10) == sample(5))
        }
    }

    @Test func oneSourceCanFinishOrDisconnectWhileAnotherKeepsRunning() {
        let primary = CodexActivityTask(shared: task("codex"), previous: nil, now: TestFixtures.now).snapshot
        let shared = CodexActivitySnapshot(waitingTasks: [], runningTasks: [primary], recentCompletions: [], recentTerminations: [])
        let probe = [task("claude"), task("gemini", "waiting")]
        let all = activity(probe, codex: shared)
        #expect(all.running.count == 2 && all.waiting.count == 1)
        #expect(activity(nil, codex: shared).running == [primary.id])
        #expect(activity(probe).running == all.running.subtracting([primary.id]))
        #expect(activity([task("claude", "completed")], codex: shared).qualifies(whileWaiting: false))
        #expect(!activity(nil).qualifies(whileWaiting: true))
    }

    @Test func remoteAndDisabledProvidersCannotDriveLocalPower() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        let controller = RemoteActivityController(defaults: preferences.defaults)
        defer { controller.stop() }
        var local = UsageSource.local
        local.includesCodex = false
        controller.setSources([local])
        controller.setConnectionAllowed(false, localAllowed: true)
        var received: [[RemoteActivityTask]?] = []
        controller.onLocalProbeUpdate = { received.append($0) }
        controller.applyProbeSnapshot(sourceID: "remote", tasks: [task("claude")], isOnline: true, emitLiveNotifications: false)
        #expect(received.isEmpty)
        controller.applyProbeSnapshot(sourceID: "local", tasks: [task("claude"), task("gemini"), task("codex")], isOnline: true, emitLiveNotifications: false)
        #expect(received == [[task("claude")]])
        controller.invalidateLocalProbe(clearTasks: false)
        #expect(received == [[task("claude")], nil])
        #expect(controller.tasks["local"]?.isEmpty == false)
        controller.applyProbeSnapshot(sourceID: "local", tasks: [], isOnline: true, emitLiveNotifications: false)
        #expect(received == [[task("claude")], nil, []])
        controller.setConnectionAllowed(false, localAllowed: false)
        #expect(received == [[task("claude")], nil, [], nil])
        controller.setConnectionAllowed(false, localAllowed: true)
        #expect(received.count == 4)
    }

    @Test func idleClaudeStartsDelayOnlyAfterTheBackgroundShellReceipt() async throws {
        let files = try TestDirectory()
        defer { try? files.remove() }
        let pid = ProcessInfo.processInfo.processIdentifier
        let now = Int(Date().timeIntervalSince1970)
        let session = #"{"pid":\#(pid),"sessionId":"worker","status":"idle","startedAt":\#(now - 1000),"statusUpdatedAt":\#(now - 700)}"#
        _ = try files.write(session, to: "sessions/\(pid).json")
        let transcript = [
            #"{"type":"user","timestamp":\#(now - 800),"message":{"content":"work"}}"#,
            #"{"type":"user","timestamp":\#(now - 790),"toolUseResult":{"backgroundTaskId":"one"}}"#,
            #"{"type":"system","timestamp":\#(now - 700),"subtype":"turn_duration"}"#
        ].joined(separator: "\n") + "\n"
        let path = "projects/test/worker.jsonl"
        _ = try files.write(transcript, to: path)
        var source = UsageSource.local
        source.includesCodex = false
        source.claudeHome = files.url.path
        let script = try #require(Bundle(for: AppUpdater.self).url(forResource: "CodexBarProbe", withExtension: "py"))
        var previous = KeepAliveTasks()
        var finished = false
        try await UsageCollectorClient().streamLocalActivity(source: source, probeURL: script) { snapshot in
            let row = try #require(snapshot.tasks.first)
            let current = KeepAliveTasks(codex: nil, probe: snapshot.tasks, inactivity: 3600)
            let hold = KeepAliveTaskDelay(after: previous, current: current, whileWaiting: false, source: .probe, terminalIDs: KeepAliveTasks.probeTerminalIDs(snapshot.tasks))
            if !previous.isEmpty {
                #expect(row.state == "completed" && hold != nil)
                finished = true
                return false
            }
            #expect(row.stage == "background-shell" && hold == nil)
            try #require(current.qualifies(whileWaiting: false))
            previous = current
            let notice = "<task-notification><task-id>one</task-id><status>completed</status></task-notification>"
            let receipt = #"{"type":"queue-operation","timestamp":\#(now - 1),"operation":"enqueue","content":"\#(notice)"}"#
            _ = try files.write(transcript + receipt + "\n", to: path)
            return true
        }
        #expect(finished)
    }

    @Test func closedLidFollowsClaudeThenAdditionalAgyThroughTheDelay() async throws {
        let files = try TestDirectory()
        defer { try? files.remove() }
        let prefs = try TestPreferences()
        defer { prefs.remove() }
        let controller = RemoteActivityController(defaults: prefs.defaults)
        defer { controller.stop() }
        var source = UsageSource.local
        source.includesCodex = false
        source.includesGemini = true
        source.claudeHome = files.url.appendingPathComponent("claude").path
        source.geminiHome = files.url.appendingPathComponent("gemini").path
        source.additionalDirectories = [.init(provider: .gemini, path: files.url.appendingPathComponent("other").path)]
        controller.setSources([source])
        controller.setConnectionAllowed(true, localAllowed: true)
        var active = KeepAliveTasks()
        var hold: KeepAliveTaskDelay?
        controller.onLocalProbeUpdate = { tasks in
            let next = KeepAliveTasks(codex: nil, probe: tasks, inactivity: 3600)
            hold = KeepAliveTaskDelay(after: active, current: next, whileWaiting: false, source: .probe, terminalIDs: KeepAliveTasks.probeTerminalIDs(tasks ?? []))
            active = next
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let now = Int(Date().timeIntervalSince1970)
        func writeSession(claude: String, agy: String) throws {
            let session = #"{"pid":\#(pid),"sessionId":"worker","status":"\#(claude)","statusUpdatedAt":\#(now)}"#
            _ = try files.write(session, to: "claude/sessions/\(pid).json")
            let key = String(repeating: "b", count: 64)
            let state = #"{"tasks":{"\#(key)":{"state":"\#(agy)","startedAt":\#(now - 30),"updatedAt":\#(now)}}}"#
            _ = try files.write(state, to: "other/codexbar-usage/live-state.json")
        }
        try writeSession(claude: "busy", agy: "waiting")
        let probe = try #require(Bundle(for: AppUpdater.self).url(forResource: "CodexBarProbe", withExtension: "py"))
        var step = 0
        try await UsageCollectorClient().streamLocalActivity(source: source, probeURL: probe) { snapshot in
            controller.applyProbeSnapshot(sourceID: "local", tasks: snapshot.tasks, isOnline: true, emitLiveNotifications: false)
            let access = SystemConnectionGate.permissions(
                isSleeping: false, lidClosed: true, areDisplaysSleeping: true, hasAwakeExternalDisplay: false,
                hasNetwork: true, followsActiveTasks: active.qualifies(whileWaiting: false) || hold != nil, wasLocalAllowed: controller.canReadLocal
            )
            #expect(!access.refresh)
            #expect(access.local)
            #expect((hold != nil) == (step == 2))
            controller.setConnectionAllowed(access.refresh, localAllowed: access.local)
            defer { step += 1 }
            switch step {
            case 0:
                #expect(active.running.count == 1 && active.waiting.count == 1)
                try writeSession(claude: "idle", agy: "running")
            case 1:
                #expect(active.running.count == 1 && active.waiting.isEmpty)
                try writeSession(claude: "idle", agy: "completed")
            default:
                #expect(active == KeepAliveTasks())
                return false
            }
            return true
        }
        #expect(step == 3)
    }
}
