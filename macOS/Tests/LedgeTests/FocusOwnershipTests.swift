import XCTest

// "这个窗口此刻在屏内可用吗"——四条 bug 共用的判据(SPEC §5/§6)。
// 错法同样是静默的:判宽了就把键盘留在屏外,判严了就凭空弹出没人要的窗口。
final class FocusOwnershipTests: XCTestCase {
    /// 主屏可用区(AX 左上原点),另一块屏在它右边
    private let main = CGRect(x: 0, y: 0, width: 1728, height: 1084)
    private let second = CGRect(x: 1728, y: 324, width: 1600, height: 1000)
    private var screens: [CGRect] { [main, second] }

    private func window(
        _ id: CGWindowID, _ frame: CGRect,
        stowed: Bool = false, expanded: Bool = false, displayed: Bool = true
    ) -> FocusOwnership.Window {
        FocusOwnership.Window(
            id: id, frame: frame, isStowed: stowed, isExpanded: expanded, isDisplayed: displayed
        )
    }

    private let onScreen = CGRect(x: 200, y: 300, width: 656, height: 422)
    /// 实测的收纳位:窗口整个躺在主屏左边
    private let stowedLeft = CGRect(x: -655, y: 300, width: 656, height: 422)
    /// 实测的收纳位:副屏右缘外,屏内只剩 1px
    private let stowedRight = CGRect(x: 3327, y: 354, width: 656, height: 422)

    // MARK: - 单个窗口的可用性

    func testOnScreenWindowIsUsable() {
        XCTAssertTrue(FocusOwnership.isUsable(window(1, onScreen), visibleScreens: screens))
    }

    func testWindowOnSecondScreenIsUsable() {
        let frame = CGRect(x: 2000, y: 400, width: 656, height: 422)
        XCTAssertTrue(FocusOwnership.isUsable(window(1, frame), visibleScreens: screens))
    }

    /// 收纳态按定义在屏外。几何在展开/收起动画途中会说反话,不能拿它当依据
    func testStowedWindowIsNeverUsableEvenIfGeometrySaysOtherwise() {
        XCTAssertFalse(FocusOwnership.isUsable(window(1, onScreen, stowed: true), visibleScreens: screens))
    }

    /// 反过来:展开态一律可用。收起动画刚起步时窗口还大半在屏上,收尾时已经全在屏外——
    /// 交还前台恰好发生在这段时间里,按几何判会把刚展开的窗口判成"接不住键盘"
    func testExpandedWindowIsUsableEvenMidAnimation() {
        let midFlight = CGRect(x: -600, y: 300, width: 656, height: 422)
        XCTAssertTrue(FocusOwnership.isUsable(window(1, midFlight, expanded: true), visibleScreens: screens))
    }

    func testFullyOffScreenWindowIsNotUsable() {
        XCTAssertFalse(FocusOwnership.isUsable(window(1, stowedLeft), visibleScreens: screens))
    }

    /// 屏内只剩 1px 的收纳窗口:用户既看不见也抓不住
    func testSliverOnScreenIsNotUsable() {
        XCTAssertFalse(FocusOwnership.isUsable(window(1, stowedRight), visibleScreens: screens))
    }

    func testWindowJustOverTheSpanThresholdIsUsable() {
        let span = FocusOwnership.minimumUsableSpan
        let frame = CGRect(x: main.maxX - span, y: 100, width: 656, height: 422)
        XCTAssertTrue(FocusOwnership.isUsable(window(1, frame), visibleScreens: screens))
    }

    func testWindowJustUnderTheSpanThresholdIsNotUsable() {
        let span = FocusOwnership.minimumUsableSpan
        // 主屏右缘露出 span-1,而副屏在 y=324 起才有,这条窄缝够不着任何一块屏的门槛
        let frame = CGRect(x: main.maxX - (span - 1), y: 0, width: 656, height: 100)
        XCTAssertFalse(FocusOwnership.isUsable(window(1, frame), visibleScreens: screens))
    }

