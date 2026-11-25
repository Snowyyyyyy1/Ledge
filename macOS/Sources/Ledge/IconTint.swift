import AppKit

// 指示条的颜色从窗口所属 App 的图标里来(SPEC §5)。
//
// 动机是 §10 的融合条:同一条边收了多个窗口时,几段一模一样的系统强调色互相之间
// 毫无区别——分段解决了"点得到",颜色才解决"知道点的是谁"。图标已经在条上,
// 取色的输入不必另找。
//
// 三个决定:
//
// - **按色相投票,不取平均色。** 整幅求平均对多色图标必然收敛成一坨灰(互补色互相抵消)。
//   改成把像素按色相分桶、以饱和度计权,让最浓的那一簇代表这个 App;近灰像素的色相是
//   量化噪声,先挡在门外。
// - **颜色与明暗分开保存。** 图标自身的明暗不能直接上屏:深灰图标在深色壁纸上就是看不见。
//   所以种子只记"是什么颜色",亮多少留到上屏那一刻按当前外观重算。
// - **按感知亮度(luma)夹,不是按 HSB 的 brightness 夹。** 同样 b=0.9,黄色扎眼、蓝色发闷;
//   夹 b 会让黄条在浅色背景上白花花一片而蓝条在深色背景上糊掉。固定色相与饱和度时 RGB
//   三分量都与 b 成正比,luma 也就与 b 成正比,一次除法即可回推目标 b。
// 固定色走十六进制串存盘:`NSColor` 归档要么带上整个色彩空间(读回来在别的显示器上不等值),
// 要么退化成一堆分量键。`#RRGGBB` 是用户在设置里看到、也能手改的同一个东西。
extension NSColor {
    /// 解析 `#RRGGBB` / `RRGGBB`。**解析不出来返回 nil 而不是黑色**——
    /// 调用方要能区分"用户选了黑"和"这串东西不是颜色",后者该退回默认值。
    convenience init?(hexString: String) {
        var s = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((v >> 16) & 0xFF) / 255,
            green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255,
            alpha: 1
        )
    }

    /// 转成 `#RRGGBB`。取色器给的可能是任意色彩空间(甚至 catalog 色),
    /// 转不到 sRGB 就返回 nil,让调用方保留原值而不是写进一个错的
    var hexString: String? {
        guard let c = usingColorSpace(.sRGB) else { return nil }
        let f = { (v: CGFloat) in Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", f(c.redComponent), f(c.greenComponent), f(c.blueComponent))
    }
}

struct IconTint: Equatable {
    /// 0..<1
    let hue: Double
    let saturation: Double
    let brightness: Double

    /// 采样边长。图标细节对"这个 App 是什么颜色"没有贡献,而 512×512 是它的 256 倍工作量
    static let sampleSize = 32
    /// 色相桶数。15° 一档:比这更细,同一片渐变会被切碎;更粗则邻近色相并成一桶
    static let bins = 24

    /// 半透明像素的颜色是与背后混出来的,不代表图标
    private static let alphaFloor = 200.0 / 255
    /// 低于此饱和度的像素,色相只是 8bit 量化噪声
    private static let chromaFloor = 0.15
    /// 纯黑区域(阴影、描边)同理
    private static let brightnessFloor = 0.10
    /// 有色像素占比低于此值就当作单色图标。挡的是"黑图标上一个小红点"这种情形:
    /// 用户眼里它是黑的,条也该是灰的
    private static let chromaticShare = 0.06
    /// 饱和度地板。原样上屏的话,一个淡到发灰的条在任何背景上都只是脏
    private static let saturationFloor = 0.45

    /// 可读区间。深色外观下的下限压着静息态来定:静息 rail 只有 0.5 alpha,
    /// 合成到深色壁纸上会再掉一半,不留余量就等于没有下限(真机实测,见 SPEC §5)
    private static let darkLuma = 0.62...0.92
    private static let lightLuma = 0.22...0.55

    /// 上屏色。`dark` 取自视图的 effectiveAppearance——指示条浮在壁纸/别人的窗口上,
    /// 真正的背景无从知晓,系统外观是唯一拿得到的近似(HUD 材质也是这么跟的)。
    func color(dark: Bool) -> NSColor {
        var s = saturation >= Self.chromaFloor ? max(saturation, Self.saturationFloor) : saturation
        let luma = Self.fullBrightnessLuma(hue: hue, saturation: s)
        let band = dark ? Self.darkLuma : Self.lightLuma
        let target = min(max(brightness * luma, band.lowerBound), band.upperBound)
        var b = target / luma
        if b > 1 {
            // 亮不上去了:饱和蓝/红/紫的 luma 天花板本来就低于深色外观的下限。
            // 此时拿饱和度换亮度(往白里掺),深色下用浅一号的同色系——
            // 系统自己的深色调色板也是这么做的。b=1 时 luma 随 s 线性下降,可直接解出。
            b = 1
            s *= (1 - target) / (1 - luma)
        }
        return NSColor(hue: hue, saturation: s, brightness: b, alpha: 1)
    }

