import XCTest

final class WindowAnimationPathPolicyTests: XCTestCase {
    func testEnhancedUserInterfaceUsesFixedLedgeFrameLoop() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.path(
                enhancedUI: true,
                slideAnimationEnabled: true
            ),
            .ledgeFrameLoop
        )
    }

    func testNonEnhancedUserInterfaceUsesSameFixedLedgeFrameLoop() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.path(
                enhancedUI: false,
                slideAnimationEnabled: true
            ),
            .ledgeFrameLoop
        )
    }

    func testUnknownEnhancedUserInterfaceUsesSameFixedLedgeFrameLoop() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.path(
                enhancedUI: nil,
                slideAnimationEnabled: true
            ),
            .ledgeFrameLoop
        )
    }

    func testObservedTargetTweenCannotSwitchTheAnimationOwner() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.path(
                observed: .targetAppCommit,
                enhancedUI: true,
                slideAnimationEnabled: true
            ),
            .ledgeFrameLoop
        )
    }

    func testDisabledSlideAnimationUsesSingleEndpointCommit() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.path(
                enhancedUI: true,
                slideAnimationEnabled: false
            ),
            .targetAppCommit
        )
    }

    func testResolveUsesFixedFrameLoopForClassicBackend() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.resolve(
                backend: .classicAX,
                slideAnimationEnabled: true,
                enhancedUI: true
            ),
            WindowAnimationPlan(
                path: .ledgeFrameLoop,
                enhancedUI: true,
                usesProxy: false,
                slideAnimationEnabled: true
            )
        )
    }

    func testResolveKeepsOverlayIndependentFromAnimationOwner() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.resolve(
                backend: .screenCaptureOverlay,
                slideAnimationEnabled: true,
                enhancedUI: true
            ),
            WindowAnimationPlan(
                path: .ledgeFrameLoop,
                enhancedUI: true,
                usesProxy: true,
                slideAnimationEnabled: true
            )
        )
    }

    func testResolveDisablesBothAnimatedPathsWhenSlideIsDisabled() {
        XCTAssertEqual(
            WindowAnimationPathPolicy.resolve(
                backend: .screenCaptureOverlay,
                slideAnimationEnabled: false,
                enhancedUI: false
            ),
            WindowAnimationPlan(
                path: .targetAppCommit,
                enhancedUI: false,
                usesProxy: false,
                slideAnimationEnabled: false
            )
        )
    }
}
