import Foundation

/// Determines whether the screen-capture overlay can own the visible motion.
///
/// 这里曾经要求 `enhancedUI == false`,理由写得很硬:增强 UI 的应用会自己给 AX 位置
/// 提交补间,面板飞行时真窗也在动,屏幕上就是两份同一扇窗。**那条理由只对了一半**——
/// 它防的是"两份同时可见",而这件事由**交接时序**决定,不由属性决定:
///
/// - 真窗藏得住(CGS alpha 生效)时,并发提交是安全的:面板飞行途中真窗即使已经在
///   目标位,alpha=0.01 也让它不可见。
/// - 真窗藏不住时(实测 Codex / Chromium:写 0.01 回读 1.0,`CGSSetWindowAlpha` 对
///   别的进程是空操作),代理路径必须回退经典 AX；静态矩形面板不能证明真窗在
///   endpoint 迁移途中始终被遮住。
///
/// 而属性本身在这件事上并不可信:实测新启动的 Chromium/Electron 会短暂答 false、
/// 增强无障碍树一开又把我们写进去的 false 翻回 true,同一次手势里 AX 往返能从 1ms
/// 掉到 39ms(`EnhancedUIReading` / `EnhancedUIOwnership` 两处注释各有现场)。把可见
/// 运动交给面板,正是为了不再赌这条 lane —— 但代理仍必须通过运行时的真窗隐藏
/// 能力检查；设置、权限、首帧或隐藏检查任一失败,都由调用方逐级回退。
enum WindowProxyEligibilityPolicy {
    static func shouldUseProxy(
        backend: WindowAnimationBackend,
        slideAnimationEnabled: Bool
    ) -> Bool {
        backend == .screenCaptureOverlay && slideAnimationEnabled
    }
}
