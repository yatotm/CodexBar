import Foundation
import SQLite3
import SwiftUI
import Testing

struct ControlCenterAndValuationTests {
    @Test func selectedSSHHistoryFollowsOnlyTheLinkedProbeAndAccount() throws {
        let suite = "HistoryLinks.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = UsageSource(id: "old", name: "旧名称", transport: .ssh, address: "dev")
        var probe = UsageSource(id: "new", name: "新名称", transport: .probe)
        let other = UsageSource(id: "other", name: probe.name, transport: .probe)
        defaults.set(["old"], forKey: "UsageAnalytics.historySources.A")
        let encoded = try #require(String(data: JSONEncoder().encode(old), encoding: .utf8))
        defaults.set(["new": encoded], forKey: "UsageAnalytics.historyLinks.A")
        let history = UsageQuotaHistoryController(defaults: defaults)
        history.setPaused(true)
        history.setSources([probe, other])
        history.setAccount("A", localEnabled: false)
        #expect(history.isSelected(probe) && !history.isSelected(other) && history.selectedSourceCount == 1)
        var changes = 0
        history.onUpdate = { changes += 1 }
        probe.isOnline = true
        probe.lastSeenAt = 100
        history.setSources([probe, other])
        #expect(changes == 0)
        history.setAccount("B", localEnabled: false)
        #expect(history.selectedSourceCount == 0)
        history.setAccount("A", localEnabled: false)
        history.setSelected(probe, enabled: false)
        #expect(defaults.stringArray(forKey: "UsageAnalytics.historySources.A") == [])
        history.setSelected(probe, enabled: true)
        #expect(defaults.stringArray(forKey: "UsageAnalytics.historySources.A") == ["old"])
        history.setSources([old, probe])
        #expect(history.isSelected(old) && !history.isSelected(probe))
    }

    @Test func dailyChartHeaderKeepsItsHeightWhenInspectingADay() {
        let metrics = UsageMetrics(tokens: 987654321, output: 12345678, cacheRead: 456789012, cacheWrite: 98765)
        let day = UsageDay(day: "2026-11-26", tokens: metrics.tokens, metrics: metrics)
        let dayWithoutBreakdown = UsageDay(day: day.day, tokens: 0)
        for width: CGFloat in [660, 820] {
            func height(_ selected: UsageDay?) -> CGFloat {
                NSHostingView(rootView: UsageDailyChartHeader(day: selected, accentColor: .blue).frame(width: width)).fittingSize.height
            }
            let idle = height(nil)
            #expect(idle > 26)
            #expect(height(day) == idle)
            #expect(height(dayWithoutBreakdown) == idle)
        }
    }

    @Test func quotaTilesStayAlignedWithPartialOrAdditionalWindows() {
        let now = Date().timeIntervalSince1970
        let weekly = UsageQuotaObservation.Window(name: "7d", usedPercent: 47, resetsAt: nil)
        let partial = UsageQuotaObservation(provider: "gemini", observedAt: now, windows: [weekly])
        let complete = UsageQuotaObservation(provider: "codex", observedAt: now, windows: [
            weekly, .init(name: "5h", usedPercent: 100, resetsAt: now - 1), .init(name: "30d", usedPercent: 0, resetsAt: now + 3600)
        ])
        let names = UsageQuotaTile.windowNames(for: [partial, complete])
        #expect(names == ["5h", "7d", "30d"])
        for width: CGFloat in [320, 400] {
            func height(_ quota: UsageQuotaObservation, primary: Bool) -> CGFloat {
                let tile = UsageQuotaTile(providerTitle: quota.provider, sourceName: String(repeating: "远程开发机", count: 5), quota: quota, windowNames: names, isPrimary: primary)
                return NSHostingView(rootView: tile.frame(width: width)).fittingSize.height
            }
            let fullHeight = height(complete, primary: true)
            #expect(fullHeight > 60)
            #expect(height(partial, primary: false) == fullHeight)
            #expect(height(partial, primary: true) == fullHeight)
        }
    }

