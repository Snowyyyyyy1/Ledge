import XCTest

final class WindowProxyFrameHealthTests: XCTestCase {
    func testMissingTimestampDoesNotAbortBeforeFirstFrame() {
        XCTAssertFalse(
            WindowProxyFrameHealth.isStalled(lastFrameAt: nil, now: 10, timeout: 0.24)
        )
    }

    func testFreshFrameIsHealthy() {
        XCTAssertFalse(
            WindowProxyFrameHealth.isStalled(lastFrameAt: 10, now: 10.239, timeout: 0.24)
        )
    }

    func testStaleFrameAbortsAtTheConfiguredBoundary() {
        XCTAssertTrue(
            WindowProxyFrameHealth.isStalled(lastFrameAt: 10, now: 10.24, timeout: 0.24)
        )
    }

    func testNonPositiveTimeoutNeverAborts() {
        XCTAssertFalse(
            WindowProxyFrameHealth.isStalled(lastFrameAt: 10, now: 20, timeout: 0)
        )
    }
}

final class WindowProxyContentModeTests: XCTestCase {
    func testFrozenArmRequiresExplicitDebugOptIn() {
        XCTAssertEqual(WindowProxyContentMode(environment: [:], diagnosticsEnabled: true), .live)
        XCTAssertEqual(WindowProxyContentMode(
            environment: ["LEDGE_PROXY_CONTENT_MODE": "invalid"], diagnosticsEnabled: true
        ), .live)
        XCTAssertEqual(WindowProxyContentMode(
            environment: ["LEDGE_PROXY_CONTENT_MODE": "frozen"], diagnosticsEnabled: true
        ), .frozen)
    }

    func testReleaseIgnoresFrozenEnvironment() {
        XCTAssertEqual(WindowProxyContentMode(
            environment: ["LEDGE_PROXY_CONTENT_MODE": "frozen"], diagnosticsEnabled: false
        ), .live)
    }

    func testFrozenArmAcceptsOnlyItsFirstDisplayableFrame() {
        XCTAssertTrue(WindowProxyContentMode.frozen.shouldUpdate(hasDisplayableFrame: false))
        XCTAssertFalse(WindowProxyContentMode.frozen.shouldUpdate(hasDisplayableFrame: true))
    }

    func testLiveArmContinuesAcceptingFrames() {
        XCTAssertTrue(WindowProxyContentMode.live.shouldUpdate(hasDisplayableFrame: false))
        XCTAssertTrue(WindowProxyContentMode.live.shouldUpdate(hasDisplayableFrame: true))
    }
}