    /// b=1 时该色相/饱和度的感知亮度
    private static func fullBrightnessLuma(hue: Double, saturation: Double) -> Double {
        let c = NSColor(hue: hue, saturation: saturation, brightness: 1, alpha: 1)
        return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent
    }

    /// 取色种子。`rgba` 为紧密排列的 RGBA8、alpha 预乘。
    /// 全透明(或空)返回 nil —— 那是"没有图标"而不是"这个图标是灰的",调用方要区别对待。
    static func extract(rgba: [UInt8]) -> IconTint? {
        var buckets = [Bucket](repeating: Bucket(), count: bins)
        var opaqueCount = 0
        var opaqueBrightness = 0.0
        var chromaticWeight = 0.0

        for i in stride(from: 0, to: rgba.count - 3, by: 4) {
            let a = Double(rgba[i + 3]) / 255
            guard a >= alphaFloor else { continue }
            // 预乘还原。不除回去的话,边缘的半透明像素会被当成"偏暗的同色"混进统计
            let (h, s, v) = hsb(
                r: min(Double(rgba[i]) / 255 / a, 1),
                g: min(Double(rgba[i + 1]) / 255 / a, 1),
                b: min(Double(rgba[i + 2]) / 255 / a, 1)
            )
            opaqueCount += 1
            opaqueBrightness += v
            guard s >= chromaFloor, v >= brightnessFloor else { continue }

            let angle = h * 2 * .pi
            let index = min(Int(h * Double(bins)), bins - 1)
            buckets[index].weight += s
            buckets[index].sinSum += s * Foundation.sin(angle)
            buckets[index].cosSum += s * Foundation.cos(angle)
            buckets[index].saturation += s * s
            buckets[index].brightness += s * v
            chromaticWeight += s
        }

        guard opaqueCount > 0 else { return nil }
        guard chromaticWeight >= chromaticShare * Double(opaqueCount) else {
            return IconTint(hue: 0, saturation: 0, brightness: opaqueBrightness / Double(opaqueCount))
        }

        // 连邻桶一起算分:一条色相正好压在桶边界上时,票会被劈成两半而输给更小的簇
        var best = 0
        var bestScore = -1.0
        for i in 0..<bins {
            let score = buckets[(i + bins - 1) % bins].weight + buckets[i].weight
                + buckets[(i + 1) % bins].weight
            if score > bestScore { bestScore = score; best = i }
        }
        var picked = Bucket()
        for offset in -1...1 { picked.merge(buckets[(best + offset + bins) % bins]) }

        // 色相是角度,0 与 1 相邻,只能在单位圆上求平均
        var hue = atan2(picked.sinSum, picked.cosSum) / (2 * .pi)
        if hue < 0 { hue += 1 }
        // 饱和度/明度按饱和度加权 —— 要的是这一簇里最浓那部分的样子,不是它的平均
        return IconTint(
            hue: hue,
            saturation: picked.saturation / picked.weight,
            brightness: picked.brightness / picked.weight
        )
    }

    static func extract(icon: NSImage) -> IconTint? {
        guard let cgIcon = icon.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(
                  data: nil, width: sampleSize, height: sampleSize, bitsPerComponent: 8,
                  bytesPerRow: sampleSize * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        // 缩图要的是面积平均而不是抽样点,否则统计随缩放相位抖动
        context.interpolationQuality = .high
        context.draw(cgIcon, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
        guard let data = context.data else { return nil }
        let count = sampleSize * sampleSize * 4
        let bytes = data.bindMemory(to: UInt8.self, capacity: count)
        return extract(rgba: Array(UnsafeBufferPointer(start: bytes, count: count)))
    }

    /// 指示条每次显示、每次分段变化都会重新配置,而图标在一次运行里不会变
    @MainActor private static var cache: [String: IconTint?] = [:]

    @MainActor
    static func of(_ app: NSRunningApplication?) -> IconTint? {
        guard let icon = app?.icon else { return nil }
        guard let bundleID = app?.bundleIdentifier else { return extract(icon: icon) }
        if let cached = cache[bundleID] { return cached }
        let tint = extract(icon: icon)
        cache[bundleID] = tint
        return tint
    }

    private struct Bucket {
        var weight = 0.0
        var sinSum = 0.0
        var cosSum = 0.0
        var saturation = 0.0
        var brightness = 0.0

        mutating func merge(_ other: Bucket) {
            weight += other.weight
            sinSum += other.sinSum
            cosSum += other.cosSum
            saturation += other.saturation
            brightness += other.brightness
        }
    }

    private static func hsb(r: Double, g: Double, b: Double) -> (h: Double, s: Double, v: Double) {
        let high = max(r, g, b)
        let low = min(r, g, b)
        let delta = high - low
        guard delta > 0 else { return (0, 0, high) }
        var h: Double
        switch high {
        case r: h = (g - b) / delta
        case g: h = 2 + (b - r) / delta
        default: h = 4 + (r - g) / delta
        }
        h /= 6
        if h < 0 { h += 1 }
        return (h, delta / high, high)
    }
}
