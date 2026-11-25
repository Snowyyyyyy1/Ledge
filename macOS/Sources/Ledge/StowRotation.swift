import Foundation

// 收纳窗口之间的轮转次序(SPEC §4 的唤回快捷键)。
//
// 原先"下一个"是从**此刻正展开的那一个**往后数的。可展开态只活 2.5s(§7 的宽限),
// 宽限一过就没有"当前",于是每一次按键都从头开始——实测:间隔 4.4s 连按 4 次全是同一个
// 窗口,间隔 1.0s 连按 3 次才正常轮转。轮转不该跟手速有关。
//
// 改由一个不会过期的游标记住"上一次展开的是谁",再从它之后往下数。
enum StowRotation {
    /// `ordered` 是稳定次序(先左后右、再按纵向位置);`eligible` 是其中此刻可展开的子集。
    /// 游标不在 `ordered` 里(那个 session 已经解除吸附)时从头开始。
    static func next(after cursor: UUID?, ordered: [UUID], eligible: Set<UUID>) -> UUID? {
        guard !ordered.isEmpty else { return nil }
        let start = cursor.flatMap { ordered.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        for offset in 0..<ordered.count {
            let candidate = ordered[(start + offset) % ordered.count]
            if eligible.contains(candidate) { return candidate }
        }
        return nil
    }
}
