import XCTest

final class FocusIntentPolicyTests: XCTestCase {
    private let target: pid_t = 200
    private let other: pid_t = 300

    func testWritesFocusWhenTargetRemainsFrontmost() {
        XCTAssertTrue(
            FocusIntentPolicy.shouldWriteExpandFocus(expectedPID: target, frontmostPID: target)
        )
    }

    func testSkipsFocusWhenUserSwitchedToAnotherApp() {
        XCTAssertFalse(
            FocusIntentPolicy.shouldWriteExpandFocus(expectedPID: target, frontmostPID: other)
        )
    }

    func testSkipsFocusWhenFrontmostIsUnknown() {
        XCTAssertFalse(
            FocusIntentPolicy.shouldWriteExpandFocus(expectedPID: target, frontmostPID: nil)
        )
    }
}
