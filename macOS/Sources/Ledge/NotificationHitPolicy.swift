import CoreGraphics

// 通知区域的命中判定(SPEC §6)。
//
// 原判据是"在通知进程里命中到任何元素即算通知区域"。它对**整块屏幕**都成立:
// 通知中心自己有一个铺满主屏的宿主窗口(实测 com.apple.notificationcenterui
// window=41,layer=21,bounds=(0,0,1728,1117)),屏幕正中 (900,600) 的普通点击照样
// 落在它身上。日志里因此塞满 `样本已命中「通知」但已过期(241666ms > 1200ms)`——
// 每一次随手点击都留下一个通知样本。
//
// 后果不止是噪音:通知与 cmd-tab 都不做归属校验(只有 Dock 走 `RevealIntentPolicy`),
// 一个误判的通知样本能唤回**任意** App 的窗口。
//
// 两条判据分工不同:
// - **点落在屏幕右缘带内**:纯几何,不依赖任何跨版本不稳的 AX 角色/层级结构。横幅与
//   通知中心面板都贴着右缘,所以它既拦得住误判又不碰真通知,主要拦截由它承担;
// - **命中元素窄到像个通知**:通知的东西横向都很窄,横跨整屏的一律不是。
//
// 判据读不到时一律**放行**。挡掉真通知点击是 SPEC §7 既有能力的回归,比放过一个误判严重。
//
// 第二条的形状是实测定的(2026-08-09,`AXUIElementCopyElementAtPosition` 打点):
//
// | 位置 | 命中元素 |
// |---|---|
// | 真通知横幅 (1550,80) | `AXGroup (1368,49,344,58)` |
// | 屏幕正中 (900,600) | `AXMenuBar (0,0,1728,33)` |
// | 右缘带内、无横幅 (1600,800) | `AXMenuBar (0,0,1728,33)` |
//
// 也就是说 AX 命中回来的从来不是 CGWindowList 里那个铺满主屏的宿主窗口(1728×1117),
// 而是菜单栏。原先按"宽高都占屏 90%"来判,菜单栏高只有 33 过不了那道坎,右缘带内的
// 普通点击于是照样被判成通知。改按**宽度**单独判:通知横幅 344pt、通知中心面板约 400pt,
// 而菜单栏横跨全屏——半屏宽这条线把两者分得很开,两边都有一倍以上余量。
enum NotificationHitPolicy {
    /// 横幅实测约 344pt 宽、通知中心面板约 400pt,留出边距与将来加宽的余量。
    /// 这条带子按屏幕**物理**右缘算:Dock 停在右边时横幅照样压着 Dock 画,不跟可用区走。
    static let rightBandWidth: CGFloat = 480

    /// 命中元素宽度占屏超过这个比例就不是通知。取半屏:横幅 344 / 菜单栏 1728 分居两侧,
    /// 离判线都有一倍以上距离,不必为了精确而贴着任何一边取值。
    static let maximumWidthShare: CGFloat = 0.5

    /// `screen` = 包含该点的那块屏的物理 frame(AX 左上原点);`elementFrame` = AX 命中到的元素几何。
    /// 两者都允许为 nil,含义都是"这道判据这次给不出结论",一律不作为拦阻理由。
    static func isNotificationHit(point: CGPoint, elementFrame: CGRect?, screen: CGRect?) -> Bool {
        if let screen, point.x < screen.maxX - rightBandWidth { return false }
        guard let screen, let elementFrame else { return true }
        return elementFrame.width < screen.width * maximumWidthShare
    }
}
