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

    @Test func closedLidFollowsClaudeThenAdditionalAgyUntilBothFinish() async throws {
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
        controller.onLocalProbeUpdate = { tasks in
            active = KeepAliveTasks(codex: nil, probe: tasks, inactivity: 3600)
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
                hasNetwork: true, followsActiveTasks: active.qualifies(whileWaiting: false), wasLocalAllowed: controller.canReadLocal
            )
            #expect(!access.refresh)
            #expect(access.local == (step < 2))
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
