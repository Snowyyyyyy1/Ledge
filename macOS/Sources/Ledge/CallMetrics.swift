import Foundation

// 调用指标(SPEC §12)。
//
// 存在的理由不是"规范里写了要有":本项目每一次修复都始于日志取证,而 §5 留档的那次
// 错误结论正是缺指标造成的——"stride 降帧实验没能证伪,因为轨迹诊断尚未加入、
// 只有主观感受"。`LEDGE_TRACE_ANIM` 是事后补的临时探针,要先想到开它才有数据;
// 常驻的 p50/p95 不需要谁提前想到。
//
// 分位数与环形缓冲是这里唯一容易写错的部分,故整体做成纯逻辑并编入测试 target。

/// 定长滚动窗口的延迟样本(毫秒)。
///
/// 故意**不留全量历史**:要回答的是"现在慢不慢",而累计分位数会被启动阶段那几次
/// 冷调用永久稀释——那恰恰是最不像稳态的一段。
struct LatencyWindow: Equatable {
    /// 一次滑动约写 20–40 帧,256 够覆盖近十次滑动;再大只会让"现在"变模糊
    static let capacity = 256

    private var samples: [Double] = []
    private var next = 0

    var count: Int { samples.count }

    mutating func record(_ milliseconds: Double) {
        if samples.count < Self.capacity {
            samples.append(milliseconds)
        } else {
            samples[next] = milliseconds
        }
        next = (next + 1) % Self.capacity
    }

    /// nearest-rank:排名 = ⌈p × n⌉,取排序后第 rank 个(1-based)。
    ///
    /// **整数运算,不碰浮点**。写成 `ceil(0.95 * Double(n))` 时,`0.95 * 20` 在 double 里
    /// 贴着 19,落在 19.0 的哪一侧取决于舍入——边界就成了掷骰子,而边界正是分位数的全部。
    /// `(p * n + 99) / 100` 是整数版的 ceilDiv,同样的意图但结果是确定的。
    ///
    /// 空窗口返回 nil 而不是 0:"还没有样本"和"耗时为 0"是两件事,后者会让汇总说谎。
    func percentile(_ p: Int) -> Double? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let rank = (p * sorted.count + 99) / 100
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }
}

/// 一个分类的累计计数。
///
/// **操作数与结果数是两个分母,不是一个**:`operations` 是经 AXExecutor lane 跑完的一次
/// 操作(延迟样本的分母),`results` 是这期间观测到的 AX 返回码个数。二者不等是常态——
/// 一次 `rescueRestore` 里有一写一读两个结果;而 `resolveWindowID` 一个结果都没有,
/// 因为 `PrivateAPI.windowID` 把 AXError 吞在了里面。合成一个数会让失败率的分子分母
/// 不同源,那正是这一节要消灭的名实差。
struct CallStats: Equatable {
    var operations = 0
    var results = 0
    var failures = 0
    var latency = LatencyWindow()
    /// 入队到 lane 真正开跑之间的等待。
    ///
    /// 分开记而不是并进 `latency`:`latency` 是"目标 App 答得多快",排队是"我们自己
    /// 发得多急"。合成一个数,一个 App 卡住时两者都难看,却分不出该修哪一层——
    /// 而 lane 分离这套机制存在的全部意义就是把它们隔开(AXExecutor 的注释写了这一点,
    /// 但当时只做到"不混进延迟里",没把排队本身量出来)。
    var queueLatency = LatencyWindow()
    /// 失败按 AXError 原始码分桶。只有失败数时,"句柄已失效"(`invalidUIElement`)与
    /// "目标 App 没答上"(`cannotComplete`)长得一模一样,而两者的处置相反:前者该重发现,
    /// 后者重发现只会多敲一次卡住的进程(2026-10-12 微信隐藏后重开,失败率 99% 却分不出是哪种)。
    var failureCodes: [Int32: Int] = [:]

    mutating func note(milliseconds: Double, queuedFor: Double? = nil) {
        operations += 1
        latency.record(milliseconds)
        // nil = 这次没测排队(同步直调路径)。不拿 0 冒充:0ms 的排队是个有意义的观测
        if let queuedFor { queueLatency.record(queuedFor) }
    }

    mutating func note(ok: Bool, code: Int32? = nil) {
        results += 1
        guard !ok else { return }
        failures += 1
        if let code { failureCodes[code, default: 0] += 1 }
    }
}

/// 按分类登记调用。写发生在 AX lane(非主线程)、主线程与 CGS 调用点三边,故加锁。
///
/// 分类键直接用 `AXExecutor.perform` 的 `label` 与 `noteResult` 的 `context`——
/// 它们本来就是分类,不必再造一套枚举。**两者必须逐字相同**,否则同一条路径会裂成
/// "只有延迟"和"只有失败"两行。
final class CallMetrics: @unchecked Sendable {
    static let shared = CallMetrics()

