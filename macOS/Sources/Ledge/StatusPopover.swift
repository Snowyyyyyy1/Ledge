import AppKit
import QuartzCore
import SwiftUI

// 状态栏图标左键弹出的面板。右键仍是原来那份 NSMenu。
//
// **为什么不直接换掉菜单。** 菜单的子菜单天然可键盘导航、可 VoiceOver 朗读,
// 那是四个窗口动作唯一不靠鼠标的入口(AppDelegate.menuNeedsUpdate 的注释)。
// 面板把日常操作摆平到一层、一眼看完,同时支持 ↑/↓/Return/Esc/⌘E/⌘,/⌘Q 键盘操作;
// 菜单留作完整而可达的后路——两边读同一个 `stowedEntries()`、调同一组 coordinator 入口。
//
// **为什么是 nonactivatingPanel。** 打开它不能把 Ledge 顶到前台:展开态的看守用
// "目标 App 是否在前台"判断要不要收起,而前台 App 一变,`toggleFrontmostApp` 读到的
// 也就不再是用户正在用的那个。面板可以成为 key(Esc、Tab、↑/↓ 能用),但 App 不激活。
//
// **不缓存。** 每次打开都按那一刻重读:session 随时增删,窗口编号也会在 AX 重发现后变。
// 点了任何动作就收起面板——与菜单点完即关同一个节奏,也就不必在开着的时候追状态。

struct StatusPopoverModel {
    struct Row: Identifiable {
        let id: UUID
        let title: String
        let subtitle: String?
        let icon: NSImage?
        let isExpanded: Bool
        let actions: NSMenu?
        let edge: SnapEdge
        let isPinned: Bool
        let bundleID: String
    }

    /// "Ledge 0.1.23" 或 "Ledge 0.1.23 — 等待辅助功能授权",与菜单状态行同一句
    let stateLine: String
    let pendingUpdateTitle: String?
    let rows: [Row]
    /// 前台 App 的名字;nil = 没有可切换的前台 App(Ledge 自己在前台、或本实例不接管)
    let frontmostName: String?
    let frontmostEnabled: Bool
    let isAccessibilityReady: Bool
    let hasManagedApps: Bool
    /// 前台应用信息,用于「收纳当前窗口」快捷入口
    let frontmostApp: (bundleID: String, name: String, icon: NSImage?)?
    let stowHotkeyDisplay: String?
}

struct StatusPopoverActions {
    let toggleRow: (UUID) -> Void
    let showRowActions: (NSMenu, NSView?) -> Void
    let restoreAll: () -> Void
    let toggleFrontmost: () -> Void
    let installUpdate: () -> Void
    let openSettings: () -> Void
    let quit: () -> Void
    let onStowFrontmost: (() -> Void)?
    let onOpenAppsSettings: () -> Void
    let onOpenAccessibilityGuide: () -> Void
}

private enum PopoverNavItem: Hashable {
    case accessibility
    case update
    case stowed(UUID)
    case restoreAll
    case emptyAddApp
    case stowFrontmost
    case toggleFrontmost
    case settings
    case quit
}

@MainActor
private final class PopoverNavigationState: ObservableObject {
    @Published var selected: PopoverNavItem?
    var items: [PopoverNavItem] = []
    var onActivate: ((PopoverNavItem) -> Void)?

    /// 方向键导航零动画:100+/day 高频交互不该加过渡延迟
    func move(delta: Int) {
        guard !items.isEmpty else { return }
        guard let current = selected, let idx = items.firstIndex(of: current) else {
            selected = delta >= 0 ? items.first : items.last
            return
        }
        let next = (idx + delta + items.count) % items.count
        selected = items[next]
    }

    func activateCurrent() -> Bool {
        guard let selected else { return false }
        onActivate?(selected)
        return true
    }
}

private final class StatusPanel: NSPanel {
    var onCancel: (@MainActor () -> Void)?
    var onArrowMove: (@MainActor (Int) -> Void)?
    var onConfirm: (@MainActor () -> Bool)?

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 126: // Up arrow
            onArrowMove?(-1)
        case 125: // Down arrow
            onArrowMove?(1)
        case 36, 76: // Return / keypad Enter (only consume when arrow selection is active)
            if onConfirm?() != true { super.keyDown(with: event) }
        case 53: // Escape
            onCancel?()
        default:
            super.keyDown(with: event)
        }
    }
}