    /// 最小化 / ⌘H 隐藏 / 在别的 Space:几何仍是屏内,可用户根本够不着
    /// (2026-08-09 实测:这三种都不在 `.optionOnScreenOnly` 集合里)
    func testUndisplayedWindowIsNotUsable() {
        XCTAssertFalse(FocusOwnership.isUsable(window(1, onScreen, displayed: false), visibleScreens: screens))
    }

    func testNoScreensMeansNothingIsUsable() {
        XCTAssertFalse(FocusOwnership.isUsable(window(1, onScreen), visibleScreens: []))
    }

    // MARK: - 裁决

    func testFocusOnVisibleWindowIsUsable() {
        let verdict = FocusOwnership.resolve(
            reported: 1, windows: [window(1, onScreen)], visibleScreens: screens
        )
        XCTAssertEqual(verdict, .usable(1))
    }

    /// 问题 1a:收纳了 w1,焦点还钉在它上面,而 w2 完整地在屏上
    func testFocusOnStowedWindowFallsBackToVisibleSibling() {
        let verdict = FocusOwnership.resolve(
            reported: 1,
            windows: [window(1, stowedLeft, stowed: true), window(2, onScreen)],
            visibleScreens: screens
        )
        XCTAssertEqual(verdict, .stale(usable: 2))
    }

    /// 问题 1b:被选中交还前台的 App,自己的 key window 也躺在屏外且再无别的窗口
    func testAppWithOnlyStowedWindowsCannotHoldKeyboard() {
        let verdict = FocusOwnership.resolve(
            reported: 2,
            windows: [window(1, stowedLeft, stowed: true), window(2, stowedRight, stowed: true)],
            visibleScreens: screens
        )
        XCTAssertEqual(verdict, .unusable(reported: 2))
    }

    /// 焦点在面板/工作表上(不在标准窗口列表里)→ 它不可能算可用,退到可见的标准窗口
    func testFocusOnNonStandardWindowFallsBackToVisibleWindow() {
        let verdict = FocusOwnership.resolve(
            reported: 99, windows: [window(1, onScreen)], visibleScreens: screens
        )
        XCTAssertEqual(verdict, .stale(usable: 1))
    }

    /// 读不到焦点,且没有可用窗口——唤回正是为这个状态存在的
    func testUnknownFocusWithNoUsableWindow() {
        let verdict = FocusOwnership.resolve(
            reported: nil, windows: [window(1, stowedLeft, stowed: true)], visibleScreens: screens
        )
        XCTAssertEqual(verdict, .unusable(reported: nil))
    }

    func testNoWindowsAtAll() {
        XCTAssertEqual(
            FocusOwnership.resolve(reported: nil, windows: [], visibleScreens: screens),
            .unusable(reported: nil)
        )
    }

    /// 多个可用窗口时取列表里的第一个 = 取最前的那个(调用方按 z 序喂进来)。
    /// 实测 2026-08-09:8 个窗口的 TextEdit 里,收纳与交还键盘都落在最前的那个可见窗口上,
    /// 而不是背后某一个——"眼前这个"必须名副其实。
    func testStaleFocusPicksFrontmostUsableWindow() {
        let verdict = FocusOwnership.resolve(
            reported: 1,
            windows: [
                window(1, stowedLeft, stowed: true),
                window(2, onScreen),
                window(3, CGRect(x: 900, y: 300, width: 400, height: 300)),
            ],
            visibleScreens: screens
        )
        XCTAssertEqual(verdict, .stale(usable: 2))
    }

    /// 展开态的受管窗口就是"用户此刻在用的那个",不该被当成陈旧焦点
    func testFocusOnExpandedManagedWindowIsUsable() {
        let verdict = FocusOwnership.resolve(
            reported: 1,
            windows: [window(1, onScreen, expanded: true), window(2, stowedRight, stowed: true)],
            visibleScreens: screens
        )
        XCTAssertEqual(verdict, .usable(1))
    }
}
