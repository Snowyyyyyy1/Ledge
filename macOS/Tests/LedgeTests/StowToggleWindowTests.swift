import XCTest

// 快捷键"再按一次放回"的回撤窗口(SPEC §4)。
// 它挡的是一个自造的陷阱:收纳会把前台交还走,于是第二次按键本会打到别的 App,
// 连按两下变成"收起两个窗口"。
final class StowToggleWindowTests: XCTestCase {
    func testSecondPressWithinGraceUndoesTheSameWindow() {
        XCTAssertTrue(StowToggleWindow.shouldUndoLastStow(stowedAt: 100, now: 100.3))
        XCTAssertTrue(StowToggleWindow.shouldUndoLastStow(stowedAt: 100, now: 100 + StowToggleWindow.undoGrace))
    }

    /// 超出回撤窗口就该回到常规语义,不能永久劫持这个键
    func testLaterPressFallsBackToFrontmostWindow() {
        XCTAssertFalse(StowToggleWindow.shouldUndoLastStow(
            stowedAt: 100, now: 100 + StowToggleWindow.undoGrace + 0.01))
        XCTAssertFalse(StowToggleWindow.shouldUndoLastStow(stowedAt: 100, now: 300))
    }

    func testNoRecentStowMeansNormalRule() {
        XCTAssertFalse(StowToggleWindow.shouldUndoLastStow(stowedAt: nil, now: 100))
    }

    /// 时钟异常时宁可退回常规规则,也不要指向一个说不清的对象
    func testNegativeElapsedIsRejected() {
        XCTAssertFalse(StowToggleWindow.shouldUndoLastStow(stowedAt: 100, now: 99))
    }
}