    private let lock = NSLock()
    private var table: [String: CallStats] = [:]

    // 两个登记方法都走 `table[label, default:]` 的**一次**下标访问,而不是
    // "读出来 → 改 → 写回"。后者读出的副本与字典里的那份共享同一个数组缓冲,
    // 于是每次 `record` 都触发一次 COW —— 256 个 Double 的堆分配加拷贝,**每帧两次**
    // (帧写路径上 `perform` 记一次、闭包里的 `noteResult` 再记一次)。
    // 实测 -O 下 103ns → 15ns。绝对值对 4ms 的帧预算无关痛痒,但 §5 的探针纪律写得很清楚:
    // 诊断**不得污染被测对象**,而这里恰好是那条被血换来的滑动路径。

    /// 一次完整操作及其耗时。`queuedFor` 是它在 lane 上排了多久
    func noteOperation(_ label: String, milliseconds: Double, queuedFor: Double? = nil) {
        lock.lock(); defer { lock.unlock() }
        table[label, default: CallStats()].note(milliseconds: milliseconds, queuedFor: queuedFor)
    }

    /// 一个 AX 返回码。`ok` 的判据见 `AXExecutor.noteResult`
    func noteResult(_ label: String, ok: Bool, code: Int32? = nil) {
        lock.lock(); defer { lock.unlock() }
        table[label, default: CallStats()].note(ok: ok, code: code)
    }

    struct Row: Equatable {
        let label: String
        let operations: Int
        let results: Int
        let failures: Int
        /// nil = 该分类没有经过 lane(例如 CGS alpha 之外的直调),没有耗时样本
        let p50: Double?
        let p95: Double?
        /// lane 排队等待。nil = 没测过
        let queueP50: Double?
        let queueP95: Double?
        /// 失败的 AXError 原始码 → 次数。空 = 没有失败,或失败没带码
        var failureCodes: [Int32: Int] = [:]

        /// nil = 没有结果可分母。**不拿 0% 冒充**:"没观测到"与"全成功"是两回事
        var failureRate: Double? {
            guard results > 0 else { return nil }
            return Double(failures) / Double(results)
        }
    }

    /// 按分类名排序:次序固定,两次运行的汇总才对得起来
    func snapshot() -> [Row] {
        lock.lock(); defer { lock.unlock() }
        return table.keys.sorted().map { label in
            let stats = table[label]!
            return Row(
                label: label,
                operations: stats.operations,
                results: stats.results,
                failures: stats.failures,
                p50: stats.latency.percentile(50),
                p95: stats.latency.percentile(95),
                queueP50: stats.queueLatency.percentile(50),
                queueP95: stats.queueLatency.percentile(95),
                failureCodes: stats.failureCodes
            )
        }
    }

    /// 日志汇总。分类名左对齐补齐,一屏扫下来数字是竖着对齐的
    static func summaryLines(_ rows: [Row]) -> [String] {
        guard !rows.isEmpty else { return ["(本次运行没有记录到任何调用)"] }
        let width = rows.map(\.label.count).max() ?? 0
        return rows.map { row in
            let name = pad(row.label, to: width)
            let rate = row.failureRate.map { String(format: " (%.1f%%)", $0 * 100) } ?? ""
            // 列名写成「AX p50」而不是「p50」:这一列一直只量 lane 内的 AX 执行,
            // 而动画日志那行量的是整趟往返。两个数都叫 p50/平均,于是差一个量级也没人对账,
            // "目标 App 答得慢"这个错误结论就是这么活了三周的(2026-09-07)。
            return name
                + "  操作 " + pad("\(row.operations)", to: 5)
                + " AX p50 " + pad(millis(row.p50), to: 8)
                + " p95 " + pad(millis(row.p95), to: 8)
                + "| 排队 p50 " + pad(millis(row.queueP50), to: 8)
                + " p95 " + pad(millis(row.queueP95), to: 8)
                + "| AX 结果 " + pad("\(row.results)", to: 5)
                + " 失败 \(row.failures)" + rate + codes(row.failureCodes)
        }
    }

    /// 按次数降序、同次数按码升序:次序固定,两次运行的汇总才对得起来
    static func codes(_ failureCodes: [Int32: Int]) -> String {
        guard !failureCodes.isEmpty else { return "" }
        let ordered = failureCodes.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        return " 码 " + ordered.map { "\($0.key)×\($0.value)" }.joined(separator: ",")
    }

    /// nil 显示成 "—" 而不是 0:没有样本要看得出来是没有样本
    static func millis(_ value: Double?) -> String {
        value.map { String(format: "%.1fms", $0) } ?? "—"
    }

    private static func pad(_ text: String, to width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }
}
