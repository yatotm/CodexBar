import AppKit
import SwiftUI

enum ControlCenterPalette {
    static let codex = Color(hex: 0x2563EB)
    static let claude = Color(hex: 0xD97757)
    static let gemini = Color(hex: 0x6366F1)

    static let oauth = Color(hex: 0x6366F1)
    static let api = Color(hex: 0x14B8A6)
    static let unknownAuth = Color(hex: 0x94A3B8)

    static let seriesPalette: [Color] = [
        Color(hex: 0x3B82F6),
        Color(hex: 0xE07A5F),
        Color(hex: 0x8B5CF6),
        Color(hex: 0x10B981),
        Color(hex: 0xF59E0B),
        Color(hex: 0xEC4899),
        Color(hex: 0x06B6D4),
        Color(hex: 0x94A3B8)
    ]

    static func seriesColor(at index: Int) -> Color {
        seriesPalette[index % seriesPalette.count]
    }

    static func providerAccent(_ provider: String) -> Color {
        switch provider.lowercased() {
        case "codex": codex
        case "claude": claude
        case "gemini": gemini
        default: .accentColor
        }
    }

    static func authAccent(_ auth: UsageAuthentication) -> Color {
        switch auth {
        case .oauth: oauth
        case .api: api
        case .unknown: unknownAuth
        }
    }

    static func canvasBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x101217) : Color(hex: 0xF4F5F8)
    }

    static func canvasNSColor(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0x10 / 255.0, green: 0x12 / 255.0, blue: 0x17 / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xF4 / 255.0, green: 0xF5 / 255.0, blue: 0xF8 / 255.0, alpha: 1)
    }

    static func borderNSColor(for appearance: NSAppearance, subtle: Bool = false) -> NSColor {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return NSColor(white: 1, alpha: subtle ? 0.055 : 0.075)
        }
        return NSColor(white: 0, alpha: subtle ? 0.045 : 0.065)
    }

    static func cardBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x181B22) : .white
    }

    static func insetBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x13161C) : Color(hex: 0xF7F8FA)
    }

    static func pillTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.048)
    }

    static func pillActiveFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x262B36) : .white
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.065)
    }

    static func subtleBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.045)
    }
}

/// 非响应式实时滚动状态, 避免开始或结束滚动时触发 SwiftUI 视图树重算
@MainActor
final class ControlCenterScrollState {
    var isLiveScrolling = false
}

extension EnvironmentValues {
    @Entry var controlCenterScrollState: ControlCenterScrollState?
}

/// 编辑过程中保持同一个宿主, 避免添加目录或节点更新时丢失输入焦点
struct ControlCenterFormScrollView<Content: View>: View {
    @State private var usesLazyRows: Bool
    private let drawsBackground: Bool
    private let content: () -> Content

    init(rowCount: Int, drawsBackground: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        _usesLazyRows = State(initialValue: rowCount > 12)
        self.drawsBackground = drawsBackground
        self.content = content
    }

    var body: some View {
        if usesLazyRows {
            ScrollView(content: content)
        } else {
            ControlCenterScrollView(drawsBackground: drawsBackground, content: content)
        }
    }
}

/// 固定高度的连续行交给 AppKit 复用, 展开的明细仍由 SwiftUI 按内容定高
struct ControlCenterRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let rowHeight: CGFloat
    var expanded: Set<Item.ID> = []
    @ViewBuilder let row: (Item) -> Row

    private var sections: [Range<Int>] {
        var sections: [Range<Int>] = []
        var start = 0
        for index in items.indices where expanded.contains(items[index].id) {
            if start < index {
                sections.append(start ..< index)
            }
            sections.append(index ..< index + 1)
            start = index + 1
        }
        if start < items.count {
            sections.append(start ..< items.count)
        }
        return sections
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(sections, id: \.lowerBound) { range in
                // 默认展示的 12 项分组和 14 天账本不必创建表格
                if range.count > 14 {
                    ControlCenterTable(count: range.count, rowHeight: rowHeight) { index in
                        AnyView(row(items[range.lowerBound + index]))
                    }
                    .frame(height: CGFloat(range.count) * rowHeight)
                } else {
                    ForEach(items[range], content: row)
                }
            }
        }
    }
}