@MainActor
final class StatusPopoverController: NSObject, NSWindowDelegate {
    private var panel: StatusPanel?
    private var outsideClickMonitor: Any?
    /// 行上的「更多」子菜单弹出期间,菜单追踪会让面板失去 key——那一刻不能把面板连同
    /// 正在弹菜单的那一行一起拆掉
    private var suppressResignClose = false
    private var lastClosedAt = Date.distantPast

    var isShown: Bool { panel?.isVisible == true }

    /// 面板开着时再点状态栏图标:那一下点击先让面板失去 key 而关闭,随后才轮到按钮的
    /// action。不认这个窗口期的话,"再点一下关掉"会变成"关掉又立刻开回来"
    var closedJustNow: Bool { Date().timeIntervalSince(lastClosedAt) < 0.3 }

    func show(model: StatusPopoverModel, actions: StatusPopoverActions, below button: NSStatusBarButton) {
        close()
        let navState = PopoverNavigationState()
        let wrapped = StatusPopoverActions(
            toggleRow: { [weak self] id in self?.close(); actions.toggleRow(id) },
            // 子菜单要从行上弹出,先弹再关:关掉面板后那一行的视图就不在了
            showRowActions: { [weak self] menu, view in
                self?.suppressResignClose = true
                actions.showRowActions(menu, view)
                self?.suppressResignClose = false
                self?.close()
            },
            restoreAll: { [weak self] in self?.close(); actions.restoreAll() },
            toggleFrontmost: { [weak self] in self?.close(); actions.toggleFrontmost() },
            installUpdate: { [weak self] in self?.close(); actions.installUpdate() },
            openSettings: { [weak self] in self?.close(); actions.openSettings() },
            quit: { [weak self] in self?.close(); actions.quit() },
            onStowFrontmost: actions.onStowFrontmost.map { fn in
                { [weak self] in self?.close(); fn() }
            },
            onOpenAppsSettings: { [weak self] in
                self?.close()
                actions.onOpenAppsSettings()
            },
            onOpenAccessibilityGuide: { [weak self] in
                self?.close()
                actions.onOpenAccessibilityGuide()
            }
        )
        // 材质与圆角画在 SwiftUI 里、hosting view 直接当 contentView:`.fixedSize()`
        // 让 SwiftUI 报出内容的真实尺寸,量之前先布一次局。
        let hosting = NSHostingView(
            rootView: StatusPopoverView(model: model, actions: wrapped, navState: navState).fixedSize()
        )
        hosting.wantsLayer = true
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)

        let panel = StatusPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = hosting
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.close() }
        panel.onArrowMove = { delta in navState.move(delta: delta) }
        panel.onConfirm = { navState.activateCurrent() }

        let anchorRect = button.window.map { $0.convertToScreen(button.convert(button.bounds, to: nil)) }
        let panelOrigin = origin(for: size, below: button)
        panel.setFrameOrigin(panelOrigin)
        self.panel = panel

        // 入场动效:从贴近状态栏按钮的顶边锚点轻缩放 0.96→1.0 + 4pt 微位移 + 淡入(160ms);
        // 减弱动态效果时直接呈现,不做位移、缩放或渐隐延迟。
        let reduceMotion = MotionPolicy.reduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.makeKeyAndOrderFront(nil)
        // 成为 key 时 AppKit 会把第一个可聚焦按钮设成焦点,开着键盘导航就每次都画蓝色焦点环。
        // 菜单栏面板应像控制中心那样打开时无焦点,按 Tab 或 ↑/↓ 才进入
        panel.makeFirstResponder(nil)

        if let layer = hosting.layer, !reduceMotion {
            // NSHostingView 的图层在 macOS 上通常是 flipped(y=0 在顶边);按实际方向取顶边锚点
            let ay: CGFloat = layer.isGeometryFlipped ? 0 : size.height
            let ax: CGFloat = anchorRect.map {
                min(max($0.midX - panelOrigin.x, 12), size.width - 12)
            } ?? size.width
            let nudgeY: CGFloat = layer.isGeometryFlipped ? -4 : 4

            var start = CATransform3DIdentity
            start = CATransform3DTranslate(start, ax, ay + nudgeY, 0)
            start = CATransform3DScale(start, 0.96, 0.96, 1)
            start = CATransform3DTranslate(start, -ax, -ay, 0)
            layer.transform = start

            let timing = MotionPolicy.uiEaseOut
            let scaleAnim = CABasicAnimation(keyPath: "transform")
            scaleAnim.fromValue = NSValue(caTransform3D: start)
            scaleAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            scaleAnim.duration = 0.16
            scaleAnim.timingFunction = timing
            layer.transform = CATransform3DIdentity
            layer.add(scaleAnim, forKey: "popoverEnter")

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = timing
                panel.animator().alphaValue = 1
            }
        }

        // 点面板外任何地方都收起:别的 App 的点击走全局监视;行子菜单打开期间跳过关闭
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.suppressResignClose else { return }
                self.close()
            }
        }
    }

    func close() {
        if panel != nil { lastClosedAt = Date() }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !suppressResignClose else { return }
        close()
    }

    /// 贴着状态栏按钮下沿,与按钮右对齐;放不下时同时夹紧 x 和 y 进可见区
    private func origin(for size: NSSize, below button: NSStatusBarButton) -> NSPoint {
        guard let window = button.window else { return .zero }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? anchor
        let x = min(max(anchor.maxX - size.width, visible.minX + 8), visible.maxX - size.width - 8)
        let y = min(max(anchor.minY - size.height - 6, visible.minY + 8), visible.maxY - size.height - 8)
        return NSPoint(x: x, y: y)
    }
}

