import AppKit

// 展开态挂在窗口外沿的固定标签,以及可选的固定描边。
//
// **为什么要有它**:固定展开这个能力一直都在,但入口只有"再点一次指示条"和右键菜单。
// 前者要求用户先知道"展开之后指示条还能再点一次会变成固定",后者要求他先想到去右键——
// 两条都是"知道了才用得上"。而窗口正展开着的时候,手就在窗口上,眼睛也在窗口上;
// 窗口边上的入口是唯一不需要先知道的入口。
//
// **为什么是标签而不是浮着的按钮(2026-10-14)**:旧版是一颗离窗口 10pt 的图钉,只有鼠标走到
// 窗口内侧上角才出现。不知道它的人碰不到,知道它的人去点红绿灯时又被它弹出来打扰。
// 现在标签一直从窗口外沿露出一小截,靠近才滑出图钉,固定后染成 App 的取色、保持伸出——
// 和收纳态贴在屏幕边上的那张图标挂签是同一个比喻:收起时屏幕边挂一张,展开时窗口边挂一张。
//
// **它的几何是个陷阱**,`SnapGeometry.pinControlLayout` 的注释写了:标签在窗口外面,
// 而"鼠标还在不在窗口上"决定窗口收不收起,所以去够它的那条路必须先算进判定区。
@MainActor
final class PinControlPanel {
    var onToggle: (() -> Void)?

    private static let enterDuration: TimeInterval = 0.2
    private static let exitDuration: TimeInterval = 0.14
    /// 描边离窗口外沿的距离,也是线宽:贴着窗口画,不压窗口内容
    fileprivate static let outlineWidth: CGFloat = 3

    private let panel: NSPanel
    private let tab = PinTabView(frame: .zero)
    private let outlinePanel: NSPanel
    private let outline = PinOutlineView(frame: .zero)
    private var presented = false
    private var outlinePresented = false

    init() {
        panel = Self.makePanel()
        // .nonactivatingPanel 是硬要求:点它把 Ledge 顶到前台的话,展开态的
        // "焦点已经离开目标 App = 收起来"会立刻把窗口收掉——按下去就把自己关了
        panel.contentView = tab

        // 描边只是画,鼠标必须穿过去落到窗口和桌面上
        outlinePanel = Self.makePanel()
        outlinePanel.ignoresMouseEvents = true
        outlinePanel.contentView = outline
        tab.onToggle = { [weak self] in self?.onToggle?() }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    /// frames 与 window 为 AX 坐标。`extended` 由调用方按"鼠标在触发区/安全区里,或已固定"决定;
    /// `outline` = 已固定且用户开了固定描边。
    /// 屏幕参数用于把当前副屏的 AX 坐标映射到 AppKit 坐标,不能偷用主屏高度。
    func update(
        frames: SnapGeometry.PinControlFrames,
        window: CGRect,
        extended: Bool,
        isPinned: Bool,
        outline showOutline: Bool,
        tint: IconTint?,
        edge: SnapEdge,
        screenAXFrame: CGRect? = nil,
        appKitScreenFrame: CGRect? = nil
    ) {
        guard let target = appKitFrame(
            frames.button, screenAXFrame: screenAXFrame, appKitScreenFrame: appKitScreenFrame
        ), let windowFrame = appKitFrame(
            window, screenAXFrame: screenAXFrame, appKitScreenFrame: appKitScreenFrame
        ) else {
            // 显示器拓扑切换期间没有完整映射时,先隐藏而不是把标签翻到主屏。
            return hide()
        }
        tab.apply(isPinned: isPinned, extended: extended, tint: tint, edge: edge)
        // 只露一小截时整块面板放行鼠标:它贴着窗口外沿,拦下来就挡住了窗口的缩放边和旁边的东西。
        // 伸出由展开监视按鼠标位置判定,用不着面板自己收事件
        panel.ignoresMouseEvents = !(extended || isPinned)
        updateOutline(
            visible: showOutline,
            frame: windowFrame.insetBy(dx: -Self.outlineWidth, dy: -Self.outlineWidth),
            tint: tint
        )
        guard !presented else {
            // 已经亮着:跟着窗口走,不重播出场动画
            panel.setFrame(target, display: true)
            return
        }
        presented = true
        panel.setFrame(target, display: false)
        // 出场 = 标签从窗口外沿里长出来,而不是凭空淡入像是贴上去的
        tab.collapseForEntrance()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.enterDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        tab.apply(isPinned: isPinned, extended: extended, tint: tint, edge: edge)
    }

    /// 入口状态变化时立即刷新标签,不用等下一次展开监视采样。
    /// 描边要窗口矩形才画得出来,所以这里只负责立刻撤掉它;重新出现交给下一拍采样
    func setPinned(_ isPinned: Bool) {
        tab.setPinned(isPinned)
        if !isPinned { hideOutline() }
    }

    func hide() {
        hideOutline()
        guard presented else {
            panel.orderOut(nil)
            return
        }
        presented = false
        fadeOut(panel, isPresented: { [weak self] in self?.presented ?? false })
    }

    private func updateOutline(visible: Bool, frame: CGRect, tint: IconTint?) {
        guard visible else { return hideOutline() }
        outline.apply(tint: tint)
        guard !outlinePresented else {
            // 展开监视每 100ms 调一次,窗口没动就不重绘
            if outlinePanel.frame != frame { outlinePanel.setFrame(frame, display: true) }
            return
        }
        outlinePresented = true
        outlinePanel.setFrame(frame, display: false)
        outlinePanel.alphaValue = 0
        outlinePanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.enterDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            outlinePanel.animator().alphaValue = 1
        }
    }

