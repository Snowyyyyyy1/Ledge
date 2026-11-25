import Foundation

// 从 UserDefaults 读回的配置值没有来源保证(SPEC §5 的各时序参数)。
//
// SettingsView 的滑块确实把范围限死了,但那是 **UI 层**的约束:`defaults write` 和 plist 损坏
// 都绕得过去,而读盘那一刻直接赋值意味着——悬停容差铺满整块屏幕,窗口再也收不起来;
// 滑动时长几十秒,逐帧动画循环一直攥着 generation。前身 fork 在这里 clamp 过两次,
// Ledge 一次都没有。
//
// 校验必须落在**读盘那一刻**而不是 `didSet`:`didSet` 只在赋值时跑,而问题恰恰是
// "读回一个本来就非法的值"——那一次赋值传给 `didSet` 的已经是脏值本身。
//
// 上下界取自 `SettingsView` 里各 `Slider(value:in:)` 的 range,两处必须一致。
// 不共用同一个常量是因为方向反了:这里是防御损坏输入,滑块是呈现可选范围,
// 而把界限下沉到这里会让 SettingsView 依赖一个它并不需要的类型。改一边就要改另一边。
enum ConfigBounds {
    private static let integerObjCTypes: Set<String> = [
        "c", "s", "i", "l", "q", "C", "S", "I", "L", "Q"
    ]
    private static let unsignedIntegerObjCTypes: Set<String> = ["C", "S", "I", "L", "Q"]
    private static let floatingPointObjCTypes: Set<String> = ["f", "d"]

    static let hoverDelayMS: ClosedRange<Int> = 0...800
    static let collapseDwellMS: ClosedRange<Int> = 0...1000
    static let slideDurationMS: ClosedRange<Int> = 0...500
    static let hoverTolerance: ClosedRange<Double> = 0...100
    /// 下限不是 0:指示条是收纳态唯一的鼠标入口,一个完全看不见的入口等于没有入口
    static let indicatorOpacity: ClosedRange<Double> = 0.2...1
    static let indicatorRailWidth: ClosedRange<Double> = 1...12
    static let indicatorIconSize: ClosedRange<Double> = 24...64

    /// 返回 `nil` = "这一项没有可用值,保留属性自己的默认值"。
    ///
    /// 不能拿 0 当"没设过"的哨兵:0 对这几项**都是合法值**(滑动时长 0 = 关掉动画),
    /// 而 `defaults.integer(forKey:)` 对没设过的键、以及对字符串之类的非数值内容一律返回 0。
    /// 两者只有 `object(forKey:)` 分得开。
    static func value(_ defaults: UserDefaults, forKey key: String, in bounds: ClosedRange<Int>) -> Int? {
        guard let raw = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(raw) != CFBooleanGetTypeID()
        else { return nil }

        let type = String(cString: raw.objCType)
        guard Self.integerObjCTypes.contains(type) else { return nil }

        let value: Int
        if Self.unsignedIntegerObjCTypes.contains(type) {
            let unsignedValue = raw.uint64Value
            value = unsignedValue > UInt64(Int.max) ? Int.max : Int(unsignedValue)
        } else {
            let signedValue = raw.int64Value
            if signedValue > Int64(Int.max) {
                value = Int.max
            } else if signedValue < Int64(Int.min) {
                value = Int.min
            } else {
                value = Int(signedValue)
            }
        }

        return min(max(value, bounds.lowerBound), bounds.upperBound)
    }

    static func value(_ defaults: UserDefaults, forKey key: String, in bounds: ClosedRange<Double>) -> Double? {
        guard let raw = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(raw) != CFBooleanGetTypeID()
        else { return nil }

        let type = String(cString: raw.objCType)
        guard Self.integerObjCTypes.contains(type) || Self.floatingPointObjCTypes.contains(type) else {
            return nil
        }

        let value = raw.doubleValue
        // NaN 既不是"太大"也不是"太小",夹不住:`min`/`max` 会把它原样传出去
        // (`lowerBound >= NaN` 为假,`max` 于是返回 NaN)。±∞ 并到同一条规则里,
        // 一起当作"没设过"——它们都不是用户能表达的意图,退回默认值就是确定行为。
        guard value.isFinite else { return nil }
        return min(max(value, bounds.lowerBound), bounds.upperBound)
    }

    /// 只接受真正的 plist 布尔值。
    ///
    /// `UserDefaults.bool(forKey:)` 会把缺失、字符串和整数都压成一个布尔值;
    /// 这会让损坏配置悄悄覆盖属性默认值。不能只看 `NSNumber.objCType`:
    /// Swift 的 `Int8` 也可能使用 `c`,而真正的 plist 布尔值是 Core Foundation
    /// 的 `CFBoolean` 对象,必须按类型 ID 区分。
    static func bool(_ defaults: UserDefaults, forKey key: String) -> Bool? {
        guard let raw = defaults.object(forKey: key) as? NSNumber else { return nil }
        guard CFGetTypeID(raw) == CFBooleanGetTypeID() else { return nil }
        return raw.boolValue
    }
}
