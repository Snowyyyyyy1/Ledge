import XCTest

// 「边缘」页的手感 / 动画档位。档位不另存配置,靠数值反推当前是哪一档,
// 所以最要紧的是:每一档都能被认回来、彼此不撞、且都落在读盘校验的范围内
// (否则选了一档,重启后被 ConfigBounds 夹掉,界面就变成「自定义」)。
final class EdgePresetsTests: XCTestCase {
    func testEveryFeelRoundTripsAndStaysInBounds() {
        for feel in EdgeFeel.allCases {
            XCTAssertEqual(
                EdgeFeel.matching(
                    hoverDelayMS: feel.hoverDelayMS, collapseDwellMS: feel.collapseDwellMS,
                    toleranceX: feel.tolerance, toleranceY: feel.tolerance
                ),
                feel
            )
            XCTAssertTrue(ConfigBounds.hoverDelayMS.contains(feel.hoverDelayMS))
            XCTAssertTrue(ConfigBounds.collapseDwellMS.contains(feel.collapseDwellMS))
            XCTAssertTrue(ConfigBounds.hoverTolerance.contains(feel.tolerance))
        }
    }

    func testMixedValuesAreCustom() {
        let quick = EdgeFeel.quick, steady = EdgeFeel.steady
        XCTAssertNil(EdgeFeel.matching(
            hoverDelayMS: quick.hoverDelayMS, collapseDwellMS: steady.collapseDwellMS,
            toleranceX: quick.tolerance, toleranceY: quick.tolerance
        ))
        // 两个方向的容差分开调过,也不算任何一档
        XCTAssertNil(EdgeFeel.matching(
            hoverDelayMS: quick.hoverDelayMS, collapseDwellMS: quick.collapseDwellMS,
            toleranceX: quick.tolerance, toleranceY: steady.tolerance
        ))
    }

    func testFeelsGetSlowerInOrder() {
        let feels = EdgeFeel.allCases
        XCTAssertEqual(feels, [.quick, .balanced, .steady])
        for (a, b) in zip(feels, feels.dropFirst()) {
            XCTAssertLessThan(a.hoverDelayMS, b.hoverDelayMS)
            XCTAssertLessThan(a.collapseDwellMS, b.collapseDwellMS)
            XCTAssertLessThan(a.tolerance, b.tolerance)
        }
    }

    func testEveryMotionRoundTripsAndStaysInBounds() {
        for motion in EdgeMotion.allCases {
            XCTAssertEqual(EdgeMotion.matching(motion.milliseconds), motion)
            XCTAssertTrue(ConfigBounds.slideDurationMS.contains(motion.milliseconds))
        }
        XCTAssertEqual(EdgeMotion.off.milliseconds, 0)
        XCTAssertNil(EdgeMotion.matching(150))
    }
}
