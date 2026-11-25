import AppKit
import QuartzCore

/// vblank 节拍源:动画每帧等一次真实的显示刷新,而不是按定时器猜。
///
/// 定时器节流(`Task.sleep` / `asyncAfter`)与屏幕刷新的相位是随机漂移的,
/// 会出现某些刷新周期写两次、下一个周期一次都没写,表现为速度不均匀。
/// `CADisplayLink` 的 `targetTimestamp` 直接给出该帧的目标呈现时间,
/// 既是节拍也是单调时钟,插值进度用它算最准。
@MainActor
final class DisplayFrameClock: NSObject {
    private var link: CADisplayLink?
    private var waiter: CheckedContinuation<CFTimeInterval?, Never>?

    /// 时钟轮次。一个 driver 只有一个时钟,而同一 driver 上**两个 `animate()` 可以重叠**——
    /// `expand()` 在 `await` 之前就置了 `.expanded`,所以滑动途中 `collapse()` 的 guard
    /// 照样通过。此时旧动画退出时的 `defer { stop() }` 会关掉**新动画刚建的** link,
    /// 新动画首次 `nextFrame()` 就拿到 nil → break → 直接 commit,整段滑动退化成瞬移。
    /// 所以关钟必须出示自己那一轮的凭据。
    private var epoch: UInt64 = 0

    /// 返回本轮凭据,调用方需在关钟时出示
    @discardableResult
    func start(on screen: NSScreen) -> UInt64 {
        stop()   // 无条件:接管者有权关掉上一轮,并让它的等待者立刻拿到 nil 而退出
        epoch &+= 1
        let link = screen.displayLink(target: self, selector: #selector(handleFrame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        return epoch
    }

    /// `epoch` 为 nil 表示无条件停;带凭据时,只有仍持有当前轮次的调用方能停
    func stop(epoch: UInt64? = nil) {
        if let epoch, epoch != self.epoch { return }
        link?.invalidate()
        link = nil
        let pending = waiter
        waiter = nil
        pending?.resume(returning: nil)   // 绝不能让等待者悬挂
    }

    /// 等下一个 vblank,返回该帧的目标呈现时间;时钟已停止时返回 nil
    func nextFrame() async -> CFTimeInterval? {
        guard link != nil else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<CFTimeInterval?, Never>) in
            let previous = waiter
            waiter = continuation
            previous?.resume(returning: nil)
        }
    }

    @objc private func handleFrame(_ link: CADisplayLink) {
        let pending = waiter
        waiter = nil
        pending?.resume(returning: link.targetTimestamp)
    }
}
