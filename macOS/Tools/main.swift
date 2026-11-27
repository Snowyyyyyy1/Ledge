import AppKit
import SwiftUI

// 设置界面的**无权限渲染入口**(仅本地构建,不进发布)。
//
// 存在的理由:设置窗口唯一的两个入口是"辅助功能就绪时的首次指引"和状态栏菜单项,
// 前者要 TCC 授权、后者要真实点击。而调试版是 ad-hoc 签名,designated requirement
// 走 cdhash,**每次重新编译授权就失效**(SPEC §9 同一条机制)——授一次撑不过一次构建。
//
// 于是"看一眼英文界面排得下排不下"这种问题就没法回答,只能拿字符宽度估算代替观察。
// 2026-08-16 就是这么做的,而同一天刚立的规矩正是"退单/结论要靠跑,不能靠听起来像
// 运行事实的类比"。这个 target 把那条路打通:它不碰 AX、不碰屏幕录制,
// 只把真的 SettingsView 放进窗口渲染出来。
//
// 用法:`./Tools/preview.sh [zh-Hans|en] [apps|edge|system|snap|pin|indicator|status|status-empty]`
//
// `snap` 渲染的是**拖拽吸附预览**而不是设置页:那东西平时只在真的拖着一个受管窗口
// 靠近屏幕边缘的那一瞬间出现,而拖拽需要辅助功能授权——授权撑不过一次编译(见上)。
// 于是"那个框好不好看"就只能靠想象,而它恰恰是纯视觉的东西,想象值不了几个钱。
// 这里直接把 `SnapPreviewPanel` 摆到屏幕左边缘,旁边放一个假的"被拖的窗口"当参照。
// `pin` 同理,渲染展开态那张固定标签:它只在真的展开着一个受管窗口时出现,同样够不着。

let app = NSApplication.shared
app.setActivationPolicy(.regular)
// 第三个参数 `dark`:强制深色外观,不用去切系统设置就能比深浅两套配色
if CommandLine.arguments.contains("dark") { app.appearance = NSAppearance(named: .darkAqua) }

// **语言必须在启动之前设好**,由 preview.sh 的 `defaults write` 负责,不在这里设。
//
// 一开始是在这里写 `UserDefaults.standard.set([lang], forKey: "AppleLanguages")` 的,
// 而它**不起作用**:bundle 的本地化在进程启动时就已经解析完毕,进程内再改已经太晚。
// 表现极其阴险——传 `zh-Hans` 照样渲染英文,而我正好是在英文之后测的中文,
// 于是"看起来"两种语言都能出。一个会静默显示错语言的观察工具,
// 比没有工具更糟:它产出的是带着实拍证据的错误结论(2026-08-16 当场撞到)。
//
// 这里只回显实际生效的语言,好让截图自己说得清它是哪一种。

