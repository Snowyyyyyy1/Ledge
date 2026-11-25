import AppKit
import SwiftUI

extension Notification.Name {
    static let ledgeSettingsDidShow = Notification.Name("LedgeSettingsDidShow")
}

/// 承载设置界面的窗口。LSUIElement 应用没有 App scene,所以自己建 NSWindow + NSHostingView,
/// 并在显示时显式激活——否则窗口拿不到键盘焦点。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(tab: SettingsTab? = nil) {
        if let tab { SettingsNavigation.shared.tab = tab }
        if let window, window.isKeyWindow {
            NotificationCenter.default.post(name: .ledgeSettingsDidShow, object: nil)
            return
        }
        // **必须在 activate 之前取。** 设置窗口一开,Ledge 自己就成了前台,那之后
        // 「添加当前前台应用」问谁都问不出正确答案(见 FrontmostBeforeSettings)。
        FrontmostBeforeSettings.capture()
        if let window {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            NotificationCenter.default.post(name: .ledgeSettingsDidShow, object: nil)
            return
        }
        let hosting = NSHostingView(rootView: SettingsView())
        // 高度按最长的页给,其余页略空好过它一进来就得滚动;
        // 加 .resizable 让用户自己调,比按标签页动态改窗口大小(要和 center() 打架)简单可靠。
        //
        // 560 → 700(2026-08-15):「通用」页加了诊断节之后,「权限」整节掉到了可视区外——
        // 而那是用户最常来找的一节。截出真窗口量过:该页内容 665pt,700 刚好装下并留出余量,
        // 在 1080p 笔记本屏上也还有富余(数字是量的,不是估的)。
        //
        // 560 → 600(2026-10-12 三区重构):「边缘」页顶部的舞台要放下窗口 + 图钉 + 边缘图标,
        // 560 时窗口滑出后几乎贴着左缘。高度 700 不变:「系统」页是长表单,本来就会滚动。
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Ledge 设置")
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .ledgeSettingsDidShow, object: nil)
    }

    /// 关闭后回到附件状态,不然 LSUIElement 应用会一直留在前台
    func windowWillClose(_ notification: Notification) {
        NSApp.deactivate()
    }
}