    private func hideOutline() {
        guard outlinePresented else {
            if outlinePanel.isVisible { outlinePanel.orderOut(nil) }
            return
        }
        outlinePresented = false
        fadeOut(outlinePanel, isPresented: { [weak self] in self?.outlinePresented ?? false })
    }

    private func fadeOut(_ panel: NSPanel, isPresented: @escaping @MainActor () -> Bool) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.exitDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            // 期间可能又亮起来了(鼠标绕回去),那就不能把新的这次关掉
            Task { @MainActor in
                guard !isPresented() else { return }
                panel.orderOut(nil)
            }
        })
    }

    private func appKitFrame(
        _ axFrame: CGRect, screenAXFrame: CGRect?, appKitScreenFrame: CGRect?
    ) -> CGRect? {
        guard let screenAXFrame, let appKitScreenFrame else { return nil }
        return SnapGeometry.appKitFrame(
            forAXRect: axFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
    }

    /// 与指示条同一条取色规则:用户设的固定色优先,否则 App 图标取色,
    /// 亮度按调用方视图的外观算。标签和描边各写一份迟早会变成两种颜色
    static func accent(tint: IconTint?, appearance: NSAppearance) -> NSColor {
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return AppConfig.shared.indicatorFixedColor ?? tint?.color(dark: dark) ?? .controlAccentColor
    }
}

/// 固定后窗口外的一圈取色边。只画,不接鼠标
private final class PinOutlineView: NSView {
    private var tint: IconTint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        // 系统窗口圆角约 10–16pt,描边在窗口外 3pt,圆角跟着放大才与窗口同心
        layer?.cornerRadius = 15
        layer?.borderWidth = PinControlPanel.outlineWidth
        applyColor()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func apply(tint: IconTint?) {
        guard tint != self.tint else { return }
        self.tint = tint
        applyColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        layer?.borderColor = PinControlPanel.accent(tint: tint, appearance: effectiveAppearance).cgColor
    }
}

private final class PinTabView: NSView {
    var onToggle: (() -> Void)?

    private static let tabHeight: CGFloat = 28
    private static let iconSize: CGFloat = 14
    private static let motion: TimeInterval = 0.18

    /// 外层 view 是完整命中区;标签只占贴窗口那一侧的一条,伸出多少由 `extended` 决定
    private let tabLayer = CALayer()
    private let iconLayer = CALayer()
    private var isPinned = false
    private var extended = false
    private var tint: IconTint?
    private var edge: SnapEdge = .left
    private var hovering = false
    private var pressed = false
    /// 出场那一拍先缩回 0 宽,下一次 apply 再长出来
    private var entering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        tabLayer.cornerCurve = .continuous
        tabLayer.cornerRadius = 8
        tabLayer.shadowColor = NSColor.black.cgColor
        tabLayer.shadowOpacity = 0.28
        tabLayer.shadowRadius = 3
        tabLayer.shadowOffset = CGSize(width: 0, height: -1)
        iconLayer.contentsGravity = .resizeAspect
        tabLayer.addSublayer(iconLayer)
        layer?.addSublayer(tabLayer)
        applyAppearance(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        layoutTab(animated: false)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        iconLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(animated: false)
    }

    func apply(isPinned: Bool, extended: Bool, tint: IconTint?, edge: SnapEdge) {
        // 展开监视每 100ms 调一次;状态没变就什么都不做,免得每拍重启一次过渡动画
        guard isPinned != self.isPinned || extended != self.extended
            || tint != self.tint || edge != self.edge || entering else { return }
        self.isPinned = isPinned
        self.extended = extended
        self.tint = tint
        self.edge = edge
        entering = false
        applyAppearance(animated: true)
    }

    func setPinned(_ isPinned: Bool) {
        guard isPinned != self.isPinned else { return }
        self.isPinned = isPinned
        applyAppearance(animated: true)
    }

