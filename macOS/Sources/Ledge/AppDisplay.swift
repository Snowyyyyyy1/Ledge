import AppKit

/// bundleID → 用户看得懂的名字与图标。
///
/// 设置页的应用列表与状态栏菜单问的是同一个问题,答案必须是同一个:
/// 分两份实现的话,同一个 App 在两处显示成两个名字只是时间问题(权限行同款理由)。
///
/// 名字与 bundleID 都是专有名词,调用方一律用 `Text(verbatim:)` / 直接赋给
/// `NSMenuItem.title`,不进本地化(SPEC §14)。
enum AppDisplay {
    static func url(for bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    /// 取不到就退回 bundleID —— 显示一个能对上号的字符串,好过显示"未知应用"
    static func name(for bundleID: String) -> String {
        guard let url = url(for: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path)
            .replacingOccurrences(of: ".app", with: "")
    }

    static func icon(for bundleID: String) -> NSImage? {
        guard let url = url(for: bundleID) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    /// 菜单项用的小图标。`NSMenuItem.image` 不会自己缩放,不设尺寸就是一张 512pt 的巨图
    static func menuIcon(for bundleID: String) -> NSImage? {
        guard let image = icon(for: bundleID)?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
