import CoreGraphics

// 焦点归属(SPEC §5/§6):`AXFocusedWindow` 回答的是"哪个窗口是 key window",
// **不是**"用户在操作哪个窗口"。
//
// macOS 不会因为窗口被挪出屏幕就撤销它的 key 身份,而收纳做的恰恰就是挪出屏幕——
// 于是被收纳的窗口无限期地扣着键盘。2026-08-09 实测(TextEdit 两个窗口都收纳):
// Ledge 收纳 Notes 后把前台交还给 TextEdit,`AXFocusedWindow` 仍是 x=3327 的收纳窗口,
// 键入的 "GHOST" 一个字不落地进了那个看不见的窗口。
//
// 链路上有三处消费 `AXFocusedWindow`(交还前台、显式唤回、快捷键收纳),各自打补丁只会
// 互相矛盾。判据收敛成这一条:**这个窗口此刻在屏内可用吗**。
enum FocusOwnership {
    /// 一个 App 的一个标准窗口在此刻的四个事实
    struct Window: Equatable {
        let id: CGWindowID
        /// AX 坐标(左上原点)
        let frame: CGRect
        /// Ledge 收着且未展开
        let isStowed: Bool
        /// Ledge 收着但正展开
        let isExpanded: Bool
        /// WindowServer 认为它正在显示。实测(2026-08-09):最小化与 ⌘H 隐藏的窗口都不在
        /// `.optionOnScreenOnly` 集合里,而收纳窗口**在**——几何与 alpha 不影响该判定(SPEC §11)。
        let isDisplayed: Bool
    }

    enum Verdict: Equatable {
        /// AX 报的焦点窗口本身在屏内可用——用户确实在用它
        case usable(CGWindowID)
        /// 焦点停在屏外,但同 App 还有可用窗口:焦点是陈旧的,真正该操作的是它
        case stale(usable: CGWindowID)
        /// 这个 App 此刻一个可用窗口都没有——它接不住键盘
        case unusable(reported: CGWindowID?)
    }

    /// 窗口要露出这么多才算"用户够得着"。收纳位只在屏内留一点余味(实测最窄 1px),
    /// 而 40pt 已经足够看见并抓住。
    static let minimumUsableSpan: CGFloat = 40

    /// 受管窗口的可用性由 session 状态回答,不看几何:展开/收起动画途中窗口正在半路上,
    /// 几何会在那几百毫秒里说反话——而交还前台恰好就发生在那段时间里。
    static func isUsable(_ window: Window, visibleScreens: [CGRect]) -> Bool {
        if window.isStowed { return false }
        if window.isExpanded { return true }
        guard window.isDisplayed else { return false }
        return visibleScreens.contains { screen in
            let shown = screen.intersection(window.frame)
            return !shown.isNull && shown.width >= minimumUsableSpan && shown.height >= minimumUsableSpan
        }
    }

    /// `windows` 只含标准窗口,**按前后 z 序、最前在首**(实测 2026-08-09:`kAXWindowsAttribute`
    /// 与 `.optionOnScreenOnly` 给出的次序一致,且都跟随 raise——把任一窗口提到最前,
    /// 它在两份列表里都会移到首位)。焦点陈旧时取第一个可用窗口,取到的就是"眼前那个"。
    ///
    /// `reported` 是 `AXFocusedWindow` 的 windowID;焦点落在面板/工作表这类非标准窗口时
    /// 它不会出现在 `windows` 里,于是必然不算可用。
    static func resolve(
        reported: CGWindowID?, windows: [Window], visibleScreens: [CGRect]
    ) -> Verdict {
        let usable = windows.filter { isUsable($0, visibleScreens: visibleScreens) }
        if let reported, usable.contains(where: { $0.id == reported }) { return .usable(reported) }
        if let first = usable.first { return .stale(usable: first.id) }
        return .unusable(reported: reported)
    }
}
