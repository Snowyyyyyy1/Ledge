import Foundation

// 展开态的折叠决策(SPEC §5/§7/§2)。
//
// 纯 reducer:输入是"此刻的观测"(时间、鼠标在不在窗内、有没有按下),输出是"要不要收起"。
// 抽出来的理由不只是行数——这套规则有四个交织的状态(豁免期、宽限期、移出计时、固定),
// 塞在 Task 循环里既读不清也测不了,而它恰恰是用户每天感知最强的一段逻辑。
//
// 时间由调用方传入(单调时钟秒),不在内部取——否则没法测。

struct ExpandedWatchPolicy {
    enum Decision: Equatable {
        case keep
        case collapse
    }

    /// 显式唤回后的三段式(SPEC §7);普通点击展开直接从 tracking 起步
    enum Phase: Equatable {
        /// 豁免期:点 Dock 的那一下还没抬手,先等松开
        case awaitingRelease
        /// 宽限期:松手后给用户一段时间把鼠标移过来
        case grace(until: TimeInterval)
        /// 常规:移出窗口持续 dwell 后收起
        case tracking
    }

    struct Snapshot: Equatable {
        let phase: Phase
        let outsideSince: TimeInterval?
        let sawAppActive: Bool
        let prevMouseDown: Bool
        let pressBeganInside: Bool
    }

    private var phase: Phase
    private var outsideSince: TimeInterval?
    private let grace: TimeInterval
    private let dwell: TimeInterval

    /// 目标 App 是否**曾经**拿到过前台。展开会激活目标 App,但激活是异步的——
    /// 没这个闩,"焦点已离开"的规则会在激活落地之前就先把窗口收掉。
    private var sawAppActive = false

    /// 固定展开(SPEC §2 的 pinMode):固定后完全退出自动收起判定。
    ///
    /// 固定是用户明确要"用一会儿":鼠标离开、焦点切走、点击窗外都不会让窗口自己收回。
    /// 解除固定由图钉按钮完成;其它普通收起入口不能越过固定状态。
    private(set) var isPinned = false

    /// 这一下按下的起点在不在窗内(含指示条)。
    ///
    /// SPEC §7 写的是"**点击**窗外",而"按住从窗内拖出去"(选文字越界、往外拖文件)与
    /// "点窗外"是两件事——只看当拍的 `mouseDown && !mouseInside` 分不出来,于是拖到越界的
    /// 那一拍窗口就被收走(2026-08-10 实测:三次拖出全部在 `inside=false down=true` 的
    /// 第一拍立即折叠)。起点在窗内的这一按,整段按住期间都不算"点窗外"。
    ///
    /// 已知边界:采样节拍 100ms,极快的拖出可能在第一次采到时鼠标已在窗外,
    /// 闩会记成"起点在外"而照收。fork 那条"只要有键按着就绝不折叠"对此免疫,
    /// 代价是"点窗外立即折叠"要推迟到松手后一拍——这里取的是保住 SPEC §7 的即时性。
    private var prevMouseDown = false
    private var pressBeganInside = false

    init(
        afterReveal: Bool,
        grace: TimeInterval,
        dwell: TimeInterval,
        snapshot: Snapshot? = nil
    ) {
        self.phase = snapshot?.phase ?? (afterReveal ? .awaitingRelease : .tracking)
        self.outsideSince = snapshot?.outsideSince
        self.grace = grace
        self.dwell = dwell
        self.sawAppActive = snapshot?.sawAppActive ?? false
        self.prevMouseDown = snapshot?.prevMouseDown ?? false
        self.pressBeganInside = snapshot?.pressBeganInside ?? false
    }

    var snapshot: Snapshot {
        Snapshot(
            phase: phase,
            outsideSince: outsideSince,
            sawAppActive: sawAppActive,
            prevMouseDown: prevMouseDown,
            pressBeganInside: pressBeganInside
        )
    }

    mutating func setPinned(_ pinned: Bool) {
        isPinned = pinned
        if pinned {
            // 固定时清掉进行中的移出计时,取消固定后重新起算
            outsideSince = nil
            phase = .tracking
        }
    }

    /// 推进一拍。`now` 为单调秒。
    ///
    /// `appActive` = 目标 App 此刻是不是前台。**光看鼠标坐标是不够的**:
    /// 判定只做几何包含、不管遮挡,用户点一个盖在展开窗口上面的别的窗口时,
    /// 鼠标坐标仍落在我们的矩形里,于是判成"还在窗内",窗口就再也收不起来了
    /// (2026-08-07 用户实测)。焦点归属能直接回答"用户还在用它吗",比算遮挡可靠。
    /// `appActive` 默认 true = "焦点一直在目标 App 上",既有用例表达的正是这个前提。
    mutating func step(
        now: TimeInterval, mouseInside: Bool, mouseDown: Bool, appActive: Bool = true
    ) -> Decision {
        if appActive { sawAppActive = true }

        // 按下的上升沿:记住这一按是从窗内还是窗外起手的
        if mouseDown, !prevMouseDown { pressBeganInside = mouseInside }
        prevMouseDown = mouseDown
        /// "点击窗外" = 这一按从窗外起手且此刻仍在窗外。从窗内起手的按住不算。
        let clickedOutside = mouseDown && !mouseInside && !pressBeganInside

        // 固定态完全跳过自动收起和焦点收起。显式入口由 session 直接处理。
        if isPinned {
            return .keep
        }

        // 焦点已经交给别的 App = 用户在用别的东西了,收起来。
        // 必须等激活真正落地过(sawAppActive)才启用,否则会在展开动画途中自己把自己收掉。
        if sawAppActive, !appActive { return .collapse }

        switch phase {
        case .awaitingRelease:
            guard !mouseDown else { return .keep }
            phase = .grace(until: now + grace)
            return .keep

        case .grace(let until):
            // 点击窗外任意处 → 立即折叠(SPEC §7),宽限期内同样适用
            if clickedOutside { return .collapse }
            // 移入窗口 → 宽限期提前结束,转常规规则
            if mouseInside {
                phase = .tracking
                outsideSince = nil
                return .keep
            }
            guard now >= until else { return .keep }
            phase = .tracking      // 宽限期满未移入 → 交给常规移出规则
            outsideSince = now
            return .keep

        case .tracking:
            if clickedOutside { return .collapse }
            if mouseInside || mouseDown {
                outsideSince = nil
                return .keep
            }
            guard let since = outsideSince else {
                outsideSince = now
                return .keep
            }
            return now - since >= dwell ? .collapse : .keep
        }
    }
}
