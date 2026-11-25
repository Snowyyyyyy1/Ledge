import XCTest

final class WindowAnimationBackendTests: XCTestCase {
    func testClassicAXRemainsTheDefaultCase() {
        XCTAssertEqual(WindowAnimationBackend.default, .classicAX)
        XCTAssertEqual(WindowAnimationBackendPersistence.defaultValue, .classicAX)
        XCTAssertEqual(WindowAnimationBackend(rawValue: "classicAX"), .classicAX)
    }

    func testOverlayBackendRoundTripsItsPersistedValue() {
        XCTAssertEqual(
            WindowAnimationBackend(rawValue: WindowAnimationBackend.screenCaptureOverlay.rawValue),
            .screenCaptureOverlay
        )
    }
}
