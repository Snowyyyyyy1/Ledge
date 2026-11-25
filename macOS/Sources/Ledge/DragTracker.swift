import CoreGraphics
import Foundation

// 拖拽轮次的纯状态 reducer(HARDENING §2):generation 防陈旧样本/跨轮污染,
// baseline 必须建立且位移达标才 armed(堵住"贴边窗口内选文字误预览"),
// finish 幂等(mouseUp 与释放轮询双通道去重)。无副作用,全部可单测。
struct DragTracker {
    enum Phase: Equatable {
        case idle
        case tracking   // 已开始,baseline 建立中/位移未达标
        case armed      // 窗口确实被拖动,允许评估预览
    }

    private(set) var generation: UInt64 = 0
    private(set) var phase: Phase = .idle
    private(set) var pid: pid_t?
    private(set) var windowID: CGWindowID?
    private(set) var baseline: CGRect?

    var isActive: Bool { phase != .idle }

    /// 开始新一轮拖拽,返回本轮 generation
    mutating func begin(pid newPID: pid_t) -> UInt64 {
        generation += 1
        phase = .tracking
        pid = newPID
        windowID = nil
        baseline = nil
        return generation
    }

    /// 接受一个探测样本;返回 true 表示当前处于 armed(可评估预览)。
    /// 焦点窗口变化会重建 baseline(重新计位移);陈旧 generation/已结束的样本一律拒绝。
    mutating func acceptSample(generation g: UInt64, pid samplePID: pid_t, windowID id: CGWindowID, frame: CGRect, minimumDrag: CGFloat) -> Bool {
        guard g == generation, isActive, samplePID == pid else { return false }
        if windowID != id {
            windowID = id
            baseline = frame
            phase = .tracking
            return false
        }
        if phase == .armed { return true }
        guard let baseline else {
            self.baseline = frame
            return false
        }
        if abs(frame.origin.x - baseline.origin.x) >= minimumDrag ||
            abs(frame.origin.y - baseline.origin.y) >= minimumDrag {
            phase = .armed
            return true
        }
        return false
    }

    /// 结束本轮;返回 true 表示本次 finish 有效(幂等:重复/陈旧 finish 返回 false)。
    /// 结束后 windowID/pid 保留供收尾读取,直到下一次 begin。
    mutating func finish(generation g: UInt64) -> Bool {
        guard g == generation, isActive else { return false }
        phase = .idle
        return true
    }
}
