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
}
