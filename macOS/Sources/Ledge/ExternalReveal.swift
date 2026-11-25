import Foundation

// 外部唤回:别的 App 请 Ledge 把某个 App 收在边上的窗口展开(SPEC §6.1)。
// 目前的发送方是 Fringe:在刘海里点一个会话"去终端"时,终端窗口可能正被 Ledge 收着,
// 激活了 App 而窗口仍在屏外。Ledge 的意图系统只认 Dock / 通知 / cmd-tab 三种点击,
// 刘海里的点击它看不见,这一下"我要这个窗口"必须由对方明说。
//
// 契约(对方只依赖这一节):
// - 分布式通知 `com.snowyy.ledge.reveal`,object 为 nil,deliverImmediately。
// - userInfo:
//     bundleID: String     必填。要唤回哪个 App 的窗口
//     pid: Int             可选。同一 bundle 有多个进程时只看这一个
//     titleHint: String    可选。窗口标题里含它(不分大小写)的优先;Fringe 传会话的项目目录名
// - 这个 App 没有收在边上的窗口 → 什么都不做。已经展开的那个就是要的 → 什么都不做。
// - 没有 titleHint、或一个都对不上 → 按轮转游标取下一个(与唤回快捷键同一个次序)。
// - 只展开,不收起:这不是开关。Ledge 没在运行时没人接,发送方不用等回音。
enum ExternalReveal {
    static let notificationName = Notification.Name("com.snowyy.ledge.reveal")

    struct Request: Equatable, Sendable {
        let bundleID: String
        let pid: pid_t?
        let titleHint: String?
    }

    /// 字段缺失或类型不对 → nil(整条不认,不猜)
    static func parse(_ userInfo: [AnyHashable: Any]?) -> Request? {
        guard let bundleID = userInfo?["bundleID"] as? String, !bundleID.isEmpty else { return nil }
        let pid = (userInfo?["pid"] as? NSNumber).map { pid_t($0.int32Value) }
        let hint = (userInfo?["titleHint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Request(bundleID: bundleID, pid: pid, titleHint: hint?.isEmpty == false ? hint : nil)
    }

    /// 按标题线索挑窗口。`titles` 按稳定次序排好;读不到标题的记 nil。
    /// 恰好一个命中才算数:多个都含线索时它说明不了要哪个,交给轮转,不在这里猜。
    static func match(hint: String?, titles: [(id: UUID, title: String?)]) -> UUID? {
        guard let hint else { return nil }
        let hits = titles.filter { $0.title?.range(of: hint, options: .caseInsensitive) != nil }
        return hits.count == 1 ? hits[0].id : nil
    }
}
