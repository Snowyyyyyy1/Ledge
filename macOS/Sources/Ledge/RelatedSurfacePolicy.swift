import CoreGraphics

// 关联表面的判定(SPEC §3):从 WindowSurfaces 的 WindowServer/AX 采集里剥出来的纯决策部分。
//
// 几何回答得了"这块表面挨着主窗口",回答不了"它是不是主窗口的附属层"。同一个 App 的
// **另一个标准窗口**同样挨着:两个同尺寸窗口一展一收时,展开位向外扩 24pt 的命中区正好
// 蹭到收纳位那一条(实测 TextEdit:展开 (2672,396,656,422)、收纳 (3327,425,656,422),
// 横向只重叠 25pt 就算命中),而"面积 > 主窗 1.75×"这道过滤对同尺寸窗口天然不成立。
// 于是 alpha 0.01 被写到用户正在用的那个窗口上,而 collapse 这条路径没有还原点——
// 只有 detachInPlace / restoreAndRelease 才写得回 1.0。
//
// 今天看不见,是因为跨进程 alpha 在 macOS 27 上是空操作;而 SPEC §3 同时写明
// "将来 Apple 放开就自动恢复效果"。所以这是颗定时炸弹,不是无害的多余项。
//
// 分界线取"它是不是 AX 窗口":附属层(阴影层/边框层)不出现在 App 的 AX 窗口列表里,
// 独立窗口一定在。几何再怎么收紧也切不出这条线——层叠摆放的两个同尺寸窗口重叠率能到 0.97,
// 与真正的阴影层在几何上无法区分。
enum RelatedSurfacePolicy {
    struct Surface {
        let id: CGWindowID
        let bounds: CGRect
    }

    /// 匹配参数承自 fork 实测行为:重叠率 ≥0.72、面积 ≤主窗 1.75×、边条距离 ≤96pt、扩展命中区 -24/-96。
    static func geometricCandidates(
        primary: CGWindowID?, target: CGRect, surfaces: [Surface]
    ) -> [CGWindowID] {
        let targetArea = max(target.width * target.height, 1)
        let expandedTarget = target.insetBy(dx: -24, dy: -96)
        var matched: [CGWindowID] = primary.map { [$0] } ?? []

        for surface in surfaces {
            if matched.contains(surface.id) { continue }
            if surface.bounds.width < 24 || surface.bounds.height < 12 { continue }
            if surface.bounds.width * surface.bounds.height > targetArea * 1.75 { continue }

            let hOverlap = overlapRatio(surface.bounds.minX, surface.bounds.maxX, target.minX, target.maxX)
            let vOverlap = overlapRatio(surface.bounds.minY, surface.bounds.maxY, target.minY, target.maxY)
            let nearTopBottom = hOverlap >= 0.72 &&
                (abs(surface.bounds.minY - target.minY) <= 96 || abs(surface.bounds.maxY - target.maxY) <= 96)
            let nearSide = vOverlap >= 0.72 &&
                (abs(surface.bounds.minX - target.minX) <= 96 || abs(surface.bounds.maxX - target.maxX) <= 96)

            if expandedTarget.intersects(surface.bounds) || nearTopBottom || nearSide {
                matched.append(surface.id)
            }
        }
        return matched
    }

    /// `axWindowIDs == nil` = 读不到那个 App 的 AX 窗口列表,此时**一个候选都不敢留**。
    /// 这条判定的唯一下游是写 alpha:漏掉一层阴影只是留下鬼影,多写一个真窗口是让它隐形。
    /// 两种错的代价不对等,不确定的时候就该倒向不做事。
    static func excludingAXWindows(
        _ candidates: [CGWindowID], primary: CGWindowID?, axWindowIDs: Set<CGWindowID>?
    ) -> [CGWindowID] {
        guard let axWindowIDs else { return candidates.filter { $0 == primary } }
        return candidates.filter { $0 == primary || !axWindowIDs.contains($0) }
    }

    private static func overlapRatio(_ aMin: CGFloat, _ aMax: CGFloat, _ bMin: CGFloat, _ bMax: CGFloat) -> CGFloat {
        let overlap = min(aMax, bMax) - max(aMin, bMin)
        let span = min(aMax - aMin, bMax - bMin)
        guard span > 0 else { return 0 }
        return max(overlap, 0) / span
    }
}
