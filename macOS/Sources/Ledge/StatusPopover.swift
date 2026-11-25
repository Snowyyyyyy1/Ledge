import AppKit
import SwiftUI

// 状态栏图标左键弹出的面板(2026-10-12 UI 重构方向 C)。右键仍是原来那份 NSMenu。
//
// **为什么不直接换掉菜单。** 菜单的子菜单天然可键盘导航、可 VoiceOver 朗读,
// 那是四个窗口动作唯一不靠鼠标的入口(AppDelegate.menuNeedsUpdate 的注释)。
// 面板把日常操作摆平到一层、一眼看完,菜单留作完整而可达的后路——两边读同一个
// `stowedEntries()`、调同一组 coordinator 入口,不另起一套引擎 API。
//
// **为什么是 nonactivatingPanel。** 打开它不能把 Ledge 顶到前台:展开态的看守用
// "目标 App 是否在前台"判断要不要收起,而前台 App 一变,`toggleFrontmostApp` 读到的
// 也就不再是用户正在用的那个。面板可以成为 key(Esc、Tab 能用),但 App 不激活。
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
    }

    /// "Ledge 0.1.23" 或 "Ledge 0.1.23 — 等待辅助功能授权",与菜单状态行同一句
    let stateLine: String
    let pendingUpdateTitle: String?
    let rows: [Row]
    /// 前台 App 的名字;nil = 没有可切换的前台 App(Ledge 自己在前台、或本实例不接管)
    let frontmostName: String?
    let frontmostEnabled: Bool
}

struct StatusPopoverActions {
    let toggleRow: (UUID) -> Void
    let showRowActions: (NSMenu, NSView?) -> Void
    let restoreAll: () -> Void
    let toggleFrontmost: () -> Void
    let installUpdate: () -> Void
    let openSettings: () -> Void
    let quit: () -> Void
}

private final class StatusPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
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
            quit: { [weak self] in self?.close(); actions.quit() }
        )
        // 材质与圆角画在 SwiftUI 里、hosting view 直接当 contentView:先前把 hosting view
        // 塞进一层 NSVisualEffectView,再用布局前的 fittingSize 定窗口尺寸,内容按错的尺寸居中,
        // 头部和列表被整块裁掉(2026-10-12 LedgePreview 实拍)。`.fixedSize()` 让 SwiftUI 报出
        // 内容的真实尺寸,量之前先布一次局。
        let hosting = NSHostingView(
            rootView: StatusPopoverView(model: model, actions: wrapped).fixedSize()
        )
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
        panel.setFrameOrigin(origin(for: size, below: button))
        self.panel = panel

        panel.makeKeyAndOrderFront(nil)
        // 成为 key 时 AppKit 会把第一个可聚焦按钮设成焦点,开着键盘导航就每次都画蓝色焦点环。
        // 菜单栏面板应像控制中心那样打开时无焦点,按 Tab 才进入按钮
        panel.makeFirstResponder(nil)
        // 点面板外任何地方都收起:别的 App 的点击走全局监视;面板失去 key 走 windowDidResignKey
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in self?.close() }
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

    /// 贴着状态栏按钮下沿,与按钮右对齐;放不下时向屏内收
    private func origin(for size: NSSize, below button: NSStatusBarButton) -> NSPoint {
        guard let window = button.window else { return .zero }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? anchor
        var x = anchor.maxX - size.width
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        return NSPoint(x: x, y: anchor.minY - size.height - 6)
    }
}

// MARK: - 内容

private struct StatusPopoverView: View {
    let model: StatusPopoverModel
    let actions: StatusPopoverActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)

            if let update = model.pendingUpdateTitle {
                Button(action: actions.installUpdate) {
                    Label { Text(verbatim: update) } icon: { Image(systemName: "arrow.down.circle.fill") }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(RowButtonStyle())
                .padding(.horizontal, 6)
            }

            if model.rows.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("没有收纳的窗口")
                        .font(.callout.weight(.medium))
                    Text("把已启用应用的窗口拖到屏幕左右边缘,松手即收纳。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.rows) { row in
                        StowedRowView(row: row, actions: actions)
                    }
                }
                .padding(.horizontal, 6)
                Button(action: actions.restoreAll) {
                    Text("全部放回")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(RowButtonStyle())
                .padding(.horizontal, 6)
            }

            Divider().padding(.vertical, 6)

            VStack(spacing: 2) {
                Button(action: actions.toggleFrontmost) {
                    HStack {
                        Text("边缘吸附")
                        if let name = model.frontmostName {
                            Text(verbatim: name).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.frontmostEnabled {
                            Image(systemName: "checkmark")
                                .font(.caption.weight(.semibold))
                                .accessibilityLabel(Text("已启用"))
                        }
                        Text(verbatim: "⌘E").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(RowButtonStyle())
                .disabled(model.frontmostName == nil)

                Button(action: actions.openSettings) {
                    HStack {
                        Text("设置…")
                        Spacer()
                        Text(verbatim: "⌘,").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(RowButtonStyle())
                .keyboardShortcut(",", modifiers: .command)

                Button(action: actions.quit) {
                    HStack {
                        Text("退出 Ledge")
                        Spacer()
                        Text(verbatim: "⌘Q").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(RowButtonStyle())
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .frame(width: 320)
        .font(.callout)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                if model.rows.isEmpty {
                    // 没有收纳时状态行自己就是抬头;再叠一行 "Ledge" 是同一个词说两遍
                    Text(verbatim: model.stateLine)
                        .font(.headline)
                } else {
                    // 数量不进本地化插值(SPEC §14),与菜单标题同一套拼法
                    HStack(spacing: 4) {
                        Text("已收纳")
                        Text(verbatim: String(model.rows.count))
                    }
                    .font(.headline)
                    Text(verbatim: model.stateLine)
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
    @State private var moreHost: NSView?

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = row.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "macwindow").resizable().foregroundStyle(.secondary)
                }
            }
            .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.title)
                    .lineLimit(1)
                if let subtitle = row.subtitle {
                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)

            Button { actions.toggleRow(row.id) } label: {
                if row.isExpanded {
                    Text("收起")
                } else {
                    Text("叫回窗口")
                }
            }
            .controlSize(.small)

            if let menu = row.actions {
                Button { actions.showRowActions(menu, moreHost) } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("更多"))
                .background(SourceViewReader(view: $moreHost))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            if row.isExpanded {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// 菜单项手感的整行按钮:悬停高亮,文字左对齐
private struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowButtonBody(configuration: configuration)
    }

    private struct RowButtonBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering && isEnabled
                              ? Color.primary.opacity(configuration.isPressed ? 0.14 : 0.08)
                              : Color.clear)
                }
                .onHover { hovering = $0 }
        }
    }
}
