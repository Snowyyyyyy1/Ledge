import XCTest

// 唤回意图的归属(SPEC §6)。
// 这条规则挡的是一类**跨 App 串门**:点 A 的图标却让 B 弹了出来。
// 它原先只被 0.55s 寿命偶然挡住,所以这里钉的是"与时间无关"。
final class RevealIntentPolicyTests: XCTestCase {
    private let a = "com.tencent.xinWeChat"
    private let b = "one.ayugram.AyuGramDesktop"

    func testDockClickIsConsumableOnlyByTheAppWhoseIconWasClicked() {
        XCTAssertTrue(RevealIntentPolicy.canConsume(dockItemBundleID: a, activatedBundleID: a))
        XCTAssertFalse(RevealIntentPolicy.canConsume(dockItemBundleID: a, activatedBundleID: b))
    }

    /// 通知与 cmd-tab 没有"目标是谁"的信息,不设限——这是能力边界,不能假装知道
    func testNonDockTriggersAreUnbound() {
        XCTAssertTrue(RevealIntentPolicy.canConsume(dockItemBundleID: nil, activatedBundleID: a))
        XCTAssertTrue(RevealIntentPolicy.canConsume(dockItemBundleID: nil, activatedBundleID: b))
    }

    /// 读不到激活方身份时不得放行:宁可不弹,也不能弹错一个
    func testUnknownActivatedAppCannotConsumeADockClick() {
        XCTAssertFalse(RevealIntentPolicy.canConsume(dockItemBundleID: a, activatedBundleID: nil))
    }
}
