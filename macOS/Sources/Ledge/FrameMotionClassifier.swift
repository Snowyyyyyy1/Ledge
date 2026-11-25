import CoreGraphics
import Foundation

/// 「这一格写下去之后,窗口是怎么到那儿的」——它决定这次动画归谁。
///
/// 逐帧路径的前提是目标 App **不会自己补间**:Ledge 写一格,它跳一格。若它其实会补间,
/// Ledge 的每一格都会再触发它自己的一段缓动,两套动画叠着走;而格数一旦被慢写压到个位数,
/// 动画就退化成"跳一格、停一下"(2026-09-10 现场:展开只落 2 帧,AX 78.8ms)。
///
/// **判据必须来自观测,不能来自 `AXEnhancedUserInterface`。** 属性只是提示,而实测新启动的
/// Chromium/Electron 进程会短暂答 `false`:Linear 从启动到翻 true 之间成功读到过一次
/// `raw=0(success) 值=false`;Codex 重启后那两秒两次判定都落在逐帧路径上(19:53:32.96 吸附
/// 17 帧、19:53:34.45 展开 2 帧),1.4 秒后同一个窗口又交给目标 App 补间。照属性分流,
/// 就会把会补间的窗口交到逐帧路径上,而那正是被报"卡断"的那两次展开。
///
/// 采集在 `WindowGeometryDriver`(CGWindowList,零 AX IPC,不进正在补间的那个进程),
/// 判定在这里 —— 与 `WindowSettlePolicy`、`RelatedSurfacePolicy` 同一分工:观测与判据分开,
/// 判据可单测。
struct FrameMotionClassifier {
    enum Verdict: Equatable {
        /// 窗口被看见停在"上一格位置"与"这一格位置"之间 → 它自己在补间
        case tween
        /// 窗口直接出现在写下的位置、中间没有别的位置 → 写多少落多少,逐帧路径成立
        case teleport
    }

    /// 步长小于它就没有判据可言:窗口只挪几像素时,"停在中间"和"还没开始动"分辨不出来。
    /// 攒够再判,不猜。
    static let minimumTravel: CGFloat = 8
    /// 「已经到写下的位置」的容差。CGWindowList 给整点,但别写成 `==`
    static let landedEpsilon: CGFloat = 1.5
    /// 判"瞬移"需要连续几拍停在写下的位置。一次补间最短也有十几帧,3 拍(≈48ms)在
    /// 两种形状之间留足了分辨力。
    static let teleportSamples = 3

    private var previous: CGPoint?
    private var written: CGPoint?
    private var settled = 0

    /// 记下这一格的位置区间。每写一格开一段新的观测,跨格的位置不算数——
    /// 那不叫补间,叫"上一格还没落地"。
    mutating func beginStep(from: CGPoint, to: CGPoint) {
        previous = from
        written = to
        settled = 0
    }

    /// 喂一次窗口的实际位置(CGWindowList)。没结论就返回 nil,继续等下一拍。
    mutating func observe(_ origin: CGPoint) -> Verdict? {
        guard let previous, let written else { return nil }
        // 判在位移大的那根轴上:X 为主的是左右边缘,竖直边缘同理
        let delta = written.x - previous.x
        let vertical = abs(written.y - previous.y) > abs(delta)
        let from = vertical ? previous.y : previous.x
        let to = vertical ? written.y : written.x
        let at = vertical ? origin.y : origin.x
        guard abs(to - from) >= Self.minimumTravel else { return nil }

        // A sample beyond the endpoint is not evidence of interpolation within
        // this step (for example, after clamping or an unrelated window move).
        let insideRange = at > min(from, to) && at < max(from, to)
        if insideRange, abs(at - to) > Self.landedEpsilon {
            return .tween
        }
        if abs(at - to) <= Self.landedEpsilon {
            settled += 1
            if settled >= Self.teleportSamples { return .teleport }
        } else {
            settled = 0
        }
        return nil
    }
}
