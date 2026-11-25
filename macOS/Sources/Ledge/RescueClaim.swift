import CoreGraphics
import Foundation

// 换了身份之后的几何收编(SPEC §8)。
//
// 立论依据是 2026-08-10 的实测:TextEdit 窗口收纳在 x=1727(600 宽,屏内只剩 1pt),
// `kill -9` 之后重开,窗口**原样回到 x=1727**。AppKit 的 `constrainFrameRect:toScreen:`
// 只管纵向(标题栏不压菜单栏),横向出屏不夹——收纳位刻意留的那 1pt 也没能触发夹取。
//
// 也就是说 SPEC §8 原来那句"窗口随 App 一同消失"只对了一半:**消失的是句柄,不是几何**。
// PID 与 windowID 都换了,可窗口还在原地、还在屏外,而且用户再也够不着。
// 记录里唯一还跨重启有效的信息就是几何,所以认领只能靠它。
//
// 三个条件同时成立才认,少一个都不行:
//  1. 得是**同一个 bundle id 的活进程**的窗口——只按几何认会把别人的窗口收走
//     (实测基线里 AutoFill 与 PixPin 就常年停在 x=3327);
//  2. 尺寸与记录接近——收纳不改尺寸,尺寸是跨重启最稳的指纹;
//  3. 窗口此刻**够不着**——只救用户自己拿不回来的窗口。它把误伤面压到近乎为零:
//     用户不可能把一个窗口特意摆在屏内只剩不到 80×40 的地方。
enum RescueClaim {

    struct Candidate: Equatable {
        let windowID: CGWindowID
        let frame: CGRect
    }

    /// 尺寸指纹容差:收纳不改尺寸,留一点是给 App 自己的取整
    static let sizeTolerance: CGFloat = 8
    /// 收纳边容差(承自 fork 的 ±24pt):App 恢复时可能按自己的规则微调
    static let edgeTolerance: CGFloat = 24

    /// 在候选里挑出该记录对应的那个窗口。候选**必须**已按 bundle id 过滤到同一个 App 的活进程。
    /// 挑不出来返回 nil —— 调用方据此保留记录待重试,绝不删除。
    static func claim(
        record: RescueRecord, candidates: [Candidate], visibleFrames: [CGRect]
    ) -> Candidate? {
        let size = record.visibleFrame.size
        guard size.width > 0, size.height > 0 else { return nil }
        let edges = collapsedXs(width: size.width, display: record.displayFrame)

        let matches = candidates.filter { candidate in
            guard abs(candidate.frame.width - size.width) <= sizeTolerance,
                  abs(candidate.frame.height - size.height) <= sizeTolerance else { return false }
            guard edges.contains(where: { abs(candidate.frame.minX - $0) <= edgeTolerance }) else { return false }
            // 够得着的窗口不需要救,也就不该碰
            return !SnapGeometry.isReachable(candidate.frame, visibleFrames: visibleFrames)
        }
        // 同一个 App 同尺寸的多个窗口都停在收纳边时,按记录的纵向位置就近认
        return matches.min { a, b in
            abs(a.frame.minY - record.visibleFrame.minY) < abs(b.frame.minY - record.visibleFrame.minY)
        }
    }

    /// 记录里没存边(只存了显示器 frame 与尺寸),两侧的收纳 x 都算出来当候选。
    /// 与 `SnapGeometry.collapsedOrigin` 同源——那边改了这边必须跟着改,否则认领会全线落空。
    static func collapsedXs(width: CGFloat, display: CGRect) -> [CGFloat] {
        [
            display.minX - width + SnapGeometry.visualPeek,   // 左边缘收纳位
            display.maxX - SnapGeometry.visualPeek            // 右边缘收纳位
        ]
    }
}