    func collapseForEntrance() {
        entering = true
        layoutTab(animated: false)
    }

    /// 贴窗口的那一侧是平的,外侧是圆角:它是从窗口里伸出来的,不是浮在旁边
    private var windowSideIsMinX: Bool { edge == .left }

    private var tabWidth: CGFloat {
        if entering { return 0 }
        // 已固定也保持伸出:那张标签是取消固定最近的入口,缩回去等于把出口藏了
        return extended || isPinned ? bounds.width - 4 : SnapGeometry.pinTabPeek
    }

    private func layoutTab(animated: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? Self.motion : 0)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        CATransaction.setDisableActions(!animated)
        let width = tabWidth
        let y = (bounds.height - Self.tabHeight) / 2
        tabLayer.maskedCorners = windowSideIsMinX
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        // 锚点放在贴窗口那条边上:按下时的缩放不会让标签离开窗口
        tabLayer.anchorPoint = CGPoint(x: windowSideIsMinX ? 0 : 1, y: 0.5)
        tabLayer.bounds = CGRect(x: 0, y: 0, width: width, height: Self.tabHeight)
        tabLayer.position = CGPoint(x: windowSideIsMinX ? 0 : bounds.width, y: y + Self.tabHeight / 2)
        let full = bounds.width - 4
        // 图钉落在完全伸出后的标签正中;没伸出时它在标签外面,同时是透明的
        let iconMidX = windowSideIsMinX ? full / 2 : width - full / 2
        iconLayer.frame = CGRect(
            x: iconMidX - Self.iconSize / 2,
            y: (Self.tabHeight - Self.iconSize) / 2,
            width: Self.iconSize,
            height: Self.iconSize
        )
        iconLayer.opacity = (extended || isPinned) && !entering ? 1 : 0
        tabLayer.transform = pressed ? CATransform3DMakeScale(0.92, 0.92, 1) : CATransform3DIdentity
        CATransaction.commit()
    }

    private func applyAppearance(animated: Bool) {
        // 文案不能走三元(会退化成 String 而不查表);SF Symbol 名不是文案,可以
        let symbol = isPinned ? "pin.fill" : "pin"
        let action = isPinned
            ? String(localized: "取消固定,恢复自动收起")
            : String(localized: "固定展开,不再自动收起")
        let state = isPinned
            ? String(localized: "已固定展开,离开窗口仍保持展开")
            : String(localized: "未固定,离开窗口后自动收起")
        let tooltip = isPinned
            ? String(localized: "固定窗口 · 已固定展开 · 点击图钉取消固定")
            : String(localized: "固定窗口 · 当前未固定 · 点击后保持展开")
        toolTip = tooltip
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "固定窗口"))
        setAccessibilityValue(state)
        setAccessibilityHelp(action)

        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent = PinControlPanel.accent(tint: tint, appearance: effectiveAppearance)
        let fill: NSColor
        let iconColor: NSColor
        if isPinned {
            fill = accent
            // 取色可能是很浅的黄或白,图钉在上面必须换成深色才看得见
            iconColor = accent.isLight ? NSColor.black.withAlphaComponent(0.75) : .white
        } else if extended {
            // 伸出来但还没固定:中性底色 + 取色的空心图钉,和固定后的实心取色拉开差别
            fill = NSColor(white: dark ? (hovering ? 0.30 : 0.24) : (hovering ? 1 : 0.96), alpha: 1)
            iconColor = accent
        } else {
            // 静息的一小截用取色:灰色在浅色窗口和桌面上几乎看不见(2026-10-14 实测),
            // 取色还和屏幕边上那条指示条是同一种颜色,一看就知道是 Ledge 的东西
            fill = accent.withAlphaComponent(0.8)
            iconColor = .clear
        }
        let config = NSImage.SymbolConfiguration(pointSize: Self.iconSize, weight: .semibold)
            .applying(.init(paletteColors: [iconColor]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: action)?
            .withSymbolConfiguration(config)

        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? Self.motion : 0)
        CATransaction.setDisableActions(!animated)
        tabLayer.backgroundColor = fill.cgColor
        iconLayer.contents = image
        iconLayer.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
        layoutTab(animated: animated)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        applyAppearance(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        applyAppearance(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        pressed = true
        layoutTab(animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        guard pressed != inside else { return }
        pressed = inside
        layoutTab(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        let shouldToggle = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        layoutTab(animated: true)
        if shouldToggle {
            onToggle?()
        }
    }
}

private extension NSColor {
    /// 按相对亮度判断前景该用深色还是浅色
    var isLight: Bool {
        guard let rgb = usingColorSpace(.sRGB) else { return false }
        let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        return luminance > 0.6
    }
}
