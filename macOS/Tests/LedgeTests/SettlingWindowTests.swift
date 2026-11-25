import XCTest

// 沉降期判定(由真机事故反推的回归防线):
// 一次唤醒 + 拔插,三个已吸附窗口在 6 秒内耗尽"连续 3 次抢不回就放弃"的额度,全部被交还。
final class SettlingWindowTests: XCTestCase {
    private let duration: TimeInterval = 20

    func testNotSettlingAtStartup() {
        // 刚启动没理由认为系统不稳定,否则开头 20 秒的真实对抗会被漏掉
        let w = SettlingWindow(duration: duration, now: 100)
        XCTAssertFalse(w.isSettling(at: 100))
    }

    func testEventStartsSettling() {
        var w = SettlingWindow(duration: duration, now: 100)
        w.noteEvent(at: 100)
        XCTAssertTrue(w.isSettling(at: 100))
        XCTAssertTrue(w.isSettling(at: 119.9))
        XCTAssertFalse(w.isSettling(at: 120.1))
    }

    func testConsecutiveEventsExtendWindow() {
        // 真机日志里拓扑事件连发:1 屏 → …6s… → 2 屏。
        // 后续事件必须顺延,否则第一次的沉降期会在还在抖动时就到期
        var w = SettlingWindow(duration: duration, now: 0)
        w.noteEvent(at: 100)
        w.noteEvent(at: 115)
        XCTAssertTrue(w.isSettling(at: 130), "第二次事件应把窗口顺延到 135")
        XCTAssertFalse(w.isSettling(at: 135.1))
    }

    func testRealIncidentTimelineWouldBeCovered() {
        // 复现事故时间线:唤醒(t=0)→ 拓扑1屏(t=0.1)→ 三轮审计(t≈2/4/6)→ 拓扑2屏(t≈6.5)
        var w = SettlingWindow(duration: duration, now: 0)
        w.noteEvent(at: 0)      // 唤醒
        w.noteEvent(at: 0.1)    // 拓扑变化(1 屏)
        for auditAt in [2.0, 4.0, 6.0] {
            XCTAssertTrue(w.isSettling(at: auditAt), "t=\(auditAt) 的审计不该计对抗次数")
        }
        w.noteEvent(at: 6.5)    // 拓扑变化(2 屏,外接屏接回)
        XCTAssertTrue(w.isSettling(at: 20), "接回后仍在沉降期")
        XCTAssertFalse(w.isSettling(at: 27), "彻底稳定后恢复计次")
    }
}
