import Foundation

// 系统物理不稳定期(2026-08-06 由真机日志暴露)。
//
// 外接屏断开→接回、睡眠唤醒的过程中,拓扑事件会**连发数次**,窗口位置写不进去,
// macOS 自己也在搬窗口。这段时间里"位置抢不回来"不代表目标 App 在对抗。
//
// 实测事故:一次唤醒 + 拔插,三个已吸附窗口在 6 秒内耗尽"连续 3 次抢不回就放弃"的额度,
// 全部被交还管理权——而那恰恰是最不该放弃的时刻。
//
// fork 对同类问题的处理是 Space 切换后"延迟 0.7s 检测系统的物理稳定状态",
// 它承认这个期间存在。拓扑变化比 Space 切换剧烈,窗口要更久;而且**连续事件要顺延**,
// 否则第一次事件的沉降期会在后续事件还在发生时就到期。

struct SettlingWindow {
    private var lastEventAt: TimeInterval
    private let duration: TimeInterval

    /// `startedSettling`:构造时是否立即处于沉降期。启动时应为 false——
    /// 刚启动没有理由认为系统不稳定,那只会让开头 20 秒的真实对抗被漏掉。
    init(duration: TimeInterval, now: TimeInterval, startedSettling: Bool = false) {
        self.duration = duration
        self.lastEventAt = startedSettling ? now : now - duration - 1
    }

    /// 记一次拓扑/唤醒事件;连续事件顺延沉降期
    mutating func noteEvent(at now: TimeInterval) {
        lastEventAt = now
    }

    func isSettling(at now: TimeInterval) -> Bool {
        now - lastEventAt < duration
    }
}
