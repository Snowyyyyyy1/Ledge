import Foundation

// 收纳后的前台归还(SPEC §5)。
//
// 把窗口挪到屏外只解决了"看不见",没解决"听得见":macOS 把键盘事件送给**前台 App 的 key window**,
// 而那个窗口此刻正躺在屏幕外面。用户吸附完顺手打字,字就进了一个他看不见的窗口——
// 不报错、不闪烁,只是凭空消失(2026-08-08 实测:前台=微信,焦点窗口 x=-870,屏内可见 1px)。
//
// 原先的做法是在 `expand()` 里记下"展开前谁在前台",收起时还回去。但拖拽吸附时 App 全程
// 在前台,根本没有 expand;而显式唤回前台已是自己时,也记不下任何可归还对象。信息取错了
// 时机,不是取漏了。
//
// 改成由激活历史回答:谁是"上一个在用的 App",这件事只有连续观察 didActivateApplication 才知道。
// 纯 reducer:历史的维护与选取都不碰系统状态,于是可以穷举。
enum FrontYieldPolicy {
    /// A handoff transaction captures the candidate history at the moment the
    /// window becomes stowed. Later external activation invalidates this
    /// transaction instead of allowing a delayed handoff to use newer history.
    struct HandoffSnapshot: Equatable, Sendable {
        let stowedPID: pid_t
        let history: [pid_t]
        let activationEpoch: UInt64
    }

    /// The delayed handoff may commit only if the user has not activated
    /// another application. Before our activation, the stowed app must still
    /// be frontmost; after we activate the chosen target, that target is the
    /// only other frontmost PID that is allowed.
    static func canCommitHandoff(
        _ snapshot: HandoffSnapshot,
        currentFrontmostPID: pid_t?,
        currentActivationEpoch: UInt64,
        allowedFrontmostPID: pid_t? = nil
    ) -> Bool {
        guard snapshot.activationEpoch == currentActivationEpoch,
              let currentFrontmostPID else { return false }
        return currentFrontmostPID == snapshot.stowedPID
            || currentFrontmostPID == allowedFrontmostPID
    }
    /// 历史深度。只需要回答"上一个",留几个是为了容忍中间夹着已退出的 App。
    static let historyLimit = 8

    /// 交还的候选序列,靠前的先试;空序列 = 不必交还。
    ///
    /// 这里只排序,不裁决。"这个 App 此刻接不接得住键盘"要问 `FocusOwnership`——
    /// 被选中的 App 自己的 key window 同样可能正躺在屏外(实测:收纳 Notes 后前台交还给
    /// TextEdit,而 TextEdit 的 key window 是 x=3327 的收纳窗口,键入的字全进了那里)。
    ///
    /// - `frontmostPID` 不是收纳 App 时一律不交还:用户已经自己走开了,再抢一次前台只会打断他。
    /// - **收纳 App 自己排在最前**:它的另一个窗口可能还完整地在屏上,此时把用户弹去一个
    ///   毫不相干的 App 才是更大的打扰(实测:收纳 TextEdit 的 w1 时 w2 就在 x=1500,
    ///   前台却被交给了 Warp)。
    /// - 永远跳过自己(`ownPID`):Ledge 是附属 App,把前台给它等于把焦点丢进虚空。
    static func candidates(
        stowedPID: pid_t, frontmostPID: pid_t?, history: [pid_t], ownPID: pid_t
    ) -> [pid_t] {
        guard frontmostPID == stowedPID else { return [] }
        return [stowedPID] + history.filter { $0 != stowedPID && $0 != ownPID }
    }

    /// 记一次激活:最近的排最前,不留重复,总长有界
    static func record(_ pid: pid_t, into history: inout [pid_t]) {
        history.removeAll { $0 == pid }
        history.insert(pid, at: 0)
        if history.count > historyLimit { history.removeLast(history.count - historyLimit) }
    }

    /// App 退出时清掉,避免把前台交给一个已经不在的进程
    static func forget(_ pid: pid_t, from history: inout [pid_t]) {
        history.removeAll { $0 == pid }
    }

    /// 自致激活的陈旧阀。激活要几十毫秒才落地(f0f9e11 的实测锚点),300ms 覆盖它,
    /// 又短到不会吞掉用户紧随其后的真实意图(例:交还给 Brave 后用户立刻点 Brave 的
    /// Dock 图标想唤回收纳窗口——窗口再长一点,这次唤回就静默失败)。
    static let selfInducedWindow: TimeInterval = 0.3

    /// 交还引发的激活不是用户意图,不该走意图分流/焦点扫描(2026-08-13 实测:
    /// 交还激活 TextEdit 后又对它连扫两轮,对大型 App 一轮扫描 p95≈450ms,
    /// 正压在紧随其后的显式唤回路径上)。
    ///
    /// **主闸是一次性消费**(调用方判定为真后必须立即清除标记),时间窗只作陈旧阀——
    /// 归属判定与时间无关,这是 a1972c5 修同型 bug 时立下的判决(RevealIntentPolicy)。
    /// 标记按 pid 匹配:中间夹进来的别的 App 激活是真实用户行为,原样放行。
    static func isSelfInduced(
        mark: (pid: pid_t, at: TimeInterval)?, activated: pid_t, now: TimeInterval
    ) -> Bool {
        guard let mark else { return false }
        return mark.pid == activated && now - mark.at <= selfInducedWindow
    }
}
