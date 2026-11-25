import XCTest

final class AppLanguageTests: XCTestCase {

    func testSystemMeansRemoveTheKey() {
        // 跟随系统 = 移除 AppleLanguages,交还给系统决定;写空数组会让 App 变成无本地化
        XCTAssertNil(AppLanguage.system.appleLanguagesValue)
        XCTAssertEqual(AppLanguage.simplifiedChinese.appleLanguagesValue, ["zh-Hans"])
        XCTAssertEqual(AppLanguage.english.appleLanguagesValue, ["en"])
    }

    func testRegionSuffixedValuesStillResolve() {
        // 系统写入的值常带地区后缀。用相等匹配的话,用户选过的语言下次启动会显示成"跟随系统"
        XCTAssertEqual(AppLanguage.from(appleLanguages: ["zh-Hans-US"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.from(appleLanguages: ["zh-Hans"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage.from(appleLanguages: ["en-US"]), .english)
        XCTAssertEqual(AppLanguage.from(appleLanguages: ["en"]), .english)
    }

    func testOnlyFirstEntryDecides() {
        // AppleLanguages 是优先级列表,只有第一项决定实际语言
        XCTAssertEqual(AppLanguage.from(appleLanguages: ["en", "zh-Hans"]), .english)
    }

    func testUnknownOrMissingFallsBackToSystem() {
        XCTAssertEqual(AppLanguage.from(appleLanguages: nil), .system)
        XCTAssertEqual(AppLanguage.from(appleLanguages: []), .system)
        XCTAssertEqual(AppLanguage.from(appleLanguages: ["ja-JP"]), .system)
    }

    func testRoundTripThroughAppleLanguages() {
        for language in AppLanguage.allCases {
            XCTAssertEqual(AppLanguage.from(appleLanguages: language.appleLanguagesValue), language)
        }
    }

    func testExplicitLocaleIdentifierIsNilWhenFollowingSystem() {
        // nil = 把语言决定权交还系统(第三方组件按各自的系统语言机制走)
        XCTAssertNil(AppLanguage.system.explicitLocaleIdentifier)
    }

    func testExplicitLocaleIdentifierUsesRawValueForExplicitChoices() {
        XCTAssertEqual(AppLanguage.simplifiedChinese.explicitLocaleIdentifier, "zh-Hans")
        XCTAssertEqual(AppLanguage.english.explicitLocaleIdentifier, "en")
    }
}
