import CoreGraphics
import XCTest

// 通知区域判定(SPEC §6)。原判据"命中到任何元素即算通知"对整块屏幕都成立,
// 日志里每一次随手点击都留下一个通知样本 —— 而通知触发不做归属校验,
// 一个误判样本能唤回任意 App 的窗口。
//
// 这里的取舍是不对称的:误判要挡,但**真通知点击一次都不能挡掉**(SPEC §7 既有能力)。
// 所以拿不到判据时一律放行。
final class NotificationHitPolicyTests: XCTestCase {
    /// 主屏物理 frame(AX 左上原点),实测值
    private let mainScreen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    /// 通知中心那个铺满整屏的宿主窗口:实测 window=41 layer=21 bounds=(0,0,1728,1117)。
    /// 它就是"屏幕正中的点击也算通知"的来源
    private let fullScreenHost = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    /// 复现日志里那条 `样本已命中「通知」但已过期(241666ms > 1200ms)`:
    /// 屏幕正中的普通点击落在宿主窗口上,原实现判"是"
    func testCenterScreenClickIsNotANotification() {
        XCTAssertFalse(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 900, y: 600), elementFrame: fullScreenHost, screen: mainScreen
        ))
    }

    /// 右缘带内、但命中的就是那个整屏宿主 —— 说明那儿其实什么都没有
    func testRightBandClickOnTheFullScreenHostIsNotANotification() {
        XCTAssertFalse(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 1500, y: 600), elementFrame: fullScreenHost, screen: mainScreen
        ))
    }

    /// 右缘带内、没有横幅时,AX 实际命中的是**菜单栏**而不是那个整屏宿主
    /// (2026-08-09 打点实测:(1600,800) → `AXMenuBar (0,0,1728,33)`)。
    /// 菜单栏高只有 33,按"宽高都占屏 90%"判它会漏过去 —— 这条钉住按宽度判。
    func testRightBandClickOnTheMenuBarIsNotANotification() {
        XCTAssertFalse(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 1600, y: 800),
            elementFrame: CGRect(x: 0, y: 0, width: 1728, height: 33), screen: mainScreen
        ))
    }

    /// 实测的真横幅几何:(1550,80) → `AXGroup (1368,49,344,58)`,必须放行
    func testMeasuredBannerGeometryIsANotification() {
        XCTAssertTrue(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 1550, y: 80),
            elementFrame: CGRect(x: 1368, y: 49, width: 344, height: 58), screen: mainScreen
        ))
    }

    /// 右上角的横幅:必须照旧放行
    func testBannerInTopRightIsANotification() {
        XCTAssertTrue(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 1550, y: 90),
            elementFrame: CGRect(x: 1368, y: 45, width: 344, height: 96),
            screen: mainScreen
        ))
    }

    /// 通知中心面板里的通知在屏幕下半部分,同样贴着右缘 —— 不能因为"横幅在顶上"就按高度切
    func testNotificationInTheOpenedPanelIsANotification() {
        XCTAssertTrue(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 1560, y: 820),
            elementFrame: CGRect(x: 1368, y: 780, width: 344, height: 80),
            screen: mainScreen
        ))
    }

    /// 桌面小组件也归通知中心进程所有(实测 window=74,(8,41,360,360),左上角),
    /// 元素尺寸跟横幅一个量级 —— 只有位置能把它分出去
    func testDesktopWidgetInTopLeftIsNotANotification() {
        XCTAssertFalse(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 100, y: 200),
            elementFrame: CGRect(x: 8, y: 41, width: 360, height: 360),
            screen: mainScreen
        ))
    }

    /// 元素几何读不到 = 这道判据给不出结论,不能拿它当拦阻理由
    func testUnreadableElementFrameInTheBandStillPasses() {
        XCTAssertTrue(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 1600, y: 120), elementFrame: nil, screen: mainScreen
        ))
    }

    /// 元素几何读不到,而且点还在带外 —— 位置这道判据自己就够
    func testUnreadableElementFrameOutsideTheBandIsRejected() {
        XCTAssertFalse(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 400, y: 600), elementFrame: nil, screen: mainScreen
        ))
    }

    /// 屏幕都反查不到时维持旧行为(放行)。这种情形实际不该发生,但不能因此挡掉通知
    func testUnknownScreenDoesNotBlock() {
        XCTAssertTrue(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 900, y: 600), elementFrame: fullScreenHost, screen: nil
        ))
    }

    /// 右缘带按**点所在那块屏**算,不是主屏。副屏实测 frame=(1728,324,1600,900)
    func testBandIsRelativeToTheScreenContainingThePoint() {
        let secondary = CGRect(x: 1728, y: 324, width: 1600, height: 900)
        let banner = CGRect(x: 2968, y: 370, width: 344, height: 96)
        XCTAssertTrue(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 3100, y: 400), elementFrame: banner, screen: secondary
        ))
        // 同一个 x 在主屏坐标里早就出带了,在副屏上却是屏幕中间
        XCTAssertFalse(NotificationHitPolicy.isNotificationHit(
            point: CGPoint(x: 2400, y: 400), elementFrame: banner, screen: secondary
        ))
    }
}