/// 表格直接使用整页的裁剪区域, 不嵌套第二个滚动视图
private struct ControlCenterTable: NSViewRepresentable {
    let count: Int
    let rowHeight: CGFloat
    let row: (Int) -> AnyView

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTableView {
        let table = NSTableView()
        table.style = .plain
        table.headerView = nil
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.rowHeight = rowHeight
        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        return table
    }

    func updateNSView(_ table: NSTableView, context: Context) {
        context.coordinator.source = self
        table.reloadData()
    }

    final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        var source: ControlCenterTable

        init(_ source: ControlCenterTable) {
            self.source = source
        }

        func numberOfRows(in _: NSTableView) -> Int {
            source.count
        }

        func tableView(_: NSTableView, shouldSelectRow _: Int) -> Bool {
            false
        }

        func tableView(_ table: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("host")
            let content = source.row(row)
            if let host = table.makeView(withIdentifier: id, owner: self) as? ControlCenterResponsiveHostingView {
                host.rootView = content
                return host
            }
            let host = ControlCenterResponsiveHostingView(rootView: content)
            host.sizingOptions = []
            host.identifier = id
            return host
        }
    }
}

/// 原生 AppKit 响应式滚动容器, 绕过 SwiftUI HostingScrollView 禁用 Responsive Scrolling 与逐帧 layout 的开销
struct ControlCenterScrollView<Content: View>: NSViewRepresentable {
    var drawsBackground = true
    var showsVerticalScroller = true
    var tracksContentHeight = false
    var scrollResetKey: AnyHashable?
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> ControlCenterScrollCoordinator {
        ControlCenterScrollCoordinator()
    }

    private func hostedContent(_ coordinator: ControlCenterScrollCoordinator) -> AnyView {
        let document = content().environment(\.controlCenterScrollState, coordinator.scrollState)
        guard tracksContentHeight else { return AnyView(document) }
        // 表格复用行时不能让 Auto Layout 反复求整页的最小尺寸和理想尺寸
        return AnyView(
            document
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak coordinator] height in
                    coordinator?.heightConstraint?.constant = ceil(height)
                }
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        )
    }

    func makeNSView(context: Context) -> ControlCenterResponsiveScrollView {
        let scrollView = ControlCenterResponsiveScrollView(
            drawsOpaqueCanvas: drawsBackground,
            showsVerticalScroller: showsVerticalScroller
        )
        let documentView = ControlCenterFlippedDocumentView()
        let hostingView = ControlCenterResponsiveHostingView(rootView: hostedContent(context.coordinator))
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        if tracksContentHeight {
            hostingView.sizingOptions = []
            let height = hostingView.heightAnchor.constraint(equalToConstant: 1)
            context.coordinator.heightConstraint = height
            height.isActive = true
        }
        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(hostingView)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            hostingView.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: documentView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: documentView.bottomAnchor)
        ])

        context.coordinator.attach(scrollView: scrollView, hostingView: hostingView, initialResetKey: scrollResetKey)
        return scrollView
    }

    func updateNSView(_ scrollView: ControlCenterResponsiveScrollView, context: Context) {
        if scrollView.drawsOpaqueCanvas != drawsBackground {
            scrollView.drawsOpaqueCanvas = drawsBackground
            scrollView.applyCanvasAppearance()
        }
        if scrollView.hasVerticalScroller != showsVerticalScroller {
            scrollView.hasVerticalScroller = showsVerticalScroller
        }
        context.coordinator.updateContent(hostedContent(context.coordinator))
        if context.coordinator.lastResetKey != scrollResetKey {
            context.coordinator.lastResetKey = scrollResetKey
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    static func dismantleNSView(_: ControlCenterResponsiveScrollView, coordinator: ControlCenterScrollCoordinator) {
        coordinator.detach()
    }
}

/// 独立非泛型协调器, 避免 Swift 6 WMO 下泛型嵌套类析构优化触发编译器异常
@MainActor
final class ControlCenterScrollCoordinator {
    weak var heightConstraint: NSLayoutConstraint?
    let scrollState = ControlCenterScrollState()
    private weak var hostingView: ControlCenterResponsiveHostingView?
    var lastResetKey: AnyHashable?
    private var startObserver: (any NSObjectProtocol)?
    private var endObserver: (any NSObjectProtocol)?
    private var cooldownTask: Task<Void, Never>?

    fileprivate func attach(
        scrollView: NSScrollView,
        hostingView: ControlCenterResponsiveHostingView,
        initialResetKey: AnyHashable?
    ) {
        detach()
        self.hostingView = hostingView
        lastResetKey = initialResetKey
        let center = NotificationCenter.default
        startObserver = center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cooldownTask?.cancel()
                self?.scrollState.isLiveScrolling = true
            }
        }
        endObserver = center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.cooldownTask?.cancel()
                self?.cooldownTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(90))
                    guard !Task.isCancelled else { return }
                    self?.scrollState.isLiveScrolling = false
                }
            }
        }
    }

    func updateContent(_ content: AnyView) {
        hostingView?.rootView = content
    }

    func detach() {
        if let startObserver {
            NotificationCenter.default.removeObserver(startObserver)
            self.startObserver = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        cooldownTask?.cancel()
        cooldownTask = nil
        scrollState.isLiveScrolling = false
    }
}

