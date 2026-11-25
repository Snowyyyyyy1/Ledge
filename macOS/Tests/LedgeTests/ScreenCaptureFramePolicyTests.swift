import XCTest
@preconcurrency import ScreenCaptureKit

final class ScreenCaptureFramePolicyTests: XCTestCase {
    func testStartedAndCompleteFramesAreDisplayable() {
        XCTAssertEqual(
            ScreenCaptureFramePolicy.kind(
                status: NSNumber(value: SCFrameStatus.started.rawValue)
            ),
            .displayable
        )
        XCTAssertEqual(
            ScreenCaptureFramePolicy.kind(
                status: NSNumber(value: SCFrameStatus.complete.rawValue)
            ),
            .displayable
        )
    }

    func testIdleFramesAreHeartbeatsForStaticContent() {
        let status = NSNumber(value: SCFrameStatus.idle.rawValue)

        XCTAssertTrue(ScreenCaptureFramePolicy.accepts(status: status))
        XCTAssertEqual(ScreenCaptureFramePolicy.kind(status: status), .heartbeat)
    }

    func testMissingAndUnknownStatusesAreRejected() {
        XCTAssertFalse(ScreenCaptureFramePolicy.accepts(status: nil))
        XCTAssertFalse(
            ScreenCaptureFramePolicy.accepts(status: NSNumber(value: Int.max))
        )
    }
}
