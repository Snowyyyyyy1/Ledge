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
// 现在标签一直从窗口外沿露出一小截,靠近才滑出毛玻璃书签图钉,固定后染成 App 的取色、
// 保持伸出——和收纳态贴在屏幕边上的那张图标挂签是同一个比喻:收起时屏幕边挂一张,展开时窗口边挂一张。
//
// **它的几何是个陷阱**,`SnapGeometry.pinControlLayout` 的注释写了:标签在窗口外面,
// 而"鼠标还在不在窗口上"决定窗口收不收起,所以去够它的那条路必须先算进判定区。
@MainActor
final class PinControlPanel {
    var onToggle: (() -> Void)?

    private static let enterDuration: TimeInterval = 0.18
    private static let exitDuration: TimeInterval = 0.13
    /// 描边线宽:贴着窗口外沿画,不压窗口内容
    fileprivate static let outlineWidth: CGFloat = 2
    /// 为外发光留出画布余量,避免柔和阴影被描边窗口裁切
    fileprivate static let outlineGlowInset: CGFloat = 6

    private let panel: NSPanel
    private let tab = PinTabView(frame: .zero)
    /// 描边面板按需懒创建:绝大多数用户默认关闭「固定时给窗口描边」,不预占离屏窗口内存
    private var outlinePanel: NSPanel?
    private var outline: PinOutlineView?
    private var presented = false
    private var outlinePresented = false

    init() {
        panel = Self.makePanel()
        // .nonactivatingPanel 是硬要求:点它把 Ledge 顶到前台的话,展开态的
        // "焦点已经离开目标 App = 收起来"会立刻把窗口收掉——按下去就把自己关了
        panel.contentView = tab
        tab.onToggle = { [weak self] in self?.onToggle?() }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return panel
    }

