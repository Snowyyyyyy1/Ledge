import AppKit
import Foundation

// 指示条的颜色从窗口所属 App 的图标里来(SPEC §5)。
//
// 动机是 §10 的融合条:同一条边收了多个窗口时,几段一模一样的系统强调色互相之间
// 毫无区别——分段解决了"点得到",颜色才解决"知道点的是谁"。图标已经在条上,
// 取色的输入不必另找。
//
// 三个决定:
//
// - **按感知色相(OKLCH)分桶投票,不取平均色。** 整幅求平均对多色图标必然收敛成一坨灰;
//   按 OKLCH 色相分 24 桶、以感知色度 C 计权,选出视觉最占优的一簇,近灰像素不投票。
// - **颜色与明暗分开保存。** 图标自身的明暗不能直接上屏:深灰图标在深色壁纸上就是看不见。
//   所以种子只记"是什么颜色",亮多少留到上屏那一刻按当前外观重算。
// - **按 OKLCH 感知亮度 L 归一化,固定色相 H 做 sRGB 色域夹取。** 相比 HSB 线形掺白,
//   OKLCH 保持感知色相零漂移(无 Abney 蓝紫偏移),不同色相在同外观下获得一致的视觉可读性。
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

    /// 统一前景色对比度判定:OKLCH 感知亮度 L > 0.62 视为亮面,需要深色前景图标/文字。
    var prefersDarkForeground: Bool {
        guard let oklch = IconTint.oklch(of: self) else { return false }
        return oklch.l > 0.62
    }
}

struct IconTint: Equatable {
    struct OKLCH: Equatable {
        /// 感知亮度 0...1
        let l: Double
        /// 感知色度 >= 0
        let c: Double
        /// 感知色相弧度 0..<2π
        let h: Double
    }

    /// 品牌米白(#E8E6E1)与炭灰(#2B2C2F),与 App 图标同源,供边缘描边与预览舞台共用。
    static let brandInkRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (
        0xE8 / 255.0, 0xE6 / 255.0, 0xE1 / 255.0
    )
    static let brandCharcoalRGB: (r: CGFloat, g: CGFloat, b: CGFloat) = (
        0x2B / 255.0, 0x2C / 255.0, 0x2F / 255.0
    )

    static func brandInk(dark: Bool) -> NSColor {
        let rgb = dark ? brandInkRGB : brandCharcoalRGB
        return NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
    }

    /// 0..<1 (HSB 种子)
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
    /// 同亮度下各色相相对其自身色域上限的最低鲜艳度占比,确保弱色相不发灰
    private static let minChromaRatio = 0.55

    /// OKLCH 感知亮度可读区间。
    /// 深色外观下限 0.70 对应静息 50% rail 合成到深色壁纸后的最低辨识度;
    /// 浅色外观上限 0.60 压住亮黄/浅绿在浅色背景上刺眼发白的问题。
    static let darkLightnessRange: ClosedRange<Double> = 0.70...0.92
    static let lightLightnessRange: ClosedRange<Double> = 0.35...0.60

    /// 上屏色。`dark` 取自视图的 effectiveAppearance——指示条浮在壁纸/别人的窗口上,
    /// 真正的背景无从知晓,系统外观是唯一拿得到的近似(HUD 材质也是这么跟的)。
    func color(dark: Bool) -> NSColor {
        let band = dark ? Self.darkLightnessRange : Self.lightLightnessRange
        guard saturation >= Self.chromaFloor else {
            let seedRGB = Self.hsbToSRGB(h: 0, s: 0, v: brightness)
            let seedL = Self.srgbToOKLCH(r: seedRGB.r, g: seedRGB.g, b: seedRGB.b).l
            let targetL = min(max(seedL, band.lowerBound), band.upperBound)
            let gray = Self.oklchToSRGB(l: targetL, c: 0, h: 0)
            return NSColor(srgbRed: gray.r, green: gray.g, blue: gray.b, alpha: 1)
        }

        let effectiveSaturation = max(saturation, Self.saturationFloor)
        let seedRGB = Self.hsbToSRGB(h: hue, s: effectiveSaturation, v: brightness)
        let seedOKLCH = Self.srgbToOKLCH(r: seedRGB.r, g: seedRGB.g, b: seedRGB.b)
        let targetL = min(max(seedOKLCH.l, band.lowerBound), band.upperBound)
        let maxC = Self.maxInGamutChroma(l: targetL, h: seedOKLCH.h)
        let targetC = min(max(seedOKLCH.c, maxC * Self.minChromaRatio), maxC)
        let resolved = Self.oklchToSRGB(l: targetL, c: targetC, h: seedOKLCH.h)
        return NSColor(srgbRed: resolved.r, green: resolved.g, blue: resolved.b, alpha: 1)
    }

