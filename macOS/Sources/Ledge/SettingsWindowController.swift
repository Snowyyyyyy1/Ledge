import AppKit
import SwiftUI

extension Notification.Name {
    static let ledgeSettingsDidShow = Notification.Name("LedgeSettingsDidShow")
}

/// 承载设置界面的窗口。LSUIElement 应用没有 App scene,所以自己建 NSWindow + NSHostingView,
/// 并在显示时显式激活——否则窗口拿不到键盘焦点。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private static let frameAutosaveName = NSWindow.FrameAutosaveName("LedgeSettingsWindow")
    private var window: NSWindow?
    private var didConfigureAutosave = false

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
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 700),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "Ledge 设置")
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        if !window.setFrameUsingName(Self.frameAutosaveName) {
            window.center()
        }
        _ = window.setFrameAutosaveName(Self.frameAutosaveName)
        didConfigureAutosave = true
        window.delegate = self
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .ledgeSettingsDidShow, object: nil)
    }

    /// 关闭后释放窗口引用并保存位置;仅在没有其他可聚焦 Ledge 窗口可见时回到附件状态,
    /// 避免把正在显示的权限引导浮窗或更新窗口一并压到后台。
    func windowWillClose(_ notification: Notification) {
        let closingWindow = window
        if didConfigureAutosave, let closingWindow {
            closingWindow.saveFrame(usingName: Self.frameAutosaveName)
        }
        closingWindow?.delegate = nil
        window = nil
        didConfigureAutosave = false
        let hasOtherVisibleKeyWindow = NSApp.windows.contains {
            $0 !== closingWindow && $0.isVisible && $0.canBecomeKey
        }
        if !hasOtherVisibleKeyWindow {
            NSApp.deactivate()
        }
    }
}
