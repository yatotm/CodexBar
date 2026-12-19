import AppKit
import Combine
import Foundation
import SwiftUI
import Testing

struct ControlCenterPerformanceTests {
    @Test func metadataOnlyPullPreservesStatisticsAndChannelChangesInvalidateThem() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let store = UsageCenterStore(directory: temp.url)
        var node = UsageSource(id: "device", name: "Device", transport: .probe)
        let epoch = UUID().uuidString
        func send(_ update: UsageSource, records: [UsageRecord] = []) async throws {
            try await store.applyHubBatch(
                epoch: epoch, cursor: 1, reset: false, generatedAt: Date().timeIntervalSince1970,
                nodes: [update], nodeStatuses: [:], records: records
            )
        }
        try await send(node, records: [record("a", node: node.id, input: 80)])
        let initial = try await store.dashboard(filter: .init())
        let generation = await store.cacheGeneration
        #expect(initial.totals.tokens == 80)
        node.isOnline = true
        node.lastSeenAt = Date().timeIntervalSince1970
        node.probeVersion = "test"
        node.detectedProviders = ["codex"]
        try await send(node)
        #expect(await store.cacheGeneration == generation)
        #expect(try await store.dashboard(filter: .init()) == initial)
        #expect(try await store.sources().first?.isOnline == true)
        node.name = "Renamed"
        try await send(node)
        #expect(try await store.dashboard(filter: .init(grouping: .machine)).groups.first?.name == node.name)
        node.includesCodex = false
        try await send(node)
        #expect(try await store.dashboard(filter: .init()).totals.tokens == 0)
        #expect(try await store.dailyValues(filter: .init()).isEmpty)
    }

    @Test func menuAndDetailShareCountingRulesAcrossWeeklyBoundariesAndDuplicateIDs() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let store = UsageCenterStore(directory: temp.url)
        let a = UsageSource(id: "one", name: "One", transport: .probe, includesClaude: true)
        let b = UsageSource(id: "two", name: "Two", transport: .probe, includesClaude: true)
        let epoch = UUID().uuidString
        let rows = [
            record("a", node: a.id, input: 50, daysAgo: 6),
            record("b", node: a.id, input: 40, daysAgo: 7),
            record("c", node: a.id, input: 20, daysAgo: 209),
            record("d", node: a.id, input: 30, daysAgo: 210),
            record("e", node: a.id, input: 0, kind: "activity"),
            record("f", node: a.id, input: 0, kind: "duration"),
            record("g", node: a.id, input: 0, kind: "sharedInterrupt")
        ]
        for duplicate in [false, true] {
            var records = rows
            if duplicate {
                records.append(record("a", node: b.id, input: 70, daysAgo: 7))
                records.append(record("b", node: b.id, input: 41, provider: "claude"))
            }
            try await store.applyHubBatch(
                epoch: epoch, cursor: 5, reset: true, generatedAt: Date().timeIntervalSince1970, nodes: [a, b],
                nodeStatuses: [:], records: records
            )
            let menus = try await store.menuDashboards(localOnly: false)
            for scope in UsageMenuScope.allCases {
                let dashboard = try await store.dashboard(filter: .init(provider: scope.rawValue, days: 210, grouping: .machine))
                #expect(menus[scope] == dashboard)
            }
            let all = try #require(menus[.all])
            #expect(all.totals.tokens == (duplicate ? 131 : 110))
            #expect(all.totals.sessions == 1)
            #expect(all.totals.interruptions == 1)
            #expect(all.longestTurnMs == 900)
            #expect(all.activities.count == 1)
            #expect(menus[.codex]?.totals.tokens == (duplicate ? 130 : 110))
            #expect(try await store.dashboard(filter: .init(days: 7, grouping: .machine)).totals.tokens == (duplicate ? 91 : 50))
        }
    }

    @Test func ledgerWeekdayMatchesTheDayKey() throws {
        let row = UsageValueRow(provider: "codex", model: "fixture", auth: "oauth")
        let report = DailyValueReport(days: [.init(day: "2026-12-18", rows: [row])], model: "")
        let day = try #require(report.days.first)
        #expect(day.id == "2026-12-18")
        #expect(day.weekday.hasSuffix("五"))
    }

    @Test func chartSelectionKeepsPinButClearsHoverWhileScrolling() {
        let cursor = UsageChartSelection()
        cursor.toggle("a")
        cursor.hover("b", scrolling: false)
        #expect(cursor.active == "b")
        var resolved = false
        func resolve() -> String {
            resolved = true
            return "c"
        }
        cursor.hover(resolve(), scrolling: true)
        #expect(!resolved)
        #expect(cursor.active == "a")
        cursor.toggle("a")
        #expect(cursor.active == nil)
    }

    @MainActor
    @Test func longLedgerReusesRowsAndPreservesScrollUntilFilterChanges() throws {
        let items = (0 ..< 180).map { UsageGroup(name: String($0), metrics: UsageMetrics()) }
        func page(expanded: Set<String> = [], filter: Int = 0) -> some View {
            ControlCenterScrollView(tracksContentHeight: true, scrollResetKey: filter) {
                ControlCenterRows(items: items, rowHeight: 46, expanded: expanded) { item in
                    Text(item.name).frame(height: expanded.contains(item.id) ? 146 : 46)
                }
            }
        }
        func views<T: NSView>(_ type: T.Type, in parent: NSView) -> [T] {
            if let match = parent as? T {
                return [match]
            }
            return parent.subviews.flatMap { views(type, in: $0) }
        }
        let rect = CGRect(x: 0, y: 0, width: 800, height: 460)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: page())
        host.frame = rect
        host.sizingOptions = []
        window.contentView = host
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
        }
        layout()
        let scroll = try #require(views(ControlCenterResponsiveScrollView.self, in: host).first)
        let document = try #require(scroll.documentView)
        let table = try #require(views(NSTableView.self, in: document).first)
        #expect(table.enclosingScrollView === scroll)
        #expect(table.numberOfRows == items.count)
        #expect(document.frame.height == 8280)
        #expect(table.view(atColumn: 0, row: 179, makeIfNecessary: false) == nil)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 7820))
        scroll.reflectScrolledClipView(scroll.contentView)
        layout()
        #expect(table.view(atColumn: 0, row: 179, makeIfNecessary: false) != nil)
        #expect(table.view(atColumn: 0, row: 0, makeIfNecessary: false) == nil)
        host.rootView = page(expanded: ["175"])
        layout()
        #expect(document.frame.height == 8380)
        #expect(scroll.contentView.bounds.minY == 7820)
        host.rootView = page(filter: 1)
        layout()
        #expect(scroll.contentView.bounds.minY == 0)
        #expect(document.frame.height == 8280)
    }

    @Test func dailyValueIgnoresOnlyGroupingAndReportMapsStableDates() {
        let f = UsageFilter(sourceID: "device", provider: "codex", authentication: "api", days: 7, localOnly: true)
        var g = f
        g.grouping = .project
        #expect(f.dailyValueFilter == g.dailyValueFilter)
        g.provider = "claude"
        #expect(f.dailyValueFilter != g.dailyValueFilter)
        let row = UsageValueRow(provider: "codex", model: "test", auth: "api", dollars: 1 ... 1)
        let report = DailyValueReport(days: ["2026-10-21", "2026-10-20"].map { UsageValueDay(day: $0, rows: [row]) }, model: "")
        #expect(report.indexByDay["2026-10-20"] == 0)
        #expect(report.cumulativeByID["2026-10-21"]?.cumMid == 2)
    }

    @Test func publishedStatusIsImmediatelyVisibleWithoutWaitingForTheNextEvent() throws {
        let suite = "NodeFrames.\(UUID().uuidString)"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = UsageCenterViewModel(refreshDefaults: prefs)
        var snapshots: [[String: UsageSourceStatus]] = []
        let sub = model.nodeUpdates.dropFirst().sink { _, statuses in snapshots.append(statuses) }
        defer { sub.cancel() }
        for revision in 1 ... 2 {
            let nodes = ["a", "b"].map { id in
                HubNodeRemoteDTO(
                    id: id,
                    name: id,
                    enabled: true,
                    enabledProviders: ["codex"],
                    bridgeStatusLine: false,
                    detectedProviders: ["codex"],
                    probeVersion: "test",
                    platform: "test",
                    lastSeenAt: Double(revision),
                    online: true,
                    warnings: ["\(revision)"],
                    quotas: [],
                    geminiPlan: nil,
                    currentCodexAuthentication: nil
                )
            }
            let frame = HubEventsResponse(protocol: 2, liveRevision: Int64(revision), sentAt: Double(revision), geminiAccountKey: nil, nodes: nodes, liveTasks: [:])
            model.applyLiveEventFrame(frame)
            model.applyLiveEventFrame(frame)
            #expect(snapshots.count == revision)
            #expect(snapshots.last?["a"]?.warnings == ["\(revision)"])
            #expect(snapshots.last?["b"]?.warnings == ["\(revision)"])
        }
    }

    @Test func deletionRequiresExplicitHubConfirmation() throws {
        try HubSyncClient.validateDeletion(Data(#"{"ok":true}"#.utf8))
        for response in ["", "{}", "not-json", #"{"ok":false}"#, #"{"ok":1}"#] {
            #expect(throws: UsageCenterError.self) {
                try HubSyncClient.validateDeletion(Data(response.utf8))
            }
        }
    }

    @Test func sourceConfigurationIgnoresOnlyLiveMetadata() {
        var source = UsageSource.local
        source.lastSeenAt = 42
        source.isOnline = true
        source.platformName = "Example"
        source.detectedProviders = ["claude"]
        #expect(source.collectionConfiguration == UsageSource.local.collectionConfiguration)
        source.additionalDirectories = [.init(provider: .codex, path: "~/api", isAPIOnly: true)]
        #expect(source.collectionConfiguration != UsageSource.local.collectionConfiguration)
    }

    @Test func invalidDraftCannotStartAListenerOrOverwriteASavedCredential() async throws {
        let temp = try TestDirectory()
        defer { try? temp.remove() }
        let client = HubSyncClient(directory: temp.url)
        let saved = String(repeating: "x", count: 32)
        try await client.saveSecret(saved, account: "remote-hub", isNodeToken: false)
        await #expect(throws: UsageCenterError.self) {
            try await client.verifyHub(mode: .lanDirect, url: "", token: "", port: 0, currentURL: "")
        }
        await #expect(throws: UsageCenterError.self) {
            try await client.verifyHub(mode: .remoteHub, url: "https://changed.invalid", token: "", port: 0, currentURL: "https://old.invalid")
        }
        #expect(await client.loadSecret(account: "remote-hub", isNodeToken: false) == saved)
    }

    private func record(_ key: String, node: String, input: Int64, daysAgo: Int = 0, provider: String = "codex", kind: String = "usage") -> UsageRecord {
        let date = Date().addingTimeInterval(Double(-daysAgo) * 86400)
        return UsageRecord(
            id: String(repeating: key, count: 64), provider: provider, auth: "oauth", day: String(ISO8601DateFormatter().string(from: date).prefix(10)),
            session: String(repeating: "s", count: 64), model: "test", project: "project", kind: kind, state: kind == "activity" ? "completed" : "",
            observedAt: date.timeIntervalSince1970, input: input, output: 0, cacheRead: 0, cacheWrite: 0, reasoning: 0, turns: 0, tools: 0, permissions: 0,
            compactions: 0, subagents: 0, durationMs: kind == "duration" ? 900 : 0, nodeId: node
        )
    }
}
