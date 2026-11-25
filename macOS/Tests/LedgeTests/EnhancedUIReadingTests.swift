import ApplicationServices
import XCTest

final class EnhancedUIReadingTests: XCTestCase {
    private func reading(_ code: AXError?, _ value: Bool?) -> EnhancedUIReading {
        EnhancedUIReading(code: code, value: value, milliseconds: 0)
    }

    func testAppSayingFalseHandsTheAnimationToLedge() {
        XCTAssertEqual(reading(.success, false).judgement, false)
    }

    func testAppSayingTrueKeepsTheAnimationWithTheApp() {
        XCTAssertEqual(reading(.success, true).judgement, true)
    }

    func testMissingAttributeCountsAsNoEnhancedAnimation() {
        // Chromium / Electron 在我们没请求过增强无障碍之前就是这个形状。
        // 折成 false 会把动画所有权交给 Ledge 的逐帧路径 —— 那是 2026-09-10
        // 19:30:59 那次展开只落 3 帧的入口,所以这一档不能悄悄改掉。
        XCTAssertEqual(reading(.attributeUnsupported, nil).judgement, false)
        XCTAssertEqual(reading(.noValue, nil).judgement, false)
    }

    func testFailedReadsStayUnknownInsteadOfBecomingFalse() {
        // 读失败若是折成 false,一次超时就能把动画判给逐帧路径;未知必须与"非增强"分开
        for code in [AXError.cannotComplete, .invalidUIElement, .apiDisabled, .notImplemented, nil] {
            XCTAssertNil(reading(code, nil).judgement, String(describing: code))
        }
    }

    func testNonBooleanValueStaysUnknown() {
        XCTAssertNil(reading(.success, nil).judgement)
    }
}
