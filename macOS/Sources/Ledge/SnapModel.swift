import CoreGraphics
import Foundation

// 吸附模型层:纯类型与纯函数,全部可单测(PLAN §3 纪律)。
// 坐标系约定:本文件所有 frame 均为 AX/CGWindow 坐标系(左上原点,y 向下)。

enum SnapEdge: String, Codable, Sendable {
    case left
    case right
}

/// 正交状态模型的 placement 维度(SPEC §2)。pinMode P4 引入,transition 由 session 内 token 表达。
enum Placement: Equatable, Sendable {
    case floating
    case snapped(SnapEdge)
    case expanded(SnapEdge)

    var edge: SnapEdge? {
        switch self {
        case .floating: return nil
        case .snapped(let e), .expanded(let e): return e
        }
    }
}

/// 一块屏幕的两个矩形。混用它们是一整类"差一个 Dock 宽度"的顽固 bug 的根源,
/// 所以在唯一同时需要两者的地方(收纳位)强制成对传递,其余函数用参数名讲清要哪一个。
///
/// - `full`:物理边界。窗口"滑出屏幕"以它为准——收纳位必须真的落到物理屏之外,
///   落在 Dock 后面的话,那 1pt 会露在内容区里被用户看见。屏幕拓扑(相邻判定、
///   重新落屏)同样以它为准:显示器按物理边界平铺,用可用边界会开出幻影缝隙。
/// - `visible`:排除菜单栏与 Dock 之后的可用边界。一切**用户要看到、要点到**的东西
///   以它为准。它由系统实时给出,自动涵盖 Dock 自动隐藏、Dock 换边、外接屏没有 Dock、
///   刘海屏菜单栏更高——因此不需要像 fork 那样让用户手选"Dock 在哪边"。
struct ScreenBox: Equatable, Sendable {
    let full: CGRect
    let visible: CGRect
}

enum SnapGeometry {
    /// 视觉隐藏时窗口在屏内保留的宽度(SPEC §3)
    static let visualPeek: CGFloat = 1
    /// "窗口到了我要的位置"的唯一判据。**提交回读与审计必须共用它。**
    /// 曾经是两个数:提交回读硬编码 2pt、审计用 4pt。于是把窗口对齐到自己网格的 App
    /// 落在 3pt 偏差上时,同一个坐标同时是"没落地"(提交回报失败 → 吸附被放弃、
    /// 展开回滚)和"收纳位正确"(审计判 .ok)——那个 App 从此根本吸附不上,
    /// 而审计一直说一切正常。判"落地"的尺子比判"正确"的尺子还严,方向本身就是反的
    /// (2026-08-16 advisor 提出容差风险后核出)。
    static let landedTolerance: CGFloat = 4
    /// 边缘接近阈值(承自 fork 实现:窗口拖到距边 40pt 内松手即吸,宽容手感)
    static let edgeProximity: CGFloat = 40
    /// "窗口确实被拖动过"的最小位移(防止文字选择等拖拽误触发)
    static let minimumDragDistance: CGFloat = 5
    /// 收纳态圆角 App 图标的默认边长。实际值由 AppConfig.indicatorIconSize 提供。
    static let defaultIndicatorIconSize: CGFloat = 32
    /// 图标靠内容一侧的透明触发带宽度;物理边一侧由收纳入口的细 rail 覆盖。
    static let indicatorHitEdgeBand: CGFloat = 8
    /// 拖拽吸附预览使用的 rail 宽度;收纳入口的 rail 宽度由 AppConfig 提供。
    static let indicatorPreviewThickness: CGFloat = 22
    /// 兼容旧调用方/测试名称;不要用于收纳态入口几何。
    static let indicatorThickness: CGFloat = indicatorPreviewThickness

    /// 拖拽结束权威判定(SPEC §4,判定逻辑承自 fork handleMouseUp):
    /// 窗口边缘进入距屏幕边缘 40pt 内即候选;两边同时命中按"深入分数"择边,
    /// 平手(近全宽窗口)按鼠标在屏幕中线哪侧裁决。
    ///
    /// 按**可用边界**判定:Dock 在左侧时,用户拖到贴着 Dock 就已经是"顶到边了",
    /// 拿物理边界算的话他得再往 Dock 里推一个 Dock 宽度才吸得上,手感是坏的。
    static func snapDecision(windowFrame: CGRect, visibleFrame: CGRect, mouseLocation: CGPoint) -> SnapEdge? {
        let leftScore = (visibleFrame.minX + edgeProximity) - windowFrame.minX
        let rightScore = windowFrame.maxX - (visibleFrame.maxX - edgeProximity)
        switch (leftScore >= 0, rightScore >= 0) {
        case (true, false): return .left
        case (false, true): return .right
        case (true, true):
            if abs(leftScore - rightScore) < 0.5 {
                return mouseLocation.x < visibleFrame.midX ? .left : .right
            }
            return leftScore > rightScore ? .left : .right
        case (false, false): return nil
        }
    }

