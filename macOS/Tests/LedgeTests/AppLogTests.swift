import XCTest

final class AppLogTests: XCTestCase {
    func testNormalizedLinesRemoveDecorationsAndKeepComponent() {
        let lines = AppLog.normalizedLines("⚠️ [Session] app#42 吸附到 right\n📐 [Trace] 写入完成 ⏱️")

        XCTAssertEqual(lines, [
            "[Session] app#42 吸附到 right",
            "[Trace] 写入完成"
        ])
    }

    func testNormalizedLinesDropBlankLines() {
        XCTAssertEqual(AppLog.normalizedLines("\n📌\n  [App] ready  \n"), ["[App] ready"])
    }

    func testNormalizedLinesFastPathForPlainASCIIAndCJK() {
        let plain = "  [Coordinator] pid=1234 expand completed in 18ms (窗口展开完成)  "
        XCTAssertEqual(
            AppLog.normalizedLines(plain),
            ["[Coordinator] pid=1234 expand completed in 18ms (窗口展开完成)"]
        )
    }

    func testNormalizedLinesStripCombiningMarksFormatAndModifierSymbols() {
        // So (emoji), Mn (U+FE0F variation selector, U+0301 combining acute), Cf (U+200D ZWJ), Sk (^ and `)
        let decorated = "🛟\u{200D} [Rescue] cafe\u{0301} ^ok` \u{200B}done"
        XCTAssertEqual(AppLog.normalizedLines(decorated), ["[Rescue] cafe ok done"])
    }
}
