import Foundation

// 唤回意图的归属判定(SPEC §6)。
//
// 点 Dock 图标这个动作**自带目标**:点的是谁的图标,要的就是谁。可意图样本原先是"全局一份、
// 谁先激活谁消费",于是一次点击可以被**另一个** App 用掉:
//
//   点 A 的图标 → A 已经展开着 → 唤回不成立、样本没被消费 → A 因这一下点击(在窗外)收起
//   → 收起时把前台交还给上一个在用的 App,而它恰好是同样收纳着的 B
//   → B 被激活 → 它拿走那个属于 A 的样本 → **B 展开了**
//
// 2026-08-08 实测抓到全过程,只差 300ms:日志显示 B 确实去消费了,被 0.55s 寿命侥幸挡住
// (858ms > 550ms)。靠时间差不是修复——同一天加的 180ms 交还延迟正是把它从必现推成偶发的原因。
//
// 归属判定与时间无关,这才是对的判据。
enum RevealIntentPolicy {
    /// `dockItemBundleID` 仅在 Dock 触发且成功读出图标归属时非 nil。
    /// 通知与 cmd-tab 无从得知用户要哪个 App,不设限——这是能力边界,不是遗漏。
    static func canConsume(dockItemBundleID: String?, activatedBundleID: String?) -> Bool {
        guard let dockItemBundleID else { return true }
        return dockItemBundleID == activatedBundleID
    }
}
