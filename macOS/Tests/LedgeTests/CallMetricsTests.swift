import Foundation
import XCTest

// 分位数与环形缓冲(SPEC §12)。指标本身是给排查用的,它自己算错就是在造假证。
//
// 钉住的是三类最容易写错的地方:
// - **nearest-rank 的定义边界**:n=1、n=2、恰好整除、p=0/p=100 各一条;
// - **环形缓冲的"只排有效样本"**:未满时不能把空位一起排,回绕后最旧的必须真被挤掉;
// - **有没有排序**:样本一律乱序喂进去。升序输入会让一个忘了 `sorted()` 的实现全绿。
//
// 只测纯类型,不碰 `CallMetrics.shared`——共享可变单例会让用例之间产生顺序依赖。
final class CallMetricsTests: XCTestCase {

    private func window(_ values: [Double]) -> LatencyWindow {
        var w = LatencyWindow()
        for v in values { w.record(v) }
        return w
    }

    // MARK: - 分位数定义边界

    /// 没有样本 ≠ 耗时 0。返回 0 会让汇总里一个从没被调用过的分类看着像"快得惊人"
    func testEmptyWindowHasNoPercentile() {
        let w = LatencyWindow()
        XCTAssertNil(w.percentile(50))
        XCTAssertNil(w.percentile(95))
        XCTAssertEqual(w.count, 0)
    }

    func testSingleSampleIsBothP50AndP95() {
        let w = window([7])
        XCTAssertEqual(w.percentile(50), 7)
        XCTAssertEqual(w.percentile(95), 7)
    }

    /// nearest-rank 在 n=2 上最见真章:⌈0.5×2⌉=1 → 小的那个,⌈0.95×2⌉=2 → 大的那个。
    /// 把 ceil 写成 floor 的实现会让 p95 也答 10
    func testTwoSamplesSplitByNearestRank() {
        let w = window([20, 10])
        XCTAssertEqual(w.percentile(50), 10)
        XCTAssertEqual(w.percentile(95), 20)
    }

    /// n=100 时排名整除,索引差一(rank vs rank-1)在这里必然暴露
    func testHundredSamples() {
        let w = window((1...100).map(Double.init).shuffled())
        XCTAssertEqual(w.percentile(50), 50)
        XCTAssertEqual(w.percentile(95), 95)
    }

    /// ⌈0.95×20⌉=19。写成浮点 `ceil(0.95 * 20)` 时结果取决于舍入,这条就是钉它的
    func testTwentySamplesP95() {
        let w = window((1...20).map(Double.init).shuffled())
        XCTAssertEqual(w.percentile(95), 19)
    }

    func testExtremePercentilesClampToMinAndMax() {
        let w = window([5, 1, 9, 3])
        XCTAssertEqual(w.percentile(0), 1)
        XCTAssertEqual(w.percentile(100), 9)
    }

    /// 样本乱序喂入,答案必须与排序后一致——这条是唯一能抓住"忘了 sorted()"的用例
    func testUnsortedInputIsSorted() {
        XCTAssertEqual(window([50, 1, 99, 2, 3]).percentile(50), 3)
        XCTAssertEqual(window([9, 8, 7, 6, 5, 4, 3, 2, 1]).percentile(50), 5)
    }

    // MARK: - 环形缓冲

    /// 未满时只能排已写入的那几个。若把整段容量一起排,后面全是 0,p50 会永远是 0
    func testPartiallyFilledWindowIgnoresUnwrittenSlots() {
        let w = window([100, 200, 300])
        XCTAssertEqual(w.count, 3)
        XCTAssertEqual(w.percentile(50), 200)
    }

    func testWindowStopsGrowingAtCapacity() {
        let w = window((1...(LatencyWindow.capacity + 50)).map(Double.init))
        XCTAssertEqual(w.count, LatencyWindow.capacity)
    }

    /// 回绕:先灌满一批慢样本,再灌满一批快样本,旧的必须被完全挤掉。
    /// 写指针没跟着回到 0 的实现会留下慢样本,p95 就退不下来
    func testOldestSamplesAreEvictedAfterWrap() {
        var w = LatencyWindow()
        for _ in 0..<LatencyWindow.capacity { w.record(999) }
        XCTAssertEqual(w.percentile(50), 999)
        for _ in 0..<LatencyWindow.capacity { w.record(1) }
        XCTAssertEqual(w.percentile(50), 1)
        XCTAssertEqual(w.percentile(100), 1)
    }

    /// 恰好挤掉一个:容量+1 次写入之后,第一个样本必须不见了。
    /// 这条比上面那条更严——只挤掉一个,任何"多绕一圈才生效"的实现都会露馅
    func testExactlyOneEvictionAtCapacityPlusOne() {
        var w = LatencyWindow()
        w.record(1000)
        for _ in 1..<LatencyWindow.capacity { w.record(5) }
        XCTAssertEqual(w.percentile(100), 1000)
        w.record(6)
        XCTAssertEqual(w.count, LatencyWindow.capacity)
        XCTAssertEqual(w.percentile(100), 6)
    }

    // MARK: - 计数与失败率

