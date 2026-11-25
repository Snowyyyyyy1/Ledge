import AppKit
import XCTest

// 指示条取色(SPEC §5)。
// 这段的错法有三种,都不会崩、只会"颜色看着怪",肉眼极难归因:
// 取平均而不是取主色、色相在 0/1 处绕不过去、归一化把可读性夹丢了。三样各钉死一批。
final class IconTintTests: XCTestCase {
    private let accuracy = 0.02

    // MARK: - 主色提取

    func testEmptyAndFullyTransparentYieldNil() {
        XCTAssertNil(IconTint.extract(rgba: []))
        XCTAssertNil(IconTint.extract(rgba: fill((0, 0, 0, 0), 64)))
        // 半透明像素的颜色是与背后混出来的,同样不算数
        XCTAssertNil(IconTint.extract(rgba: fill((100, 0, 0, 100), 64)))
    }

    func testFlatColorIsReportedAsIs() {
        let tint = IconTint.extract(rgba: fill((0, 128, 255, 255), 64))
        XCTAssertEqual(tint?.hue ?? -1, 0.5833, accuracy: accuracy)
        XCTAssertEqual(tint?.saturation ?? -1, 1, accuracy: accuracy)
        XCTAssertEqual(tint?.brightness ?? -1, 1, accuracy: accuracy)
    }

    /// 取平均色会把红+绿调成橙——一个图标里根本不存在的颜色。要的是占优的那一簇
    func testDominantClusterWinsOverAverage() {
        let tint = IconTint.extract(rgba: fill((255, 0, 0, 255), 60) + fill((0, 255, 0, 255), 40))
        XCTAssertEqual(tint?.hue ?? -1, 0, accuracy: accuracy, "应是红,不是红绿平均出来的橙(0.111)")
        XCTAssertEqual(tint?.saturation ?? -1, 1, accuracy: accuracy)
    }

    /// 色相是角度:红分布在 0 的两侧,线性平均会得到 0.5(青),正好是它的补色
    func testHueWrapsAroundZero() {
        let tint = IconTint.extract(rgba: fill((255, 0, 8, 255), 50) + fill((255, 8, 0, 255), 50))
        let hue = tint?.hue ?? -1
        XCTAssertLessThan(min(hue, 1 - hue), accuracy, "环形平均应回到红附近,实得 \(hue)")
    }

    /// 近灰像素的色相只是量化噪声。大片灰底上的一小块彩色才是这个 App 的颜色
    func testNearGrayPixelsDoNotVote() {
        let tint = IconTint.extract(rgba: fill((128, 130, 132, 255), 90) + fill((255, 128, 0, 255), 10))
        XCTAssertEqual(tint?.hue ?? -1, 0.0833, accuracy: accuracy)
    }

    // MARK: - 单色图标

    func testMonochromeIconStaysColorless() {
        let tint = IconTint.extract(rgba: fill((30, 30, 30, 255), 64))
        XCTAssertEqual(tint?.saturation ?? -1, 0)
        XCTAssertEqual(tint?.brightness ?? -1, 30.0 / 255, accuracy: accuracy)
    }

    /// 黑图标上一个小红点:用户眼里它是黑的,条也该是灰的
    func testTinyColorAccentDoesNotColorizeAMonochromeIcon() {
        let tint = IconTint.extract(rgba: fill((20, 20, 20, 255), 97) + fill((255, 0, 0, 255), 3))
        XCTAssertEqual(tint?.saturation ?? -1, 0)
    }

    func testColorlessSeedIsNeverGivenAHue() {
        for dark in [true, false] {
            let color = IconTint(hue: 0.3, saturation: 0, brightness: 0.1).color(dark: dark)
            XCTAssertEqual(color.redComponent, color.greenComponent, accuracy: 0.001)
            XCTAssertEqual(color.greenComponent, color.blueComponent, accuracy: 0.001)
        }
    }

    // MARK: - 可读性归一化

    /// 深灰图标提出来的深灰条,在深色壁纸上就是看不见
    func testDarkSeedIsLiftedForDarkAppearance() {
        let color = IconTint(hue: 0.6, saturation: 0.8, brightness: 0.15).color(dark: true)
        XCTAssertGreaterThanOrEqual(luma(color), 0.62 - 0.001)
    }

    func testBrightSeedIsDarkenedForLightAppearance() {
        // 黄色是最刁的:HSB 的 brightness 已经到顶,感知亮度却还高得晃眼
        let color = IconTint(hue: 0.14, saturation: 0.9, brightness: 1).color(dark: false)
        XCTAssertLessThanOrEqual(luma(color), 0.55 + 0.001)
    }

