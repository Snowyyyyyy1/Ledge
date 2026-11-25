import Foundation

/// 逐帧路径的写入排程:一格要付一次 AX 往返,所以"这一拍该不该写"不是时间问题,
/// 而是**这一格值不值得一次往返**的问题。
///
/// **沿革(2026-09-10 现场)。** 旧规则量上一笔写的耗时,慢就冷却 32 / 48ms。它治的是
/// "过期帧排队",但把一个更糟的形状留在了原地——节拍由时钟驱动时,慢写只能让**格数缩水**:
///
/// ```text
/// 2026-09-10 19:53:34.454  com.openai.codex#38417  滑动 2 帧,
///     往返平均 78.9ms(排队 0.0 + AX 78.8 + 回主线程 0.1),实际 225ms/命令 222ms
/// ```
///
/// 按循环的真实节奏复算:第一格写在原点(进度 0,位移为零,但照样付了一次 78.8ms),
/// 第二格落在曲线位置的 ~86%,此后循环要等到 `progress ≥ 1` 才退出,而**终点提交是循环外
/// 单独一次往返**——窗口于是停在 86% 干等约 100ms,才补完最后 14%。用户原话是
/// "最后快完成全部展开还差一点点的时候有一次明显卡断",模拟复算出的格数与日志逐字一致。
///
/// 新规则用位置说话:还剩几格付得起,这一格就至少要吃掉剩余位移的 `1/格数`。
/// 吃不下就攒到下一拍——**攒本身就是"不发过期帧"**,不需要再叠一层时间冷却。
struct AdaptiveFrameWritePolicy {
    /// 标称单格成本:一帧量级。估低了首格偏小、估高了首格偏大,而实测单格成本横跨
    /// 0.5ms(Safari 类瞬移)到 78.8ms(刚被激活的 Electron),取中间值起步,
    /// 之后由实测接管。
    static let nominalStepCost: TimeInterval = 0.016

    /// 单格成本的估计。慢写立即抬高预算，快写只按较慢速度回落，避免一次
    /// 36–69ms 长尾后下一笔 1ms 写入立刻把预算压回过低值。
    private(set) var stepCost: TimeInterval = AdaptiveFrameWritePolicy.nominalStepCost

    /// AX 响应恢复通常比变慢更快；保留大部分旧预算可以避免恢复瞬间排出过期帧。
    private static let recoveryWeight: TimeInterval = 0.25

    /// 剩余时间里付得起几格(**含终点提交那一格**,它同样要走一次往返)。
    /// 返回 1 表示只剩终点:调用方应当收尾,让提交正好落在命令时长上。
    func affordableSteps(remaining: TimeInterval) -> Int {
        max(1, Int(remaining / max(stepCost, 0.001)))
    }

    /// 这一拍值不值得写一次。两个作用合一:挡住"写在原点、没人看得见"的空转那一格,
    /// 也挡住慢写时那些只推进一点点的过期帧。
    static func isStepWorthWriting(
        eased: Double, written: Double, affordableSteps: Int
    ) -> Bool {
        guard affordableSteps > 1 else { return false }
        return eased - written >= (1 - written) / Double(affordableSteps)
    }

    /// 记一笔实测往返。慢写立即抬高预算；恢复时保留 75% 的旧预算，仅缓慢回落。
    /// 这样一次慢 AX 写后的首个快速写入不会把下一拍误判成 1ms，仍会先跳过
    /// 付不起的过期帧。重复的快速写会自然恢复到真实成本。
    mutating func recordStep(measured: TimeInterval) {
        guard measured.isFinite, measured >= 0 else { return }
        if measured >= stepCost {
            stepCost = measured
        } else {
            stepCost = stepCost * (1 - Self.recoveryWeight) + measured * Self.recoveryWeight
        }
    }

    mutating func reset() {
        stepCost = Self.nominalStepCost
    }
}
