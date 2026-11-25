import XCTest

// 展开态折叠决策的行为矩阵(SPEC §5/§7/§2)。
// 这段逻辑用户每天感知最强,却最难在真机上穷举——纯 reducer 就是为此抽出来的。
final class ExpandedWatchPolicyTests: XCTestCase {
    private let grace: TimeInterval = 2.5
    private let dwell: TimeInterval = 0.22
    /// 断言取在阈值之外一点点:恰好等于阈值时 `2.92 - 2.7` 这类减法会差一个 ulp,
    /// 那是浮点表示的事,不是这段逻辑的语义。实际节拍 100ms,边界从不精确命中。
    private let past: TimeInterval = 0.001

    private func policy(afterReveal: Bool) -> ExpandedWatchPolicy {
        ExpandedWatchPolicy(afterReveal: afterReveal, grace: grace, dwell: dwell)
    }

    // MARK: - 普通展开后的离开检测

    func testHoverExpandCollapsesAfterDwellOutside() {
        var p = policy(afterReveal: false)
        XCTAssertEqual(p.step(now: 0, mouseInside: false, mouseDown: false), .keep)   // 开始计时
        XCTAssertEqual(p.step(now: 0.1, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 0.22, mouseInside: false, mouseDown: false), .collapse)
    }

    func testReturningInsideResetsDwell() {
        var p = policy(afterReveal: false)
        _ = p.step(now: 0, mouseInside: false, mouseDown: false)
        _ = p.step(now: 0.15, mouseInside: true, mouseDown: false)      // 回到窗内
        XCTAssertEqual(p.step(now: 0.30, mouseInside: false, mouseDown: false), .keep)  // 从这一刻重新起算
        // 若 dwell 是从最初的 0 起算,这里早就该收了——断言的正是"回窗内会清零"
        XCTAssertEqual(p.step(now: 0.30 + dwell + past, mouseInside: false, mouseDown: false), .collapse)
    }

    func testMouseDownOutsideCollapsesImmediately() {
        var p = policy(afterReveal: false)
        XCTAssertEqual(p.step(now: 0, mouseInside: false, mouseDown: true), .collapse)
    }

    func testMouseDownInsideKeeps() {
        // 在窗口里拖选文字不该把窗口收起来
        var p = policy(afterReveal: false)
        XCTAssertEqual(p.step(now: 0, mouseInside: true, mouseDown: true), .keep)
        XCTAssertEqual(p.step(now: 5, mouseInside: true, mouseDown: true), .keep)
    }

    // MARK: - 按住从窗内拖出去(2026-08-10 实测)

    /// 事故:从展开的窗口里往外拖内容(选文字越界、往外拖文件),越界的那一拍
    /// `mouseDown && !mouseInside` 成立,窗口被当成"点击窗外"立即收走。
    /// SPEC §7 说的是"**点击**窗外",而这是一次起点在窗内的按住——两者必须分得开。
    func testHoldingFromInsideAndDraggingOutKeeps() {
        var p = policy(afterReveal: false)
        XCTAssertEqual(p.step(now: 0, mouseInside: true, mouseDown: true), .keep)     // 窗内按下
        XCTAssertEqual(p.step(now: 0.1, mouseInside: true, mouseDown: true), .keep)
        // 越界:仍按着,不该收
        XCTAssertEqual(p.step(now: 0.2, mouseInside: false, mouseDown: true), .keep)
        // 一直按着拖在窗外,dwell 再久也不收(按住期间 dwell 本就被抑制)
        XCTAssertEqual(p.step(now: 5, mouseInside: false, mouseDown: true), .keep)
    }

    /// 在窗外松手后就回到常规规则:用户已经放下东西了,dwell 到点照收。
    func testReleasingOutsideAfterDragResumesDwell() {
        var p = policy(afterReveal: false)
        _ = p.step(now: 0, mouseInside: true, mouseDown: true)
        _ = p.step(now: 0.2, mouseInside: false, mouseDown: true)
        XCTAssertEqual(p.step(now: 0.3, mouseInside: false, mouseDown: false), .keep)   // 松手,起算 dwell
        XCTAssertEqual(p.step(now: 0.3 + dwell + past, mouseInside: false, mouseDown: false), .collapse)
    }

    /// 拖出去又拖回来再拖出去:第二次仍是同一按,依旧不算"点窗外"。
    func testDraggingBackAndOutAgainStillKeeps() {
        var p = policy(afterReveal: false)
        _ = p.step(now: 0, mouseInside: true, mouseDown: true)
        _ = p.step(now: 0.2, mouseInside: false, mouseDown: true)
        XCTAssertEqual(p.step(now: 0.4, mouseInside: true, mouseDown: true), .keep)
        XCTAssertEqual(p.step(now: 0.6, mouseInside: false, mouseDown: true), .keep)
    }

