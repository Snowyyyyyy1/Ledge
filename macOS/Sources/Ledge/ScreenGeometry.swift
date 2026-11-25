import AppKit

// 屏幕几何的 AX 坐标视图(左上原点)。
// AppKit 用主屏左下原点、AX/CGWindow 用左上原点,SPEC §1 要求所有 frame 注明坐标系——
// 换算集中在这一个地方,别处只拿 AX 坐标,免得每个调用点各自换一遍再各自算错一次。
//
// 每块屏都有**两个**矩形(见 ScreenBox):物理边界与排除菜单栏/Dock 后的可用边界。
// 这里是全项目唯一知道怎么从 NSScreen 取出它们的地方。

enum ScreenGeometry {
    /// 全部屏幕的 AX 表示(物理 + 可用)
    static func allBoxesAX() -> [ScreenBox] {
        guard let primaryHeight = coordinateSpaceHeight(for: NSScreen.screens) else {
            return []
        }
        return NSScreen.screens.map { box(for: $0, primaryHeight: primaryHeight) }
    }

    /// 全部屏幕物理 frame 的 AX 表示。屏幕拓扑判定(相邻排除、重新落屏)专用:
    /// 显示器按物理边界平铺,用可用边界会在屏幕之间开出幻影缝隙。
    static func allFramesAX() -> [CGRect] {
        allBoxesAX().map(\.full)
    }

    /// 全部屏幕可用区的 AX 表示。可达性判定专用:窗口躲在 Dock 后面等于抓不住。
    static func allVisibleFramesAX() -> [CGRect] {
        allBoxesAX().map(\.visible)
    }

    /// 找到与窗口实际相交最多的屏幕。
    ///
    /// 窗口拖动到两块屏之间的空隙时,没有任何屏幕相交,此时返回 nil。
    /// 不能把这类过渡状态静默归到主屏,否则吸附方向、固定控件和镜像都会跳屏。
    static func boxAX(containing axFrame: CGRect) -> ScreenBox? {
        guard let screen = screen(forAXFrame: axFrame),
              let primaryHeight = coordinateSpaceHeight(for: NSScreen.screens) else {
            return nil
        }
        return box(for: screen, primaryHeight: primaryHeight)
    }

    /// AX 左上原点矩形反查 AppKit 屏幕。
    ///
    /// 先按窗口与屏幕物理 frame 的相交面积排序,面积相同时按窗口中心到屏幕
    /// 矩形的距离排序,最后按 NSScreen 当前稳定顺序打破完全相同的平局。
    /// 没有实际相交时返回 nil,把屏幕间隙留给上层的上一有效状态或隐藏策略处理。
    static func screen(forAXFrame axFrame: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        guard let primaryHeight = coordinateSpaceHeight(for: screens), !screens.isEmpty else {
            return nil
        }
        let frames = screens.map { toAX($0.frame, primaryHeight: primaryHeight) }
        guard let index = bestScreenIndex(for: axFrame, in: frames) else { return nil }
        return screens[index]
    }

    /// 按物理 frame 反查该屏当前的可用区。
    ///
    /// 受控窗口锁定的是**物理** frame(它是 EdgeGroupKey 的哈希键,必须稳定;而可用区
    /// 会随 Dock 移动、自动隐藏而变,缓存下来会让融合分组静默裂开)。可用区因此不缓存,
    /// 每次用时现查——Dock 刚换到左边,指示条下一次显示就该躲开它。
    /// 该屏已不存在时退回物理 frame 本身,调用方拿到的仍是可用的几何。
    static func visibleFrameAX(for fullFrame: CGRect) -> CGRect {
        allBoxesAX().first { $0.full == fullFrame }?.visible ?? fullFrame
    }

    /// 鼠标位置(AppKit 左下原点)→ AX 左上原点
    static func mouseLocationAX() -> CGPoint {
        let loc = NSEvent.mouseLocation
        guard let primaryHeight = coordinateSpaceHeight(for: NSScreen.screens) else {
            return loc
        }
        return CGPoint(x: loc.x, y: primaryHeight - loc.y)
    }

    /// 吸附判定 + 邻屏排除(SPEC §4):贴着另一块屏幕的那条边对用户不是"屏幕边缘",
    /// 窗口往那推是进入隔壁屏,吸附只会碍事
    static func snapEdge(windowFrame: CGRect, screen: ScreenBox, mouseLocation: CGPoint) -> SnapEdge? {
        guard let edge = SnapGeometry.snapDecision(
            windowFrame: windowFrame, visibleFrame: screen.visible, mouseLocation: mouseLocation
        ) else { return nil }
        guard !SnapGeometry.bordersAnotherScreen(
            edge: edge, screenFrame: screen.full, screens: allFramesAX()
        ) else { return nil }
        return edge
    }

