import AppKit
import Combine
import SwiftUI

/// 点击活动卡片后展开的并发任务中心, 复用菜单侧边抽屉定位和动画
@MainActor
final class ActivityCenterPanelController {
    private let settings: MainPanelSettings
    private let activityPresentation: ActivityPresentationModel
    private let presentationState: CodexActivityCenterPresentationState
    private let contentHost = SidePanelContentHost<CodexActivityCenterView>(
        initialSize: CodexActivityCenterView.initialPanelSize,
        ignoresMouseEvents: false,
        sizingOptions: [],
        cornerRadius: CodexActivityCenterView.panelCornerRadius
    )
    private var currentContext: CodexActivityCenterPanelContext?
    private weak var menuSurfaceWindow: NSWindow?
    private weak var menuContentView: NSView?
    private var cancellables = Set<AnyCancellable>()
    private var presentationTask: Task<Void, Never>?
    private var panelUpdateTask: Task<Void, Never>?
    private lazy var presenter = SidePanelDrawerPresenter(
        animationKey: Metrics.drawerTransformAnimationKey,
        contentViewProvider: { [weak self] in
            self?.contentHost.contentView
        }
    )

    init(
        activityPresentation: ActivityPresentationModel,
        presentationState: CodexActivityCenterPresentationState, settings: MainPanelSettings
    ) {
        self.settings = settings
        self.activityPresentation = activityPresentation
        self.presentationState = presentationState
    }

    var isVisible: Bool {
        presenter.isVisible
    }

    func containsScreenPoint(_ screenPoint: NSPoint) -> Bool {
        contentHost.containsScreenPoint(screenPoint)
    }

    func toggle(
        context: CodexActivityCenterPanelContext,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        if isVisible || presentationTask != nil {
            hide()
            return
        }

        schedulePresentation(
            context: context,
            relativeTo: menuSurfaceWindow,
            contentView: contentView
        )
    }

    func hide(immediate: Bool = false) {
        cancelScheduledPresentation()
        cancelScheduledPanelUpdate()
        cancellables.removeAll()
        currentContext = nil
        menuSurfaceWindow = nil
        menuContentView = nil
        // 热力图 hover 等高频路径会盲调 hide; 已隐藏时跳过 @Published 写入, 避免整个菜单重算
        if presentationState.isPresented || presenter.isVisible {
            presentationState.isPresented = false
        } else if !immediate {
            return
        }
        presenter.hide(immediate: immediate || !settings.areEntranceAnimationsEnabled)
    }

