import Foundation
import Testing

@MainActor
struct LocalGeminiQuotaPollingTests {
    private let accountA = String(repeating: "a", count: 64)
    private let accountB = String(repeating: "b", count: 64)
    private var local: UsageSource {
        UsageSource(id: "local", name: "本机 Mac", transport: .local, includesGemini: true)
    }

    private func observation(for account: String) -> UsageQuotaObservation {
        UsageQuotaObservation(
            provider: "gemini",
            observedAt: 100,
            windows: [.init(name: "7d", usedPercent: 25, resetsAt: 300)],
            accountKey: account
        )
    }

    @Test func toggleDefaultsOffAndPersistsIndependentlyOfOrdinaryRefresh() throws {
        let preferences = try TestPreferences()
        defer { preferences.remove() }
        preferences.defaults.set(false, forKey: "UsageCenter.automaticRefresh")
        let first = UsageCenterViewModel(refreshDefaults: preferences.defaults)
        #expect(!first.localGeminiQuotaProbeEnabled && !first.automaticRefresh)
        first.localGeminiQuotaProbeEnabled = true
        #expect(!first.automaticRefresh)
        let second = UsageCenterViewModel(refreshDefaults: preferences.defaults)
        #expect(second.localGeminiQuotaProbeEnabled && !second.automaticRefresh)
        second.localGeminiQuotaProbeEnabled = false
        #expect(!UsageCenterViewModel(refreshDefaults: preferences.defaults).localGeminiQuotaProbeEnabled)
    }

    @Test func initialProbeNeedsNoPassiveRecordAndIgnoresRemoteNodes() async throws {
        let result = observation(for: accountA)
        var starts = 0
        var saved: [String] = []
        let polling = LocalGeminiQuotaPolling { _ in
            starts += 1
            return result
        }
        let start = ContinuousClock.now
        func tick(_ source: UsageSource?, _ account: String?, _ offset: Int) -> Task<Void, Never>? {
            polling.update(source: source, account: account, now: start.advanced(by: .seconds(offset))) { _, account in
                saved.append(account)
            } failed: {
                Issue.record("有效样本未保存")
            }
        }

        var disabled = local
        disabled.isEnabled = false
        var noGemini = local
        noGemini.includesGemini = false
        for invalid in [
            nil,
            disabled,
            noGemini,
            UsageSource(id: "remote", transport: .probe, includesGemini: true),
            UsageSource(id: "local", transport: .ssh, includesGemini: true)
        ] {
            #expect(tick(invalid, nil, 0) == nil)
        }
        let first = try #require(tick(local, nil, 0))
        await first.value
        #expect(starts == 1)
        #expect(saved == [accountA])
        #expect(tick(local, accountA, 5) == nil)

        polling.suspend()
        #expect(tick(local, accountA, 899) == nil)
        try await (#require(tick(local, accountA, 900))).value
        polling.suspend()
        try await (#require(tick(local, accountA, 10000))).value
        #expect(tick(local, accountA, 10001) == nil)
        #expect(starts == 3)
    }

    @Test func accountChangesAndSleepDiscardLateRepliesWithoutOverlappingProcesses() async throws {
        let gate = QuotaFetchGate()
        var next = observation(for: accountA)
        var saved: [String] = []
        var failures = 0
        let polling = LocalGeminiQuotaPolling { _ in
            let captured = next
            await gate.enter()
            return captured
        }
        let now = ContinuousClock.now
        func tick(_ account: String, at seconds: Int) -> Task<Void, Never>? {
            polling.update(source: local, account: account, now: now.advanced(by: .seconds(seconds))) { _, account in
                saved.append(account)
            } failed: { failures += 1 }
        }
        let old = try #require(tick(accountA, at: 0))
        await gate.waitUntilEntered()
        next = observation(for: accountB)
        #expect(tick(accountB, at: 1) == nil)
        gate.release()
        await old.value
        #expect(saved.isEmpty)

        let interrupted = try #require(tick(accountB, at: 2))
        await gate.waitUntilEntered()
        polling.suspend()
        #expect(tick(accountB, at: 3600) == nil)
        gate.release()
        await interrupted.value
        #expect(saved.isEmpty)
        let resumed = try #require(tick(accountB, at: 3601))
        await gate.waitUntilEntered()
        #expect(tick(accountB, at: 7000) == nil)
        gate.release()
        await resumed.value
        #expect(saved == [accountB] && failures == 0)
    }

    @Test func failureKeepsTheNormalCadence() async throws {
        var failures = 0
        let polling = LocalGeminiQuotaPolling { _ in throw UsageCenterError(message: "测试错误") }
        let start = ContinuousClock.now
        func tick(_ offset: Int) -> Task<Void, Never>? {
            polling.update(source: local, account: accountA, now: start.advanced(by: .seconds(offset))) { _, _ in
                Issue.record("失败查询不应提供额度")
            } failed: { failures += 1 }
        }
        try await (#require(tick(0))).value
        #expect(tick(30) == nil)
        try await (#require(tick(900))).value
        #expect(failures == 2)
    }
}

@MainActor
private final class QuotaFetchGate {
    private var fetch: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func enter() async {
        await withCheckedContinuation { continuation in
            fetch = continuation
            waiter?.resume()
            waiter = nil
        }
    }

    func waitUntilEntered() async {
        if fetch == nil {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    func release() {
        fetch?.resume()
        fetch = nil
    }
}
