import Foundation

// 快捷键收纳的"再按一次放回"(SPEC §4)。
//
// 按常理这只该是一句"当前窗口已在管就放回,否则收起"。但收纳会把前台交还给上一个
// 在用的 App(§5,否则键盘会打进看不见的窗口)——于是**第二次按键打到的已经是另一个
// App 了**。连按两下的结果不是"收起再放回",而是"收起两个窗口"。这与设置里写的
// "再按一次放回原处"直接矛盾,而且用户第一次试这个键时极可能就这么按(2026-08-09 实测撞到)。
//
// 所以给刚收纳的那一个留一段回撤窗口:这段时间内再按,一律指回它,不看当前前台是谁。
// 超出这段就回到"作用于当前窗口"的常规规则——那才是长期语义,不能永久劫持这个键。
enum StowToggleWindow {
    /// 回撤窗口。够按第二下,又短到不会误伤"收起 A 之后想接着收起 B"的连续操作。
    static let undoGrace: TimeInterval = 2.0

    /// 刚收纳的那一个是否仍在回撤窗口内。
    /// `stowedAt` 为 nil = 这一轮没有刚收纳的对象。
    static func shouldUndoLastStow(stowedAt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let stowedAt else { return false }
        let elapsed = now - stowedAt
        // 负数只可能来自时钟异常;当作不在窗口内,宁可退回常规规则
        return elapsed >= 0 && elapsed <= undoGrace
    }
}