    /// 保证用户自定义固定色(如浅色模式下的纯白、深色模式下的纯黑)在毛玻璃标签上保持清晰对比度。
    /// 已有足够对比度的颜色原样返回;不足时仅调整 OKLCH 感知亮度 L,保持色相 H 不变。
    static func readableOnGlass(_ color: NSColor, dark: Bool) -> NSColor {
        guard let oklch = Self.oklch(of: color) else { return color }
        let targetL: Double
        if dark {
            guard oklch.l < 0.56 else { return color }
            targetL = 0.72
        } else {
            guard oklch.l > 0.62 else { return color }
            targetL = 0.48
        }
        let maxC = maxInGamutChroma(l: targetL, h: oklch.h)
        let targetC = min(oklch.c, maxC)
        let resolved = oklchToSRGB(l: targetL, c: targetC, h: oklch.h)
        return NSColor(srgbRed: resolved.r, green: resolved.g, blue: resolved.b, alpha: 1)
    }

    /// 读取任意 NSColor 的 OKLCH 坐标(用于测试、对比度判定与跨外观色相一致性验证)。
    static func oklch(of color: NSColor) -> OKLCH? {
        guard let rgb = color.usingColorSpace(.sRGB) else { return nil }
        return srgbToOKLCH(
            r: Double(rgb.redComponent),
            g: Double(rgb.greenComponent),
            b: Double(rgb.blueComponent)
        )
    }

    /// 取色种子。`rgba` 为紧密排列的 RGBA8、alpha 预乘。
    /// 全透明(或空)返回 nil —— 那是"没有图标"而不是"这个图标是灰的",调用方要区别对待。
    static func extract(rgba: [UInt8]) -> IconTint? {
        rgba.withUnsafeBufferPointer { extract(rgba: $0) }
    }

    /// 直接从 RGBA8 缓冲区提取色相种子。
    static func extract(rgba: UnsafeBufferPointer<UInt8>) -> IconTint? {
        guard rgba.count >= 4 else { return nil }
        var buckets = [Bucket](repeating: Bucket(), count: bins)
        var opaqueCount = 0
        var opaqueBrightness = 0.0
        var chromaticWeight = 0.0
        let twoPi = 2 * Double.pi

        var i = 0
        let limit = rgba.count - 3
        while i < limit {
            let a = Double(rgba[i + 3]) / 255
            if a >= alphaFloor {
                // 预乘还原。不除回去的话,边缘的半透明像素会被当成"偏暗的同色"混进统计
                let r = min(Double(rgba[i]) / 255 / a, 1)
                let g = min(Double(rgba[i + 1]) / 255 / a, 1)
                let b = min(Double(rgba[i + 2]) / 255 / a, 1)
                let (_, s, v) = hsb(r: r, g: g, b: b)
                opaqueCount += 1
                opaqueBrightness += v
                if s >= chromaFloor, v >= brightnessFloor {
                    let oklch = srgbToOKLCH(r: r, g: g, b: b)
                    let weight = max(oklch.c, 1e-4)
                    let normalizedHue = oklch.h / twoPi
                    let index = min(Int(normalizedHue * Double(bins)), bins - 1)
                    buckets[index].weight += weight
                    buckets[index].sinSum += weight * Foundation.sin(oklch.h)
                    buckets[index].cosSum += weight * Foundation.cos(oklch.h)
                    buckets[index].chromaSum += weight * oklch.c
                    buckets[index].lightnessSum += weight * oklch.l
                    chromaticWeight += s
                }
            }
            i += 4
        }

        guard opaqueCount > 0 else { return nil }
        guard chromaticWeight >= chromaticShare * Double(opaqueCount) else {
            return IconTint(hue: 0, saturation: 0, brightness: opaqueBrightness / Double(opaqueCount))
        }

        // 连邻桶一起算分:一条色相正好压在桶边界上时,票会被劈成两半而输给更小的簇
        var best = 0
        var bestScore = -1.0
        for index in 0..<bins {
            let score = buckets[(index + bins - 1) % bins].weight
                + buckets[index].weight
                + buckets[(index + 1) % bins].weight
            if score > bestScore {
                bestScore = score
                best = index
            }
        }
        var picked = Bucket()
        for offset in -1...1 {
            picked.merge(buckets[(best + offset + bins) % bins])
        }
        guard picked.weight > 0 else {
            return IconTint(hue: 0, saturation: 0, brightness: opaqueBrightness / Double(opaqueCount))
        }

        // 色相是角度,0 与 2π 相邻,只能在单位圆上求平均
        var hueRad = atan2(picked.sinSum, picked.cosSum)
        if hueRad < 0 { hueRad += twoPi }
        let l = picked.lightnessSum / picked.weight
        let c = min(picked.chromaSum / picked.weight, maxInGamutChroma(l: l, h: hueRad))
        let rgb = oklchToSRGB(l: l, c: c, h: hueRad)
        let (h, s, v) = hsb(r: rgb.r, g: rgb.g, b: rgb.b)
        return IconTint(hue: h, saturation: s, brightness: v)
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
        return extract(rgba: UnsafeBufferPointer(start: bytes, count: count))
    }

    private final class CachedTintBox: NSObject {
        let tint: IconTint
        init(_ tint: IconTint) { self.tint = tint }
    }