final class ControlCenterResponsiveScrollView: NSScrollView {
    var drawsOpaqueCanvas: Bool

    override static var isCompatibleWithResponsiveScrolling: Bool {
        true
    }

    init(drawsOpaqueCanvas: Bool, showsVerticalScroller: Bool = true) {
        self.drawsOpaqueCanvas = drawsOpaqueCanvas
        super.init(frame: .zero)
        hasVerticalScroller = showsVerticalScroller
        hasHorizontalScroller = false
        autohidesScrollers = true
        borderType = .noBorder
        verticalScrollElasticity = .automatic
        wantsLayer = true
        contentView.wantsLayer = true
        applyCanvasAppearance()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyCanvasAppearance()
    }

    func applyCanvasAppearance() {
        drawsBackground = drawsOpaqueCanvas
        contentView.drawsBackground = drawsOpaqueCanvas
        if drawsOpaqueCanvas {
            let color = ControlCenterPalette.canvasNSColor(for: effectiveAppearance)
            backgroundColor = color
            contentView.backgroundColor = color
        } else {
            backgroundColor = .clear
            contentView.backgroundColor = .clear
        }
    }
}

private final class ControlCenterFlippedDocumentView: NSView {
    override var isFlipped: Bool {
        true
    }

    override static var isCompatibleWithResponsiveScrolling: Bool {
        true
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}

private final class ControlCenterResponsiveHostingView: NSHostingView<AnyView> {
    override static var isCompatibleWithResponsiveScrolling: Bool {
        true
    }