    /// 松手之后**新**按下的那一下,起点在窗外 → 恢复"点击窗外立即折叠"。
    /// 闩不能把这条 SPEC §7 的即时性一起吃掉。
    func testNewPressOutsideAfterDragStillCollapses() {
        var p = policy(afterReveal: false)
        _ = p.step(now: 0, mouseInside: true, mouseDown: true)
        _ = p.step(now: 0.2, mouseInside: false, mouseDown: true)
        _ = p.step(now: 0.3, mouseInside: false, mouseDown: false)     // 松手
        XCTAssertEqual(p.step(now: 0.35, mouseInside: false, mouseDown: true), .collapse)
    }

    /// 固定态:拖出去以及窗外点击都不触发自动收起。
    func testPinnedKeepsWhileDraggingOutAndOutsideClick() {
        var p = policy(afterReveal: false)
        p.setPinned(true)
        _ = p.step(now: 0, mouseInside: true, mouseDown: true)
        XCTAssertEqual(p.step(now: 0.2, mouseInside: false, mouseDown: true), .keep)
        _ = p.step(now: 0.3, mouseInside: false, mouseDown: false)
        XCTAssertEqual(p.step(now: 0.4, mouseInside: false, mouseDown: true), .keep)
    }

    // MARK: - 显式唤回三段式(SPEC §7)

    func testRevealWaitsForReleaseBeforeGrace() {
        // 点 Dock 那一下还没抬手:鼠标在窗外且按下,也不能收
        var p = policy(afterReveal: true)
        XCTAssertEqual(p.step(now: 0, mouseInside: false, mouseDown: true), .keep)
        XCTAssertEqual(p.step(now: 0.5, mouseInside: false, mouseDown: true), .keep)
    }

    func testRevealGraceExpiresThenNormalDwell() {
        var p = policy(afterReveal: true)
        _ = p.step(now: 0, mouseInside: false, mouseDown: true)       // 豁免期
        _ = p.step(now: 0.2, mouseInside: false, mouseDown: false)    // 松手 → 宽限期至 2.7
        XCTAssertEqual(p.step(now: 2.0, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 2.7, mouseInside: false, mouseDown: false), .keep)   // 期满,起算 dwell
        XCTAssertEqual(p.step(now: 2.7 + dwell + past, mouseInside: false, mouseDown: false), .collapse)
    }

    func testMovingInDuringGraceSwitchesToNormalRules() {
        var p = policy(afterReveal: true)
        _ = p.step(now: 0, mouseInside: false, mouseDown: false)     // 已松手 → 宽限期
        XCTAssertEqual(p.step(now: 1.0, mouseInside: true, mouseDown: false), .keep)   // 移入 → 转常规
        XCTAssertEqual(p.step(now: 1.1, mouseInside: false, mouseDown: false), .keep)  // 起算 dwell
        XCTAssertEqual(p.step(now: 1.1 + dwell + past, mouseInside: false, mouseDown: false), .collapse)
    }

