import AppKit

/// bundleID → 用户看得懂的名字与图标。
///
/// 设置页的应用列表与状态栏菜单问的是同一个问题,答案必须是同一个:
/// 分两份实现的话,同一个 App 在两处显示成两个名字只是时间问题(权限行同款理由)。
///
/// 名字与 bundleID 都是专有名词,调用方一律用 `Text(verbatim:)` / 直接赋给
/// `NSMenuItem.title`,不进本地化(SPEC §14)。
enum AppDisplay {
    private final class MetaEntry: NSObject {
        let url: URL
        let name: String

        init(url: URL, name: String) {
            self.url = url
            self.name = name
        }
    }

    private final class IconEntry: NSObject {
        let icon: NSImage
        let menuIcon: NSImage?

        init(icon: NSImage, menuIcon: NSImage?) {
            self.icon = icon
            self.menuIcon = menuIcon
        }
    }

    /// 元数据(url/name)与位图图标分层有界缓存:排序和名称查询不会顺带把多分辨率图标加载进内存;
    /// 未安装应用的 nil 查询不写入缓存,新安装的应用立即可被识别。
    private final class CacheStore: @unchecked Sendable {
        static let shared = CacheStore()

        private let lock = NSLock()
        private let metaCache: NSCache<NSString, MetaEntry> = {
            let c = NSCache<NSString, MetaEntry>()
            c.countLimit = 128
            return c
        }()
        private let iconCache: NSCache<NSString, IconEntry> = {
            let c = NSCache<NSString, IconEntry>()
            c.countLimit = 96
            return c
        }()

        private init() {
            let center = NSWorkspace.shared.notificationCenter
            for name in [
                NSWorkspace.didLaunchApplicationNotification,
                NSWorkspace.didTerminateApplicationNotification,
            ] {
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          let id = app.bundleIdentifier else {
                        self?.invalidateAll()
                        return
                    }
                    self?.invalidate(bundleID: id)
                }
            }
        }

        func meta(for bundleID: String) -> MetaEntry? {
            let key = bundleID as NSString
            lock.lock()
            if let hit = metaCache.object(forKey: key) {
                lock.unlock()
                return hit
            }
            lock.unlock()

            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                return nil
            }
            let name = FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
            let built = MetaEntry(url: url, name: name)

            lock.lock()
            metaCache.setObject(built, forKey: key)
            lock.unlock()
            return built
        }

        func icons(for bundleID: String) -> IconEntry? {
            let key = bundleID as NSString
            lock.lock()
            if let hit = iconCache.object(forKey: key) {
                lock.unlock()
                return hit
            }
            lock.unlock()

            guard let url = meta(for: bundleID)?.url else { return nil }
            let rawIcon = NSWorkspace.shared.icon(forFile: url.path)
            let menuIcon: NSImage?
            if let small = rawIcon.copy() as? NSImage {
                small.size = NSSize(width: 16, height: 16)
                menuIcon = small
            } else {
                menuIcon = nil
            }
            let built = IconEntry(icon: rawIcon, menuIcon: menuIcon)

            lock.lock()
            iconCache.setObject(built, forKey: key)
            lock.unlock()
            return built
        }

        func invalidate(bundleID: String) {
            let key = bundleID as NSString
            lock.lock()
            metaCache.removeObject(forKey: key)
            iconCache.removeObject(forKey: key)
            lock.unlock()
        }

        func invalidateAll() {
            lock.lock()
            metaCache.removeAllObjects()
            iconCache.removeAllObjects()
            lock.unlock()
        }
    }

    static func url(for bundleID: String) -> URL? {
        CacheStore.shared.meta(for: bundleID)?.url
    }

    /// 取不到就退回 bundleID —— 显示一个能对上号的字符串,好过显示"未知应用"
    static func name(for bundleID: String) -> String {
        CacheStore.shared.meta(for: bundleID)?.name ?? bundleID
    }

    static func icon(for bundleID: String) -> NSImage? {
        CacheStore.shared.icons(for: bundleID)?.icon
    }

    /// 菜单项用的小图标。`NSMenuItem.image` 不会自己缩放,不设尺寸就是一张 512pt 的巨图
    static func menuIcon(for bundleID: String) -> NSImage? {
        CacheStore.shared.icons(for: bundleID)?.menuIcon
    }
}