// MARK: - 内容

private struct StatusPopoverView: View {
    let model: StatusPopoverModel
    let actions: StatusPopoverActions
    @ObservedObject var navState: PopoverNavigationState

    @Environment(\.accessibilityReduceTransparency) private var envReduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    private var reduceTransparency: Bool {
        envReduceTransparency || MotionPolicy.reduceTransparency
    }

    private var canStowFrontmost: Bool {
        model.isAccessibilityReady && actions.onStowFrontmost != nil && model.frontmostApp != nil
    }

    /// 已有顶部琥珀色权限提示条时,抬头只保留「Ledge 版本号」,避免相邻两行重复报权限缺失
    private var headerStateLine: String {
        guard !model.isAccessibilityReady, let range = model.stateLine.range(of: " — ") else {
            return model.stateLine
        }
        return String(model.stateLine[..<range.lowerBound])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)

            if !model.isAccessibilityReady {
                accessibilityBanner
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
            }

            if let update = model.pendingUpdateTitle {
                Button(action: actions.installUpdate) {
                    Label { Text(verbatim: update) } icon: { Image(systemName: "arrow.down.circle.fill") }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(RowButtonStyle(
                    isKeyboardSelected: navState.selected == .update,
                    onHoverStart: { navState.selected = nil }
                ))
                .padding(.horizontal, 6)
            }

            if model.rows.isEmpty {
                emptySection
            } else {
                stowedListSection
                Button(action: actions.restoreAll) {
                    HStack {
                        Text("全部放回")
                        Spacer()
                        Text(verbatim: "\(model.rows.count)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(RowButtonStyle(
                    isKeyboardSelected: navState.selected == .restoreAll,
                    onHoverStart: { navState.selected = nil }
                ))
                .padding(.horizontal, 6)
                .padding(.top, 2)
            }

            Divider().padding(.vertical, 6)

            VStack(spacing: 2) {
                if let app = model.frontmostApp, let onStow = actions.onStowFrontmost {
                    Button(action: onStow) {
                        HStack(spacing: 6) {
                            if let icon = app.icon {
                                Image(nsImage: icon)
                                    .resizable()
                                    .frame(width: 15, height: 15)
                            }
                            Text("收纳当前窗口")
                            Text(verbatim: app.name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(Text(verbatim: app.name))
                            Spacer(minLength: 6)
                            if let key = model.stowHotkeyDisplay {
                                Text(verbatim: key)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                        }
                    }
                    .buttonStyle(RowButtonStyle(
                        isKeyboardSelected: navState.selected == .stowFrontmost,
                        onHoverStart: { navState.selected = nil }
                    ))
                    .disabled(!model.isAccessibilityReady)
                }

                Button(action: actions.toggleFrontmost) {
                    HStack {
                        Text("边缘吸附")
                        if let name = model.frontmostName {
                            Text(verbatim: name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(Text(verbatim: name))
                        }
                        Spacer(minLength: 6)
                        if model.frontmostEnabled {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .accessibilityLabel(Text("已启用"))
                        }
                        Text(verbatim: "⌘E").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(RowButtonStyle(
                    isKeyboardSelected: navState.selected == .toggleFrontmost,
                    onHoverStart: { navState.selected = nil }
                ))
                .keyboardShortcut("e", modifiers: .command)
                .disabled(model.frontmostName == nil)

                Button(action: actions.openSettings) {
                    HStack {
                        Text("设置…")
                        Spacer()
                        Text(verbatim: "⌘,").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(RowButtonStyle(
                    isKeyboardSelected: navState.selected == .settings,
                    onHoverStart: { navState.selected = nil }
                ))
                .keyboardShortcut(",", modifiers: .command)

                Button(action: actions.quit) {
                    HStack {
                        Text("退出 Ledge")
                        Spacer()
                        Text(verbatim: "⌘Q").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(RowButtonStyle(
                    isKeyboardSelected: navState.selected == .quit,
                    onHoverStart: { navState.selected = nil }
                ))
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .frame(width: 324)
        .font(.callout)
        .background {
            if reduceTransparency {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.regularMaterial)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    Color.primary.opacity(reduceTransparency ? 0.24 : 0.12),
                    lineWidth: reduceTransparency ? 1 : 0.5
                )
        }
        .onAppear { wireKeyboardNavigation() }
    }

    private func wireKeyboardNavigation() {
        var list: [PopoverNavItem] = []
        if !model.isAccessibilityReady { list.append(.accessibility) }
        if model.pendingUpdateTitle != nil { list.append(.update) }
        if model.rows.isEmpty {
            if !model.hasManagedApps { list.append(.emptyAddApp) }
        } else {
            list.append(contentsOf: model.rows.map { .stowed($0.id) })
            list.append(.restoreAll)
        }
        if canStowFrontmost { list.append(.stowFrontmost) }
        if model.frontmostName != nil { list.append(.toggleFrontmost) }
        list.append(.settings)
        list.append(.quit)

        navState.items = list
        navState.onActivate = { item in
            switch item {
            case .accessibility:
                actions.onOpenAccessibilityGuide()
            case .update:
                actions.installUpdate()
            case .stowed(let id):
                actions.toggleRow(id)
            case .restoreAll:
                actions.restoreAll()
            case .emptyAddApp:
                actions.onOpenAppsSettings()
            case .stowFrontmost:
                actions.onStowFrontmost?()
            case .toggleFrontmost:
                actions.toggleFrontmost()
            case .settings:
                actions.openSettings()
            case .quit:
                actions.quit()
            }
        }
    }

    private var accessibilityBanner: some View {
        Button(action: actions.onOpenAccessibilityGuide) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("需要辅助功能权限")
                        .font(.callout.weight(.medium))
                    Text("点击前往系统设置授予权限")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(BannerButtonStyle(
            isKeyboardSelected: navState.selected == .accessibility,
            onHoverStart: { navState.selected = nil }
        ))
    }

    @ViewBuilder
    private var stowedListSection: some View {
        if model.rows.count > 6 {
            ScrollViewReader { proxy in
                ScrollView {
                    stowedRowsStack
                }
                .frame(height: 320)
                .onChange(of: navState.selected) { _, target in
                    if case .stowed = target {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        } else {
            stowedRowsStack
        }
    }

    private var stowedRowsStack: some View {
        VStack(spacing: 2) {
            ForEach(model.rows) { row in
                StowedRowView(
                    row: row,
                    actions: actions,
                    isDark: colorScheme == .dark,
                    isKeyboardSelected: navState.selected == .stowed(row.id),
                    onHoverStart: { navState.selected = nil }
                )
                .id(PopoverNavItem.stowed(row.id))
            }
        }
        .padding(.horizontal, 6)
    }

    private var emptySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("没有收纳的窗口")
                    .font(.callout.weight(.medium))
                if !model.hasManagedApps {
                    Text("还没有启用自动吸附的应用。可以先添加应用,或按快捷键收纳当前窗口。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("把已启用应用的窗口拖到屏幕左右边缘,松手即收纳。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !model.hasManagedApps {
                Button(action: actions.onOpenAppsSettings) {
                    Label("管理应用…", systemImage: "macwindow.badge.plus")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .overlay {
                    if navState.selected == .emptyAddApp {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                if model.rows.isEmpty {
                    // 没有收纳时状态行自己就是抬头;再叠一行 "Ledge" 是同一个词说两遍
                    Text(verbatim: headerStateLine)
                        .font(.headline)
                } else {
                    // 数量不进本地化插值(SPEC §14),与菜单标题同一套拼法
                    HStack(spacing: 5) {
                        Text("已收纳")
                        Text(verbatim: String(model.rows.count))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.headline)
                    Text(verbatim: headerStateLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }
}

private struct StowedRowView: View {
    let row: StatusPopoverModel.Row
    let actions: StatusPopoverActions
    let isDark: Bool
    let isKeyboardSelected: Bool
    let onHoverStart: () -> Void

    @State private var moreHost: NSView?
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var edgeSymbol: String {
        row.edge == .left ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled"
    }

    private var accentColor: Color {
        if let fixed = AppConfig.shared.indicatorFixedColor {
            return Color(nsColor: fixed)
        }
        guard let tint = IconTint.cached(key: row.bundleID, icon: row.icon) else {
            return .accentColor
        }
        return Color(nsColor: tint.color(dark: isDark))
    }

    var body: some View {
        let accent = accentColor
        HStack(spacing: 6) {
            Button { actions.toggleRow(row.id) } label: {
                HStack(spacing: 10) {
                    ZStack(alignment: .bottomTrailing) {
                        Group {
                            if let icon = row.icon {
                                Image(nsImage: icon).resizable()
                            } else {
                                Image(systemName: "macwindow").resizable().foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 26, height: 26)

                        Circle()
                            .fill(accent)
                            .frame(width: 7, height: 7)
                            .overlay {
                                Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1)
                            }
                            .offset(x: 1, y: 1)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(verbatim: row.title)
                                .lineLimit(1)
                                .help(Text(verbatim: row.title))
                            if row.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(accent)
                                    .accessibilityLabel(Text("已固定"))
                            }
                        }
                        if let subtitle = row.subtitle {
                            HStack(spacing: 4) {
                                Image(systemName: edgeSymbol)
                                    .font(.system(size: 9))
                                Text(verbatim: subtitle)
                                    .lineLimit(1)
                                    .help(Text(verbatim: subtitle))
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 8)

                    Group {
                        if row.isExpanded {
                            Text("收起")
                        } else {
                            Text("叫回窗口")
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(row.isExpanded ? Color.primary : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background {
                        Capsule()
                            .fill(Color.primary.opacity(row.isExpanded ? 0.12 : 0.06))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(StowedRowBodyButtonStyle())

            if let menu = row.actions {
                Button { actions.showRowActions(menu, moreHost) } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableIconStyle())
                .accessibilityLabel(Text("更多"))
                .background(SourceViewReader(view: $moreHost))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(backgroundColor)
        }
        .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.12), value: hovering)
        .onHover { isOver in
            hovering = isOver
            if isOver { onHoverStart() }
        }
        .accessibilityElement(children: .contain)
    }

    private var backgroundColor: Color {
        if isKeyboardSelected {
            return Color.accentColor.opacity(0.18)
        }
        if hovering {
            return Color.primary.opacity(0.08)
        }
        if row.isExpanded {
            return Color.primary.opacity(0.05)
        }
        return .clear
    }
}

private struct StowedRowBodyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.10), value: configuration.isPressed)
        }
    }
}

private struct BannerButtonStyle: ButtonStyle {
    let isKeyboardSelected: Bool
    let onHoverStart: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            isKeyboardSelected: isKeyboardSelected,
            onHoverStart: onHoverStart
        )
    }

    private struct BodyView: View {
        let configuration: ButtonStyleConfiguration
        let isKeyboardSelected: Bool
        let onHoverStart: () -> Void
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(fillOpacity))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.75)
                }
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.12), value: hovering)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.10), value: configuration.isPressed)
                .contentShape(Rectangle())
                .onHover { isOver in
                    hovering = isOver
                    if isOver { onHoverStart() }
                }
        }

        private var fillOpacity: Double {
            if configuration.isPressed { return 0.26 }
            if isKeyboardSelected { return 0.22 }
            if hovering { return 0.18 }
            return 0.12
        }
    }
}

/// 菜单项手感的整行按钮:悬停高亮,文字左对齐,支持键盘选中态
private struct RowButtonStyle: ButtonStyle {
    var isKeyboardSelected: Bool = false
    var onHoverStart: (() -> Void)? = nil

    func makeBody(configuration: Configuration) -> some View {
        RowButtonBody(
            configuration: configuration,
            isKeyboardSelected: isKeyboardSelected,
            onHoverStart: onHoverStart
        )
    }

    private struct RowButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let isKeyboardSelected: Bool
        let onHoverStart: (() -> Void)?
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(fillColor)
                }
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.12), value: hovering)
                .onHover { isOver in
                    hovering = isOver
                    if isOver { onHoverStart?() }
                }
        }

        private var fillColor: Color {
            guard isEnabled else { return .clear }
            if configuration.isPressed { return Color.primary.opacity(0.14) }
            if isKeyboardSelected { return Color.accentColor.opacity(0.18) }
            if hovering { return Color.primary.opacity(0.08) }
            return .clear
        }
    }
}
