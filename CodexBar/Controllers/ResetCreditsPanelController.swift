import AppKit
import Combine
import SwiftUI

/// 重置次数详情控制器, 复用共享侧边抽屉定位和动画
@MainActor
final class ResetCreditsPanelController {
    private let viewModel: CodexStatusViewModel
    private var subscriptions = Set<AnyCancellable>()
    private var visibleDates: [Date]?
    private let settings: MainPanelSettings

    init(viewModel: CodexStatusViewModel, settings: MainPanelSettings) {
        self.viewModel = viewModel
        self.settings = settings
    }

    private let contentHost = SidePanelContentHost<ResetCreditsPanelView>(
        initialSize: ResetCreditsPanelView.initialPanelSize,
        ignoresMouseEvents: false,
        sizingOptions: [],
        cornerRadius: ResetCreditsPanelView.panelCornerRadius
    )
    private lazy var presenter = SidePanelDrawerPresenter(
        animationKey: Metrics.drawerTransformAnimationKey,
        contentViewProvider: { [weak self] in
            self?.contentHost.contentView
        }
    )

    var isVisible: Bool {
        presenter.isVisible
    }

    func containsScreenPoint(_ screenPoint: NSPoint) -> Bool {
        contentHost.containsScreenPoint(screenPoint)
    }

    func toggle(
        anchor: ScreenFrameProvider,
        relativeTo window: NSWindow,
        contentView: NSView?
    ) {
        guard !isVisible, subscriptions.isEmpty else {
            hide()
            return
        }
        guard let account = viewModel.snapshot?.account else { return }
        let dates = Self.expirationDateUpdates(from: viewModel.$snapshot, for: account)
        dates
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.hide(immediate: true) } receiveValue: { [weak self, weak window, weak contentView] dates in
                guard let self, let window else { return }
                update(dates, anchor: anchor, window: window, contentView: contentView)
            }.store(in: &subscriptions)
        anchor.layoutChanges(in: window)
            .sink { [weak self, weak window, weak contentView] in
                guard let self, let window, let visibleDates else { return }
                update(visibleDates, anchor: anchor, window: window, contentView: contentView)
            }.store(in: &subscriptions)
    }

    /// 账号切换或入口消失时结束本次展示, 额度仍有效但缺少日期时显示空态
    static func expirationDateUpdates(
        from snapshots: some Publisher<CodexQuotaSnapshot?, Never>,
        for account: CodexAccount
    ) -> some Publisher<[Date], Never> {
        let identity = AutoResetIdentity.accountIdentity(for: account)
        return snapshots.prefix { snapshot in
            guard let snapshot, !snapshot.limits.isEmpty, (snapshot.resetCreditsAvailableCount ?? 0) > 0 else { return false }
            return AutoResetIdentity.accountIdentity(for: snapshot.account) == identity
        }
        .map { $0?.resetCreditExpirationDates?.sorted() ?? [] }
        .removeDuplicates()
    }

    func hide(immediate: Bool = false) {
        subscriptions.removeAll()
        visibleDates = nil
        presenter.hide(immediate: immediate || !settings.areEntranceAnimationsEnabled)
    }

    private func update(_ dates: [Date], anchor: ScreenFrameProvider, window: NSWindow, contentView: NSView?) {
        guard window.isVisible else {
            hide(immediate: true)
            return
        }
        let menuFrame = SidePanelSupport.contentScreenFrame(for: contentView, in: window) ?? window.frame
        let alignment = SidePanelSupport.validatedAlignmentScreenFrame(anchor.currentScreenFrame(in: window), menuSurfaceFrame: menuFrame)
        let view = ResetCreditsPanelView(expirationDates: dates, maximumPanelHeight: panelMaximumHeight(menuSurfaceFrame: menuFrame, alignmentScreenFrame: alignment))
        let size = view.panelSize
        let position = SidePanelSupport.anchoredPosition(
            panelSize: size, menuSurfaceFrame: menuFrame,
            visibleFrame: (window.screen ?? NSScreen.main)?.visibleFrame ?? menuFrame,
            screenFrame: nil, alignmentScreenFrame: alignment, preferredSide: .right
        )
        let panel = contentHost.ensurePanel()
        let opening = visibleDates == nil
        let needsContent = visibleDates != dates || panel.frame.size != size
        visibleDates = dates
        if needsContent {
            contentHost.updateContent(view, size: size, resizesPanel: false)
        }
        if opening {
            panel.level = window.level
            presenter.present(panel, at: position, relativeTo: window, animated: settings.areEntranceAnimationsEnabled)
            SidePanelSupport.restoreMenuSurfaceKeyWindow(window)
        } else if panel.frame != position.frame {
            panel.setFrame(position.frame, display: true)
        }
    }

    private func panelMaximumHeight(
        menuSurfaceFrame: CGRect,
        alignmentScreenFrame: CGRect?
    ) -> CGFloat? {
        guard let alignmentScreenFrame else {
            return nil
        }

        let maximumHeight = alignmentScreenFrame.maxY - menuSurfaceFrame.minY
        guard maximumHeight.isFinite, maximumHeight > 0 else {
            return nil
        }
        return maximumHeight
    }

    private enum Metrics {
        static let drawerTransformAnimationKey = "CodexBar.resetCreditsDrawerTransform"
    }
}