    /// 快捷键收纳的选边。**不能复用 `snapDecision`**:那条判据以"窗口边缘离屏幕边缘多近"
    /// 起手,再用鼠标位置裁平局——而按快捷键时窗口通常摆在屏幕中间、离两边都远,
    /// 鼠标也不在窗上,两个输入都不成立。这里改问"它更靠哪半边"。
    ///
    /// 恰好居中时取 `left`:得有个定死的答案,连按两次结果才可预期。
    static func nearerEdge(windowFrame: CGRect, visibleFrame: CGRect) -> SnapEdge {
        windowFrame.midX <= visibleFrame.midX ? .left : .right
    }

    /// 收纳位(visualHidden):留 1pt 在屏内(SPEC §3)。
    ///
    /// 横向用 `full`,纵向用 `visible`——这是全项目唯一同时需要两个矩形的地方:
    /// 窗口必须滑到**物理**屏外(停在 Dock 后面的话那 1pt 会露在内容区被看见),
    /// 而纵向仍要避开菜单栏,否则窗口顶部会钻到菜单栏底下。
    static func collapsedOrigin(edge: SnapEdge, windowFrame: CGRect, screen: ScreenBox) -> CGPoint {
        let y = clampedY(windowFrame: windowFrame, visibleFrame: screen.visible)
        switch edge {
        case .left: return CGPoint(x: screen.full.minX - windowFrame.width + visualPeek, y: y)
        case .right: return CGPoint(x: screen.full.maxX - visualPeek, y: y)
        }
    }

    /// 展开位:贴**可用**边完整可见——贴物理边会让窗口被 Dock 压住一条
    static func expandedOrigin(edge: SnapEdge, windowFrame: CGRect, visibleFrame: CGRect) -> CGPoint {
        let y = clampedY(windowFrame: windowFrame, visibleFrame: visibleFrame)
        switch edge {
        case .left: return CGPoint(x: visibleFrame.minX, y: y)
        case .right: return CGPoint(x: visibleFrame.maxX - windowFrame.width, y: y)
        }
    }

