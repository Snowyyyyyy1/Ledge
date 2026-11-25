import XCTest

final class WindowProxyEligibilityPolicyTests: XCTestCase {
    func testOptInBackendAllowsProxy() {
        XCTAssertTrue(
            WindowProxyEligibilityPolicy.shouldUseProxy(
                backend: .screenCaptureOverlay,
                slideAnimationEnabled: true
            )
        )
    }

    func testClassicBackendNeverUsesProxy() {
        XCTAssertFalse(
            WindowProxyEligibilityPolicy.shouldUseProxy(
                backend: .classicAX,
                slideAnimationEnabled: true
            )
        )
    }

    func testDisabledSlideAnimationNeverUsesProxy() {
        XCTAssertFalse(
            WindowProxyEligibilityPolicy.shouldUseProxy(
                backend: .screenCaptureOverlay,
                slideAnimationEnabled: false
            )
        )
    }
}