    /// 卡片内容不含嵌套滚动容器, 直接将滚轮事件交给外层 NSScrollView 保持 120Hz 响应式滚动
    override func scrollWheel(with event: NSEvent) {
        if let scrollView = enclosingScrollView {
            scrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// 供分栏宿主使用的非泛型外层 NSHostingView, 兼顾 AppKit Responsive Scrolling 与 Swift 6 Release WMO 稳定编译
final class ControlCenterContainerHostingView: NSHostingView<AnyView> {
    override static var isCompatibleWithResponsiveScrolling: Bool {
        true
    }
}

/// 替代 SwiftUI grouped Form 的原生分组卡片容器, 配合 ControlCenterScrollView 实现 120Hz 表单弹窗滚动
struct ControlCenterFormGroup<Content: View>: View {
    let title: String?
    @ViewBuilder let content: () -> Content

    init(_ title: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .usageCenterCard(cornerRadius: 11)
        }
    }
}

/// 表单单行标签与控件对齐行, 用于替代 grouped Form 自动两栏排版
struct ControlCenterFormRow<Control: View>: View {
    let label: String
    var labelWidth: CGFloat = 152
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .frame(width: labelWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            control()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

/// 表单单行开关控件, 保持与 macOS 设置页一致的右对齐开关风格
struct ControlCenterFormToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }
}

/// 单次 Canvas 绘制的分段比例条, 消除列表行内大量 GeometryReader 与多子图层开销
struct ControlCenterProportionalBar: View {
    struct Segment {
        let fraction: Double
        let color: Color
    }

    let segments: [Segment]
    var trackColor: Color = .primary.opacity(0.065)
    var height: CGFloat = 6
    var segmentGap: CGFloat = 1

    var body: some View {
        Canvas { context, size in
            let fullRect = CGRect(origin: .zero, size: size)
            let radius = size.height / 2
            let trackPath = Path(roundedRect: fullRect, cornerRadius: radius)
            context.fill(trackPath, with: .color(trackColor))

            var x: CGFloat = 0
            context.clip(to: trackPath)
            for segment in segments where segment.fraction > 0 {
                let rawWidth = size.width * CGFloat(min(max(segment.fraction, 0), 1))
                let width = max(rawWidth > 0 ? 2 : 0, min(size.width - x, rawWidth))
                guard width > 0 else { continue }
                let drawWidth = x + width < size.width ? max(1, width - segmentGap) : width
                context.fill(Path(CGRect(x: x, y: 0, width: drawWidth, height: size.height)), with: .color(segment.color))
                x += width
                if x >= size.width {
                    break
                }
            }
        }
        .frame(height: height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 原生毛玻璃侧边栏宿主, 由系统窗口合成器硬件加速而不在滚动层重复模糊
struct ControlCenterVibrancySidebar: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_: NSVisualEffectView, context _: Context) {}
}

struct ControlCenterPillOption<Value: Hashable>: Identifiable {
    let value: Value
    let title: String
    var dotColor: Color?

    var id: Value {
        value
    }
}

struct ControlCenterPillPicker<Value: Hashable>: View {
    let options: [ControlCenterPillOption<Value>]
    @Binding var selection: Value
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 1) {
            ForEach(options) { option in
                pillButton(option)
            }
        }
        .padding(2)
        .background(ControlCenterPalette.pillTrack(colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(ControlCenterPalette.subtleBorder(colorScheme), lineWidth: 0.7)
        }
    }

    private func pillButton(_ option: ControlCenterPillOption<Value>) -> some View {
        let isSelected = selection == option.value
        return Button {
            withAnimation(.easeOut(duration: 0.14)) {
                selection = option.value
            }
        } label: {
            HStack(spacing: 4) {
                if let dot = option.dotColor {
                    Circle()
                        .fill(dot)
                        .frame(width: 5, height: 5)
                        .opacity(isSelected ? 1.0 : 0.65)
                }
                Text(option.title)
                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 21)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(ControlCenterPalette.pillActiveFill(colorScheme))
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.07), radius: 2, y: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ControlCenterStatusBadge: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.12), in: Capsule(style: .continuous))
    }
}

struct ControlCenterSectionHeader<Trailing: View>: View {
    let title: String
    var subtitle: String?
    var symbol: String?
    var tint: Color = .accentColor
    @ViewBuilder var trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        symbol: String? = nil,
        tint: Color = .accentColor,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.tint = tint
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
    }
}

struct ControlCenterBentoMetricCard: View {
    let title: String
    let value: String
    let detail: String
    let symbol: String
    let tint: Color
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            Text(value)
                .font(.system(size: 23, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(ControlCenterPalette.cardBackground(colorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ControlCenterPalette.cardBorder(colorScheme), lineWidth: 0.8)
        }
    }
}

struct ControlCenterIconButton: View {
    let symbol: String
    var helpText = ""
    var isDisabled = false
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 28, height: 28)
                .background(
                    isHovered ? ControlCenterPalette.pillTrack(colorScheme) : .clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

struct ControlCenterCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 13
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                ControlCenterPalette.cardBackground(colorScheme),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(ControlCenterPalette.cardBorder(colorScheme), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
    }
}

struct ControlCenterInsetModifier: ViewModifier {
    var cornerRadius: CGFloat = 10
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(
                ControlCenterPalette.insetBackground(colorScheme),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(ControlCenterPalette.subtleBorder(colorScheme), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func usageCenterCard(cornerRadius: CGFloat = 13) -> some View {
        modifier(ControlCenterCardModifier(cornerRadius: cornerRadius))
    }

    func usageCenterInset(cornerRadius: CGFloat = 10) -> some View {
        modifier(ControlCenterInsetModifier(cornerRadius: cornerRadius))
    }
}