@MainActor
final class PreviewDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    /// 摆出吸附预览:一个假窗口 + 贴在左边缘的 SnapPreviewPanel
    private var snapPanel: SnapPreviewPanel?

    private func showSnapPreview() {
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        // 假的"正被拖向左边缘"的窗口,给预览一个真实的纵向跨度与视觉参照
        let dragged = NSWindow(
            contentRect: NSRect(x: vf.minX + 40, y: vf.minY + 160, width: 520, height: 420),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        dragged.title = "被拖动的窗口(示意)"   // i18n-ok 预览工具自用,不进发布
        dragged.backgroundColor = .windowBackgroundColor
        dragged.makeKeyAndOrderFront(nil)
        window = dragged

        // AX 坐标系:y 从工作区最高点向下。不能依赖 NSScreen.screens 的枚举顺序,
        // 否则副屏拓扑变化时预览工具自己的转换也会漂移。
        let primaryHeight = NSScreen.screens.map(\.frame.maxY).max() ?? screen.frame.maxY
        let axFull = CGRect(
            x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
            width: screen.frame.width, height: screen.frame.height
        )
        let axWindow = CGRect(
            x: dragged.frame.minX,
            y: primaryHeight - dragged.frame.maxY,
            width: dragged.frame.width, height: dragged.frame.height
        )
        let axVisible = CGRect(
            x: vf.minX, y: primaryHeight - vf.maxY, width: vf.width, height: vf.height
        )
        let panel = SnapPreviewPanel()
        snapPanel = panel
        panel.show(
            edge: .left,
            axFrame: SnapGeometry.indicatorFrame(
                edge: .left, windowFrame: axWindow, visibleFrame: axVisible
            ),
            // 借 Finder 的图标取色:预览工具自己没有图标,取出来是灰的,
            // 而"颜色来自 App 图标"正是这张截图要看的东西之一
            pid: NSWorkspace.shared.runningApplications
                .first { $0.bundleIdentifier == "com.apple.finder" }?
                .processIdentifier ?? ProcessInfo.processInfo.processIdentifier,
            screenAXFrame: axFull,
            appKitScreenFrame: screen.frame
        )
    }

    /// 摆出展开态的固定标签:假的"已展开窗口"外沿各挂一张真实的 PinControlPanel,
    /// 左侧依次是静息露出一截 / 靠近伸出 / 已固定且开了描边,右侧再摆一个收在右边的已固定窗口
    private var pinPanels: [PinControlPanel] = []
    private var pinWindows: [NSWindow] = []

    private func showPinControl() {
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let primaryHeight = NSScreen.screens.map(\.frame.maxY).max() ?? screen.frame.maxY
        let axFull = CGRect(
            x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
            width: screen.frame.width, height: screen.frame.height
        )
        let axVisible = CGRect(
            x: vf.minX, y: primaryHeight - vf.maxY, width: vf.width, height: vf.height
        )
        let finderTint = IconTint.of(
            NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        )
        // 前三个收在左边、标签挂在右外沿;第四个收在右边,验另一侧的圆角和锚点
        let states: [(extended: Bool, pinned: Bool, edge: SnapEdge)] = [
            (false, false, .left), (true, false, .left), (false, true, .left), (false, true, .right),
        ]
        for (index, state) in states.enumerated() {
            let x = state.edge == .left ? vf.minX : vf.maxX - 460
            let row = state.edge == .left ? index : 0
            let expanded = NSWindow(
                contentRect: NSRect(x: x, y: vf.maxY - 200 - CGFloat(row) * 200, width: 460, height: 150),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            expanded.title = "展开的窗口(示意)"   // i18n-ok 预览工具自用,不进发布
            expanded.orderFrontRegardless()
            pinWindows.append(expanded)
            let f = expanded.frame
            let axWindow = CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
            guard let frames = SnapGeometry.pinControlLayout(
                edge: state.edge, window: axWindow, screen: axVisible
            ) else { continue }
            let panel = PinControlPanel()
            pinPanels.append(panel)
            panel.update(
                frames: frames,
                window: axWindow,
                extended: state.extended,
                isPinned: state.pinned,
                outline: state.pinned,
                tint: finderTint,
                edge: state.edge,
                screenAXFrame: axFull,
                appKitScreenFrame: screen.frame
            )
        }
        window = pinWindows.first
    }

    /// 摆出收纳态的边缘入口:左缘两颗真实的 EdgeIndicatorPanel,上面静息态、下面激活态
    /// (悬停 / 固定同一外观),好在一张截图里比出描边的两档。图标借 Finder 与 Safari。
    private var indicatorPanels: [EdgeIndicatorPanel] = []

    private func showIndicators() {
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let primaryHeight = NSScreen.screens.map(\.frame.maxY).max() ?? screen.frame.maxY
        let axFull = CGRect(
            x: screen.frame.minX, y: primaryHeight - screen.frame.maxY,
            width: screen.frame.width, height: screen.frame.height
        )
        let axVisibleTop = primaryHeight - vf.maxY
        let size = CGFloat(AppConfig.shared.indicatorIconSize)
        let apps = ["com.apple.finder", "com.apple.Safari"]
        for (index, bundleID) in apps.enumerated() {
            let running = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }
            let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
            let top = axVisibleTop + 120 + CGFloat(index) * (size + 40)
            let iconFrame = CGRect(x: axFull.minX + 4, y: top, width: size, height: size)
            let panel = EdgeIndicatorPanel()
            indicatorPanels.append(panel)
            // 激活态借 isPinned 摆出来:它与悬停走同一档外观(EdgeIndicatorView.applyAppearance)
            panel.configure(
                edge: .left, appIcon: icon, tint: IconTint.of(running), ordinal: nil, isPinned: index == 1
            )
            panel.show(
                axFrame: iconFrame.insetBy(dx: -4, dy: 0).offsetBy(dx: 4, dy: 0),
                iconAXFrame: iconFrame,
                edgeTriggerAXFrame: CGRect(x: axFull.minX, y: top, width: 3, height: size),
                screenAXFrame: axFull,
                appKitScreenFrame: screen.frame
            )
        }
    }

    /// 状态栏左键面板:临时建一个状态栏图标,在它下面用假数据弹出真实的 StatusPopoverController
    private var previewStatusItem: NSStatusItem?
    private let statusPopover = StatusPopoverController()

    private func showStatusPopover(empty: Bool) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "L"
        previewStatusItem = item
        let more = NSMenu()
        more.addItem(withTitle: "…", action: nil, keyEquivalent: "")   // i18n-ok 预览工具自用
        let rows: [StatusPopoverModel.Row] = empty ? [] : [
            .init(id: UUID(), title: "Finder", subtitle: String(localized: "右边缘"),
                  icon: AppDisplay.icon(for: "com.apple.finder"), isExpanded: true, actions: more,
                  edge: .right, isPinned: true, bundleID: "com.apple.finder"),
            .init(id: UUID(), title: "Safari 2", subtitle: String(localized: "左边缘"),
                  icon: AppDisplay.icon(for: "com.apple.Safari"), isExpanded: false, actions: more,
                  edge: .left, isPinned: false, bundleID: "com.apple.Safari"),
        ]
        let model = StatusPopoverModel(
            stateLine: "Ledge 0.1.23", pendingUpdateTitle: nil, rows: rows,
            frontmostName: "Safari", frontmostEnabled: true,
            isAccessibilityReady: true, hasManagedApps: !empty,
            frontmostApp: (bundleID: "com.apple.Safari", name: "Safari",
                           icon: AppDisplay.icon(for: "com.apple.Safari")),
            stowHotkeyDisplay: "⌥⌘\\"
        )
        let noop = StatusPopoverActions(
            toggleRow: { _ in }, showRowActions: { _, _ in }, restoreAll: {}, toggleFrontmost: {},
            installUpdate: {}, openSettings: {}, quit: {},
            onStowFrontmost: {}, onOpenAppsSettings: {}, onOpenAccessibilityGuide: {}
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let button = item.button else { return }
            self.statusPopover.show(model: model, actions: noop, below: button)
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        if CommandLine.arguments.dropFirst(2).first == "snap" {
            showSnapPreview()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let mode = CommandLine.arguments.dropFirst(2).first, mode.hasPrefix("status") {
            showStatusPopover(empty: mode == "status-empty")
            return
        }
        if CommandLine.arguments.dropFirst(2).first == "indicator" {
            showIndicators()
            return
        }
        if CommandLine.arguments.dropFirst(2).first == "pin" {
            showPinControl()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // 尺寸与 SettingsWindowController 里的 contentRect 一致:排版问题只在真实宽度下现形
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        let effective = Bundle.main.preferredLocalizations.first ?? "?"
        w.title = "Ledge 设置(预览 · \(effective))"   // i18n-ok 预览工具自用,不进发布
        // 页签也从参数来:切页要点击,而这个 target 存在的全部意义就是不依赖点击
        if let name = CommandLine.arguments.dropFirst(2).first,
           let tab = SettingsTab(rawValue: name) {
            SettingsNavigation.shared.tab = tab
        }
        w.contentView = NSHostingView(rootView: SettingsView())
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

let previewDelegate = PreviewDelegate()
app.delegate = previewDelegate
app.run()
