import XCTest

// 外部唤回的契约(SPEC §6.1):字段怎么读、标题线索怎么挑窗口。
// 挑不出来时交给轮转——那一半是 StowRotation 的事,它有自己的测试。
final class ExternalRevealTests: XCTestCase {
    func testParsesAllFields() {
        let request = ExternalReveal.parse(["bundleID": "com.mitchellh.ghostty", "pid": 42, "titleHint": " Eave "])
        XCTAssertEqual(request, .init(bundleID: "com.mitchellh.ghostty", pid: 42, titleHint: "Eave"))
    }

    func testBundleIDIsRequiredAndAnEmptyHintIsNone() {
        XCTAssertNil(ExternalReveal.parse(["pid": 42]))
        XCTAssertNil(ExternalReveal.parse(nil))
        XCTAssertEqual(ExternalReveal.parse(["bundleID": "x", "titleHint": "  "])?.titleHint, nil)
    }

    func testOneTitleHitWinsCaseInsensitively() {
        let a = UUID(), b = UUID()
        XCTAssertEqual(ExternalReveal.match(hint: "eave", titles: [(a, "fringe — zsh"), (b, "~/Code/Eave")]), b)
    }

    /// 两个都含线索、一个都不含、没有线索:都说明不了要哪个,交给轮转
    func testNoSingleHitIsNoMatch() {
        let a = UUID(), b = UUID()
        XCTAssertNil(ExternalReveal.match(hint: "Code", titles: [(a, "~/Code/A"), (b, "~/Code/B")]))
        XCTAssertNil(ExternalReveal.match(hint: "Eave", titles: [(a, "zsh"), (b, nil)]))
        XCTAssertNil(ExternalReveal.match(hint: nil, titles: [(a, "Eave")]))
    }
}
