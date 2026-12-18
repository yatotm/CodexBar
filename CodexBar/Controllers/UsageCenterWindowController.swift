import AppKit
import Combine
import SwiftUI

@MainActor
final class UsageCenterWindowController: HostingWindowController {
    private let viewModel: UsageCenterViewModel
    private var observers = Set<AnyCancellable>()

    init(viewModel: UsageCenterViewModel, screenProvider: @escaping () -> NSScreen?) {
        self.viewModel = viewModel
        super.init(screenProvider: screenProvider)
    }

    override func makeWindow() -> NSWindow {
        let controller = ControlCenterRootViewController(viewModel: viewModel)
        let window = AuxiliaryHostingWindow(contentViewController: controller)
        window.title = "控制中心"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = false
        window.backgroundColor = .windowBackgroundColor
        window.contentMinSize = NSSize(width: 980, height: 660)
        window.setContentSize(NSSize(width: 1160, height: 780))
        // 窗口关闭后仍会被复用, SwiftUI 的 onDisappear 不能代表窗口可见性
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            NotificationCenter.default.publisher(for: name, object: window)
                .sink { [weak self] note in
                    self?.viewModel.setCenterVisible(note.name == NSWindow.didDeminiaturizeNotification)
                }
                .store(in: &observers)
        }
        return window
    }

    override func open() {
        viewModel.setCenterVisible(true)
        super.open()
    }
}

/// 原生 AppKit 分栏宿主, 将毛玻璃侧边栏与不透明内容滚动区隔离在不同图层树与更新域中
@MainActor
private final class ControlCenterRootViewController: NSViewController {
    private let viewModel: UsageCenterViewModel
    private let sheetState = ControlCenterSheetState()
    private let canvasState: ControlCenterCanvasState

    private let sidebarEffectView = NSVisualEffectView()
    private let verticalDivider = NSView()
    private let contentContainer = ControlCenterOpaqueCanvasView()
    private let horizontalDivider = NSView()

    init(viewModel: UsageCenterViewModel) {
        self.viewModel = viewModel
        canvasState = ControlCenterCanvasState(viewModel: viewModel)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func loadView() {
        let root = ControlCenterRootView { [weak self] appearance in
            self?.applyAppearance(appearance)
        }
        root.wantsLayer = true

        sidebarEffectView.material = .sidebar
        sidebarEffectView.blendingMode = .behindWindow
        sidebarEffectView.state = .followsWindowActiveState
        sidebarEffectView.translatesAutoresizingMaskIntoConstraints = false

        let sidebarHost = ControlCenterContainerHostingView(
            rootView: AnyView(
                ControlCenterSidebarView(viewModel: viewModel, sheetState: sheetState)
                    .ignoresSafeArea(.container, edges: .top)
            )
        )
        sidebarHost.translatesAutoresizingMaskIntoConstraints = false
        sidebarEffectView.addSubview(sidebarHost)

        verticalDivider.wantsLayer = true
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false

        contentContainer.translatesAutoresizingMaskIntoConstraints = false

        let headerHost = ControlCenterContainerHostingView(
            rootView: AnyView(
                ControlCenterHeaderView(viewModel: viewModel, canvasState: canvasState, sheetState: sheetState)
                    .ignoresSafeArea(.container, edges: .top)
            )
        )
        headerHost.translatesAutoresizingMaskIntoConstraints = false

        horizontalDivider.wantsLayer = true
        horizontalDivider.translatesAutoresizingMaskIntoConstraints = false

        let detailHost = ControlCenterContainerHostingView(
            rootView: AnyView(
                ControlCenterDetailHostView(
                    viewModel: viewModel,
                    canvasState: canvasState,
                    sheetState: sheetState
                )
            )
        )
        detailHost.translatesAutoresizingMaskIntoConstraints = false

        contentContainer.addSubview(headerHost)
        contentContainer.addSubview(horizontalDivider)
        contentContainer.addSubview(detailHost)

        root.addSubview(sidebarEffectView)
        root.addSubview(verticalDivider)
        root.addSubview(contentContainer)

        NSLayoutConstraint.activate([
            sidebarEffectView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarEffectView.topAnchor.constraint(equalTo: root.topAnchor),
            sidebarEffectView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarEffectView.widthAnchor.constraint(equalToConstant: 234),

            sidebarHost.leadingAnchor.constraint(equalTo: sidebarEffectView.leadingAnchor),
            sidebarHost.trailingAnchor.constraint(equalTo: sidebarEffectView.trailingAnchor),
            sidebarHost.topAnchor.constraint(equalTo: sidebarEffectView.topAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: sidebarEffectView.bottomAnchor),

            verticalDivider.leadingAnchor.constraint(equalTo: sidebarEffectView.trailingAnchor),
            verticalDivider.topAnchor.constraint(equalTo: root.topAnchor),
            verticalDivider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            verticalDivider.widthAnchor.constraint(equalToConstant: 1),

            contentContainer.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: root.topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            headerHost.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            headerHost.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            headerHost.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            headerHost.heightAnchor.constraint(equalToConstant: 56),

            horizontalDivider.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            horizontalDivider.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            horizontalDivider.topAnchor.constraint(equalTo: headerHost.bottomAnchor),
            horizontalDivider.heightAnchor.constraint(equalToConstant: 1),

            detailHost.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            detailHost.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            detailHost.topAnchor.constraint(equalTo: horizontalDivider.bottomAnchor),
            detailHost.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
        ])

        view = root
        applyAppearance(root.effectiveAppearance)
    }

    private func applyAppearance(_ appearance: NSAppearance) {
        contentContainer.updateCanvasColor(for: appearance)
        verticalDivider.layer?.backgroundColor = ControlCenterPalette.borderNSColor(for: appearance, subtle: false).cgColor
        horizontalDivider.layer?.backgroundColor = ControlCenterPalette.borderNSColor(for: appearance, subtle: true).cgColor
    }
}

private final class ControlCenterRootView: NSView {
    private let onAppearanceChange: (NSAppearance) -> Void

    init(onAppearanceChange: @escaping (NSAppearance) -> Void) {
        self.onAppearanceChange = onAppearanceChange
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange(effectiveAppearance)
    }
}

private final class ControlCenterOpaqueCanvasView: NSView {
    override var isOpaque: Bool {
        true
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    func updateCanvasColor(for appearance: NSAppearance) {
        layer?.backgroundColor = ControlCenterPalette.canvasNSColor(for: appearance).cgColor
    }
}