    /// 饱和蓝/红/紫的感知亮度天花板本就低于深色下限,只能拿饱和度换
    func testSaturatedBlueTradesSaturationToReachTheFloor() {
        let seed = IconTint(hue: 0.63, saturation: 0.9, brightness: 1)
        let color = seed.color(dark: true)
        XCTAssertGreaterThanOrEqual(luma(color), 0.62 - 0.001)
        XCTAssertLessThan(color.saturationComponent, seed.saturation, "亮不上去时必须降饱和")
    }

    /// 换外观只该改亮度,不该换一个 App 的身份色
    func testAppearanceDoesNotChangeHue() {
        for seed in [IconTint(hue: 0.08, saturation: 0.9, brightness: 0.95),
                     IconTint(hue: 0.63, saturation: 0.85, brightness: 0.5),
                     IconTint(hue: 0.72, saturation: 0.56, brightness: 0.75)] {
            XCTAssertEqual(
                seed.color(dark: true).hueComponent, seed.color(dark: false).hueComponent,
                accuracy: 0.005
            )
        }
    }

    /// 两端都要夹住:任何种子进去,出来的都得落在当前外观的可读区间里
    func testEverySeedLandsInTheReadableBand() {
        for h in stride(from: 0.0, to: 1.0, by: 0.05) {
            for s in [0.0, 0.2, 0.5, 0.8, 1.0] {
                for b in [0.05, 0.3, 0.6, 1.0] {
                    let seed = IconTint(hue: h, saturation: s, brightness: b)
                    let dark = luma(seed.color(dark: true))
                    let light = luma(seed.color(dark: false))
                    XCTAssertGreaterThanOrEqual(dark, 0.62 - 0.001, "深色下限 h\(h) s\(s) b\(b)")
                    XCTAssertLessThanOrEqual(dark, 0.92 + 0.001, "深色上限 h\(h) s\(s) b\(b)")
                    XCTAssertGreaterThanOrEqual(light, 0.22 - 0.001, "浅色下限 h\(h) s\(s) b\(b)")
                    XCTAssertLessThanOrEqual(light, 0.55 + 0.001, "浅色上限 h\(h) s\(s) b\(b)")
                }
            }
        }
    }

    // MARK: -

    private func fill(_ pixel: (UInt8, UInt8, UInt8, UInt8), _ count: Int) -> [UInt8] {
        Array(repeating: [pixel.0, pixel.1, pixel.2, pixel.3], count: count).flatMap { $0 }
    }

    private func luma(_ color: NSColor) -> Double {
        0.299 * color.redComponent + 0.587 * color.greenComponent + 0.114 * color.blueComponent
    }
}

// 固定色的十六进制存盘(设置 → 交互 → 指示条外观)。
// 这一段的错法只有一种表现:条变成黑的或透明的,而用户看不出是自己填错了还是程序坏了。
// 所以"解析不出来"必须与"用户真的选了黑"分得开——前者退回默认色,后者照画。
final class ColorHexTests: XCTestCase {
    func testParsesWithAndWithoutHash() {
        for s in ["#FF6B35", "FF6B35", "  #ff6b35  "] {
            let c = NSColor(hexString: s)?.usingColorSpace(.sRGB)
            XCTAssertEqual(c?.redComponent ?? -1, 1, accuracy: 0.004, s)
            XCTAssertEqual(c?.greenComponent ?? -1, 0x6B / 255.0, accuracy: 0.004, s)
            XCTAssertEqual(c?.blueComponent ?? -1, 0x35 / 255.0, accuracy: 0.004, s)
        }
    }

    /// nil 而不是黑色:调用方要能退回默认色。返回黑色的话,一个手滑写坏的
    /// `defaults write` 会让指示条在深色壁纸上彻底消失,而且看不出原因
    func testGarbageYieldsNilRatherThanBlack() {
        for s in ["", "#", "#FFF", "#FF6B3", "#FF6B355", "#GGGGGG", "rgb(1,2,3)", "#FF 6B35"] {
            XCTAssertNil(NSColor(hexString: s), "「\(s)」不是颜色,不该解析成黑色")
        }
    }

    func testRoundTripIsStable() {
        for s in ["#000000", "#FFFFFF", "#0A84FF", "#FF6B35"] {
            XCTAssertEqual(NSColor(hexString: s)?.hexString, s)
        }
    }

    /// 取色器给的可能是任意色彩空间。转到 sRGB 之后往返仍要落回同一个值,
    /// 否则用户每打开一次设置页,存下来的颜色就漂一点
    func testNonSRGBColorConvertsBeforeEncoding() {
        let hex = NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1).hexString
        XCTAssertEqual(NSColor(hexString: hex ?? "")?.hexString, hex)
    }
}
