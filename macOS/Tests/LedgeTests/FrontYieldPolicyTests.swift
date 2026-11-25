import XCTest

// 收纳后键盘该交给谁(SPEC §5)。
// 这段规则的错法是静默的:交错人只是"焦点跳到奇怪的 App",交漏了则是"打字进了看不见的窗口"——
// 两种都不会报错,只能靠穷举把行为钉死。
//
// 这里只排候选次序;"这个 App 此刻接不接得住键盘"由 `FocusOwnership` 回答,
// 调用方按序试到第一个接得住的为止。
final class FrontYieldPolicyTests: XCTestCase {
    private let ledge: pid_t = 100
    private let wechat: pid_t = 200
    private let brave: pid_t = 300
    private let finder: pid_t = 400

    private func candidates(front: pid_t?, history: [pid_t]) -> [pid_t] {
        FrontYieldPolicy.candidates(
            stowedPID: wechat, frontmostPID: front, history: history, ownPID: ledge
        )
    }

    // MARK: - 需要交还

    func testYieldsToPreviousAppWhenStowedAppStillFront() {
        XCTAssertEqual(candidates(front: wechat, history: [wechat, brave, finder]), [wechat, brave, finder])
    }

    /// 激活历史里收纳 App 未必排在最前(例如它是被我们自己 activate 上去的)
    func testSkipsStowedAppAnywhereInHistory() {
        XCTAssertEqual(candidates(front: wechat, history: [brave, wechat, finder]), [wechat, brave, finder])
    }

    /// 收纳 App **自己排在最前**:它的另一个窗口可能还完整地在屏上,
    /// 此时把用户弹去一个毫不相干的 App 才是更大的打扰(实测:w2 就在 x=1500,前台却给了 Warp)
    func testStowedAppComesFirstSoItsOwnVisibleWindowWins() {
        XCTAssertEqual(candidates(front: wechat, history: [brave]).first, wechat)
    }

    // MARK: - 不该交还

    /// 用户已经自己走开了,再抢一次前台只会打断他
    func testNoYieldWhenAnotherAppIsAlreadyFront() {
        XCTAssertEqual(candidates(front: brave, history: [brave, wechat]), [])
    }

    func testNoYieldWhenFrontmostUnknown() {
        XCTAssertEqual(candidates(front: nil, history: [brave]), [])
    }

    /// 绝不交还给自己:Ledge 是附属 App,把前台给它等于把焦点丢进虚空
    func testNeverYieldsToSelf() {
        XCTAssertFalse(candidates(front: wechat, history: [ledge, wechat]).contains(ledge))
        XCTAssertEqual(candidates(front: wechat, history: [ledge, brave]), [wechat, brave])
    }

    /// 历史里没有别人时只剩收纳 App 自己:它若也接不住键盘,调用方就无处可交(候选耗尽)
    func testOnlyTheStowedAppRemainsWhenHistoryHasNoOtherApp() {
        XCTAssertEqual(candidates(front: wechat, history: [wechat]), [wechat])
        XCTAssertEqual(candidates(front: wechat, history: []), [wechat])
    }

    /// 收纳 App 在候选里只出现一次,否则第一轮判它接不住之后还会再试一次
    func testStowedAppIsNotDuplicated() {
        XCTAssertEqual(
            candidates(front: wechat, history: [wechat, brave, wechat]).filter { $0 == wechat }.count, 1
        )
    }

    // MARK: - 历史维护

    func testRecordingMovesAppToFrontWithoutDuplicating() {
        var history: [pid_t] = []
        FrontYieldPolicy.record(brave, into: &history)
        FrontYieldPolicy.record(wechat, into: &history)
        FrontYieldPolicy.record(brave, into: &history)
        XCTAssertEqual(history, [brave, wechat])
    }

    func testRecordingIsBounded() {
        var history: [pid_t] = []
        for pid in 1...(FrontYieldPolicy.historyLimit + 5) {
            FrontYieldPolicy.record(pid_t(pid), into: &history)
        }
        XCTAssertEqual(history.count, FrontYieldPolicy.historyLimit)
        // 丢的必须是最旧的那一端
        XCTAssertEqual(history.first, pid_t(FrontYieldPolicy.historyLimit + 5))
    }

    func testForgettingRemovesTerminatedApp() {
        var history: [pid_t] = [brave, wechat, finder]
        FrontYieldPolicy.forget(wechat, from: &history)
        XCTAssertEqual(history, [brave, finder])
    }

    // MARK: - 自致激活(交还引发的激活不是用户意图)

    func testSelfInducedMatchesMarkedPidWithinWindow() {
        XCTAssertTrue(FrontYieldPolicy.isSelfInduced(mark: (pid: brave, at: 100.0), activated: brave, now: 100.25))
    }

    func testSelfInducedMarkExpires() {
        // 交还的激活可能根本不来(目标已在前台/激活失败),陈旧标记不得永远压制
        XCTAssertFalse(FrontYieldPolicy.isSelfInduced(mark: (pid: brave, at: 100.0), activated: brave, now: 100.35))
    }

    func testSelfInducedIgnoresInterleavedOtherApp() {
        // 中间夹进来的别的 App 激活是真实用户行为,不该被压制
        XCTAssertFalse(FrontYieldPolicy.isSelfInduced(mark: (pid: brave, at: 100.0), activated: wechat, now: 100.1))
    }

    func testNoMarkMeansNoSuppression() {
        XCTAssertFalse(FrontYieldPolicy.isSelfInduced(mark: nil, activated: brave, now: 100.0))
    }
}

final class HandoffSnapshotTests: XCTestCase {
    private let stowed: pid_t = 200
    private let previous: pid_t = 300

    private func snapshot(epoch: UInt64 = 7) -> FrontYieldPolicy.HandoffSnapshot {
        FrontYieldPolicy.HandoffSnapshot(
            stowedPID: stowed, history: [stowed, previous], activationEpoch: epoch
        )
    }

    func testCommitsWhenFrontmostAndActivationEpochAreUnchanged() {
        XCTAssertTrue(
            FrontYieldPolicy.canCommitHandoff(
                snapshot(), currentFrontmostPID: stowed, currentActivationEpoch: 7
            )
        )
    }

    func testCancelsWhenUserActivatesAnotherAppDuringSettle() {
        XCTAssertFalse(
            FrontYieldPolicy.canCommitHandoff(
                snapshot(), currentFrontmostPID: previous, currentActivationEpoch: 8
            )
        )
    }

    func testCancelsWhenFrontmostCannotBeConfirmed() {
        XCTAssertFalse(
            FrontYieldPolicy.canCommitHandoff(
                snapshot(), currentFrontmostPID: nil, currentActivationEpoch: 7
            )
        )
    }

    func testAllowsTheTargetWeActivatedDuringFocusHandoff() {
        XCTAssertTrue(
            FrontYieldPolicy.canCommitHandoff(
                snapshot(),
                currentFrontmostPID: previous,
                currentActivationEpoch: 7,
                allowedFrontmostPID: previous
            )
        )
    }

    func testRejectsAnUnexpectedFrontmostAppBeforeActivationNotification() {
        XCTAssertFalse(
            FrontYieldPolicy.canCommitHandoff(
                snapshot(),
                currentFrontmostPID: 400,
                currentActivationEpoch: 7,
                allowedFrontmostPID: previous
            )
        )
    }
}
