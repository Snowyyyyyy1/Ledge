import CoreGraphics
import XCTest

// 崩溃重启后的几何收编(SPEC §8,2026-08-10 实测立论)。
//
// 实测事实:TextEdit 窗口收纳在 x=1727(600 宽,主屏 1728),`kill -9` 之后重开,
// 窗口原样回到 x=1727。PID 与 windowID 都换了,几何没变——收编能成立正是因为这一点。
final class RescueClaimTests: XCTestCase {

    private let display = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    private let visible = [CGRect(x: 0, y: 33, width: 1728, height: 1084)]

    private func record(
        size: CGSize = CGSize(width: 600, height: 500), y: CGFloat = 250,
        display: CGRect? = nil
    ) -> RescueRecord {
        RescueRecord(
            bundleID: "com.apple.TextEdit",
            windowID: 2720,
            pid: 42270,
            // 记录里的 origin.x 不可靠:`commitWindowID` 两个调用点传的 frame 不同
            // (实测抓到过 0 也抓到过 1050)。收编只用 size 与 minY,正是因为这个。
            visibleFrame: CGRect(origin: CGPoint(x: 0, y: y), size: size),
            safeRestoreOrigin: CGPoint(x: 1128, y: y),
            displayFrame: display ?? self.display,
            updatedAt: Date().timeIntervalSince1970
        )
    }

    // MARK: - 正例

    func testClaimsWindowLeftAtRightEdgeStowOrigin() {
        // 主屏右缘收纳位 = 1728 - 1 = 1727
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 1727, y: 250, width: 600, height: 500)
        )
        XCTAssertEqual(
            RescueClaim.claim(record: record(), candidates: [candidate], visibleFrames: visible),
            candidate
        )
    }

    func testClaimsWindowAtLeftEdgeStowOrigin() {
        // 左缘收纳位 = 0 - 600 + 1 = -599
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: -599, y: 250, width: 600, height: 500)
        )
        XCTAssertEqual(
            RescueClaim.claim(record: record(), candidates: [candidate], visibleFrames: visible),
            candidate
        )
    }

    func testToleratesSmallDrift() {
        // App 恢复时按自己的规则微调:边 ±24pt、尺寸 ±8pt 之内仍然认
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 1727 - 20, y: 250, width: 604, height: 496)
        )
        XCTAssertNotNil(
            RescueClaim.claim(record: record(), candidates: [candidate], visibleFrames: visible)
        )
    }

    // MARK: - 反例(误伤面)

    func testRejectsReachableWindow() {
        // 够得着的窗口不需要救。这是把误伤压到近乎为零的那一条:
        // 用户不会特意把窗口摆在屏内只剩不到 80×40 的地方。
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 1100, y: 250, width: 600, height: 500)
        )
        XCTAssertNil(
            RescueClaim.claim(record: record(), candidates: [candidate], visibleFrames: visible)
        )
    }

    func testRejectsWrongSize() {
        // 尺寸是跨重启最稳的指纹:对不上就不是它
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 1727, y: 250, width: 900, height: 500)
        )
        XCTAssertNil(
            RescueClaim.claim(record: record(), candidates: [candidate], visibleFrames: visible)
        )
    }

    func testRejectsOffscreenWindowAwayFromStowEdge() {
        // 屏外但不在收纳边(例如整块被丢到 x=3327 的常驻窗口)不认
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 3327, y: 250, width: 600, height: 500)
        )
        XCTAssertNil(
            RescueClaim.claim(record: record(), candidates: [candidate], visibleFrames: visible)
        )
    }

    func testRejectsWhenDisplayTopologyChanged() {
        // 记录的显示器已经不在了:算出来的收纳边对不上,宁可不认
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 1727, y: 250, width: 600, height: 500)
        )
        let stale = record(display: CGRect(x: 5000, y: 0, width: 1600, height: 1000))
        XCTAssertNil(
            RescueClaim.claim(record: stale, candidates: [candidate], visibleFrames: visible)
        )
    }

    func testRejectsZeroSizedRecord() {
        let candidate = RescueClaim.Candidate(
            windowID: 2776, frame: CGRect(x: 1727, y: 250, width: 0, height: 0)
        )
        let empty = record(size: .zero)
        XCTAssertNil(
            RescueClaim.claim(record: empty, candidates: [candidate], visibleFrames: visible)
        )
    }

    // MARK: - 多候选

    func testPicksNearestByRecordedY() {
        // 同 App 同尺寸的多个窗口都停在收纳边:按记录的纵向位置就近认
        let far = RescueClaim.Candidate(
            windowID: 3001, frame: CGRect(x: 1727, y: 600, width: 600, height: 500)
        )
        let near = RescueClaim.Candidate(
            windowID: 3002, frame: CGRect(x: 1727, y: 260, width: 600, height: 500)
        )
        XCTAssertEqual(
            RescueClaim.claim(record: record(), candidates: [far, near], visibleFrames: visible),
            near
        )
    }

    func testEmptyCandidatesYieldNil() {
        XCTAssertNil(RescueClaim.claim(record: record(), candidates: [], visibleFrames: visible))
    }
}
