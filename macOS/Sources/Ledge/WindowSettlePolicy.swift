import CoreGraphics
import Foundation

/// 「目标 App 自己的补间动完了没有」的判据(纯逻辑,可单测)。
///
/// 采集在 `WindowGeometryDriver.awaitTargetAppSettle`(CGWindowList,零 AX IPC),
/// 判定在这里 —— 与 `RelatedSurfacePolicy`、`ExpandedWatchPolicy` 同一分工。
///
/// 取代的是一个定值 340ms。定值在两个方向上都错:快的 App 白等,慢的 App 被误判成
/// "未落地"并回滚(2026-09-06 现场日志里那条 `展开未落地 → 审计推回屏外 → 交还管理权`)。
enum WindowSettlePolicy {
    /// 采样间隔。一帧一采:比这更密只是多枚举几次 WindowServer,补间本身跑不过刷新率。
    static let pollInterval: Duration = .milliseconds(16)

    /// 兜底上限。它防的是**无限期**,不是延迟 —— 正常补间(实测微信 ~250ms)由
    /// `.landed` / `.stalled` 提前收场,走到这里说明目标 App 真的还在动或已经病了。
    static let ceiling: TimeInterval = 1.0

    /// 静止判据在此之前不生效。提交刚发出的头几拍窗口还没开始动,那也是"位置没变",
    /// 不设这道门槛的话每次都会在第一拍就误判成"它停住了"。
    static let stillArmsAfter: TimeInterval = 0.12

    /// 连续多少拍位置没变算"它停了"。4 拍 ≈ 64ms,比任何一段 AppKit 补间的帧间隔都长。
    static let stillSamples = 4

    /// 位置相等的容差。CGWindowList 给的是整点,但别把判等写成 `==` —— 那是
    /// 浮点比较的老坑,而这里一旦误判成"变了"就永远攒不满 `stillSamples`。
    static let samePositionEpsilon: CGFloat = 0.5

    enum Verdict: Equatable {
        /// 还在动,继续等
        case keepWaiting
        /// 已经在目标容差内
        case landed
        /// 不动了,但没到目标 —— 不必等满上限,立刻去权威回读
        case stalled
        /// 等到上限仍在动
        case timedOut
    }

    static func isSamePosition(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
        abs(lhs.x - rhs.x) <= samePositionEpsilon && abs(lhs.y - rhs.y) <= samePositionEpsilon
    }

    /// 判定顺序即优先级:**到位优先于超时**。等到上限的那一拍如果恰好已经到位,
    /// 它就是落地,不该因为慢而被记成失败 —— 这一层的输出只描述窗口在哪,不描述谁的错。
    static func verdict(
        elapsed: TimeInterval,
        offsetFromTarget: CGFloat,
        unchangedSamples: Int
    ) -> Verdict {
        if offsetFromTarget <= SnapGeometry.landedTolerance { return .landed }
        if elapsed >= ceiling { return .timedOut }
        if elapsed >= stillArmsAfter, unchangedSamples >= stillSamples { return .stalled }
        return .keepWaiting
    }
}
