import XCTest

final class WindowAnimationBackendPersistenceTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suiteName = "com.snowyy.ledge.WindowAnimationBackendPersistenceTests"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testSaveAndLoadRoundTrip() {
        WindowAnimationBackendPersistence.save(.screenCaptureOverlay, to: defaults)

        XCTAssertEqual(
            WindowAnimationBackendPersistence.load(from: defaults),
            .screenCaptureOverlay
        )
    }

    func testMissingAndUnknownValuesUseClassicFallback() {
        XCTAssertEqual(
            WindowAnimationBackendPersistence.load(from: defaults),
            .classicAX
        )

        defaults.set("futureBackend", forKey: WindowAnimationBackendPersistence.key)
        XCTAssertEqual(
            WindowAnimationBackendPersistence.load(from: defaults),
            .classicAX
        )
    }

    func testSaveUsesTheStableDefaultsKey() {
        WindowAnimationBackendPersistence.save(.classicAX, to: defaults)

        XCTAssertEqual(
            defaults.string(forKey: "LedgeWindowAnimationBackend"),
            WindowAnimationBackend.classicAX.rawValue
        )
    }
}
