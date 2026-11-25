import XCTest

final class IndicatorHoverPolicyTests: XCTestCase {
    private func decision(
        placement: Placement = .snapped(.left),
        generationMatches: Bool = true,
        mirrorIsPersistent: Bool = false,
        mirrorIsPersistentPending: Bool = false,
        mouseDown: Bool = false,
        clickCollapseLockActive: Bool = false
    ) -> IndicatorHoverPolicy.Decision {
        IndicatorHoverPolicy.decision(
            placement: placement,
            generationMatches: generationMatches,
            mirrorIsPersistent: mirrorIsPersistent,
            mirrorIsPersistentPending: mirrorIsPersistentPending,
            mouseDown: mouseDown,
            clickCollapseLockActive: clickCollapseLockActive
        )
    }

    func testCompletedHoverRequestsRealWindowExpansion() {
        XCTAssertEqual(decision(), .expand)
    }

    func testHoverCannotExpandAfterStateChanges() {
        XCTAssertEqual(decision(placement: .expanded(.left)), .ignore)
        XCTAssertEqual(decision(generationMatches: false), .ignore)
    }

    func testHoverCannotExpandWhileMirrorIsPersistentOrPending() {
        XCTAssertEqual(decision(mirrorIsPersistent: true), .ignore)
        XCTAssertEqual(decision(mirrorIsPersistentPending: true), .ignore)
    }

    func testMouseDownCancelsPendingHoverReveal() {
        XCTAssertEqual(decision(mouseDown: true), .ignore)
    }

    func testClickCollapseLockBlocksHoverUntilPointerLeavesIndicator() {
        XCTAssertEqual(decision(clickCollapseLockActive: true), .ignore)
    }
}
