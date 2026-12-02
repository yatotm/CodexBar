import Foundation

@MainActor
final class LocalGeminiQuotaPolling {
    private struct Target: Equatable {
        let home: String
        let cache: String?
        var account: String?
    }

    private let fetch: (UsageSource) async throws -> UsageQuotaObservation
    private var target: Target?
    private var lastAttempt: Target?
    private var verifiedTarget: Target?
    private var nextAttempt: ContinuousClock.Instant?
    private var task: Task<Void, Never>?

    init(fetch: @escaping (UsageSource) async throws -> UsageQuotaObservation = {
        try await LocalGeminiQuotaProbe.fetch(source: $0, account: nil)
    }) {
        self.fetch = fetch
    }

    func suspend() {
        target = nil
        task?.cancel()
    }

    @discardableResult
    func update(
        source: UsageSource?, account: String?, now: ContinuousClock.Instant = .now,
        receive: @escaping (UsageQuotaObservation, String) async -> Void,
        failed: @escaping () -> Void
    ) -> Task<Void, Never>? {
        guard let source, source.id == "local", source.transport == .local, source.isEnabled, source.includesGemini else {
            suspend()
            return nil
        }
        let next = Target(home: source.geminiHome, cache: source.collectorCacheDirectory, account: account)
        if target != next {
            if verifiedTarget == next {
                // 本次主动查询确认的身份随后也出现在本地快照中, 无须再查一次
                lastAttempt = next
            } else {
                task?.cancel()
            }
            target = next
        }
        guard task == nil else { return nil }
        if lastAttempt == next, let nextAttempt, now < nextAttempt {
            return nil
        }
        lastAttempt = next
        verifiedTarget = nil
        nextAttempt = now.advanced(by: .seconds(900))
        task = Task { [weak self] in
            guard let self else { return }
            // 即使取消, 也等旧子进程退出再开放下一次查询
            defer { task = nil }
            do {
                try Task.checkCancellation()
                let observation = try await fetch(source)
                try Task.checkCancellation()
                guard target == next, observation.provider == "gemini", observation.isValid, !observation.windows.isEmpty,
                      let account = observation.accountKey, account.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                    failed()
                    return
                }
                var confirmed = next
                confirmed.account = account
                verifiedTarget = confirmed
                await receive(observation, account)
            } catch {
                if !Task.isCancelled, target == next {
                    failed()
                }
            }
        }
        return task
    }
}