    private func ensureOutlinePanel() -> (NSPanel, PinOutlineView) {
        if let outlinePanel, let outline { return (outlinePanel, outline) }
        let createdPanel = Self.makePanel()
        // 描边只是画,鼠标必须穿过去落到窗口和桌面上
        createdPanel.ignoresMouseEvents = true
        let createdView = PinOutlineView(frame: .zero)
        createdPanel.contentView = createdView
        outlinePanel = createdPanel
        outline = createdView
        return (createdPanel, createdView)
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
        let shouldIgnoreMouse = !(extended || isPinned)
        if panel.ignoresMouseEvents != shouldIgnoreMouse {
            panel.ignoresMouseEvents = shouldIgnoreMouse
        }
        let outlineMargin = Self.outlineWidth + Self.outlineGlowInset
        updateOutline(
            visible: showOutline,
            frame: windowFrame.insetBy(dx: -outlineMargin, dy: -outlineMargin),
            tint: tint
        )
        guard !presented else {
            // 展开监视高频采样:坐标不变时绝不调用 setFrame(display: true),避免 10Hz 重绘风暴
            if panel.frame != target {
                panel.setFrame(target, display: true)
            }
            return
        }
        presented = true
        panel.setFrame(target, display: false)
        // 出场 = 标签从窗口外沿里长出来,而不是凭空淡入像是贴上去的
        if !MotionPolicy.reduceMotion {
            tab.collapseForEntrance()
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.enterDuration
                context.timingFunction = MotionPolicy.uiEaseOut
                panel.animator().alphaValue = 1
            }
        } else {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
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
        let (outlinePanel, outline) = ensureOutlinePanel()
        outline.apply(tint: tint)
        guard !outlinePresented else {
            // 展开监视每 100ms 调一次,窗口没动就不重绘
            if outlinePanel.frame != frame { outlinePanel.setFrame(frame, display: true) }
            return
        }
        outlinePresented = true
        outlinePanel.setFrame(frame, display: false)
        if MotionPolicy.reduceMotion {
            outlinePanel.alphaValue = 1
            outlinePanel.orderFrontRegardless()
            return
        }
        outlinePanel.alphaValue = 0
        outlinePanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.enterDuration
            context.timingFunction = MotionPolicy.uiEaseOut
            outlinePanel.animator().alphaValue = 1
        }
    }

    private func hideOutline() {
        guard let outlinePanel else {
            outlinePresented = false
            return
        }
        guard outlinePresented else {
            if outlinePanel.isVisible { outlinePanel.orderOut(nil) }
            return
        }
        outlinePresented = false
        fadeOut(outlinePanel, isPresented: { [weak self] in self?.outlinePresented ?? false })
    }

    private func fadeOut(_ panel: NSPanel, isPresented: @escaping @MainActor () -> Bool) {
        guard !MotionPolicy.reduceMotion else {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.exitDuration
            context.timingFunction = MotionPolicy.uiEaseOut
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

/// 固定后窗口外的一圈精致取色边 + 柔和外发光。只画,不接鼠标
private final class PinOutlineView: NSView {
    private var tint: IconTint?
    private let ringLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        ringLayer.cornerCurve = .continuous
        // 系统窗口圆角约 10–16pt,描边贴外沿放大 2pt,与窗口同心
        ringLayer.cornerRadius = 14
        ringLayer.borderWidth = PinControlPanel.outlineWidth
        ringLayer.backgroundColor = nil
        ringLayer.shadowOpacity = 0.36
        ringLayer.shadowRadius = 4
        ringLayer.shadowOffset = .zero
        layer?.addSublayer(ringLayer)
        applyColor()

        NotificationCenter.default.addObserver(
            self, selector: #selector(indicatorAppearanceChanged),
            name: AppConfig.indicatorAppearanceChanged, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func indicatorAppearanceChanged() {
        applyColor()
    }

    override func layout() {
        super.layout()
        let inset = PinControlPanel.outlineGlowInset
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.frame = bounds.insetBy(dx: inset, dy: inset)
        CATransaction.commit()
    }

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
        let accent = PinControlPanel.accent(tint: tint, appearance: effectiveAppearance)
        ringLayer.borderColor = accent.withAlphaComponent(0.86).cgColor
        ringLayer.shadowColor = accent.cgColor
    }
}

private final class PinTabView: NSView {
    var onToggle: (() -> Void)?

    private static let tabHeight: CGFloat = 28
    private static let iconSize: CGFloat = 14
    private static let extendMotion: TimeInterval = 0.18
    private static let retractMotion: TimeInterval = 0.13
    private static let pressMotion: TimeInterval = 0.12
    private static let pressScale: CGFloat = 0.96
    private static let accentTipWidth: CGFloat = 2

    /// 外层 pressHost 只承载 0.96 按下缩放(固定全 bounds),内层 tabContainer 只管宽度展开 frame,
    /// 彻底隔离 AppKit 的 frame 动画与 CALayer.transform,避免带缩放矩阵修改 frame 引发漂移
    private let pressHost = NSView()
    private let tabContainer = NSView()
    private var glassBacking: NSView?
    private let tintFloodLayer = CALayer()
    private let accentTipLayer = CALayer()
    private let hairlineLayer = CALayer()
    private let iconLayer = CALayer()

    private var isPinned = false
    private var extended = false
    private var tint: IconTint?
    private var edge: SnapEdge = .left
    private var hovering = false
    private var trackingPress = false
    private var pressed = false
    /// 出场那一拍先缩回 0 宽,下一次 apply 再长出来
    private var entering = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        pressHost.wantsLayer = true
        pressHost.layer?.masksToBounds = true
        addSubview(pressHost)

        tabContainer.wantsLayer = true
        tabContainer.layer?.cornerCurve = .continuous
        tabContainer.layer?.cornerRadius = 8
        tabContainer.layer?.masksToBounds = true
        pressHost.addSubview(tabContainer)

        // 自适应毛玻璃/液态玻璃底材:未固定伸出时像系统书签一样轻盈通透
        let backing = Self.makeGlassBacking()
        backing.wantsLayer = true
        backing.autoresizingMask = [.width, .height]
        tabContainer.addSubview(backing)
        glassBacking = backing

        // 固定后从窗口外沿铺满的取色层 + 静息小截底色
        tabContainer.layer?.addSublayer(tintFloodLayer)
        // 未固定伸出时外沿保留 2pt 取色帽,把书签和 App 身份色自然连在一起
        tabContainer.layer?.addSublayer(accentTipLayer)

        hairlineLayer.backgroundColor = nil
        hairlineLayer.cornerCurve = .continuous
        hairlineLayer.cornerRadius = 8
        hairlineLayer.borderWidth = 0.5
        tabContainer.layer?.addSublayer(hairlineLayer)

        iconLayer.contentsGravity = .resizeAspect
        tabContainer.layer?.addSublayer(iconLayer)

        // 投影画在外层 view.layer 上,让 tabContainer 可以安全开启 masksToBounds
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.24
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: -1)

        applyAppearance(animated: false)

        NotificationCenter.default.addObserver(
            self, selector: #selector(indicatorAppearanceChanged),
            name: AppConfig.indicatorAppearanceChanged, object: nil
        )
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func makeGlassBacking() -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: .zero)
            glass.style = .regular
            glass.cornerRadius = 8
            return glass
        }
        #endif
        let effect = NSVisualEffectView(frame: .zero)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        return effect
    }

    @objc private func indicatorAppearanceChanged() {
        applyAppearance(animated: true)
    }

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
        let pinFlipped = isPinned != self.isPinned
        self.isPinned = isPinned
        self.extended = extended
        self.tint = tint
        self.edge = edge
        entering = false
        applyAppearance(animated: true, animatePinPop: pinFlipped)
    }

    func setPinned(_ isPinned: Bool) {
        guard isPinned != self.isPinned else { return }
        self.isPinned = isPinned
        applyAppearance(animated: true, animatePinPop: true)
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
        return extended || isPinned ? max(0, bounds.width - 4) : SnapGeometry.pinTabPeek
    }

    private func layoutTab(animated: Bool, pressOnly: Bool = false) {
        let reduceMotion = MotionPolicy.reduceMotion
        let isOpen = (extended || isPinned) && !entering
        let motionDuration = isOpen ? Self.extendMotion : Self.retractMotion
        let duration: TimeInterval = (animated && !reduceMotion)
            ? (pressOnly ? Self.pressMotion : motionDuration)
            : 0
        let width = tabWidth
        let full = max(0, bounds.width - 4)
        let y = (bounds.height - Self.tabHeight) / 2
        let corners: CACornerMask = windowSideIsMinX
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]

        let fullFrame = CGRect(
            x: windowSideIsMinX ? 0 : bounds.width - full,
            y: y,
            width: full,
            height: Self.tabHeight
        )
        let fullBounds = CGRect(origin: .zero, size: fullFrame.size)
        let iconRect = CGRect(
            x: (full - Self.iconSize) / 2,
            y: (Self.tabHeight - Self.iconSize) / 2,
            width: Self.iconSize,
            height: Self.iconSize
        )
        let tipX = windowSideIsMinX ? max(0, full - Self.accentTipWidth) : 0
        let tipRect = CGRect(x: tipX, y: 0, width: Self.accentTipWidth, height: Self.tabHeight)

        // 只在宿主尺寸真正变化时归零 transform 并同步 frame,避免打断松手时的 0.96 -> 1.0 回弹动画
        if pressHost.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pressHost.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            pressHost.frame = bounds
        }

        // tabContainer 与毛玻璃底材保持满宽,展开/收起仅靠 GPU translateX 沿窗口边缘滑进滑出
        if tabContainer.frame != fullFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tabContainer.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            tabContainer.frame = fullFrame
            glassBacking?.frame = fullBounds
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tabContainer.layer?.maskedCorners = corners
        tintFloodLayer.frame = fullBounds
        hairlineLayer.frame = fullBounds
        hairlineLayer.maskedCorners = corners
        accentTipLayer.frame = tipRect
        iconLayer.frame = iconRect
        CATransaction.commit()

        // 围绕贴窗口一侧边缘缩放 0.96,按下时不脱离窗口边界
        var pressTransform = CATransform3DIdentity
        if pressed && !reduceMotion {
            let anchorX: CGFloat = windowSideIsMinX ? 0 : bounds.width
            let anchorY = bounds.midY
            pressTransform = CATransform3DTranslate(pressTransform, anchorX, anchorY, 0)
            pressTransform = CATransform3DScale(pressTransform, Self.pressScale, Self.pressScale, 1)
            pressTransform = CATransform3DTranslate(pressTransform, -anchorX, -anchorY, 0)
        }

        let hiddenOffset = max(0, full - width)
        let tx: CGFloat = windowSideIsMinX ? -hiddenOffset : hiddenOffset
        let slideTransform = CATransform3DMakeTranslation(tx, 0, 0)

        MotionPolicy.animateTransform(of: pressHost.layer, to: pressTransform, duration: duration)
        if !pressOnly {
            MotionPolicy.animateTransform(of: tabContainer.layer, to: slideTransform, duration: duration)
            // iconLayer 是独立 CALayer,隐式动画有效
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(MotionPolicy.uiEaseOut)
            CATransaction.setDisableActions(duration == 0)
            iconLayer.opacity = isOpen ? 1 : 0
            CATransaction.commit()
        }
    }

    private func applyAppearance(animated: Bool, animatePinPop: Bool = false) {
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
        let reduceTransparency = MotionPolicy.reduceTransparency
        let reduceMotion = MotionPolicy.reduceMotion
        let accent = PinControlPanel.accent(tint: tint, appearance: effectiveAppearance)

        let showGlass = extended && !isPinned && !reduceTransparency
        let floodColor: NSColor
        let iconColor: NSColor
        let borderColor: NSColor
        let showAccentTip: Bool

        if isPinned {
            floodColor = accent
            // 统一采用 OKLCH 感知亮度判定亮面/暗面前景对比度
            iconColor = accent.prefersDarkForeground ? NSColor.black.withAlphaComponent(0.78) : .white
            borderColor = (dark ? NSColor.white : NSColor.black).withAlphaComponent(0.14)
            showAccentTip = false
        } else if extended {
            if reduceTransparency {
                floodColor = NSColor(white: dark ? (hovering ? 0.28 : 0.22) : (hovering ? 1 : 0.96), alpha: 1)
            } else {
                // 毛玻璃之上叠一层极薄的悬停高光,保持通透同时给足反馈
                floodColor = dark
                    ? NSColor.white.withAlphaComponent(hovering ? 0.14 : 0.06)
                    : NSColor.white.withAlphaComponent(hovering ? 0.72 : 0.54)
            }
            // 若用户选了与玻璃明暗相近的固定色(如浅色下 #FFFFFF / 深色下 #000000),在恒定色相下修正 L 保住可读性
            iconColor = IconTint.readableOnGlass(accent, dark: dark)
            borderColor = dark
                ? NSColor.white.withAlphaComponent(0.18)
                : NSColor.black.withAlphaComponent(0.14)
            showAccentTip = true
        } else {
            // 静息的一小截用取色:灰色在浅色窗口和桌面上几乎看不见(2026-10-14 实测),
            // 取色还和屏幕边上那条指示条是同一种颜色,一看就知道是 Ledge 的东西
            floodColor = accent.withAlphaComponent(0.84)
            iconColor = .clear
            borderColor = .clear
            showAccentTip = false
        }

        let config = NSImage.SymbolConfiguration(pointSize: Self.iconSize, weight: .semibold)
            .applying(.init(paletteColors: [iconColor]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: action)?
            .withSymbolConfiguration(config)

        let motionDuration = (extended || isPinned) && !entering ? Self.extendMotion : Self.retractMotion
        let duration: TimeInterval = (animated && !reduceMotion) ? motionDuration : 0
        glassBacking?.isHidden = !showGlass

        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(MotionPolicy.uiEaseOut)
        CATransaction.setDisableActions(duration == 0)
        tintFloodLayer.backgroundColor = floodColor.cgColor
        accentTipLayer.backgroundColor = accent.withAlphaComponent(0.90).cgColor
        accentTipLayer.opacity = showAccentTip ? 1 : 0
        hairlineLayer.borderColor = borderColor.cgColor
        iconLayer.contents = image
        iconLayer.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()

        if animatePinPop && !reduceMotion && (extended || isPinned) {
            let pop = CASpringAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.94
            pop.toValue = 1.0
            pop.damping = 28
            pop.stiffness = 320
            pop.mass = 0.9
            pop.duration = pop.settlingDuration
            iconLayer.add(pop, forKey: "pinPop")
        }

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
        trackingPress = true
        pressed = true
        layoutTab(animated: true, pressOnly: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard trackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        guard pressed != inside else { return }
        pressed = inside
        layoutTab(animated: true, pressOnly: true)
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldToggle = trackingPress && inside
        trackingPress = false
        pressed = false
        layoutTab(animated: true, pressOnly: true)
        if shouldToggle {
            onToggle?()
        }
    }
}