    func testSnapshotPreservesRemainingRevealGraceAcrossRebuild() {
        var p = policy(afterReveal: true)
        _ = p.step(now: 0, mouseInside: false, mouseDown: false) // 宽限期至 2.5
        let snapshot = p.snapshot

        var rebuilt = ExpandedWatchPolicy(
            afterReveal: false,
            grace: grace,
            dwell: dwell,
            snapshot: snapshot
        )
        XCTAssertEqual(rebuilt.step(now: 2.4, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(rebuilt.step(now: 2.5, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(
            rebuilt.step(now: 2.5 + dwell + past, mouseInside: false, mouseDown: false),
            .collapse
        )
    }

    func testClickOutsideDuringGraceCollapses() {
        var p = policy(afterReveal: true)
        _ = p.step(now: 0, mouseInside: false, mouseDown: false)     // 进入宽限期
        XCTAssertEqual(p.step(now: 0.5, mouseInside: false, mouseDown: true), .collapse)
    }

    // MARK: - 固定展开(SPEC §2 pinMode)

    func testPinnedIgnoresLeaveAndOutsideClick() {
        var p = policy(afterReveal: false)
        p.setPinned(true)
        // 关掉的是自动收起:鼠标离开多久都不收
        XCTAssertEqual(p.step(now: 0, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 100, mouseInside: false, mouseDown: false), .keep)
        // 固定期间点击窗外也不触发自动收起,解除固定由显式固定入口负责
        XCTAssertEqual(p.step(now: 101, mouseInside: false, mouseDown: true), .keep)
    }

    func testUnpinningResumesNormalDwell() {
        var p = policy(afterReveal: false)
        p.setPinned(true)
        _ = p.step(now: 10, mouseInside: false, mouseDown: false)
        p.setPinned(false)
        XCTAssertEqual(p.step(now: 10, mouseInside: false, mouseDown: false), .keep)   // 重新起算
        XCTAssertEqual(p.step(now: 10 + dwell + past, mouseInside: false, mouseDown: false), .collapse)
    }

    func testPinningMidDwellCancelsPendingCollapse() {
        var p = policy(afterReveal: false)
        _ = p.step(now: 0, mouseInside: false, mouseDown: false)   // dwell 起算
        p.setPinned(true)
        XCTAssertEqual(p.step(now: 0.5, mouseInside: false, mouseDown: false), .keep)
        p.setPinned(false)
        // 取消固定后是全新的 dwell,不是接着之前那半截
        XCTAssertEqual(p.step(now: 0.5, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 0.5 + dwell + past, mouseInside: false, mouseDown: false), .collapse)
    }

    // MARK: - 焦点归属(2026-08-07 用户实测)

    /// 事故:展开后点一个盖在它上面的别的窗口,鼠标坐标仍落在我们的矩形里
    /// (判定只做几何包含、不管遮挡),于是判成"还在窗内",窗口再也收不起来。
    func testCollapsesWhenFocusMovesToAnotherApp() {
        var p = ExpandedWatchPolicy(afterReveal: false, grace: 2.5, dwell: 0.22)
        // 激活落地:目标 App 拿到前台
        XCTAssertEqual(p.step(now: 0, mouseInside: true, mouseDown: false, appActive: true), .keep)
        // 焦点交给别的 App —— 哪怕鼠标坐标还"在窗内",也要收起
        XCTAssertEqual(p.step(now: 0.1, mouseInside: true, mouseDown: false, appActive: false), .collapse)
    }

    func testDoesNotCollapseBeforeActivationLands() {
        // 展开会激活目标 App,但激活是异步的。没见过前台之前不得启用该规则,
        // 否则窗口会在展开动画途中把自己收掉。
        var p = ExpandedWatchPolicy(afterReveal: false, grace: 2.5, dwell: 0.22)
        for i in 0..<5 {
            XCTAssertEqual(
                p.step(now: Double(i) * 0.1, mouseInside: true, mouseDown: false, appActive: false),
                .keep, "第 \(i) 拍:激活尚未落地"
            )
        }
    }

    func testPinnedSurvivesFocusLoss() {
        // 固定 = "我要一边用别的一边看着它",切走焦点不该收
        var p = ExpandedWatchPolicy(afterReveal: false, grace: 2.5, dwell: 0.22)
        _ = p.step(now: 0, mouseInside: true, mouseDown: false, appActive: true)
        p.setPinned(true)
        XCTAssertEqual(p.step(now: 0.1, mouseInside: false, mouseDown: false, appActive: false), .keep)
        // 固定期间焦点切走和窗外点击都保持展开
        XCTAssertEqual(p.step(now: 0.2, mouseInside: false, mouseDown: true, appActive: false), .keep)
    }

    /// 外部唤回(SPEC §6.1)把宽限设成无限长:没移进来就一直不收,
    /// 而点窗外、焦点切走照收;移进来过一次就回到常规的移出计时
    func testUntimedRevealWaitsUntilEnteredOrLeft() {
        var p = ExpandedWatchPolicy(afterReveal: true, grace: .infinity, dwell: dwell)
        XCTAssertEqual(p.step(now: 0, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 600, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 601, mouseInside: true, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 602, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(p.step(now: 602 + dwell + past, mouseInside: false, mouseDown: false), .collapse)

        var clicked = ExpandedWatchPolicy(afterReveal: true, grace: .infinity, dwell: dwell)
        XCTAssertEqual(clicked.step(now: 0, mouseInside: false, mouseDown: false), .keep)
        XCTAssertEqual(clicked.step(now: 900, mouseInside: false, mouseDown: true), .collapse)

        var switched = ExpandedWatchPolicy(afterReveal: true, grace: .infinity, dwell: dwell)
        XCTAssertEqual(switched.step(now: 0, mouseInside: false, mouseDown: false, appActive: true), .keep)
        XCTAssertEqual(switched.step(now: 900, mouseInside: false, mouseDown: false, appActive: false), .collapse)
    }
}
