import Foundation
import XCTest

// 读盘校验(SPEC §5 的时序参数)。滑块拦不住 `defaults write` 和损坏的 plist,
// 而这几个值失控的后果都不是"看着不对"级别的:悬停容差铺满屏幕 = 窗口永远收不起来。
//
// 这里最容易写错的两处,各自钉了用例:
// - **0 与"没设过"必须分开**。0 对每一项都是合法值(滑动时长 0 = 关掉动画),
//   而 `defaults.integer(forKey:)` 对这两种情形返回的都是 0;
// - **NaN 夹不住**。`min`/`max` 会把 NaN 原样传出去,不加 `isFinite` 这道闸,
//   容差就成了 NaN,之后每一次几何比较都是假。
final class ConfigBoundsTests: XCTestCase {
    private let suiteName = "com.snowyy.ledge.ConfigBoundsTests"
    private var defaults: UserDefaults!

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

    // MARK: - 整数项

    func testLegalIntPassesThroughUntouched() {
        defaults.set(150, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS), 150)
    }

    func testIntAboveUpperBoundIsClampedToUpperBound() {
        defaults.set(999_999, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.slideDurationMS), 500)
    }

    func testNegativeIntIsClampedToLowerBound() {
        defaults.set(-1, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.collapseDwellMS), 0)
    }

    func testBoundsAreInclusive() {
        defaults.set(800, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS), 800)
    }

    /// 未设置 → nil,调用方保留属性的默认值(150/220/…),而不是被拉到下界 0
    func testMissingIntKeyYieldsNil() {
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS))
    }

    /// 显式 0 是用户表达过的意图(滑动时长 0 = 关掉动画),不能和"没设过"混为一谈
    func testExplicitZeroIntStaysZero() {
        defaults.set(0, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.slideDurationMS), 0)
    }

    /// 非整数内容必须返回 nil,不能借 `integer(forKey:)` 的默认 0 混入合法配置。
    /// 数组和字典单列,因为损坏的 plist 可能交出这些合法的 property-list 容器。
    func testNonIntegerIntValueYieldsNil() {
        defaults.set("garbage", forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS))
        defaults.set(["a"], forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS))
        defaults.set(["a": 1], forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS))
    }

    func testFloatingPointIntValueYieldsNil() {
        defaults.set(150.0, forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS))
    }

    func testBooleanIntValueYieldsNil() {
        defaults.set(true, forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverDelayMS))
    }

    // MARK: - 浮点项

    func testLegalDoublePassesThroughUntouched() {
        defaults.set(12.0, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance), 12.0)
    }

    /// 容差 5000pt 就是"热区铺满整块屏幕",鼠标去哪儿都算还在窗口上
    func testDoubleAboveUpperBoundIsClampedToUpperBound() {
        defaults.set(5000.0, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance), 100)
    }

    func testNegativeDoubleIsClampedToLowerBound() {
        defaults.set(-30.0, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance), 0)
    }

    /// NaN 不属于"太大/太小"任何一边,`min`/`max` 夹不住它 —— 只能整条退回默认值
    func testNaNYieldsNil() {
        defaults.set(Double.nan, forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
    }

    /// ±∞ 走同一条规则。虽然它俩 clamp 得动,但"无穷大的容差"同样不是谁表达过的意图
    func testInfinitiesYieldNil() {
        defaults.set(Double.infinity, forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
        defaults.set(-Double.infinity, forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
    }

    func testMissingDoubleKeyYieldsNil() {
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
    }

    func testExplicitZeroDoubleStaysZero() {
        defaults.set(0.0, forKey: "k")
        XCTAssertEqual(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance), 0)
    }

    /// `double(forKey:)` 会把字符串、布尔和容器静默转成数字;损坏配置不能借此混入合法值。
    func testNonNumericDoubleValueYieldsNil() {
        defaults.set("12.5", forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
        defaults.set(true, forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
        defaults.set(["value"], forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
        defaults.set(["value": 12.5], forKey: "k")
        XCTAssertNil(ConfigBounds.value(defaults, forKey: "k", in: ConfigBounds.hoverTolerance))
    }

    // MARK: - 与 AppConfig 默认值的一致性

    /// `AppConfig` 的属性默认值(同时也是 `resetInteractionDefaults()` 写回的那五个数)
    /// 必须落在界内。上下界一旦收窄到默认值以下,"未设置时用默认值"就会交出一个
    /// 刚被声明为非法的值,而重置按钮会往盘上写一个下次启动才被夹掉的数——
    /// 用户看到的是"重置完再打开,数字自己变了"
    func testAppConfigDefaultsAreInsideTheBounds() {
        XCTAssertTrue(ConfigBounds.hoverDelayMS.contains(150))
        XCTAssertTrue(ConfigBounds.hoverTolerance.contains(12))
        XCTAssertTrue(ConfigBounds.collapseDwellMS.contains(220))
        XCTAssertTrue(ConfigBounds.slideDurationMS.contains(220))
        XCTAssertTrue(ConfigBounds.indicatorIconSize.contains(32))
    }

    // MARK: - 布尔项

    func testMissingBoolKeyYieldsNil() {
        XCTAssertNil(ConfigBounds.bool(defaults, forKey: "k"))
    }

    func testBoolValuesPassThroughUntouched() {
        defaults.set(true, forKey: "k")
        XCTAssertEqual(ConfigBounds.bool(defaults, forKey: "k"), true)
        defaults.set(false, forKey: "k")
        XCTAssertEqual(ConfigBounds.bool(defaults, forKey: "k"), false)
    }

    func testNonBoolValuesYieldNil() {
        defaults.set(1, forKey: "k")
        XCTAssertNil(ConfigBounds.bool(defaults, forKey: "k"))
        defaults.set(NSNumber(value: Int8(1)), forKey: "k")
        XCTAssertNil(ConfigBounds.bool(defaults, forKey: "k"))
        defaults.set("true", forKey: "k")
        XCTAssertNil(ConfigBounds.bool(defaults, forKey: "k"))
        defaults.set(["true"], forKey: "k")
        XCTAssertNil(ConfigBounds.bool(defaults, forKey: "k"))
    }
}
