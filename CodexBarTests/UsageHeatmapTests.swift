import SwiftUI
import Testing

struct UsageHeatmapTests {
    @Test func fullWaveFinishesWithTheQuotaBars() throws {
        let duration = MenuMetrics.contentEntranceDuration
        let timings = UsageHeatmapTransition.tileTimings
        let lastTileEnd = try #require(timings.map { $0.delay + $0.duration }.max())
        #expect(abs(lastTileEnd - duration) < 1e-12)

        for mode in [UsageHeatmapMode.daily, .weekly] {
            let otherMode: UsageHeatmapMode = mode == .daily ? .weekly : .daily
            for source in [nil, otherMode] {
                let transition = UsageHeatmapTransition(to: mode, from: source, interrupting: nil, at: 0)
                #expect(transition.endsAt == duration)
                let finalFrame = transition.frameSampler(at: duration)
                #expect(timings.allSatisfy { finalFrame($0) == .resting(mode) })
            }
        }
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func tileChangesModeWhileHiddenAndRoundsAsItShrinksAndExpands(source: UsageHeatmapMode) {
        let destination: UsageHeatmapMode = source == .daily ? .weekly : .daily
        let transition = UsageHeatmapTransition(to: destination, from: source, interrupting: nil, at: 0)
        let timing = UsageHeatmapTransition.tileTimings[0]
        func frame(at fraction: Double) -> UsageHeatmapTransition.Frame {
            transition.frameSampler(at: timing.delay + timing.duration * fraction)(timing)
        }
        let shrinking = frame(at: 0.3)
        let growing = frame(at: 0.64)
        let circleRadius = UsageHeatmap.Metrics.squareSize / 2
        #expect(frame(at: 0) == .resting(source))
        #expect(shrinking.mode == source && shrinking.scale > 0 && shrinking.scale < 1)
        #expect(shrinking.cornerRadius == circleRadius)
        #expect(frame(at: 0.49).scale == 0 && frame(at: 0.51).scale == 0)
        #expect(growing.mode == destination && growing.scale > 0 && growing.scale < 1)
        #expect(growing.cornerRadius == circleRadius)
        #expect(frame(at: 0.8).scale > 1)
        #expect(frame(at: 1) == .resting(destination))
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func entranceExpandsOnceFromAnEmptyCell(mode: UsageHeatmapMode) {
        let transition = UsageHeatmapTransition(to: mode, from: nil, interrupting: nil, at: 0)
        let timing = UsageHeatmapTransition.tileTimings[0]
        let frames = (0 ... 20).map { step in
            transition.frameSampler(at: timing.duration * (Double(step) / 20))(timing)
        }
        #expect(frames[0].scale == 0)
        #expect(frames[1].mode == mode && frames[1].cornerRadius == UsageHeatmap.Metrics.squareSize / 2)
        #expect(zip(frames.prefix(16), frames.dropFirst()).allSatisfy { $0.scale < $1.scale })
        #expect(frames[16].scale > 1)
        #expect(frames[20] == .resting(mode))
    }

    @Test(arguments: [UsageHeatmapMode.daily, .weekly])
    func interruptedSwitchAndSecondToggleRetraceEachTilesTimeline(source: UsageHeatmapMode) {
        let destination: UsageHeatmapMode = source == .daily ? .weekly : .daily
        let forward = UsageHeatmapTransition(to: destination, from: source, interrupting: nil, at: 0)
        let reverse = UsageHeatmapTransition(to: source, from: destination, interrupting: forward, at: 0.375)
        let resumed = UsageHeatmapTransition(to: destination, from: source, interrupting: reverse, at: 0.5)
        for delta in [0.0, 0.0625, 0.125, 0.25, 0.375] {
            let retraced = reverse.frameSampler(at: 0.375 + delta)
            let returning = forward.frameSampler(at: 0.375 - delta)
            let continued = resumed.frameSampler(at: 0.5 + delta)
            let advancing = forward.frameSampler(at: 0.25 + delta)
            for timing in UsageHeatmapTransition.tileTimings {
                #expect(retraced(timing) == returning(timing))
                #expect(continued(timing) == advancing(timing))
            }
        }
    }

    @Test func interruptedEntranceRewindsBeforeRevealingTheOtherMode() {
        let daily = UsageHeatmapTransition(to: .daily, from: nil, interrupting: nil, at: 0)
        let toWeekly = UsageHeatmapTransition(to: .weekly, from: .daily, interrupting: daily, at: 0.25)
        let weekly = UsageHeatmapTransition(to: .weekly, from: nil, interrupting: nil, at: 0.5)
        for delta in [0.0, 0.125, 0.25] {
            let retraced = toWeekly.frameSampler(at: 0.25 + delta)
            let returning = daily.frameSampler(at: 0.25 - delta)
            let continued = toWeekly.frameSampler(at: 0.5 + delta)
            let entering = weekly.frameSampler(at: 0.5 + delta)
            for timing in UsageHeatmapTransition.tileTimings {
                #expect(retraced(timing) == returning(timing))
                #expect(continued(timing) == entering(timing))
            }
        }
    }

    @Test @MainActor func reusedGridClearsHoverOnRapidReopen() {
        typealias Metrics = UsageHeatmap.Metrics
        let firstDay = day("2026-11-01", tokens: .available(100))
        let target = UsageHeatmapSelection(dateID: firstDay.id, mode: .daily)
        var selection: UsageHeatmapSelection?
        let binding = Binding(get: { selection }, set: { selection = $0 })
        func grid(_ presentation: UInt?) -> some View {
            UsageHeatmapGrid(
                days: [firstDay], weeks: [], mode: .daily, selection: binding,
                peakDailyTokens: 100, peakWeeklyTokens: 100
            )
            .environment(\.mainPanelEntranceAnimationsEnabled, false)
            .environment(\.menuPresentationID, presentation)
        }

        let host = NSHostingView(rootView: grid(1))
        host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
        host.layoutSubtreeIfNeeded()
        selection = target
        host.rootView = grid(1)
        host.layoutSubtreeIfNeeded()
        #expect(selection == target)

        host.rootView = grid(2)
        host.layoutSubtreeIfNeeded()
        #expect(selection == nil)
    }

    @Test @MainActor func reopeningPanelStartsTheSelectedEntranceFromTheBeginning() throws {
        typealias Metrics = UsageHeatmap.Metrics
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        let dates = UsageHeatmapDay.grid(usage: nil, workflow: .empty, showsWorkflow: true, columnCount: Metrics.columnCount, today: today)
        let days = dates.enumerated().map { index, date in
            date.map { day($0.startDate, tokens: .available(index.isMultiple(of: Metrics.rowCount) ? 100 : 0)) }
        }
        let weeks = UsageHeatmapPeriod.weeks(in: days)
        var playback = UsageHeatmapPlayback()
        func grid(_ mode: UsageHeatmapMode, at time: TimeInterval) -> some View {
            UsageHeatmapGrid(
                days: days, weeks: weeks, mode: mode, selection: .constant(nil),
                peakDailyTokens: 100, peakWeeklyTokens: 100
            )
            .tiles(sampling: playback.frameSampler(at: time))
            .environment(\.colorScheme, .light)
        }

        let host = NSHostingView(rootView: grid(.daily, at: 0))
        host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
        func sample(_ mode: UsageHeatmapMode, at time: TimeInterval) throws -> [CGFloat] {
            host.rootView = grid(mode, at: time)
            return try edgeAlphas(in: host)
        }

        let middleRow = Metrics.rowCount / 2
        let left = UsageHeatmapTransition.tileTimings[middleRow]
        let right = UsageHeatmapTransition.tileTimings[(Metrics.columnCount - 1) * Metrics.rowCount + middleRow]
        let midWave = (left.delay + left.duration + right.delay) / 2
        let closeAt = 3 + midWave
        let reopenAt = closeAt + 0.01
        playback.setPresented(true, mode: .daily, animated: true, at: 0)
        _ = try sample(.daily, at: 0)
        let daily = try sample(.daily, at: 2)
        playback.switchMode(from: .daily, to: .weekly, animated: true, at: 3)
        _ = try sample(.weekly, at: 3)
        let switching = try sample(.weekly, at: closeAt)
        playback.setPresented(false, mode: .weekly, animated: true, at: closeAt)
        let closing = try sample(.weekly, at: closeAt)
        playback.setPresented(true, mode: .weekly, animated: true, at: reopenAt)
        let reopened = try sample(.weekly, at: reopenAt)
        let entering = try sample(.weekly, at: reopenAt + midWave)
        playback.setPresented(false, mode: .weekly, animated: true, at: reopenAt + midWave)
        _ = try sample(.weekly, at: reopenAt + midWave)
        let frozen = try sample(.weekly, at: 5)
        playback.setPresented(true, mode: .weekly, animated: true, at: 5)
        let reopenedAgain = try sample(.weekly, at: 5)
        let weekly = try sample(.weekly, at: 7)
        #expect(zip(daily, weekly).allSatisfy { day, week in day > 0 && week > 0 && day != week })
        #expect(switching == [weekly[0], daily[1]])
        #expect(closing == switching)
        #expect(reopened.allSatisfy { $0 == 0 })
        #expect(entering == [weekly[0], 0])
        #expect(frozen == entering)
        #expect(reopenedAgain == reopened)
        playback.setPresented(true, mode: .weekly, animated: false, at: 8)
        #expect(try sample(.weekly, at: 8) == weekly)
        playback.switchMode(from: .weekly, to: .daily, animated: false, at: 8)
        #expect(try sample(.daily, at: 8) == daily)
    }

    @Test @MainActor func settledTileReflectsUsageRefreshWhileOtherTilesAreEntering() throws {
        typealias Metrics = UsageHeatmap.Metrics
        let today = try #require(CodexDateFormat.dayDate(from: "2026-10-24"))
        let dates = UsageHeatmapDay.grid(usage: nil, workflow: .empty, showsWorkflow: true, columnCount: Metrics.columnCount, today: today)
        var playback = UsageHeatmapPlayback()
        playback.setPresented(true, mode: .daily, animated: true, at: 0)
        func grid(tokens: Int, time: TimeInterval, animation: Animation? = nil) -> some View {
            let days = dates.map { $0.map { day($0.startDate, tokens: .available(tokens)) } }
            return UsageHeatmapGrid(
                days: days, weeks: [], mode: .daily, selection: .constant(nil),
                peakDailyTokens: 100, peakWeeklyTokens: 1
            )
            .tiles(sampling: playback.frameSampler(at: time))
            .environment(\.colorScheme, .light)
            .animation(animation, value: days)
        }

        let host = NSHostingView(rootView: grid(tokens: 0, time: 0))
        host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
        _ = try edgeAlphas(in: host)
        let left = UsageHeatmapTransition.tileTimings[Metrics.rowCount / 2]
        let time = left.delay + left.duration
        host.rootView = grid(tokens: 0, time: time)
        let light = try edgeAlphas(in: host)
        host.rootView = grid(tokens: 100, time: time)
        let dark = try edgeAlphas(in: host)
        host.rootView = grid(tokens: 0, time: time, animation: .codexStatus)
        let fading = try edgeAlphas(in: host)
        #expect(light[0] > 0 && dark[0] > light[0])
        // 系统可以立即完成颜色过渡, 但不能提前显示未入场的格子
        #expect(fading[0] > 0)
        #expect(light[1] == 0 && dark[1] == 0 && fading[1] == 0)
        let finalHost = NSHostingView(rootView: grid(tokens: 100, time: MenuMetrics.contentEntranceDuration))
        finalHost.frame = host.frame
        let settled = try edgeAlphas(in: finalHost)
        #expect(settled[0] == settled[1] && settled[0] > light[0])
    }

    @MainActor private func edgeAlphas(in host: NSView) throws -> [CGFloat] {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        let center = UsageHeatmap.Metrics.squareSize / 2
        return try [center, host.bounds.width - center].map { x in
            try #require(bitmap.colorAt(x: Int(x * scale), y: bitmap.pixelsHigh / 2)).alphaComponent
        }
    }

    @Test @MainActor func weeklyBarsUseHeightForVolumeAndKeepTheSameFillColor() throws {
        typealias Metrics = UsageHeatmap.Metrics
        var days = [UsageHeatmapDay?](repeating: nil, count: Metrics.columnCount * Metrics.rowCount)
        days[0] = day("2026-11-01", tokens: .available(10))
        days[Metrics.rowCount] = day("2026-11-08", tokens: .available(70))
        let grid = UsageHeatmapGrid(
            days: days, weeks: UsageHeatmapPeriod.weeks(in: days), mode: .weekly, selection: .constant(nil),
            peakDailyTokens: 70, peakWeeklyTokens: 70
        )
        let host = NSHostingView(rootView: grid.tiles(sampling: nil).environment(\.colorScheme, .light))
        host.frame = CGRect(x: 0, y: 0, width: Metrics.totalWidth, height: Metrics.gridHeight)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        func alpha(column: Int, row: Int) throws -> CGFloat {
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let x = Int((CGFloat(column) * Metrics.squarePitch + Metrics.squareSize / 2) * scale)
            let y = Int((CGFloat(row) * Metrics.squarePitch + Metrics.squareSize / 2) * scale)
            return try #require(bitmap.colorAt(x: x, y: y)).alphaComponent
        }
        let filled = try alpha(column: 1, row: 0)
        #expect(try alpha(column: 0, row: 6) == filled)
        #expect(try alpha(column: 0, row: 5) < filled)
        #expect(try alpha(column: 2, row: 6) == 0)
    }

    @Test func weeklyRangeKeepsFutureDaysOutOfTotalsAcrossYearBoundary() throws {
        let days: [UsageHeatmapDay?] = [
            day("2026-12-27", tokens: .available(10)),
            day("2026-12-28", tokens: .available(20)),
            day("2026-12-29", tokens: .pending), nil, nil, nil, nil
        ]
        let weeks = UsageHeatmapPeriod.weeks(in: days)
        let week = try #require(weeks.first ?? nil)
        #expect(week.day.startDate == "2026-12-27")
        #expect(week.endDate == "2027-01-02")
        #expect(week.day.tokenCount == 30)
        #expect(week.filledRowCount(peakTokens: 30) == 7)
        #expect(week.filledRowCount(peakTokens: 60) == 4)
        #expect(week.filledRowCount(peakTokens: 0) == 0)
    }

    @Test func unavailableOfficialTotalsDoNotDiscardDeviceLogs() throws {
        let days = [day("2026-11-01", tokens: .unavailable), day("2026-11-02", tokens: .available(20))]
        let week = try #require(UsageHeatmapPeriod.weeks(in: days).first ?? nil)
        #expect(week.day.tokenState == .unavailable)
        let recorded = try #require(week.recordedUsage(in: [
            UsageDay(day: "2026-10-31", tokens: 1000),
            UsageDay(day: "2026-11-01", tokens: 30, metrics: UsageMetrics(tokens: 30, turns: 1)),
            UsageDay(day: "2026-11-02", tokens: 40, metrics: UsageMetrics(tokens: 40, turns: 2)),
            UsageDay(day: "2026-11-03", tokens: 3000),
            UsageDay(day: "2026-11-08", tokens: 2000)
        ]))
        #expect(recorded.tokens == 70)
        #expect(recorded.metrics?.turns == 3)
        #expect(recorded.metrics?.interruptions == nil)
    }

    @Test func weeklyMainModelUsesAllModelTotalsInsteadOfDailyWinners() throws {
        let week = try #require(UsageHeatmapPeriod.weeks(in: [day("2026-11-01", tokens: .available(0)), day("2026-11-02", tokens: .available(0))]).first ?? nil)
        let recorded = try #require(week.recordedUsage(in: [
            UsageDay(
                day: "2026-11-01",
                tokens: 190,
                metrics: UsageMetrics(tokens: 190, sessions: 2, interruptions: 0),
                topModel: "first",
                longestTurnMs: 100,
                modelTokens: ["first": 100, "shared": 90]
            ),
            UsageDay(
                day: "2026-11-02",
                tokens: 190,
                metrics: UsageMetrics(tokens: 190, sessions: 3, interruptions: 1),
                topModel: "second",
                longestTurnMs: 80,
                modelTokens: ["second": 100, "shared": 90]
            )
        ]))
        #expect(recorded.topModel == "shared")
        #expect(recorded.modelTokens["shared"] == 180)
        #expect(recorded.metrics?.sessions == 5)
        #expect(recorded.metrics?.interruptions == 1)
        #expect(recorded.longestTurnMs == 100)
    }

    @Test func weeklyUnknownCountersRemainUnknownWhileKnownZerosStayZero() throws {
        let week = try #require(UsageHeatmapPeriod.weeks(in: [day("2026-11-01", tokens: .available(0)), day("2026-11-02", tokens: .available(0))]).first ?? nil)
        let unknown = try #require(week.recordedUsage(in: [
            UsageDay(day: "2026-11-01", tokens: 10, topModel: "only-daily-winner"),
            UsageDay(day: "2026-11-02", tokens: 20, metrics: UsageMetrics(tokens: 20, interruptions: 0))
        ]))
        #expect(unknown.tokens == 30)
        #expect(unknown.metrics == nil)
        #expect(unknown.topModel == nil)
        let zero = try #require(week.recordedUsage(in: [
            UsageDay(day: "2026-11-01", tokens: 0, metrics: UsageMetrics(interruptions: 0))
        ]))
        #expect(zero.metrics?.turns == 0)
        #expect(zero.metrics?.interruptions == 0)
    }

    @Test func overflowingWeeklyCountsDoNotWrapOrCrash() throws {
        let days = [day("2026-11-01", tokens: .available(.max)), day("2026-11-02", tokens: .available(1))]
        let week = try #require(UsageHeatmapPeriod.weeks(in: days).first ?? nil)
        #expect(week.day.tokenState == .unavailable)
        #expect(week.recordedUsage(in: [UsageDay(day: "2026-11-01", tokens: .max), UsageDay(day: "2026-11-02", tokens: 1)]) == nil)
        let metrics = try #require(week.recordedUsage(in: [
            UsageDay(day: "2026-11-01", tokens: 1, metrics: UsageMetrics(turns: .max)),
            UsageDay(day: "2026-11-02", tokens: 1, metrics: UsageMetrics(turns: 1))
        ]))
        #expect(metrics.tokens == 2)
        #expect(metrics.metrics == nil)
    }

    @Test func dailyDetailKeepsItsOriginalMetricsAndModel() {
        let period = UsageHeatmapPeriod(day: day("2026-11-02", tokens: .pending))
        let source = UsageDay(day: "2026-11-02", tokens: 22, metrics: UsageMetrics(tokens: 22, interruptions: nil), topModel: "daily")
        #expect(!period.isWeekly)
        #expect(period.recordedUsage(in: [source]) == source)
        #expect(period.day.tokenState == .pending)
        #expect(period.recordedUsage(in: [])?.tokens == 0)
        #expect(period.recordedUsage(in: [])?.metrics == nil)
    }

    @Test func weekSelectionUsesWholeColumnAndTracksDateAfterGridMoves() throws {
        let days: [UsageHeatmapDay?] = [day("2026-11-01", tokens: .available(1)), day("2026-11-02", tokens: .available(2)), nil, nil, nil, nil, nil]
        let selection = try #require(UsageHeatmapSelection.at(column: 0, row: 0, in: days, mode: .weekly))
        for row in 0 ..< 7 {
            #expect(UsageHeatmapSelection.at(column: 0, row: row, in: days, mode: .weekly) == selection)
        }
        #expect(UsageHeatmapSelection.at(column: 0, row: 6, in: days, mode: .daily) == nil)
        #expect(UsageHeatmapSelection.at(column: 1, row: 0, in: days, mode: .weekly) == nil)
        let moved: [UsageHeatmapDay?] = Array(repeating: nil, count: 7) + days
        #expect(selection.column(in: moved) == 1)
        #expect(selection.period(in: moved, weeks: UsageHeatmapPeriod.weeks(in: moved))?.day.tokenCount == 3)
        #expect(selection.period(in: [], weeks: []) == nil)
    }

    @Test func emptyWeeksAndPendingTotalsStayDistinctFromKnownZero() throws {
        #expect(UsageHeatmapPeriod.weeks(in: []).isEmpty)
        #expect(UsageHeatmapPeriod.weeks(in: Array(repeating: nil, count: 7)) == [nil])
        let pending = try #require(UsageHeatmapPeriod.weeks(in: [day("2026-11-01", tokens: .pending)]).first ?? nil)
        let zero = try #require(UsageHeatmapPeriod.weeks(in: [day("2026-11-01", tokens: .available(0))]).first ?? nil)
        #expect(pending.day.tokenState == .pending)
        #expect(zero.day.tokenState == .available(0))
    }

    private func day(_ key: String, tokens: UsageHeatmapTokenState) -> UsageHeatmapDay {
        UsageHeatmapDay(startDate: key, tokenState: tokens, workflow: .empty(startDate: key))
    }
}