    /// 操作数与结果数是两个分母。失败率只能用结果数当分母,
    /// 拿操作数当分母时 `rescueRestore`(一次操作两个结果)能算出 200%
    func testFailureRateUsesResultsAsDenominator() {
        let metrics = CallMetrics()
        metrics.noteOperation("rescueRestore", milliseconds: 3)
        metrics.noteResult("rescueRestore", ok: false)
        metrics.noteResult("rescueRestore", ok: false)
        let row = metrics.snapshot().first
        XCTAssertEqual(row?.operations, 1)
        XCTAssertEqual(row?.results, 2)
        XCTAssertEqual(row?.failures, 2)
        XCTAssertEqual(row?.failureRate, 1.0)
    }

    /// 一个结果都没观测到的分类(`resolveWindowID`:AXError 被 `PrivateAPI.windowID` 吞了)
    /// 不能显示 0% —— 那会读成"从没失败过"
    func testNoResultsMeansNoFailureRate() {
        let metrics = CallMetrics()
        metrics.noteOperation("resolveWindowID", milliseconds: 1)
        let row = metrics.snapshot().first
        XCTAssertEqual(row?.operations, 1)
        XCTAssertNil(row?.failureRate)
    }

    /// 只有 AX 结果、没有 lane 操作的分类(`relatedSurfaces` 是同步直调,不走 lane)
    /// 必须照常成行,延迟列留空
    func testResultOnlyCategoryStillAppears() {
        let metrics = CallMetrics()
        metrics.noteResult("relatedSurfaces", ok: true)
        let row = metrics.snapshot().first
        XCTAssertEqual(row?.label, "relatedSurfaces")
        XCTAssertEqual(row?.operations, 0)
        XCTAssertNil(row?.p50)
    }

    /// 日志汇总只在退出那一刻跑一次,平时谁也不会看见它崩。补齐用的减法一旦为负就是崩溃,
    /// 空表也得答得出话——两条都在这里钉住
    func testSummaryLinesSurviveEdgeCases() {
        XCTAssertEqual(CallMetrics.summaryLines([]).count, 1)
        let metrics = CallMetrics()
        metrics.noteOperation("aVeryLongCategoryNameIndeed", milliseconds: 1)
        metrics.noteResult("x", ok: false)
        let lines = CallMetrics.summaryLines(metrics.snapshot())
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines.allSatisfy { $0.contains("操作") })
    }

    // MARK: - 排队与执行是两列

    /// 排队和 AX 执行必须分开成列。合成一个数时,"目标 App 答得慢"和"我们自己发得急"
    /// 长得一模一样 —— 这正是 2026-09-07 之前那三周的误读
    func testQueueLatencyIsRecordedSeparatelyFromExecution() {
        let metrics = CallMetrics()
        metrics.noteOperation("positionFrame", milliseconds: 0.8, queuedFor: 25)
        let row = metrics.snapshot().first
        XCTAssertEqual(row?.p50, 0.8)
        XCTAssertEqual(row?.queueP50, 25)
    }

    /// 没测排队时那一列留空,不拿 0 冒充 —— 0ms 的排队本身是个有意义的观测
    func testUnmeasuredQueueStaysNil() {
        let metrics = CallMetrics()
        metrics.noteOperation("relatedSurfaces", milliseconds: 3)
        let row = metrics.snapshot().first
        XCTAssertEqual(row?.p50, 3)
        XCTAssertNil(row?.queueP50)
        XCTAssertNil(row?.queueP95)
    }

    func testZeroQueueIsRecordedNotDroppedAsNil() {
        let metrics = CallMetrics()
        metrics.noteOperation("positionFrame", milliseconds: 1, queuedFor: 0)
        XCTAssertEqual(metrics.snapshot().first?.queueP50, 0)
    }

    func testSummaryLineShowsBothColumns() {
        let metrics = CallMetrics()
        metrics.noteOperation("positionFrame", milliseconds: 0.8, queuedFor: 25)
        let line = CallMetrics.summaryLines(metrics.snapshot())[0]
        XCTAssertTrue(line.contains("AX p50"))
        XCTAssertTrue(line.contains("排队 p50"))
    }

    // MARK: - 失败带错误码

    /// 只有失败数时,"句柄失效"和"目标 App 没答"分不开,而两者处置相反。
    /// 码按次数降序列出;成功与没带码的失败不进桶
    func testFailureCodesAreBucketedAndListedByCount() {
        let metrics = CallMetrics()
        metrics.noteResult("positionFrame", ok: false, code: -25202)
        metrics.noteResult("positionFrame", ok: false, code: -25202)
        metrics.noteResult("positionFrame", ok: false, code: -25204)
        metrics.noteResult("positionFrame", ok: false)
        metrics.noteResult("positionFrame", ok: true, code: 0)
        let row = metrics.snapshot().first
        XCTAssertEqual(row?.failures, 4)
        XCTAssertEqual(row?.failureCodes, [-25202: 2, -25204: 1])
        let line = CallMetrics.summaryLines(metrics.snapshot())[0]
        XCTAssertTrue(line.hasSuffix(" 码 -25202×2,-25204×1"), line)
    }

    func testSummaryLineOmitsCodesWithoutFailures() {
        let metrics = CallMetrics()
        metrics.noteResult("readFrame", ok: true)
        XCTAssertFalse(CallMetrics.summaryLines(metrics.snapshot())[0].contains(" 码 "))
    }

    func testSnapshotIsSortedByLabel() {
        let metrics = CallMetrics()
        metrics.noteResult("zeta", ok: true)
        metrics.noteResult("alpha", ok: true)
        XCTAssertEqual(metrics.snapshot().map(\.label), ["alpha", "zeta"])
    }
}