    /// 快捷键收纳的选边 + 同一条邻屏排除。
    ///
    /// 拖拽路径的排除写在 `snapEdge` 里,快捷键这条**同样需要**——实测:副屏上的 Safari
    /// 按"更靠左"收到副屏左缘,而那条边紧贴主屏,收纳位 x=405 正压在主屏中间完全可见。
    /// 那条边对用户根本不是"屏幕边缘"。
    ///
    /// 更近的那边被排除时改用另一边:用户按了键就是要把窗口收走,能收就别不响应。
    /// 两边都贴着别的屏(夹在中间的显示器)则放弃——没有可收之处。
    static func stowEdge(windowFrame: CGRect, screen: ScreenBox) -> SnapEdge? {
        let screens = allFramesAX()
        let preferred = SnapGeometry.nearerEdge(windowFrame: windowFrame, visibleFrame: screen.visible)
        for edge in [preferred, preferred == .left ? .right : .left] {
            if !SnapGeometry.bordersAnotherScreen(edge: edge, screenFrame: screen.full, screens: screens) {
                return edge
            }
        }
        return nil
    }

    private static func box(for screen: NSScreen, primaryHeight: CGFloat) -> ScreenBox {
        ScreenBox(
            full: toAX(screen.frame, primaryHeight: primaryHeight),
            visible: toAX(screen.visibleFrame, primaryHeight: primaryHeight)
        )
    }

    private static func toAX(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x, y: primaryHeight - rect.origin.y - rect.height,
            width: rect.width, height: rect.height
        )
    }

    private static func coordinateSpaceHeight(for screens: [NSScreen]) -> CGFloat? {
        guard !screens.isEmpty else { return nil }

        // AppKit 的全局原点通常落在主显示器上。按几何位置找它,避免依赖
        // NSScreen.screens 的枚举顺序;若系统正在重建显示器拓扑,用最高的 maxY
        // 保持转换有定义,而屏幕反查仍由 bestScreenIndex 严格决定。
        if let originScreen = screens
            .filter({ $0.frame.contains(CGPoint.zero) })
            .min(by: stableScreenOrder) {
            return originScreen.frame.maxY
        }
        return screens.map { $0.frame.maxY }.max()
    }

    private static func bestScreenIndex(for axFrame: CGRect, in screenFrames: [CGRect]) -> Int? {
        guard !screenFrames.isEmpty else { return nil }

        let center = CGPoint(x: axFrame.midX, y: axFrame.midY)
        let isPointProbe = axFrame.width <= 0 || axFrame.height <= 0
        let candidates = screenFrames.enumerated().map { index, screenFrame in
            let intersection = axFrame.intersection(screenFrame)
            let area = max(0, intersection.width) * max(0, intersection.height)
            let distance = distanceSquared(from: center, to: screenFrame)
            let containsPoint = screenFrame.contains(center)
            return (index: index, area: area, distance: distance, containsPoint: containsPoint)
        }

        if isPointProbe {
            return candidates
                .filter { $0.containsPoint }
                .min(by: { lhs, rhs in
                    lhs.distance == rhs.distance
                        ? lhs.index < rhs.index
                        : lhs.distance < rhs.distance
                })?
                .index
        }

        guard let bestArea = candidates.map({ $0.area }).max(), bestArea > 0 else {
            return nil
        }
        return candidates
            .filter { $0.area == bestArea }
            .min(by: { lhs, rhs in
                lhs.distance == rhs.distance
                    ? lhs.index < rhs.index
                    : lhs.distance < rhs.distance
            })?
            .index
    }

    private static func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }

        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }
        return dx * dx + dy * dy
    }

    private static func stableScreenOrder(_ lhs: NSScreen, _ rhs: NSScreen) -> Bool {
        if lhs.frame.minY != rhs.frame.minY { return lhs.frame.minY < rhs.frame.minY }
        if lhs.frame.minX != rhs.frame.minX { return lhs.frame.minX < rhs.frame.minX }
        if lhs.frame.width != rhs.frame.width { return lhs.frame.width < rhs.frame.width }
        return lhs.frame.height < rhs.frame.height
    }
}
