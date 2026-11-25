import AppKit

/// 打开设置窗口**之前**的那个前台 App。
///
/// 「应用 → 添加当前前台应用」在按钮被点下的那一刻是问不出答案的:设置窗口一开,
/// Ledge 自己就是前台,没有任何 `.regular` App 还处于 `isActive`。原实现因此有一条
/// 回退——取 `runningApplications` 的第一个非自身 `.regular` App——而那个数组的顺序
/// **Apple 没有任何文档保证**。实测它看着像"最近使用序"(Finder 明明最早启动却排在第 6),
/// 但"看着像"不能当契约:哪天顺序变了,这个按钮就开始静默地添加错误的 App,
/// 而用户要到窗口开始乱动才发现(2026-08-15 UX 复审)。
///
/// 改成在窗口显示前主动捕获:那一刻的 `frontmostApplication` 就是用户刚刚在用的那个,
/// 无需依赖任何未定义行为。
@MainActor
enum FrontmostBeforeSettings {
    private(set) static var bundleID: String?

    /// 只在拿得到**非自身**的前台 App 时更新。设置窗口反复开关时,后面几次读到的
    /// 可能已经是 Ledge 自己了——那时保留上一次的答案,比覆盖成 nil 有用。
    static func capture() {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              id != Bundle.main.bundleIdentifier else { return }
        bundleID = id
    }
}