    /// 有界共享缓存(供指示条、状态栏面板与设置页舞台共用)。只缓存成功提取的结果,
    /// 不把瞬时缺失的 `nil` 永久锁死。
    @MainActor private static let cache: NSCache<NSString, CachedTintBox> = {
        let cache = NSCache<NSString, CachedTintBox>()
        cache.countLimit = 128
        return cache
    }()

    @MainActor
    static func cached(key: String, icon: NSImage?) -> IconTint? {
        let nsKey = key as NSString
        if !key.isEmpty, let existing = cache.object(forKey: nsKey) {
            return existing.tint
        }
        guard let icon, let tint = extract(icon: icon) else { return nil }
        if !key.isEmpty {
            cache.setObject(CachedTintBox(tint), forKey: nsKey)
        }
        return tint
    }

    @MainActor
    static func of(_ app: NSRunningApplication?) -> IconTint? {
        guard let icon = app?.icon else { return nil }
        guard let bundleID = app?.bundleIdentifier else { return extract(icon: icon) }
        return cached(key: bundleID, icon: icon)
    }

    // MARK: - OKLCH / sRGB / HSB 纯数值转换

    private static func srgbToLinear(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        return clamped <= 0.04045 ? clamped / 12.92 : Foundation.pow((clamped + 0.055) / 1.055, 2.4)
    }

    private static func linearToSRGB(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        return clamped <= 0.0031308
            ? 12.92 * clamped
            : 1.055 * Foundation.pow(clamped, 1.0 / 2.4) - 0.055
    }

    static func srgbToOKLCH(r: Double, g: Double, b: Double) -> OKLCH {
        let lr = srgbToLinear(r)
        let lg = srgbToLinear(g)
        let lb = srgbToLinear(b)

        let l = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb
        let m = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb
        let s = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb

        let l_ = Foundation.cbrt(l)
        let m_ = Foundation.cbrt(m)
        let s_ = Foundation.cbrt(s)

        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let a = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let bLab = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_

        let c = Foundation.hypot(a, bLab)
        var h = Foundation.atan2(bLab, a)
        if h < 0 { h += 2 * Double.pi }
        return OKLCH(l: L, c: c, h: h)
    }

    private static func oklchToLinearRGB(l: Double, c: Double, h: Double) -> (r: Double, g: Double, b: Double) {
        let a = c * Foundation.cos(h)
        let bLab = c * Foundation.sin(h)

        let l_ = l + 0.3963377774 * a + 0.2158037573 * bLab
        let m_ = l - 0.1055613458 * a - 0.0638541728 * bLab
        let s_ = l - 0.0894841775 * a - 1.2914855480 * bLab

        let lc = l_ * l_ * l_
        let mc = m_ * m_ * m_
        let sc = s_ * s_ * s_

        let r = 4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc
        let g = -1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc
        let b = -0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc
        return (r, g, b)
    }

    private static func oklchToSRGB(l: Double, c: Double, h: Double) -> (r: Double, g: Double, b: Double) {
        let linear = oklchToLinearRGB(l: l, c: c, h: h)
        return (linearToSRGB(linear.r), linearToSRGB(linear.g), linearToSRGB(linear.b))
    }

    /// 给定感知亮度 L 与感知色相 H,二分搜索 sRGB 色域内可表达的最大色度 C。
    /// 固定 H 仅缩放 C,彻底避免 HSB 掺白造成的蓝紫/红橙色相漂移。
    private static func maxInGamutChroma(l: Double, h: Double) -> Double {
        guard l > 0, l < 1 else { return 0 }
        var low = 0.0
        var high = 0.40
        for _ in 0..<18 {
            let mid = (low + high) * 0.5
            let rgb = oklchToLinearRGB(l: l, c: mid, h: h)
            if rgb.r >= 0, rgb.r <= 1, rgb.g >= 0, rgb.g <= 1, rgb.b >= 0, rgb.b <= 1 {
                low = mid
            } else {
                high = mid
            }
        }
        return low
    }

    private static func hsbToSRGB(h: Double, s: Double, v: Double) -> (r: Double, g: Double, b: Double) {
        let sat = min(max(s, 0), 1)
        let val = min(max(v, 0), 1)
        guard sat > 0 else { return (val, val, val) }
        var wrapped = h.truncatingRemainder(dividingBy: 1)
        if wrapped < 0 { wrapped += 1 }
        let scaled = wrapped * 6
        let sector = Int(scaled) % 6
        let f = scaled - Foundation.floor(scaled)
        let p = val * (1 - sat)
        let q = val * (1 - sat * f)
        let t = val * (1 - sat * (1 - f))
        switch sector {
        case 0: return (val, t, p)
        case 1: return (q, val, p)
        case 2: return (p, val, t)
        case 3: return (p, q, val)
        case 4: return (t, p, val)
        default: return (val, p, q)
        }
    }

    private struct Bucket {
        var weight = 0.0
        var sinSum = 0.0
        var cosSum = 0.0
        var chromaSum = 0.0
        var lightnessSum = 0.0

        mutating func merge(_ other: Bucket) {
            weight += other.weight
            sinSum += other.sinSum
            cosSum += other.cosSum
            chromaSum += other.chromaSum
            lightnessSum += other.lightnessSum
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