    private func schedulePresentation(
        context: CodexActivityCenterPanelContext,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        presentationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            contentView?.layoutSubtreeIfNeeded()
            if let menuSurfaceWindow,
               context.anchorProvider.currentScreenFrame(
                   in: menuSurfaceWindow,
                   allowingCachedFrame: false
               ) == nil {
                await Task.yield()
            }

            guard !Task.isCancelled else {
                return
            }
            presentationTask = nil
            show(
                context: context,
                relativeTo: menuSurfaceWindow,
                contentView: contentView
            )
        }
    }

    private func cancelScheduledPresentation() {
        presentationTask?.cancel()
        presentationTask = nil
    }

    private func show(
        context: CodexActivityCenterPanelContext,
        relativeTo menuSurfaceWindow: NSWindow?,
        contentView: NSView?
    ) {
        cancelScheduledPanelUpdate()
        activityPresentation.$snapshot
            .map { snapshot -> CGSize? in
                guard snapshot.hasTaskCenterContent else { return nil }
                return CodexActivityCenterView.panelSize(maximumHeight: .greatestFiniteMagnitude, snapshot: snapshot)
            }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] size in self?.schedulePanelUpdate(hasContent: size != nil) }
            .store(in: &cancellables)
        let snapshot = activityPresentation.snapshot
        guard snapshot.hasTaskCenterContent,
              let menuSurfaceWindow else {
            hide(immediate: true)
            return
        }

        let panel = contentHost.ensurePanel()
        currentContext = context
        self.menuSurfaceWindow = menuSurfaceWindow
        menuContentView = contentView
        guard let layout = panelLayout(
            context: context,
            menuSurfaceWindow: menuSurfaceWindow,
            contentView: contentView,
            snapshot: snapshot
        ) else {
            hide(immediate: true)
            return
        }

        updateContent(panelSize: layout.size)
        panel.level = menuSurfaceWindow.level
        presentationState.isPresented = true
        defer {
            SidePanelSupport.restoreMenuSurfaceKeyWindow(menuSurfaceWindow)
        }
        presenter.present(panel, at: layout.position, relativeTo: menuSurfaceWindow, animated: settings.areEntranceAnimationsEnabled)
        context.anchorProvider.layoutChanges(in: menuSurfaceWindow)
            .sink { [weak self] in
                guard let self, activityPresentation.snapshot.hasTaskCenterContent else { return }
                if !updateVisibleLayout(for: activityPresentation.snapshot) {
                    schedulePanelUpdate(hasContent: true)
                }
            }.store(in: &cancellables)
    }

    private func panelLayout(
        context: CodexActivityCenterPanelContext,
        menuSurfaceWindow: NSWindow,
        contentView: NSView?,
        snapshot: CodexActivitySnapshot
    ) -> (size: CGSize, position: SidePanelPosition)? {
        let menuSurfaceFrame = SidePanelSupport.contentScreenFrame(
            for: contentView,
            in: menuSurfaceWindow
        ) ?? menuSurfaceWindow.frame
        let screen = menuSurfaceWindow.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? menuSurfaceFrame
        guard let alignmentScreenFrame = SidePanelSupport.validatedAlignmentScreenFrame(
            context.anchorProvider.currentScreenFrame(
                in: menuSurfaceWindow,
                allowingCachedFrame: false
            ),
            menuSurfaceFrame: menuSurfaceFrame
        ) else { return nil }
        let screenMaximumHeight = visibleFrame.height - SidePanelSupport.Metrics.screenPadding * 2
        let menuMaximumHeight = max(1, alignmentScreenFrame.maxY - menuSurfaceFrame.minY)
        let panelSize = CodexActivityCenterView.panelSize(
            maximumHeight: min(screenMaximumHeight, menuMaximumHeight),
            snapshot: snapshot
        )
        let position = SidePanelSupport.anchoredPosition(
            panelSize: panelSize,
            menuSurfaceFrame: menuSurfaceFrame,
            visibleFrame: visibleFrame,
            screenFrame: screen?.frame,
            alignmentScreenFrame: alignmentScreenFrame,
            preferredSide: context.preferredSide
        )

        return (panelSize, position)
    }

    @discardableResult
    private func updateVisibleLayout(for snapshot: CodexActivitySnapshot) -> Bool {
        guard let panel = contentHost.panel, panel.isVisible, let currentContext, let menuSurfaceWindow,
              let layout = panelLayout(
                  context: currentContext,
                  menuSurfaceWindow: menuSurfaceWindow,
                  contentView: menuContentView,
                  snapshot: snapshot
              ) else { return false }
        if panel.frame != layout.position.frame {
            panel.setFrame(layout.position.frame, display: true)
        }
        return true
    }

    private func schedulePanelUpdate(hasContent: Bool) {
        cancelScheduledPanelUpdate()
        panelUpdateTask = Task { @MainActor [weak self] in
            if hasContent {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .seconds(Metrics.contentUpdateDuration))
            }

            guard let self, !Task.isCancelled else {
                return
            }
            let snapshot = activityPresentation.snapshot
            guard snapshot.hasTaskCenterContent == hasContent else {
                return
            }

            panelUpdateTask = nil
            if !hasContent || !updateVisibleLayout(for: snapshot) {
                hide()
            }
        }
    }

    private func cancelScheduledPanelUpdate() {
        panelUpdateTask?.cancel()
        panelUpdateTask = nil
    }

    private func updateContent(panelSize: CGSize) {
        contentHost.updateContent(
            CodexActivityCenterView(
                activityPresentation: activityPresentation,
                presentationState: presentationState
            ),
            size: panelSize
        )
    }

    private enum Metrics {
        static let drawerTransformAnimationKey = "CodexBar.activityCenterDrawerTransform"
        static let contentUpdateDuration: TimeInterval = 0.20
    }
}
