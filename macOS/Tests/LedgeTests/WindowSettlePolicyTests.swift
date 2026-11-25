import CoreGraphics
import XCTest

final class WindowSettlePolicyTests: XCTestCase {
    private func verdict(
        elapsed: TimeInterval = 0.2,
        offset: CGFloat = 500,
        unchanged: Int = 0
    ) -> WindowSettlePolicy.Verdict {
        WindowSettlePolicy.verdict(
            elapsed: elapsed, offsetFromTarget: offset, unchangedSamples: unchanged
        )
    }

    func testStillMovingKeepsWaiting() {
        XCTAssertEqual(verdict(elapsed: 0.2, offset: 500, unchanged: 1), .keepWaiting)
    }

    func testWithinToleranceIsLanded() {
        XCTAssertEqual(verdict(offset: SnapGeometry.landedTolerance), .landed)
        XCTAssertEqual(verdict(offset: 0), .landed)
    }

    /// 到位优先于超时:等满上限的那一拍如果已经到了,就是落地
    func testLandedWinsOverTimeout() {
        XCTAssertEqual(
            verdict(elapsed: WindowSettlePolicy.ceiling + 1, offset: 0, unchanged: 99), .landed
        )
    }

    /// 头几拍窗口还没开始动,不能当成"它停住了"
    func testStillDetectorDoesNotArmBeforeFloor() {
        XCTAssertEqual(
            verdict(
                elapsed: WindowSettlePolicy.stillArmsAfter - 0.01,
                unchanged: WindowSettlePolicy.stillSamples + 5
            ),
            .keepWaiting
        )
    }

    func testStalledAfterFloorWithEnoughUnchangedSamples() {
        XCTAssertEqual(
            verdict(
                elapsed: WindowSettlePolicy.stillArmsAfter,
                unchanged: WindowSettlePolicy.stillSamples
            ),
            .stalled
        )
    }

    /// 攒够拍数才算停;差一拍仍要继续等
    func testOneSampleShortKeepsWaiting() {
        XCTAssertEqual(
            verdict(
                elapsed: WindowSettlePolicy.stillArmsAfter + 0.5,
                unchanged: WindowSettlePolicy.stillSamples - 1
            ),
            .keepWaiting
        )
    }

    func testCeilingTimesOutWhileStillMoving() {
        XCTAssertEqual(verdict(elapsed: WindowSettlePolicy.ceiling, unchanged: 0), .timedOut)
    }

    func testSamePositionUsesEpsilonNotEquality() {
        XCTAssertTrue(WindowSettlePolicy.isSamePosition(.init(x: 10, y: 10), .init(x: 10.4, y: 9.6)))
        XCTAssertFalse(WindowSettlePolicy.isSamePosition(.init(x: 10, y: 10), .init(x: 11, y: 10)))
    }
}
