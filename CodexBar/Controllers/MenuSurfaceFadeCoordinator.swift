import AppKit

/// 菜单面板淡入淡出的集中控制, 新动画取消旧的完成任务
@MainActor
final class MenuSurfaceFadeCoordinator {
    private let windowProvider: () -> NSWindow?
    private let closeActiveMenuSurface: () -> Void
    private var completionTask: Task<Void, Never>?

    init(
        windowProvider: @escaping () -> NSWindow?,
        closeActiveMenuSurface: @escaping () -> Void
    ) {
        self.windowProvider = windowProvider
        self.closeActiveMenuSurface = closeActiveMenuSurface
    }

    func cancel() {
        completionTask?.cancel()
        completionTask = nil
    }

    func resetAlpha() {
        windowProvider()?.alphaValue = 1
    }

    func fadeIn(duration: TimeInterval, completion: @escaping () -> Void) {
        cancel()
        guard duration > 0, let window = windowProvider() else {
            resetAlpha()
            completion()
            return
        }

        // 首帧就能看清内容, 避免窗口和内容视图的透明度相乘
        window.alphaValue = 0.8
        fade(window, to: 1, duration: duration, timing: .easeOut, completion: completion)
    }

    func fadeOut(duration: TimeInterval, completion: @escaping () -> Void) -> Bool {
        cancel()
        guard let window = windowProvider() else { return false }

        fade(window, to: 0, duration: duration, timing: .easeInEaseOut) { [weak self, weak window] in
            self?.closeActiveMenuSurface()
            window?.alphaValue = 1
            completion()
        }
        return true
    }

    private func fade(
        _ window: NSWindow,
        to alpha: CGFloat,
        duration: TimeInterval,
        timing: CAMediaTimingFunctionName,
        completion: @escaping () -> Void
    ) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: timing)
            window.animator().alphaValue = alpha
        }

        completionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000)))
            guard let self, !Task.isCancelled else { return }
            completionTask = nil
            completion()
        }
    }
}