    @Test(arguments: [false, true])
    func localClaudeSnapshotUsesTaskTimeAcrossPolls(inAdditionalDirectory: Bool) async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let home = temp.url
        let session = "timing-test"
        let pid = ProcessInfo.processInfo.processIdentifier
        let now = Int(Date().timeIntervalSince1970)
        let worker = home.appendingPathComponent("sessions/\(pid).json")
        let transcript = home.appendingPathComponent("projects/project/\(session).jsonl")
        for file in [worker, transcript] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let registration: [String: Any] = ["pid": pid, "sessionId": session, "status": "busy", "startedAt": now - 54000, "statusUpdatedAt": now - 1]
        try JSONSerialization.data(withJSONObject: registration).write(to: worker)
        var source = UsageSource.local
        source.claudeHome = inAdditionalDirectory ? home.appendingPathComponent("unused-primary").path : home.path
        if inAdditionalDirectory {
            source.additionalDirectories = [.init(provider: .claude, path: home.path)]
        }
        let client = UsageCollectorClient()
        let probe = try #require(Bundle(for: AppUpdater.self).url(forResource: "CodexBarProbe", withExtension: "py"))
        var reads = 0
        try await client.streamLocalActivity(source: source, probeURL: probe) { snapshot in
            let task = try #require(snapshot.tasks.first)
            func prompt(_ at: Int) -> String {
                #"{"type":"user","sessionId":"timing-test","timestamp":\#(at),"origin":{"kind":"human"},"message":{"content":"work"}}"#
            }
            defer { reads += 1 }
            switch reads {
            case 0:
                #expect(task.lifecycleComplete == false)
                let row = ActivityPresentationModel.taskSnapshot(task, id: UUID())
                let stage = try #require(row.stageTitle)
                #expect(CodexActivityTaskDetails.components(for: row, now: Date(), isWaiting: false) == [stage])
                try (prompt(now - 60) + "\n").write(to: transcript, atomically: false, encoding: .utf8)
            case 1:
                #expect(task.startedAt == Double(now - 60))
                let stop = #"{"type":"system","sessionId":"timing-test","timestamp":\#(now - 30),"subtype":"turn_duration"}"#
                let file = try FileHandle(forWritingTo: transcript)
                defer { try? file.close() }
                try file.seekToEnd()
                try file.write(contentsOf: Data((stop + "\n" + prompt(now - 5) + "\n").utf8))
            default:
                #expect(task.startedAt == Double(now - 5))
                #expect(task.lifecycleComplete == true)
                return false
            }
            return true
        }
        #expect(reads == 3)
    }

    @Test func localAdditionalCodexUsesItsOwnHealthAndPresentation() throws {
        let suite = "AdditionalLive." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let controller = RemoteActivityController(defaults: prefs)
        var primaryUpdates = 0
        controller.onLocalCodexUpdate = { _, _, _, _ in primaryUpdates += 1 }
        let now = Date()
        let task = RemoteActivityTask(
            id: String(repeating: "a", count: 64),
            provider: "codex",
            state: "running",
            project: "extra",
            updatedAt: now.timeIntervalSince1970,
            startedAt: now.timeIntervalSince1970 - 3,
            modelName: "example"
        )
        controller.applyProbeSnapshot(sourceID: "local", tasks: [task], isOnline: true, emitLiveNotifications: true)
        func presentation() -> CodexActivitySnapshot {
            ActivityPresentationModel.merge(
                local: .empty,
                tasks: controller.tasks,
                states: controller.states,
                enabled: [],
                sources: [.local],
                scope: .codex,
                now: now
            )
        }
        #expect(presentation().runningTasks.first?.projectName == "extra")
        controller.invalidateLocalProbe(clearTasks: false)
        #expect(presentation().runningTasks.isEmpty && presentation().unconfirmedTasks.count == 1)
        controller.invalidateLocalProbe(clearTasks: true)
        #expect(!presentation().hasTaskCenterContent && primaryUpdates == 0)
    }

    @Test func localSnapshotLeavesBundledResourcesUntouched() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let resources = Bundle(for: AppUpdater.self)
        for name in ["CodexBarProbe", "UsageCollector"] {
            let src = try #require(resources.url(forResource: name, withExtension: "py"))
            try FileManager.default.copyItem(at: src, to: temp.url.appendingPathComponent(name + ".py"))
        }
        var source = UsageSource.local
        source.claudeHome = temp.url.appendingPathComponent("claude").path
        let probe = temp.url.appendingPathComponent("CodexBarProbe.py")
        try await UsageCollectorClient().streamLocalActivity(source: source, probeURL: probe) { _ in false }
        #expect(!FileManager.default.fileExists(atPath: temp.url.appendingPathComponent("__pycache__").path))
    }

    @Test
    func menuScopeIncludesRespectsEnabledAndProviderToggles() {
        var local = UsageSource.local
        local.includesCodex = true
        local.includesClaude = true
        local.includesGemini = false

        #expect(UsageMenuScope.codex.includes(local))
        #expect(UsageMenuScope.claude.includes(local))
        #expect(!UsageMenuScope.gemini.includes(local))
        #expect(UsageMenuScope.all.includes(local))

        local.isEnabled = false
        #expect(!UsageMenuScope.codex.includes(local))
        #expect(!UsageMenuScope.all.includes(local))
    }

    @Test
    func geminiAndClaudeWeeklyValuationExtrapolation() {
        let now = Date(timeIntervalSince1970: 1780000000)
        let resetAt = now.timeIntervalSince1970 + 86400 * 3
        let stepTs = now.timeIntervalSince1970 - 3600
        let account = String(repeating: "a", count: 64)

        let geminiObs = UsageQuotaObservation(
            provider: "gemini",
            observedAt: now.timeIntervalSince1970 - 120,
            windows: [
                .init(name: "5h", usedPercent: 15, resetsAt: now.timeIntervalSince1970 + 7200),
                .init(name: "7d", usedPercent: 25, resetsAt: resetAt)
            ], accountKey: account
        )
        let geminiRecord = GeminiStepUsageRecord(
            id: "gem-1",
            at: stepTs,
            model: "gemini-4-neon",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 200000)
        )
        let geminiPeriods = GeminiValuationCalculator.computePeriods(
            provider: "gemini",
            evidences: [
                GeminiValuationEvidence(accountKey: account, accountScoped: true, planTier: "Ultra", windows: [], records: [geminiRecord]),
                GeminiValuationEvidence(accountKey: account, accountScoped: true, windows: [], records: [geminiRecord]),
                GeminiValuationEvidence(
                    accountKey: String(repeating: "b", count: 64),
                    accountScoped: true,
                    windows: [],
                    records: [.init(id: "other", at: stepTs, model: geminiRecord.model, tokens: geminiRecord.tokens)]
                )
            ],
            liveWeeklyObservation: geminiObs,
            priceBook: .fallback,
            now: now
        ) { _, _ in Issue.record("Gemini 估值不应读取无账号的通用账本") }
        #expect(geminiPeriods.count == 1)
        let gPeriod = geminiPeriods[0]
        #expect(abs(gPeriod.dollars - 6.0) < 0.001)
        #expect(gPeriod.projectedDollars != nil)
        #expect(abs((gPeriod.projectedDollars ?? 0) - 24.0) < 0.01)
        #expect(gPeriod.planTitle == "Ultra")
        #expect(gPeriod.tokens == geminiRecord.tokens)

        let claudeObs = UsageQuotaObservation(
            provider: "claude",
            observedAt: now.timeIntervalSince1970 - 60,
            windows: [
                .init(name: "7d", usedPercent: 20, resetsAt: resetAt)
            ]
        )
        let claudeRecord = GeminiStepUsageRecord(
            id: "cc-1",
            at: stepTs,
            model: "claude-sonnet-5-5",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 300000)
        )
        let claudePeriods = GeminiValuationCalculator.computePeriods(
            provider: "claude",
            evidences: [GeminiValuationEvidence(windows: [], records: [claudeRecord])],
            liveWeeklyObservation: claudeObs,
            priceBook: .fallback,
            now: now
        ) { _, visit in visit(claudeRecord) }
        #expect(claudePeriods.count == 1)
        let cPeriod = claudePeriods[0]
        #expect(abs(cPeriod.dollars - 5.0) < 0.001)
        #expect(abs((cPeriod.projectedDollars ?? 0) - 25.0) < 0.01)
    }

    @Test func claudeFiveHourQuotaKeepsPeakUntilRolloverOrConfirmedReset() {
        let now = 1800000000.0
        func sample(_ at: Double, _ short: Double, _ week: Double, reset: Double? = 1800003600) -> UsageQuotaObservation {
            .init(provider: "claude", observedAt: now + at, windows: [
                .init(name: "5h", usedPercent: short, resetsAt: reset), .init(name: "7d", usedPercent: week, resetsAt: now + 86400)
            ])
        }
        let peak = sample(-60, 16, 3)
        let stale = sample(-30, 10, 2)
        let zero = sample(-20, 0, 0)
        let advanced = sample(-10, 18, 3)
        let next = sample(-5, 1, 3, reset: now + 17000)
        func select(_ live: [UsageQuotaObservation], _ previous: UsageQuotaObservation?, week: UsageQuotaObservation) -> UsageQuotaObservation? {
            UsageQuotaObservation.claudeFiveHourQuota(observations: live, previous: previous, weekly: week, now: now)
        }
        #expect(select([peak, stale], nil, week: peak) == peak)
        #expect(select([stale], peak, week: peak) == peak)
        #expect(select([advanced, stale], peak, week: peak) == advanced)
        #expect(select([next], peak, week: peak) == next)
        #expect(select([zero], peak, week: peak) == peak)
        #expect(select([zero], peak, week: zero) == zero)
        #expect(select([peak, stale], zero, week: zero) == zero)
        #expect(select([sample(1, 80, 3), sample(-1, 60, 3, reset: nil)], peak, week: peak) == peak)
    }

    @Test func claudeWeeklyMenuRejectsRedrawsWithoutRetimingTheAcceptedReading() throws {
        let now = 1800000000.0
        let reset = now + 86400
        func reading(_ used: Double, _ at: Double, fiveHour: Bool = false) -> UsageQuotaObservation {
            var windows = [UsageQuotaObservation.Window(name: "7d", usedPercent: used, resetsAt: reset)]
            if fiveHour {
                windows.append(.init(name: "5h", usedPercent: 3, resetsAt: now + 3600))
            }
            return .init(provider: "claude", observedAt: at, windows: windows)
        }
        let history = UsageObservedWindow(
            resetsAt: reset, firstAt: now - 86400, firstUsed: 0, lastAt: now - 30, lastUsed: 99,
            maxUsed: 99, decreased: false, observations: [.init(at: now - 86400, used: 0), .init(at: now - 30, used: 99)]
        )
        let stale = reading(74, now - 27)
        let recent = reading(91, now, fiveHour: true)
        let expected = reading(99, now - 30)
        for readings in [[stale], [recent, stale], [stale, recent]] {
            let selected = GeminiValuationCalculator.claudeWeeklyQuota(observations: readings, history: [history], now: now)
            #expect(selected == expected)
        }
        let advanced = reading(100, now - 5)
        let live = try #require(GeminiValuationCalculator.claudeWeeklyQuota(observations: [advanced, recent], history: [history], now: now))
        #expect(live == advanced)
        #expect(GeminiValuationCalculator.claudeWeeklyQuota(observations: [live, stale], history: [], now: now) == advanced)
    }

    @Test func claudeWeeklyMenuHonorsExpiryAndIgnoresUnrelatedReadings() {
        let now = 1800000000.0
        func quota(_ at: Double, _ used: Double, _ reset: Double?, provider: String = "claude") -> UsageQuotaObservation {
            .init(provider: provider, observedAt: at, windows: [.init(name: "7d", usedPercent: used, resetsAt: reset)])
        }
        let old = quota(now - 30, 99, now - 10)
        let current = quota(now - 5, 0, now + 604790)
        let other = quota(now, 100, now + 604790, provider: "gemini")
        let future = quota(now + 15, 89, now + 604790)
        let cache = quota(now - 20, 97, nil)
        let fresh = quota(now, 1, nil)
        func select(_ readings: [UsageQuotaObservation]) -> UsageQuotaObservation? {
            GeminiValuationCalculator.claudeWeeklyQuota(observations: readings, history: [], now: now)
        }
        #expect(select([old, cache, other, future]) == nil)
        #expect(select([old, fresh]) == fresh)
        #expect(select([old, current, fresh, future, other]) == current)
        #expect(select([quota(now - 604800, 99, nil)]) == nil)
    }

    @Test func claudeResetCardFreezesTheOldRowAndStartsNewUsageAtTheBoundary() throws {
        let start = 1800000000.0
        let end = start + 604800
        let cut = start + 10000
        func window(_ values: [(Double, Double)], decreased: Bool) -> UsageObservedWindow {
            let points = values.map { UsageQuotaPoint(at: cut + $0.0, used: $0.1) }
            return .init(
                resetsAt: end,
                firstAt: points[0].at,
                firstUsed: points[0].used,
                lastAt: points.last!.at,
                lastUsed: points.last!.used,
                maxUsed: points.map(\.used).max()!,
                decreased: decreased,
                observations: points
            )
        }
        let confirmed = window([(-900, 50), (-300, 50), (0, 0), (300, 1), (600, 12)], decreased: true)
        let delayed = window([(-800, 50), (30, 50), (90, 0), (330, 2), (610, 12)], decreased: true)
        let stale = window([(-500, 49), (700, 49)], decreased: false)
        func menu(_ windows: [UsageObservedWindow], live: Double) -> Double? {
            let observation = UsageQuotaObservation(provider: "claude", observedAt: cut + 900, windows: [.init(name: "7d", usedPercent: live, resetsAt: end)])
            return GeminiValuationCalculator.claudeWeeklyQuota(observations: [observation], history: windows, now: cut + 1200)?.windows.first?.usedPercent
        }
        #expect(menu([confirmed, delayed, stale], live: 49) == 12)
        #expect(menu([confirmed, delayed, stale], live: 17) == 17)
        let records = [-800, -1, 0, 750, 1000].map { offset in
            GeminiStepUsageRecord(
                id: String(offset),
                at: cut + Double(offset),
                model: "claude-sonnet-5-5",
                tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
            )
        }
        func periods(_ windows: [UsageObservedWindow], now: Double, live: Double? = nil) -> [GeminiValuationPeriod] {
            GeminiValuationCalculator.computePeriods(
                provider: "claude", evidences: [.init(windows: windows, records: records)],
                liveWeeklyObservation: live.map { .init(provider: "claude", observedAt: cut + 900, windows: [.init(name: "7d", usedPercent: $0, resetsAt: end)]) },
                priceBook: .fallback, now: Date(timeIntervalSince1970: now)
            ) { _, _ in }
        }
        let rows = periods([confirmed, delayed, stale], now: cut + 1200, live: 17)
        try #require(rows.count == 2)
        #expect(Set(rows.map(\.id)).count == 2)
        #expect(rows.map(\.start) == Array(repeating: Date(timeIntervalSince1970: start), count: 2))
        #expect(rows.map(\.end) == Array(repeating: Date(timeIntervalSince1970: end), count: 2))
        #expect(rows.map(\.earlyReset) == [false, true])
        #expect(rows.map(\.usedPercent) == [17, 50])
        #expect(rows.map(\.unreliable) == [false, false])
        #expect(rows.map(\.tokens.input) == [3000000, 2000000])
        #expect(rows.map(\.dollars) == [6, 4])
        #expect(rows[0].usageRange.lowerBound == rows[1].usageRange.upperBound)
        #expect(rows[0].usageRange.lowerBound == Date(timeIntervalSince1970: cut))
        #expect(rows[1].projectedDollars == 8)
        #expect(try abs(#require(rows[0].projectedDollars) - 400 / 17.0) < 0.001)
        #expect(periods([confirmed, delayed, stale], now: cut + 1500, live: 49)[1] == rows[1])
        #expect(periods([confirmed, delayed, stale], now: cut + 1500, live: 49)[0].usedPercent == 12)
        #expect(periods([confirmed], now: cut - 1).map(\.unreliable) == [false])

        let twice = window([(-900, 50), (0, 0), (200, 1), (320, 17), (500, 0), (750, 1), (900, 7)], decreased: true)
        let three = periods([twice, twice], now: cut + 1200)
        #expect(menu([twice], live: 17) == 7)
        #expect(three.map(\.usedPercent) == [7, 17, 50])
        #expect(three.map(\.earlyReset) == [false, true, true])
        #expect(Set(three.map(\.id)).count == 3)
        let partial = window([(-9500, 0), (-900, 50), (600, 17)], decreased: true)
        #expect(menu([partial], live: 17) == 50)
        #expect(periods([partial], now: cut + 1200).map(\.unreliable) == [true])
        let rebound = window([(-900, 50), (0, 0), (20, 1), (80, 50)], decreased: true)
        #expect(menu([rebound], live: 1) == 50)
        #expect(periods([rebound], now: cut + 1200).count == 1)
        let zero = window([(-900, 50), (0, 0), (180, 0)], decreased: true)
        #expect(menu([zero], live: 50) == 0)
        #expect(periods([zero], now: cut + 200).map(\.usedPercent) == [0, 50])
        let justCleared = window([(-900, 50), (0, 0)], decreased: true)
        #expect(menu([justCleared], live: 3) == 3)
        #expect(periods([justCleared], now: cut + 900, live: 3).map(\.usedPercent) == [3, 50])
    }

    @Test
    func storeMigratesLegacyV1DatabaseAndAppliesHubBatch() async throws {
        let tempDir = try TestDirectory()
        defer { try? tempDir.remove() }
        let dbURL = tempDir.url.appendingPathComponent("center-v1.sqlite")

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let localPayload = #"{"id":"local","name":"本机 Mac","transport":"local","address":"","#
            + #""isEnabled":true,"includesCodex":true,"includesClaude":true,"codexAuthentication":"oauth","codexHome":"","claudeHome":""}"#
        let remotePayload = #"{"id":"sk_203","name":"sk_203","transport":"ssh","address":"sk_203","#
            + #""isEnabled":true,"includesCodex":true,"includesClaude":true,"codexAuthentication":"oauth","codexHome":"","claudeHome":""}"#
        let legacySQL = """
        CREATE TABLE sources (
            id TEXT PRIMARY KEY, payload TEXT NOT NULL, name TEXT NOT NULL, auth TEXT NOT NULL,
            enabled INTEGER NOT NULL, codex INTEGER NOT NULL, claude INTEGER NOT NULL,
            epoch TEXT NOT NULL DEFAULT '', cursor INTEGER NOT NULL DEFAULT 0,
            collected REAL NOT NULL DEFAULT 0, warnings TEXT NOT NULL DEFAULT '[]', quotas TEXT NOT NULL DEFAULT '[]'
        );
        INSERT INTO sources VALUES ('local', '\(localPayload)', '本机 Mac', 'oauth', 1, 1, 1, '', 0, 0, '[]', '[]');
        INSERT INTO sources VALUES ('sk_203', '\(remotePayload)', 'sk_203', 'oauth', 1, 1, 1, 'e1', 42, 1770000000, '[]', '[]');
        """
        #expect(sqlite3_exec(db, legacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let store = UsageCenterStore(directory: tempDir.url)
        let loaded = try await store.sources()
        #expect(loaded.count == 2)
        #expect(FileManager.default.fileExists(atPath: tempDir.url.appendingPathComponent("center-v1.backup.sqlite").path))

        var probeNode = UsageSource(id: "lan-box", name: "LAN Box", transport: .probe)
        probeNode.includesGemini = true
        probeNode.isOnline = true
        let now = Date().timeIntervalSince1970
        let day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        let recordData = try JSONSerialization.data(withJSONObject: [
            "nodeId": "lan-box",
            "id": String(repeating: "g", count: 64),
            "session": String(repeating: "s", count: 64),
            "provider": "gemini",
            "auth": "oauth",
            "day": day,
            "model": "gemini-4-neon",
            "project": "demo",
            "kind": "usage",
            "state": "",
            "observedAt": now,
            "input": 2000,
            "output": 400,
            "cacheRead": 500,
            "cacheWrite": 100,
            "reasoning": 0,
            "turns": 1,
            "tools": 2,
            "permissions": 0,
            "compactions": 0,
            "subagents": 0,
            "durationMs": 1200
        ])
        let record = try JSONDecoder().decode(UsageRecord.self, from: recordData)
        try await store.applyHubBatch(
            epoch: UUID().uuidString,
            cursor: 1,
            reset: false,
            generatedAt: now,
            nodes: [probeNode],
            nodeStatuses: ["lan-box": UsageSourceStatus(geminiPlan: "Pro")],
            records: [record]
        )

        let allDash = try await store.dashboard(filter: UsageFilter(provider: "gemini", days: 210, localOnly: false))
        #expect(allDash.totals.tokens == 3000)

        let localOnlyDash = try await store.dashboard(filter: UsageFilter(provider: "gemini", days: 210, localOnly: true))
        #expect(localOnlyDash.totals.tokens == 0)

        #expect(allDash.totals.input == 2000)
        #expect(allDash.totals.cacheRead == 500)
        #expect(allDash.totals.cacheWrite == 100)
        #expect(allDash.totals.output == 400)
    }

    @Test func claudeHistoryKeepsOlderCyclesAfterTwentyFiveThousandNewRequests() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let store = UsageCenterStore(directory: temp.url)
        try await store.save(.local)
        var remote = UsageSource(id: "vps", name: "VPS", transport: .probe)
        remote.includesClaude = true
        try await store.save(remote)
        let now = Date().timeIntervalSince1970
        let boundary = now - 3600
        var db: OpaquePointer?
        #expect(sqlite3_open(temp.url.appendingPathComponent("center-v1.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let insert = """
        WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<25001),
        events(source,id,at,auth,n) AS (
            SELECT 'vps',printf('new-%d',i),\(boundary),'oauth',10 FROM seq UNION ALL
            SELECT 'local','old',\(boundary - 1),'oauth',1000000 UNION ALL
            SELECT 'vps','old',\(boundary),'oauth',200 UNION ALL
            SELECT 'vps','api',\(boundary - 1),'api',1000000
        )
        INSERT INTO records(source,id,provider,auth,day,session,model,project,kind,state,observed,
        input,output,cacheRead,cacheWrite,reasoning,turns,tools,permissions,compactions,subagents,durationMs)
        SELECT source,id,'claude',auth,date(at,'unixepoch'),'s','claude-sonnet-5-5','p','usage','',at,
        n,0,0,0,0,0,0,0,0,0,0 FROM events
        """
        try #require(sqlite3_exec(db, insert, nil, nil, nil) == SQLITE_OK)
        let windows = [boundary, boundary + 604800].map { reset in
            let at = min(now, reset - 1)
            return UsageObservedWindow(
                resetsAt: reset,
                firstAt: at,
                firstUsed: 50,
                lastAt: at,
                lastUsed: 50,
                maxUsed: 50,
                decreased: false,
                observations: [.init(at: at, used: 50)]
            )
        }
        let evidence = GeminiValuationEvidence(windows: windows, records: [])
        let periods = try await store.claudeValuationPeriods(evidences: [evidence], weekly: nil, localOnly: false, prices: .fallback)
        #expect(periods.map(\.tokens.input) == [250010, 1000000])
        #expect(periods.last?.projectedDollars == 4)
    }

    @Test func claudeLocalCommandDecodesWithNoRequestRowsAndAnOlderLivePercentage() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let cache = temp.url.appendingPathComponent("ccline")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let now = Date()
        let reset = Int(now.timeIntervalSince1970) + 86400
        let payload: [String: Any] = [
            "cached_at": ISO8601DateFormatter().string(from: now.addingTimeInterval(-60)),
            "seven_day_utilization": 91,
            "seven_day_resets_at": reset
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: cache.appendingPathComponent(".api_usage_cache.json"))
        let script = try #require(Bundle(for: AppUpdater.self).url(forResource: "UsageCollector", withExtension: "py"))
        let pythonCandidates = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map { "\($0)/python3" }
            + ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        let python = try #require(pythonCandidates.first { FileManager.default.isExecutableFile(atPath: $0) })
        let data = try await UsageCommandRunner.run(executable: python, arguments: [
            "-B", script.path, "claude-valuation", "--claude-home", temp.url.path, "--state-dir", temp.url.appendingPathComponent("state").path
        ])
        let evidence = try JSONDecoder().decode(GeminiValuationEvidence.self, from: data)
        #expect(evidence.records.isEmpty)
        #expect(evidence.complete == true)
        let live = UsageQuotaObservation(
            provider: "claude",
            observedAt: now.timeIntervalSince1970,
            windows: [.init(name: "7d", usedPercent: 80, resetsAt: Double(reset))]
        )
        let result = GeminiValuationCalculator.computePeriods(provider: "claude", evidences: [evidence], liveWeeklyObservation: live, now: now) { _, _ in }
        let menu = GeminiValuationCalculator.claudeWeeklyQuota(observations: [live], history: evidence.windows, now: now.timeIntervalSince1970)
        #expect(menu?.windows.first?.usedPercent == 91)
        #expect(menu?.observedAt == evidence.windows.first?.lastAt)
        #expect(result.first?.usedPercent == 91)
        #expect(result.first?.unreliable == false)
    }

    @Test func installCommandPreservesDirectoryArgumentsAcrossShells() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let fakeCurl = temp.url.appendingPathComponent("curl")
        // 以输出 argv 的本地安装器替代下载, 覆盖两层 shell 传参且不联网
        try Data("#!/bin/sh\nprintf '%s\\n' '# codexbar-installer-feature: additional-dirs' 'printf \"%s\\n\" \"$@\"'\n".utf8).write(to: fakeCurl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCurl.path)
        let token = HubCrypto.randomToken(prefix: "cbw_")
        #expect(HubCrypto.deriveSigningKey(rawWriteToken: token).count == 64)
        let hub = "https://hub.example.invalid:65120"
        let directories = [
            UsageDataDirectory(provider: .codex, path: #"~/API 项目/'"$HOME"\\one"#, isAPIOnly: true),
            UsageDataDirectory(provider: .claude, path: #"/mnt/普通目录/A\B;C"#),
            UsageDataDirectory(provider: .gemini, path: "/srv/Gemini 2")
        ]
        var probe = UsageSource(id: "lan_node", name: "Node", transport: .probe)
        for config: [UsageDataDirectory]? in [nil, directories, []] {
            probe.additionalDirectories = config
            let arguments = try probe.additionalDirectoryArguments
            let command = HubCrypto.probeInstallCommand(
                hubURL: hub, nodeID: probe.id, rawWriteToken: token,
                providers: ["codex", "claude", "gemini"], bridgeStatusLine: false, directoryArguments: arguments
            )
            #expect(command.hasPrefix("env CODEXBAR_TOKEN="))
            #expect(command.contains(hub + "/install.sh"))
            #expect(!command.contains("install.sh?token="))
            if let config {
                #expect(arguments.first == "--additional-dirs")
                let data = try Data(#require(arguments.last).utf8)
                #expect(try JSONDecoder().decode([UsageDataDirectory].self, from: data) == config)
            } else {
                #expect(arguments.isEmpty)
            }
            let expected = ["--hub", hub, "--node", probe.id, "--providers", "codex,claude,gemini", "--pure-readonly"] + arguments
            for shell in ["/bin/sh", "/bin/zsh", "/opt/homebrew/bin/fish"] where FileManager.default.isExecutableFile(atPath: shell) {
                let shellArgs = shell.hasSuffix("/fish") ? ["--no-config", "-c"] : ["-c"]
                let output = try await UsageCommandRunner.run(
                    executable: "/usr/bin/env",
                    arguments: ["PATH=\(temp.url.path):/bin:/usr/bin", shell] + shellArgs + [command]
                )
                let captured = try #require(String(data: output, encoding: .utf8))
                #expect(captured.split(separator: "\n").map(String.init) == expected)
            }
        }
    }

    @Test func windowsProbeUsesPowerShellAndPreservesNativePaths() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let store = UsageCenterStore(directory: temp.url)
        var source = UsageSource(id: "win-01", name: "PC", transport: .probe)
        let entries = [UsageDataDirectory(provider: .codex, path: #"D:\工作 数据\$HOME's\Codex"#, isAPIOnly: true)]
        source.additionalDirectories = entries
        #expect(source.validationError != nil)
        source.platformName = "Windows AMD64"
        #expect(source.validationError == nil)
        try await store.save(source)
        #expect(try await store.sources().first?.additionalDirectories == entries)
        let arguments = try source.additionalDirectoryArguments
        let encoded = try Data(#require(arguments.last).utf8).base64EncodedString()
        let command = HubCrypto.probeInstallCommand(
            hubURL: "https://hub.example.invalid/", nodeID: source.id, rawWriteToken: "cbw_fixture",
            providers: ["codex"], bridgeStatusLine: true, directoryArguments: arguments, windows: source.isWindowsProbe
        )
        #expect(command.contains("$token | & $py"))
        #expect(command.contains("--token-stdin --hub $hub --node=win-01 --providers=codex --pure-readonly --additional-dirs-base64 " + encoded))
        #expect(!command.contains("$HOME"))
        #expect(!command.contains("\n"))
        #expect(!command.contains("install.sh"))
        for invalid in [#"D:relative"#, #"\root"#, #"\\server\share"#, "/unix"] {
            source.additionalDirectories = [.init(provider: .codex, path: invalid)]
            #expect(source.validationError != nil)
        }
    }

    @Test func olderHubInstallerOnlyRunsCommandsWithoutDirectoryOptions() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let fakeCurl = temp.url.appendingPathComponent("curl")
        try Data("#!/bin/sh\nprintf '%s\\n' 'echo legacy-install'\n".utf8).write(to: fakeCurl)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCurl.path)
        func install(_ directoryArgs: [String]) async throws -> String {
            let command = HubCrypto.probeInstallCommand(
                hubURL: "https://hub.example.invalid", nodeID: "node", rawWriteToken: "fixture",
                providers: ["codex"], bridgeStatusLine: false, directoryArguments: directoryArgs
            )
            let data = try await UsageCommandRunner.run(executable: "/usr/bin/env", arguments: ["PATH=\(temp.url.path):/bin:/usr/bin", "/bin/sh", "-c", command])
            return try #require(String(data: data, encoding: .utf8))
        }
        #expect(try await install([]) == "legacy-install\n")
        await #expect(throws: UsageCenterError.self) { try await install(["--additional-dirs", "[]"]) }
    }

    @Test func sourceDirectoryConfigurationSurvivesSyncAndLegacyWrites() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let store = UsageCenterStore(directory: temp.url)
        let original = UsageSource(id: "test-node", name: "Node", transport: .probe)
        var configured = original
        configured.additionalDirectories = [.init(provider: .codex, path: "~/subscribed"), .init(provider: .claude, path: "/data/claude")]
        try await store.save(configured)
        let payload = try JSONEncoder().encode(configured)
        let serializedSource = try #require(String(data: payload, encoding: .utf8))
        #expect(!serializedSource.contains("subscribed"))
        try await store.applyHubBatch(
            epoch: UUID().uuidString, cursor: 2, reset: true, generatedAt: Date().timeIntervalSince1970,
            nodes: [original], nodeStatuses: [:], records: []
        )
        try await store.save(original)
        let saved = try #require(try await store.sources().first)
        #expect(saved.additionalDirectories == configured.additionalDirectories)
        try await store.setProbeDirectories([], nodeID: original.id)
        try await store.save(configured, updateDirectories: false)
        let cleared = try #require(try await store.sources().first)
        #expect(cleared.additionalDirectories == [])
        #expect(try cleared.additionalDirectoryArguments == ["--additional-dirs", "[]"])
        #expect(try await store.hubCursor().revision == 2)
        try await store.remove(original)
        try await store.save(original)
        #expect(try await store.sources().first?.additionalDirectories == nil)
    }

    @Test func directoryConfigurationValidatesRoleAndDeduplicatesWithoutResolvingRemoteHome() throws {
        let bare = try JSONDecoder().decode(UsageDataDirectory.self, from: Data(#"{"provider":"codex","path":"~/custom"}"#.utf8))
        #expect(!bare.isAPIOnly)
        var probe = UsageSource(id: "test", name: "Test", transport: .probe)
        probe.additionalDirectories = [bare, .init(provider: .codex, path: "~//./custom/")]
        let data = try Data(#require(try probe.additionalDirectoryArguments.last).utf8)
        #expect(try JSONDecoder().decode([UsageDataDirectory].self, from: data) == [bare])
        probe.additionalDirectories?.append(.init(provider: .codex, path: "~/custom/", isAPIOnly: true))
        #expect(probe.validationError != nil)
        for invalid in [
            UsageDataDirectory(provider: .claude, path: "~/claude", isAPIOnly: true),
            .init(provider: .all, path: "/any"),
            .init(provider: .gemini, path: "relative"),
            .init(provider: .codex, path: "/tmp/new\nline")
        ] {
            probe.additionalDirectories = [invalid]
            #expect(probe.validationError != nil)
        }
    }

    @MainActor
    @Test
    func probeSnapshotOverridesLegacyPausedProviderStateAndDeduplicatesEffortSuffix() throws {
        let suiteName = "ControlCenterProbeStateTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = RemoteActivityController(defaults: defaults)
        var legacySource = UsageSource(id: "ssh-sk203", name: "sk_203", transport: .ssh, address: "sk_203")
        legacySource.includesClaude = true
        controller.setSources([legacySource])
        controller.setConnectionAllowed(false, localAllowed: false)

        var upgradedProbe = legacySource
        upgradedProbe.transport = .probe
        upgradedProbe.isOnline = true
        controller.setSources([upgradedProbe])

        let now = Date().timeIntervalSince1970
        let taskData = try JSONSerialization.data(withJSONObject: [
            "id": String(repeating: "c", count: 64),
            "provider": "claude",
            "state": "running",
            "project": "YJOS",
            "startedAt": now - 120,
            "updatedAt": now,
            "stateChangedAt": now - 120,
            "modelName": "claude-opus-5-5",
            "stage": "background-shell",
            "eventName": "BackgroundShell"
        ])
        let task = try JSONDecoder().decode(RemoteActivityTask.self, from: taskData)
        controller.applyProbeSnapshot(sourceID: "ssh-sk203", tasks: [task], isOnline: true, emitLiveNotifications: false)

        let merged = ActivityPresentationModel.merge(
            local: .empty,
            tasks: controller.tasks,
            states: controller.states,
            enabled: controller.enabledSourceIDs,
            sources: [upgradedProbe],
            scope: .all,
            now: Date(timeIntervalSince1970: now)
        )
        #expect(merged.runningTasks.count == 1)
        #expect(merged.unconfirmedTasks.isEmpty)
        #expect(merged.runningTasks.first?.projectName == "YJOS")
        #expect(merged.runningTasks.first?.stageTitle == "后台 Shell 运行中")

        #expect(
            CodexActivityDisplayFormat.modelMetadata(
                modelName: "gemini-4-carbon-high",
                effort: "high",
                machineName: "sk_203"
            ) == "gemini-4-carbon-high • sk_203"
        )
        #expect(
            CodexActivityDisplayFormat.modelMetadata(
                modelName: "gpt-5.4",
                effort: "xhigh",
                machineName: "本机"
            ) == "gpt-5.4 • xhigh • 本机"
        )
    }

    @Test
    func geminiValuationUsesRequestPromoTimeAlignmentAndDriftCollapse() {
        let promoEnd: Double = 1796083200
        let now = Date(timeIntervalSince1970: promoEnd + 86400)
        let resetAt = promoEnd + 2 * 86400
        let account = String(repeating: "d", count: 64)

        // 0% 漂移窗口与 41 秒后的首个非零窗口 (0.01%) 合并, 不产生幽灵提前重置周期
        let driftZero = UsageObservedWindow(
            resetsAt: resetAt - 41, firstAt: promoEnd - 4 * 86400, firstUsed: 0,
            lastAt: promoEnd - 4 * 86400 + 30, lastUsed: 0, maxUsed: 0, decreased: false,
            observations: [.init(at: promoEnd - 4 * 86400, used: 0), .init(at: promoEnd - 4 * 86400 + 30, used: 0)]
        )
        let activeWin = UsageObservedWindow(
            resetsAt: resetAt, firstAt: promoEnd - 4 * 86400 + 41, firstUsed: 0.01,
            lastAt: promoEnd + 3600, lastUsed: 10, maxUsed: 10, decreased: false,
            observations: [.init(at: promoEnd - 4 * 86400 + 41, used: 0.01), .init(at: promoEnd + 3600, used: 10)]
        )
        let beforePromo = GeminiStepUsageRecord(
            id: "g-before", at: promoEnd - 3600, model: "gemini-4-carbon-high",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )
        let afterPromo = GeminiStepUsageRecord(
            id: "g-after", at: promoEnd + 1800, model: "gemini-4-carbon-high",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )
        // 晚于额度采样的请求进入已用明细, 不进入本次外推的分子
        let afterQuotaObs = GeminiStepUsageRecord(
            id: "g-late", at: promoEnd + 7200, model: "gemini-4-carbon-high",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )
        let gPeriods = GeminiValuationCalculator.computePeriods(
            provider: "gemini",
            evidences: [GeminiValuationEvidence(
                accountKey: account, accountScoped: true, planTier: "Ultra",
                windows: [driftZero, activeWin], records: [beforePromo, afterPromo, afterQuotaObs]
            )],
            liveWeeklyObservation: nil,
            preferredGeminiAccount: account,
            priceBook: .fallback,
            now: now
        ) { _, _ in }
        #expect(gPeriods.count == 1)
        #expect(abs(gPeriods[0].dollars - 10.0) < 0.001)
        #expect(gPeriods[0].tokens.input == 3000000)
        #expect(gPeriods[0].models.first?.dollars == 10)
        #expect(gPeriods[0].valuedThrough?.timeIntervalSince1970 == promoEnd + 3600)
        #expect(gPeriods[0].recordedThrough.timeIntervalSince1970 == afterQuotaObs.at)
        #expect(abs((gPeriods[0].projectedDollars ?? 0) - 60.0) < 0.01)
    }

    @Test
    func geminiPendingLogsFollowKnownResetBoundariesAndRejoinTheForecastOnce() {
        let start: Double = 1800000000
        let reset = start + 86400
        let now = reset + 1800
        let account = String(repeating: "b", count: 64)
        let old = UsageObservedWindow(
            resetsAt: start + 604800, firstAt: start, firstUsed: 0, lastAt: start + 600, lastUsed: 10, maxUsed: 10, decreased: false,
            observations: [.init(at: start, used: 0), .init(at: start + 600, used: 10)]
        )
        let current = UsageObservedWindow(
            resetsAt: reset + 604800, firstAt: reset, firstUsed: 1, lastAt: reset + 600, lastUsed: 10, maxUsed: 10, decreased: false,
            observations: [.init(at: reset, used: 1), .init(at: reset + 600, used: 10)]
        )
        func request(_ time: Double, model: String = "gemini-4-neon") -> GeminiStepUsageRecord {
            .init(id: "\(time)", at: time, model: model, tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0))
        }
        let requests = [request(start + 601), request(reset - 1), request(reset), request(now, model: "gemini-4-hydrogen"), request(now + 1)]
        let evidence = GeminiValuationEvidence(accountKey: account, accountScoped: true, windows: [old, current], records: requests)
        let copied = GeminiValuationEvidence(accountKey: account, accountScoped: true, windows: [], records: [requests[3]])
        let other = GeminiValuationEvidence(accountKey: String(repeating: "a", count: 64), accountScoped: true, windows: [], records: [request(now - 1)])
        func periods(observation: UsageQuotaObservation?) -> [GeminiValuationPeriod] {
            GeminiValuationCalculator.computePeriods(
                evidences: [evidence, copied, other], liveWeeklyObservation: observation,
                preferredGeminiAccount: account, priceBook: .fallback, now: Date(timeIntervalSince1970: now)
            ) { _, _ in Issue.record("不能将未分账号的普通账本算入 Gemini") }
        }
        let initial = periods(observation: nil)
        #expect(initial.count == 2)
        #expect(initial.last?.earlyReset == true && initial.last?.dollars == 6)
        #expect(initial.last?.projectedDollars == nil)
        #expect(initial.first?.dollars == 4.5)
        #expect(initial.first?.tokens.input == 2000000)
        #expect(initial.first?.models.map(\.dollars) == [3, 1.5])
        #expect(initial.first?.projectedDollars == 30)

        let fresh = UsageQuotaObservation(provider: "gemini", observedAt: now, windows: [
            .init(name: "7d", usedPercent: 20, resetsAt: current.resetsAt)
        ], accountKey: account)
        let refreshed = periods(observation: fresh)
        #expect(refreshed.first?.dollars == initial.first?.dollars)
        #expect(refreshed.first?.tokens == initial.first?.tokens)
        #expect(refreshed.first?.projectedDollars == 22.5)
        #expect(refreshed.last == initial.last)

        let expired = GeminiValuationCalculator.computePeriods(
            evidences: [GeminiValuationEvidence(
                accountKey: account,
                accountScoped: true,
                windows: [old],
                records: [request(old.resetsAt - 1), request(old.resetsAt)]
            )],
            liveWeeklyObservation: nil, preferredGeminiAccount: account, priceBook: .fallback,
            now: Date(timeIntervalSince1970: old.resetsAt + 1)
        ) { _, _ in }
        #expect(expired.count == 1 && expired[0].dollars == 3 && expired[0].projectedDollars == nil)
    }

    @Test
    func geminiFutureQuotaPointsCannotAdvanceTheProjectionSample() {
        let now = Date(timeIntervalSince1970: 1800000000)
        let t = now.timeIntervalSince1970
        let reset = t + 86400
        let account = String(repeating: "c", count: 64)
        let window = UsageObservedWindow(
            resetsAt: reset, firstAt: t - 600, firstUsed: 10, lastAt: t + 60, lastUsed: 30, maxUsed: 30, decreased: false,
            observations: [.init(at: t - 600, used: 10), .init(at: t + 60, used: 30)]
        )
        let future = UsageQuotaObservation(
            provider: "gemini",
            observedAt: t + 1,
            windows: [.init(name: "7d", usedPercent: 40, resetsAt: reset)],
            accountKey: account
        )
        let records = [t - 600, t, t + 1].enumerated().map { index, at in
            GeminiStepUsageRecord(id: String(index), at: at, model: "gemini-4-neon", tokens: .init(input: 1000000, cached: 0, cacheWrite: 0, output: 0))
        }
        let periods = GeminiValuationCalculator.computePeriods(
            evidences: [.init(accountKey: account, accountScoped: true, windows: [window], records: records)],
            liveWeeklyObservation: future, preferredGeminiAccount: account, priceBook: .fallback, now: now
        ) { _, _ in }
        #expect(periods.first?.usedPercent == 10 && periods.first?.dollars == 6 && periods.first?.projectedDollars == 30)
        #expect(periods.first?.valuedThrough == Date(timeIntervalSince1970: t - 600))
    }

    @Test func claude56PricesCoverBothCatalogsAndFullContext() throws {
        let bundle = Bundle(for: AppUpdater.self)
        let url = try #require(bundle.url(forResource: "GeminiPrices", withExtension: "json"))
        let bundled = try JSONDecoder().decode(GeminiPriceBook.self, from: Data(contentsOf: url))
        let tokens = GeminiStepTokens(input: 100000, cached: 800000, cacheWrite: 100000, cacheWrite1h: 60000, output: 50000)
        for book in [bundled, .fallback] {
            for (family, factor) in [("opus", 1.0), ("sonnet", 0.5)] {
                for model in ["claude-\(family)-5-6", "global.anthropic.claude-\(family)-5-6-v1:0", "Claude \(family) 5.6", "claude-\(family)-5.6[1m]"] {
                    let rate = try #require(book.knownRate(for: model, provider: "claude"))
                    #expect(rate.id == "claude-\(family)-5.6")
                    for context: Int64 in [1, 200001, 1000000] {
                        let unit = rate.unitRates(at: 1797934800, promptTokens: context)
                        #expect([unit.inRate, unit.crRate, unit.cwRate, unit.cw1hRate, unit.outRate] == [4, 0.2, 5, 8, 20].map { $0 * factor })
                        #expect(abs(unit.dollars(for: tokens) - 2.24 * factor) < 0.000001)
                    }
                }
                #expect(book.knownRate(for: "claude-\(family)-5-7", provider: "claude") == nil)
                #expect(book.knownRate(for: "claude-\(family)-5-60", provider: "claude") == nil)
            }
            #expect(book.knownRate(for: "claude-opus-5-5", provider: "claude")?.id == "claude-opus-5.5")
            #expect(book.knownRate(for: "claude-opus-5", provider: "claude")?.input == 5)
        }
    }

    @Test
    func claudeValuationSupportsCacheWrite1hAndOpus5Pricing() {
        let promoEnd: Double = 1796083200
        let now = Date(timeIntervalSince1970: promoEnd + 86400)
        let resetAt = promoEnd + 2 * 86400
        let claudeWin = UsageObservedWindow(
            resetsAt: resetAt, firstAt: promoEnd - 3600, firstUsed: 0,
            lastAt: promoEnd + 3600, lastUsed: 50, maxUsed: 50, decreased: false,
            observations: [.init(at: promoEnd - 3600, used: 0), .init(at: promoEnd + 3600, used: 50)]
        )
        let opus55 = GeminiStepUsageRecord(
            id: "c-55", at: promoEnd, model: "claude-opus-5-5",
            tokens: GeminiStepTokens(input: 0, cached: 0, cacheWrite: 1000000, cacheWrite1h: 600000, output: 0)
        )
        let opus5 = GeminiStepUsageRecord(
            id: "c-5", at: promoEnd + 10, model: "claude-opus-5",
            tokens: GeminiStepTokens(input: 1000000, cached: 1000000, cacheWrite: 0, output: 1000000)
        )
        let synthetic = GeminiStepUsageRecord(id: "c-syn", at: promoEnd + 20, model: "<synthetic>", tokens: .zero)
        let unknown = GeminiStepUsageRecord(
            id: "c-unk", at: promoEnd + 30, model: "claude-future-9",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )
        let cPeriods = GeminiValuationCalculator.computePeriods(
            provider: "claude",
            evidences: [GeminiValuationEvidence(windows: [claudeWin], records: [])],
            liveWeeklyObservation: nil,
            priceBook: .fallback,
            now: now
        ) { _, visit in
            for item in [opus55, opus5, synthetic, unknown] {
                visit(item)
            }
            visit(.init(id: "c-after-sample", at: claudeWin.lastAt + 1, model: opus5.model, tokens: opus5.tokens))
        }
        #expect(cPeriods.count == 1)
        #expect(cPeriods[0].recordedThrough == cPeriods[0].valuedThrough)
        #expect(abs(cPeriods[0].dollars - 39.3) < 0.001)
        #expect(!cPeriods[0].models.contains { $0.model == "<synthetic>" })
        #expect(cPeriods[0].unknownModels == ["claude-future-9"])
    }

    @Test
    func storeMigratesLegacyRecordsAndPersistsCacheWrite1h() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let dbURL = temp.url.appendingPathComponent("center-v1.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let legacyRecordsSQL = """
        CREATE TABLE records (
            source TEXT NOT NULL, id TEXT NOT NULL, provider TEXT NOT NULL, auth TEXT NOT NULL,
            day TEXT NOT NULL, session TEXT NOT NULL, model TEXT NOT NULL, project TEXT NOT NULL,
            kind TEXT NOT NULL, state TEXT NOT NULL, observed REAL NOT NULL,
            input INTEGER NOT NULL, output INTEGER NOT NULL, cacheRead INTEGER NOT NULL,
            cacheWrite INTEGER NOT NULL, reasoning INTEGER NOT NULL, turns INTEGER NOT NULL,
            tools INTEGER NOT NULL, permissions INTEGER NOT NULL, compactions INTEGER NOT NULL,
            subagents INTEGER NOT NULL, durationMs INTEGER NOT NULL, PRIMARY KEY(source, id));
        """
        #expect(sqlite3_exec(db, legacyRecordsSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let store = UsageCenterStore(directory: temp.url)
        var node = UsageSource(id: "vps", name: "VPS", transport: .probe)
        node.includesClaude = true
        let liveNow = Date()
        let liveTs = liveNow.timeIntervalSince1970
        let liveDay = String(ISO8601DateFormatter().string(from: liveNow).prefix(10))
        let liveWin = UsageObservedWindow(
            resetsAt: liveTs + 3 * 86400, firstAt: liveTs - 3600, firstUsed: 0,
            lastAt: liveTs, lastUsed: 50, maxUsed: 50, decreased: false,
            observations: [.init(at: liveTs - 3600, used: 0), .init(at: liveTs, used: 50)]
        )
        let recData = try JSONSerialization.data(withJSONObject: [
            "nodeId": "vps", "id": String(repeating: "c", count: 64), "session": String(repeating: "s", count: 64),
            "provider": "claude", "auth": "oauth", "day": liveDay, "model": "claude-opus-5-5",
            "project": "demo", "kind": "usage", "state": "", "observedAt": liveTs - 600,
            "input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 1000000, "cacheWrite1h": 1000000,
            "reasoning": 0, "turns": 0, "tools": 0, "permissions": 0, "compactions": 0, "subagents": 0, "durationMs": 0
        ])
        let rec = try JSONDecoder().decode(UsageRecord.self, from: recData)
        try await store.applyHubBatch(
            epoch: UUID().uuidString, cursor: 1, reset: false, generatedAt: liveTs,
            nodes: [node], nodeStatuses: [:], records: [rec]
        )
        let stored = try await store.claudeValuationPeriods(
            evidences: [GeminiValuationEvidence(windows: [liveWin], records: [])],
            weekly: nil, localOnly: false, prices: .fallback, now: liveNow
        )
        #expect(stored.count == 1)
        #expect(abs(stored[0].dollars - 8.0) < 0.001)
    }

    @Test
    func geminiValuationReconcilesRecoveredLegacyProbeAndLiveJitter() {
        let now = Date(timeIntervalSince1970: 1796120000)
        let earlyReset = 1796287670.0
        let currentReset = 1796710993.0
        let account = String(repeating: "e", count: 64)
        // 旧探针在中间波动后已恢复至 32.24% (尾部仅抖动至 32.05%), 客户端应恢复单调曲线并正常外推
        let legacyHubWin = UsageObservedWindow(
            resetsAt: earlyReset, firstAt: earlyReset - 604800 + 60, firstUsed: 0.01,
            lastAt: currentReset - 604800 + 2600, lastUsed: 32.05, maxUsed: 32.24, decreased: true,
            observations: [
                .init(at: earlyReset - 604800 + 60, used: 0.01),
                .init(at: currentReset - 604800 - 10000, used: 30.22),
                .init(at: currentReset - 604800 - 6800, used: 28.50),
                .init(at: currentReset - 604800 - 2300, used: 32.24),
                .init(at: currentReset - 604800 + 2600, used: 32.05)
            ]
        )
        let currentWin = UsageObservedWindow(
            resetsAt: currentReset, firstAt: currentReset - 604800 + 90, firstUsed: 0.08,
            lastAt: now.timeIntervalSince1970 - 120, lastUsed: 11.02, maxUsed: 11.02, decreased: false,
            observations: [.init(at: currentReset - 604800 + 90, used: 0.08), .init(at: now.timeIntervalSince1970 - 120, used: 11.02)]
        )
        // 单来源模式下实时快照出现 1.5% 短期抖动时不应触发回落误判, 并推进对齐上限
        let jitteredLive = UsageQuotaObservation(
            provider: "gemini", observedAt: now.timeIntervalSince1970 - 10,
            windows: [.init(name: "7d", usedPercent: 9.52, resetsAt: currentReset)], accountKey: account
        )
        let prevRecord = GeminiStepUsageRecord(
            id: "gem-prev", at: currentReset - 604800 - 1800, model: "gemini-4-neon",
            tokens: GeminiStepTokens(input: 10000000, cached: 0, cacheWrite: 0, output: 0)
        )
        let sampledRecord = GeminiStepUsageRecord(id: "gem-sampled", at: currentReset - 604800 - 2800, model: prevRecord.model, tokens: prevRecord.tokens)
        let curRecord = GeminiStepUsageRecord(
            id: "gem-cur", at: now.timeIntervalSince1970 - 30, model: "gemini-4-neon",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )
        let periods = GeminiValuationCalculator.computePeriods(
            provider: "gemini",
            evidences: [GeminiValuationEvidence(
                accountKey: account, accountScoped: true, planTier: "Google AI Ultra",
                windows: [legacyHubWin, currentWin], records: [sampledRecord, prevRecord, curRecord]
            )],
            liveWeeklyObservation: jitteredLive, preferredGeminiAccount: account, priceBook: .fallback, now: now
        ) { _, _ in }

        #expect(periods.count == 2)
        #expect(periods[0].unreliable == false && periods[0].usedPercent == 11.02)
        #expect(abs(periods[0].dollars - 3.0) < 0.001)
        #expect(periods[1].unreliable == false && periods[1].earlyReset == true)
        #expect(periods[1].usedPercent == 32.24)
        #expect(periods[1].dollars == 60)
        #expect(abs((periods[1].projectedDollars ?? 0) - (30.0 * 100.0 / 32.24)) < 0.02)
    }

    @Test
    func geminiValuationPreservesGenuineUnrecoveredRollback() {
        let now = Date(timeIntervalSince1970: 1796120000)
        let reset = 1795682870.0
        let account = String(repeating: "f", count: 64)
        let genuineRollback = UsageObservedWindow(
            resetsAt: reset, firstAt: reset - 604800 + 60, firstUsed: 10,
            lastAt: reset - 86400, lastUsed: 45, maxUsed: 80, decreased: true,
            observations: [
                .init(at: reset - 604800 + 60, used: 10),
                .init(at: reset - 3 * 86400, used: 80),
                .init(at: reset - 86400, used: 45)
            ]
        )
        let periods = GeminiValuationCalculator.computePeriods(
            provider: "gemini",
            evidences: [GeminiValuationEvidence(accountKey: account, accountScoped: true, windows: [genuineRollback], records: [])],
            liveWeeklyObservation: nil, preferredGeminiAccount: account, priceBook: .fallback, now: now
        ) { _, _ in }
        #expect(periods.count == 1)
        #expect(periods[0].unreliable == true)
        #expect(periods[0].projectedDollars == nil)
    }

    @Test
    func repeatedZeroWithFixedDeadlineSurvivesUntilUsageHistoryArrives() throws {
        let start = 1797033600.0
        let reset = start + 604800
        let first = UsageObservedWindow(
            resetsAt: reset, firstAt: start, firstUsed: 0, lastAt: start, lastUsed: 0, maxUsed: 0,
            decreased: false, observations: [.init(at: start, used: 0)]
        )
        #expect(first.canAdvanceZero(to: reset + 60, at: start + 60))
        #expect(!first.canAdvanceZero(to: reset, at: start + 60))
        var second = first
        second.observations = [.init(at: start + 60, used: 0)]
        let fixed = try #require(UsageAnalyticsValuation.merge([first, second]).first)
        #expect(!fixed.canAdvanceZero(to: reset + 43200, at: start + 43200))
    }

    @Test
    func settledWindowsCollapsesUnanchoredZeroPlaceholdersAcrossSleepGap() {
        let baseReset = 1795960519.0
        let finishedWeek = UsageObservedWindow(
            resetsAt: baseReset,
            firstAt: baseReset - 604800 + 30, firstUsed: 0,
            lastAt: baseReset - 30000, lastUsed: 43, maxUsed: 43, decreased: false,
            observations: [
                .init(at: baseReset - 604800 + 30, used: 0),
                .init(at: baseReset - 30000, used: 43)
            ]
        )
        let beforeSleepZero = UsageObservedWindow(
            resetsAt: baseReset + 618321,
            firstAt: baseReset + 13521, firstUsed: 0,
            lastAt: baseReset + 13521, lastUsed: 0, maxUsed: 0, decreased: false,
            observations: [.init(at: baseReset + 13521, used: 0)]
        )
        let afterSleepZero = UsageObservedWindow(
            resetsAt: baseReset + 647167,
            firstAt: baseReset + 42367, firstUsed: 0,
            lastAt: baseReset + 42367, lastUsed: 0, maxUsed: 0, decreased: false,
            observations: [.init(at: baseReset + 42367, used: 0)]
        )
        let anchoredStart = baseReset + 59116
        let anchoredActive = UsageObservedWindow(
            resetsAt: anchoredStart + 604800,
            firstAt: anchoredStart + 38, firstUsed: 0,
            lastAt: anchoredStart + 45871, lastUsed: 38, maxUsed: 38, decreased: false,
            observations: [
                .init(at: anchoredStart + 38, used: 0),
                .init(at: anchoredStart + 45871, used: 38)
            ]
        )

        let settled = UsageAnalyticsValuation.settledWindows(
            [finishedWeek, beforeSleepZero, afterSleepZero, anchoredActive]
        )
        #expect(settled.count == 2)
        #expect(settled[0].resetsAt == baseReset && settled[0].maxUsed == 43)
        #expect(settled[1].resetsAt == anchoredStart + 604800 && settled[1].maxUsed == 38)
        #expect(settled[1].firstAt >= anchoredStart - 300)

        var plans = UsagePlanHistory()
        plans.observe(plan: "pro", at: baseReset - 1000, resetsAt: baseReset)
        plans.observe(plan: "pro", at: baseReset + 13521, resetsAt: beforeSleepZero.resetsAt)
        plans.observe(
            plan: "pro", at: baseReset + 42367,
            resetsAt: afterSleepZero.resetsAt, replacingReset: beforeSleepZero.resetsAt
        )
        plans.observe(
            plan: "pro", at: anchoredStart + 38,
            resetsAt: anchoredActive.resetsAt, replacingReset: afterSleepZero.resetsAt
        )
        #expect(plans.observations.count == 2)
        #expect(plans.entries(for: baseReset).last?.reference == .pro20x)
        #expect(plans.entries(for: anchoredActive.resetsAt).last?.reference == .pro20x)
    }

    @Test
    func geminiValuationExcludesSandwichedPhantomFallbackWindow() {
        let now = Date(timeIntervalSince1970: 1796142500)
        let prevReset = 1796287670.0
        let realReset = 1796710993.0
        let phantomReset = 1796724602.0
        let account = String(repeating: "a", count: 64)

        // 远端空闲终端在真实新周期开启后仍重绘固定旧值 32.24%, 不得误删真实新周期
        let prevWin = UsageObservedWindow(
            resetsAt: prevReset,
            firstAt: prevReset - 5 * 86400, firstUsed: 0.03,
            lastAt: realReset - 604800 + 2643, lastUsed: 32.24, maxUsed: 32.24, decreased: false,
            observations: [
                .init(at: prevReset - 5 * 86400, used: 0.03),
                .init(at: realReset - 604800 - 60, used: 32.24),
                .init(at: realReset - 604800 + 2643, used: 32.24)
            ]
        )
        let realWin = UsageObservedWindow(
            resetsAt: realReset,
            firstAt: realReset - 604800 + 97, firstUsed: 0.08,
            lastAt: 1796142200, lastUsed: 35.23, maxUsed: 35.23, decreased: false,
            observations: [
                .init(at: realReset - 604800 + 97, used: 0.08),
                .init(at: 1796139757, used: 27.01),
                .init(at: 1796139818, used: 27.14),
                .init(at: 1796142200, used: 35.23)
            ]
        )
        let phantomWin = UsageObservedWindow(
            resetsAt: phantomReset,
            firstAt: 1796139758, firstUsed: 6.76,
            lastAt: 1796139817, lastUsed: 6.76, maxUsed: 6.76, decreased: false,
            observations: [
                .init(at: 1796139758, used: 6.76),
                .init(at: 1796139817, used: 6.76)
            ]
        )
        let earlyRec = GeminiStepUsageRecord(
            id: "r-early", at: realReset - 604800 + 3600, model: "gemini-4-carbon-high",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )
        let lateRec = GeminiStepUsageRecord(
            id: "r-late", at: phantomReset - 604800 + 3600, model: "gemini-4-carbon-high",
            tokens: GeminiStepTokens(input: 1000000, cached: 0, cacheWrite: 0, output: 0)
        )

        let periods = GeminiValuationCalculator.computePeriods(
            provider: "gemini",
            evidences: [GeminiValuationEvidence(
                accountKey: account, accountScoped: true, planTier: "Google AI Ultra",
                windows: [prevWin, realWin, phantomWin], records: [earlyRec, lateRec]
            )],
            liveWeeklyObservation: nil, preferredGeminiAccount: account, priceBook: .fallback, now: now
        ) { _, _ in }

        #expect(periods.count == 2)
        #expect(periods[0].id == realReset && periods[0].earlyReset == false)
        #expect(periods[0].usedPercent == 35.23)
        #expect(abs(periods[0].dollars - 8.0) < 0.001)
    }
}