    /// 收纳态圆角 App 图标 frame(AX 坐标;渲染时由调用方转 AppKit 坐标)。
    /// 图标以窗口/融合分段的纵向中心为锚点,并夹在可用区内,因此 Dock 与菜单栏不会遮住入口。
    static func indicatorFrame(
        edge: SnapEdge,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        iconSize: CGFloat = defaultIndicatorIconSize
    ) -> CGRect {
        guard windowFrame.height > 0, visibleFrame.width > 0, visibleFrame.height > 0 else {
            return .zero
        }
        let y = clampedY(windowFrame: windowFrame, visibleFrame: visibleFrame)
        let height = min(windowFrame.height, visibleFrame.height)
        let size = min(max(iconSize, 1), height)
        let centerY = y + height / 2
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - size)
        let iconY = min(max(centerY - size / 2, minY), maxY)
        switch edge {
        case .left:
            return CGRect(x: visibleFrame.minX, y: iconY, width: size, height: size)
        case .right:
            return CGRect(x: visibleFrame.maxX - size, y: iconY, width: size, height: size)
        }
    }

    /// 收纳态 App 图标的独立命中 frame(AX 坐标)。
    ///
    /// 只包住图标和朝内容侧的 8pt 容错带。不要把物理屏幕边缘到可用区边缘
    /// 连成一个透明顶层窗口:AppKit 的 `hitTest(nil)` 不能让窗口服务器把事件穿透给
    /// 下层 App,那条透明桥会直接挡住用户拖动/缩放靠边窗口。
    static func indicatorHitFrame(
        edge: SnapEdge,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        iconSize: CGFloat = defaultIndicatorIconSize,
        physicalFrame _: CGRect? = nil
    ) -> CGRect {
        guard iconSize.isFinite else { return .zero }
        let icon = indicatorFrame(
            edge: edge, windowFrame: windowFrame, visibleFrame: visibleFrame, iconSize: iconSize
        )
        guard !icon.isEmpty else { return .zero }
        switch edge {
        case .left:
            return CGRect(
                x: icon.minX, y: icon.minY,
                width: icon.width + indicatorHitEdgeBand, height: icon.height
            )
        case .right:
            return CGRect(
                x: icon.minX - indicatorHitEdgeBand, y: icon.minY,
                width: icon.width + indicatorHitEdgeBand, height: icon.height
            )
        }
    }

    /// 物理屏幕边缘的独立细条命中 frame。它与图标 panel 分开,中间区域不存在窗口,
    /// 因此 Dock/安全区造成的间隔会真正穿透给下面的 App。
    static func indicatorEdgeTriggerFrame(
        edge: SnapEdge,
        windowFrame: CGRect,
        visibleFrame: CGRect,
        physicalFrame: CGRect,
        width: CGFloat
    ) -> CGRect {
        guard windowFrame.height > 0,
              visibleFrame.width > 0, visibleFrame.height > 0,
              physicalFrame.width > 0, physicalFrame.height > 0,
              width.isFinite else { return .zero }
        let y = clampedY(windowFrame: windowFrame, visibleFrame: visibleFrame)
        let height = min(windowFrame.height, visibleFrame.height)
        let triggerWidth = max(width, 1)
        switch edge {
        case .left:
            return CGRect(x: physicalFrame.minX, y: y, width: triggerWidth, height: height)
        case .right:
            return CGRect(
                x: physicalFrame.maxX - triggerWidth, y: y, width: triggerWidth, height: height
            )
        }
    }

    /// 拖拽吸附预览仍需要整段 rail + target 的旧 host 几何,与实际收纳入口分开。
    static func indicatorPreviewFrame(
        edge: SnapEdge,
        windowFrame: CGRect,
        visibleFrame: CGRect
    ) -> CGRect {
        let y = clampedY(windowFrame: windowFrame, visibleFrame: visibleFrame)
        let height = min(windowFrame.height, visibleFrame.height)
        switch edge {
        case .left:
            return CGRect(x: visibleFrame.minX, y: y, width: indicatorPreviewThickness, height: height)
        case .right:
            return CGRect(x: visibleFrame.maxX - indicatorPreviewThickness, y: y, width: indicatorPreviewThickness, height: height)
        }
    }

    // MARK: - 固定标签(展开态直接固定)

    /// 标签面板的边长,也是完整命中区。标签贴着窗口外沿,与窗口之间没有间距
    static let pinControlSize: CGFloat = 34
    /// 静息时标签从窗口外沿露出的宽度:窄到不碍事,又宽到一眼看得出那里有东西可以拉
    static let pinTabPeek: CGFloat = 7
    /// 按钮离屏幕边缘至少留这么多,否则会被挤到屏外点不着
    static let pinControlScreenPadding: CGFloat = 8

    /// 把 AX 全局矩形映射到对应显示器的 AppKit 全局坐标。
    ///
    /// 两套坐标都可能包含负的显示器原点,所以不能只拿主屏高度做一次全局翻转:
    /// 先转成当前显示器内的相对位置,再加回该显示器的 AppKit frame,上下排列的副屏才不会漂移。
    static func appKitFrame(
        forAXRect axRect: CGRect, screenAXFrame: CGRect, appKitScreenFrame: CGRect
    ) -> CGRect {
        let relativeX = axRect.minX - screenAXFrame.minX
        let relativeY = axRect.minY - screenAXFrame.minY
        return CGRect(
            x: appKitScreenFrame.minX + relativeX,
            y: appKitScreenFrame.maxY - relativeY - axRect.height,
            width: axRect.width,
            height: axRect.height
        )
    }

    /// 固定标签的三个矩形,AX 坐标。
    ///
    /// 三个而不是一个,因为这张标签挂在**窗口外面**,而"鼠标还在不在窗口上"决定窗口收不收起——
    /// 一张放在判定区外的标签,用户伸手去够的路上窗口就先收走了,标签跟着消失。
    struct PinControlFrames: Equatable {
        /// 标签面板的位置:内侧边正好贴着窗口外沿
        let button: CGRect
        /// 触发区:标签外扩一圈,向窗口内只探进 12pt。标签平时就露着一截,
        /// 不需要再靠一大块触发区"召唤"它;旧版向内探 56pt,正好盖住红绿灯和工具栏,
        /// 用户去点关闭按钮时图钉会突然弹出来
        let trigger: CGRect
        /// 安全区:标签外扩 10pt。**鼠标落在这里不算移出窗口**,否则去够标签的那一下就是自杀。
        /// 标签贴着窗口,外扩的 10pt 已经搭回窗口里面,中间没有缝
        let safe: CGRect
    }

    /// `window` 为展开态窗口矩形,`screen` 为该屏可用区,均为 AX 坐标(y 向下)。
    /// 返回 nil = 这一侧摆不下(窗口宽到贴满两边),此时不显示标签而不是硬塞一个点不着的。
    static func pinControlLayout(edge: SnapEdge, window: CGRect, screen: CGRect) -> PinControlFrames? {
        let size = pinControlSize
        let pad = pinControlScreenPadding
        // 标签挂在**背离吸附边**的那一侧:窗口收进左边,标签就在窗口右外沿。
        // 挂在吸附边那一侧等于挂到屏幕外面
        let outerIsRight = edge == .left
        let x: CGFloat
        if outerIsRight {
            guard window.maxX + size <= screen.maxX - pad else { return nil }
            x = window.maxX
        } else {
            guard window.minX - size >= screen.minX + pad else { return nil }
            x = window.minX - size
        }
        // 挂在标题栏下方:窗口顶端是圆角,贴着顶端挂,标签和窗口之间会裂开一道弧形的缝。
        // 窗口太矮时居中,免得标签探出窗口之外无处依附
        let y = window.height >= size + 48
            ? window.minY + 40
            : window.midY - size / 2
        let button = CGRect(x: x, y: y, width: size, height: size)
        return PinControlFrames(
            button: button,
            trigger: button.insetBy(dx: -12, dy: -12),
            safe: button.insetBy(dx: -10, dy: -10)
        )
    }

    /// 判定点是否在窗口的悬停缓冲区内(SPEC §5)
    static func isPoint(_ point: CGPoint, inside frame: CGRect, toleranceX: CGFloat, toleranceY: CGFloat) -> Bool {
        frame.insetBy(dx: -toleranceX, dy: -toleranceY).contains(point)
    }

    /// 展开态的"用户还在这儿吗"(SPEC §10)。
    ///
    /// 光看展开窗口的矩形是不够的:分段(融合条)把指示条挪到了均分位置,而窗口显式展开后回的是
    /// **自己的自然位置**,两者可以完全错开。于是鼠标明明停在触发展开的那条指示条上,
    /// 却被判成"在窗外"→ dwell 收起 → 指示条重现,来回震荡。
    /// 独占一条边时不会暴露:那时指示条正贴着窗口边缘,落在容差里。
    ///
    /// **指示条那一侧不加纵向容差**。同边相邻分段是首尾相接的(实测 y=396 h=259 | y=654 h=259),
    /// 给它 12pt 纵向容差,交界处 642–667 就同时属于两段:指向下一段时上一段判成"还在里面"
    /// 不肯收起,而下一段仍可能被用户显式展开——把单窗口的震荡换成两个窗口一起僵住,更糟。
    /// 横向容差保留:指示条贴着屏幕边缘,那个方向不与任何兄弟分段相邻。
    /// **固定按钮的安全区也算"还在这儿"**。按钮浮在窗口外面,而这个函数的答案决定窗口收不收起:
    /// 不并进来的话,用户伸手去点它的路上窗口就先收走了,按钮跟着消失——一颗永远点不到的按钮。
    /// 安全区本身已经含了外扩,这里不再叠加容差,免得判定区探进相邻分段(理由同指示条那一条)。
    static func isWithinExpandedReach(
        _ point: CGPoint, window: CGRect, indicator: CGRect?, edgeTrigger: CGRect? = nil,
        pinControlSafe: CGRect? = nil, toleranceX: CGFloat, toleranceY: CGFloat
    ) -> Bool {
        if isPoint(point, inside: window, toleranceX: toleranceX, toleranceY: toleranceY) { return true }
        if let pinControlSafe, pinControlSafe.contains(point) { return true }
        if let indicator,
           isPoint(point, inside: indicator, toleranceX: toleranceX, toleranceY: 0) { return true }
        guard let edgeTrigger else { return false }
        return isPoint(point, inside: edgeTrigger, toleranceX: toleranceX, toleranceY: 0)
    }

    /// 同边缘多窗口的指示条分段输入
    struct EdgeMember: Equatable {
        let id: UUID
        let bundleID: String
        let top: CGFloat
        let height: CGFloat
    }

    struct EdgeSegment: Equatable {
        let id: UUID
        let top: CGFloat
        let height: CGFloat
        /// 同 App 同边多窗口时的序号(自上而下从 1 起);同边没有同 App 兄弟时为 nil
        let ordinal: Int?
    }

    /// 分段至少要放得下图标标签,否则等于点不到
    static let minSegmentHeight: CGFloat = 56

    /// 融合条分段(SPEC §10):纯派生,不含交互状态。
    ///
    /// 自然跨度互不重叠时**保留原样**——指示条高度反映窗口高度,是有用的线索,
    /// 没理由为了整齐把它抹掉。一旦重叠就均分并集:重叠意味着有窗口的入口被压住点不到,
    /// 此时可达性优先于保真度。
    ///
    /// `blocked` 是邻居 App(Eave)在这条边上要的纵向范围(SPEC §10 让边)。上面的结果
    /// 不碰它们就原样返回;碰了先让开,让不开(空间不够每段 56pt)就和邻居平分。
    static func deriveSegments(
        members: [EdgeMember], visibleFrame: CGRect, blocked: [Range<CGFloat>] = []
    ) -> [EdgeSegment] {
        let sorted = members.sorted { $0.top < $1.top }
        let ordinal = ordinals(sorted)
        var spans = ownSpans(sorted, visibleFrame: visibleFrame)
        let colliding = blocked.filter { cut in spans.contains { overlapLength($0, cut) > 1 } }
        if !colliding.isEmpty {
            spans = yieldingSpans(sorted, visibleFrame: visibleFrame, blocked: blocked)
                ?? sharingSpans(sorted, visibleFrame: visibleFrame, neighbors: colliding)
        }
        return zip(sorted, spans).map { member, span in
            EdgeSegment(
                id: member.id, top: span.lowerBound, height: span.upperBound - span.lowerBound,
                ordinal: ordinal[member.id]
            )
        }
    }

    /// 不考虑邻居时的分段:不重叠保留自然跨度,重叠均分并集
    private static func ownSpans(_ sorted: [EdgeMember], visibleFrame: CGRect) -> [Range<CGFloat>] {
        let natural = sorted.map { $0.top..<($0.top + max($0.height, 0)) }
        let overlapping = sorted.indices.dropFirst().contains {
            sorted[$0].top < sorted[$0 - 1].top + sorted[$0 - 1].height - 1
        }
        guard overlapping else { return natural }

        let count = CGFloat(sorted.count)
        let naturalTop = sorted.map(\.top).min() ?? visibleFrame.minY
        let naturalBottom = sorted.map { $0.top + $0.height }.max() ?? visibleFrame.maxY
        // 并集夹进可用区,且保证每段够高;够不到就从可用区顶部起算
        var top = max(naturalTop, visibleFrame.minY)
        var span = min(naturalBottom, visibleFrame.maxY) - top
        if span < count * minSegmentHeight {
            span = min(count * minSegmentHeight, visibleFrame.height)
            top = min(top, max(visibleFrame.minY, visibleFrame.maxY - span))
        }
        let each = span / count
        return sorted.indices.map {
            let start = top + each * CGFloat($0)
            return start..<(start + each)
        }
    }

    /// 让开邻居后的分段;放不下返回 nil。
    /// - 单个窗口:缩到自然跨度扣掉邻居后最大的那块。指示条要挨着窗口,不搬去别处。
    /// - 多个窗口:先在并集里扣,放不下再用整条可用边扣,各段按纵向次序填进剩下的空隙。
    private static func yieldingSpans(
        _ sorted: [EdgeMember], visibleFrame: CGRect, blocked: [Range<CGFloat>]
    ) -> [Range<CGFloat>]? {
        guard let first = sorted.first, visibleFrame.height > 0 else { return nil }
        if sorted.count == 1 {
            let own = first.top..<(first.top + max(first.height, 0))
            guard let best = subtracting(blocked, from: own).max(by: { length($0) < length($1) }),
                  length(best) >= minSegmentHeight else { return nil }
            return [best]
        }
        let edge = visibleFrame.minY..<visibleFrame.maxY
        let unionTop = max(first.top, edge.lowerBound)
        let unionBottom = min(sorted.map { $0.top + $0.height }.max() ?? edge.upperBound, edge.upperBound)
        let union = unionTop..<max(unionTop, unionBottom)
        for area in [union, edge] {
            if let spans = distribute(sorted.count, over: subtracting(blocked, from: area)) { return spans }
        }
        return nil
    }

    /// 让不开时和邻居平分:邻居压到的每一段当作一个成员,和 Ledge 的窗口一起均分并集——
    /// 与同边多窗口重叠时是同一条规则。只取 Ledge 自己那几份;邻居避开 Ledge 公布的段,
    /// 剩下的那份就是它的。不平分的话,邻居占满整条边(Eave 没设高度的网站)时 Ledge 一寸不让,
    /// 邻居就一寸都拿不到。
    private static func sharingSpans(
        _ sorted: [EdgeMember], visibleFrame: CGRect, neighbors: [Range<CGFloat>]
    ) -> [Range<CGFloat>] {
        let neighborMembers = neighbors.map {
            EdgeMember(id: UUID(), bundleID: "", top: $0.lowerBound, height: $0.upperBound - $0.lowerBound)
        }
        let ledgeIDs = Set(sorted.map(\.id))
        // 同一个 top 时 Ledge 在前,结果不依赖排序的稳定性
        let all = (sorted + neighborMembers).sorted {
            ($0.top, ledgeIDs.contains($0.id) ? 0 : 1) < ($1.top, ledgeIDs.contains($1.id) ? 0 : 1)
        }
        let shares = Dictionary(uniqueKeysWithValues: zip(all.map(\.id), ownSpans(all, visibleFrame: visibleFrame)))
        return sorted.map { shares[$0.id] ?? ($0.top..<($0.top + max($0.height, 0))) }
    }

    /// 把 n 段分进若干空隙:每次把下一段给"多放一段后每段最高"的空隙,各段高度因此尽量接近。
    /// 任一段低于 56pt 就算放不下。
    private static func distribute(_ count: Int, over gaps: [Range<CGFloat>]) -> [Range<CGFloat>]? {
        var counts = Array(repeating: 0, count: gaps.count)
        let share = { (i: Int) in length(gaps[i]) / CGFloat(counts[i] + 1) }
        for _ in 0..<count {
            guard let pick = gaps.indices.filter({ share($0) >= minSegmentHeight })
                .max(by: { share($0) < share($1) }) else { return nil }
            counts[pick] += 1
        }
        return gaps.indices.flatMap { i -> [Range<CGFloat>] in
            guard counts[i] > 0 else { return [] }
            let each = length(gaps[i]) / CGFloat(counts[i])
            return (0..<counts[i]).map {
                let start = gaps[i].lowerBound + each * CGFloat($0)
                return start..<(start + each)
            }
        }
    }

    /// 从 area 里扣掉 blocked,剩下的空隙按纵向次序
    static func subtracting(_ blocked: [Range<CGFloat>], from area: Range<CGFloat>) -> [Range<CGFloat>] {
        blocked.reduce([area]) { gaps, cut in
            gaps.flatMap { gap -> [Range<CGFloat>] in
                guard cut.overlaps(gap) else { return [gap] }
                return [
                    gap.lowerBound..<max(gap.lowerBound, cut.lowerBound),
                    min(gap.upperBound, cut.upperBound)..<gap.upperBound,
                ].filter { !$0.isEmpty }
            }
        }
    }

    private static func length(_ range: Range<CGFloat>) -> CGFloat { range.upperBound - range.lowerBound }

    private static func overlapLength(_ a: Range<CGFloat>, _ b: Range<CGFloat>) -> CGFloat {
        min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound)
    }

    /// 同 App 序号(SPEC §10)。分段解决"点得到"、取色解决"点的是谁",但**取色只认 App**——
    /// 同一个 App 的两段图标一样、颜色也一样,退回到跟一根长条同样的匿名。
    ///
    /// 只发给"同边有同 App 兄弟"的那些窗口:跨 App 是常见情形,那里本就分得清,
    /// 一个数字都不该多出来。编号按纵向次序,于是它与分段次序、与快捷键轮转的次序
    /// (`orderedStowSessions` 同样按 top 排)天然是同一个顺序,不必再教用户第二套规则。
    private static func ordinals(_ sortedByTop: [EdgeMember]) -> [UUID: Int] {
        var total: [String: Int] = [:]
        for member in sortedByTop { total[member.bundleID, default: 0] += 1 }
        var seen: [String: Int] = [:]
        var result: [UUID: Int] = [:]
        for member in sortedByTop where total[member.bundleID] ?? 0 > 1 {
            let next = (seen[member.bundleID] ?? 0) + 1
            seen[member.bundleID] = next
            result[member.id] = next
        }
        return result
    }

    /// 相邻显示器排除(SPEC §4):某条边如果紧贴着另一块屏幕,它对用户就不是"屏幕边缘"——
    /// 窗口往那边推是进入另一块屏,吸附反而碍事。
    static func bordersAnotherScreen(edge: SnapEdge, screenFrame: CGRect, screens: [CGRect]) -> Bool {
        screens.contains { other in
            guard other != screenFrame else { return false }
            // 垂直方向必须真的有重叠,只在角上碰一下不算相邻
            let verticalOverlap = min(other.maxY, screenFrame.maxY) - max(other.minY, screenFrame.minY)
            guard verticalOverlap > 1 else { return false }
            switch edge {
            case .left: return abs(other.maxX - screenFrame.minX) <= 1
            case .right: return abs(other.minX - screenFrame.maxX) <= 1
            }
        }
    }

    /// 显示器拓扑变化后为受控窗口重新选屏(P3a):
    /// 原屏还在就用原屏;拔掉了就选与原屏区域重叠最多的那块(用户通常在原位置附近继续用);
    /// 都不重叠则退回第一块屏。没有任何屏幕时返回 nil。
    static func rehomeScreen(previous: CGRect, screens: [CGRect]) -> CGRect? {
        if screens.contains(previous) { return previous }
        var best: CGRect?
        var bestArea: CGFloat = 0
        for screen in screens {
            let overlap = screen.intersection(previous)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                best = screen
            }
        }
        return best ?? screens.first
    }

    /// 把 y 夹进可用范围,保证窗口纵向完整可见(拓扑变化后原 y 可能已越界)
    static func clampY(_ y: CGFloat, height: CGFloat, visibleFrame: CGRect) -> CGFloat {
        min(max(y, visibleFrame.minY), max(visibleFrame.minY, visibleFrame.maxY - height))
    }

    /// 崩溃救援的落点(SPEC §8):优先用记录里的贴边可见位;记录的显示器已不在时
    /// 落到现有屏幕并夹紧。救援的底线是"一定回到屏内",不是"回到原处"。
    /// screens 为空或尺寸无效时原样返回 safeOrigin(无屏可放,由调用方按未确认处理)。
    ///
    /// 选屏用 `full`(救援记录里存的是物理 frame,得对得上),夹取用 `visible`——
    /// 救回来的窗口要让用户抓得住,落在 Dock 或菜单栏底下等于没救。
    static func rescueOrigin(
        safeOrigin: CGPoint, size: CGSize, recordedDisplay: CGRect, screens: [ScreenBox]
    ) -> CGPoint {
        let host = screens.first { $0.full == recordedDisplay }
            ?? screens.first { $0.full.contains(safeOrigin) }
            ?? screens.first
        guard let host, size.width > 0, size.height > 0 else { return safeOrigin }
        let usable = host.visible
        return CGPoint(
            x: min(max(safeOrigin.x, usable.minX), max(usable.minX, usable.maxX - size.width)),
            y: min(max(safeOrigin.y, usable.minY), max(usable.minY, usable.maxY - size.height))
        )
    }

    /// 收纳位漂移的形态(SPEC §11)。
    ///
    /// 系统不稳定期由 SettlingWindow 单独处理。剩下的漂移分两种形态:
    /// - 窗口仍在屏外徘徊:目标 App 只是不接受我给的精确坐标;
    /// - 窗口被**完整放回屏上**:可能是外部窗口管理器/用户搬的,也可能是 App 自己恢复了几何。
    ///
    /// **后者这两种可能在单帧里无法区分**(2026-08-07 微信实测教训:只看一帧就交还,
    /// 会把"App 抢了一下"误判成"用户要用它",表现为吸附完指示条自己就没了)。
    /// 判据因此不是形态本身,而是**纠正一次之后它回不回来**——见 `auditSnappedGeometry`。
    enum DriftKind {
        /// 仍在屏外徘徊
        case offscreenJitter
        /// 已被完整放回屏上
        case placedOnScreen
    }

    /// 收纳态下窗口只有 visualPeek 一线在屏内,过半可见只可能是被整个搬上来的;
    /// 按所有屏幕取最大交集,窗口被搬到另一块屏时同样成立。
    static let placedOnScreenRatio: CGFloat = 0.5

    /// 窗口面积落在屏幕上的最大占比。按所有屏幕取最大值,窗口被搬到另一块屏时同样成立。
    static func visibleRatio(of frame: CGRect, screens: [CGRect]) -> CGFloat {
        let area = frame.width * frame.height
        guard area > 0 else { return 0 }
        return screens.reduce(CGFloat.zero) { best, screen in
            let overlap = screen.intersection(frame)
            guard !overlap.isNull else { return best }
            return max(best, overlap.width * overlap.height / area)
        }
    }

    static func driftKind(actual: CGRect, screens: [CGRect]) -> DriftKind {
        visibleRatio(of: actual, screens: screens) >= placedOnScreenRatio
            ? .placedOnScreen : .offscreenJitter
    }

    /// 纠正过至少这么多次仍被放在屏上,才判定"是别人要它在那儿"
    static let externalIntentMinFights = 2

    /// 一轮审计抓到漂移之后,该往哪个账上记。
    ///
    /// **两个计数回答的是两种不同的问题,所以能喂给它们的证据也不同**——这条区分是
    /// 2026-08-16 一次自伤换来的:当时把两个出口一起挂在"上一轮补正落地了吗"上面,
    /// 结果目标 App 彻底不响应时计数永不增长,两条出口都不再触发,session 就在兼容轮询里
    /// 无限循环——而它还占着 `.managed`,救援重放也被挡在外面。修一个误判,换来一个死循环。
    ///
    ///  · `fights` —— "是不是有人在跟我们抢"。这是关于**对方意图**的结论,
    ///    只有我们真的推出去过才算证据;推没送到时窗口不动是理所当然,不是谁在抢。
    ///  · `unresolved` —— "我们还搞不搞得定"。这是关于**我们自己能力**的结论,
    ///    推不出去恰恰是最强的证据,绝不能因此不记账,否则"打不过就别打了"这条
    ///    有界补正的边界就消失了。
    ///
    /// 系统沉降期两者都不记:那期间的漂移由 SettlingWindow 负责,会自行消退。
    struct AuditTally: Equatable {
        var fights = 0
        var unresolved = 0

        static let clean = AuditTally()
    }

    static func nextTally(
        _ current: AuditTally, systemSettled: Bool, lastCorrectionLanded: Bool
    ) -> AuditTally {
        guard systemSettled else { return current }
        return AuditTally(
            fights: current.fights + (lastCorrectionLanded ? 1 : 0),
            unresolved: current.unresolved + 1
        )
    }

    /// 是否该把管理权交还给外部意图(SPEC §11)。
    ///
    /// 只看几何是不够的:"App 自己把窗口恢复了"和"用户用 Rectangle 摆了个左半屏"
    /// 在单帧里完全一样。真机教训(2026-08-07,微信):只凭一帧就交还,会把前者
    /// 误判成后者,用户看到的是"吸附完指示条自己就没了"。
    ///
    /// 加上 `fightStreak` 这一维就分得开了——**先纠正一次,看它回不回来**:
    /// App 抢一下就罢手是常态(纠正后下一轮就干净了,计数归零);
    /// 而用户/外部工具放的位置是他要的,纠正完还会在那儿。
    static func shouldSurrenderToExternalIntent(
        actual: CGRect, screens: [CGRect], fightStreak: Int
    ) -> Bool {
        guard fightStreak >= externalIntentMinFights else { return false }
        return driftKind(actual: actual, screens: screens) == .placedOnScreen
    }

    /// 救援成功的判据不是"坐标精确相等"(目标 App 可能把位置夹到自己允许的范围),
    /// 而是"用户抓得住":与某块屏幕**可用区**的交集大到足以拖动。
    /// 用可用区而非物理区:整个躲在 Dock 后面的窗口,层级上根本点不到。
    static let reachableMinWidth: CGFloat = 80
    static let reachableMinHeight: CGFloat = 40

    static func isReachable(_ frame: CGRect, visibleFrames: [CGRect]) -> Bool {
        visibleFrames.contains { usable in
            let overlap = usable.intersection(frame)
            return !overlap.isNull && overlap.width >= reachableMinWidth && overlap.height >= reachableMinHeight
        }
    }

    private static func clampedY(windowFrame: CGRect, visibleFrame: CGRect) -> CGFloat {
        let maxY = visibleFrame.maxY - windowFrame.height
        return min(max(windowFrame.origin.y, visibleFrame.minY), max(visibleFrame.minY, maxY))
    }
}
