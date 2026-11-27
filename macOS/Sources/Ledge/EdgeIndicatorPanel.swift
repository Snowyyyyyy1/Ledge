import AppKit

// 边缘指示条:收纳态的悬停/点击入口。tracking 事件驱动,零轮询(SPEC §5,Spike2 已验证含全屏/Space)。
//
// 视觉设计有一条功能理由,不只是好看:统一颜色的条是**匿名**的——同一条边收了多个窗口时
// 用户无从分辨。所以指示条承载 App 图标,并从图标取色(`IconTint`),身份一眼可辨。
// 构成:贴边的圆角 App 图标(抓取目标与身份)+ 一条极细的贴边触发线。
// 不再绘制包住图标的毛玻璃 tab 或 handle;触发线既是稳定的边缘入口,也是
// 图标被壁纸吞掉或用户关闭图标显示时仍然可用的物理边缘入口。
//
// 图标与取色只认 App,同一个 App 的两段因此仍然一模一样。差的那一位由序号补上,
// 且**只在同 App 同边多窗口时才出现**(SPEC §10)——跨 App 的常见情形一个像素都不多。

@MainActor
protocol EdgeIndicatorDelegate: AnyObject {
    func indicatorHoverBegan()
    func indicatorHoverEnded()
    /// 物理离开整个 panel,与展开态里离开可见标签区区分。
    func indicatorPointerExited()
    func indicatorClicked()
    /// ⌥ 点击:镜像固定(PLAN P6)
    func indicatorOptionClicked()
    /// 右键菜单。**手势得有个地方说出自己的名字**:点击=展开/收起、图钉=固定展开
    /// 这两条能力做好了几个月,UI 上一个字都没有,用户只能靠读源码知道(2026-08-16 产品复审)。
    /// 右键看看这东西能干什么,是 macOS 里最不需要教的那个动作。
    func indicatorMenu() -> NSMenu?
}

final class EdgeIndicatorView: NSView {
    weak var delegate: EdgeIndicatorDelegate?

    private var configuredIconSize: CGFloat { CGFloat(AppConfig.shared.indicatorIconSize) }
    private static let minimumIconGlyphSize: CGFloat = 12
    /// 序号占的那一格。标签高度不变,图标上移让出这一格——静息态的轮廓不该因为
    /// 同一个 App 多开了一个窗口就换个样子
    private static let badgeHeight: CGFloat = 13
    private static let hoverDuration: TimeInterval = 0.14
    private static let pressDuration: TimeInterval = 0.10
    private static let inwardNudge: CGFloat = 2.5
    private static let hoverScale: CGFloat = 1.02
    private static let pressScale: CGFloat = 0.96
    private static let mirrorPipSize: CGFloat = 6

    /// 独立视觉容器:悬停微抬与按下缩放只作用于子视图,不改变外层 tracking bounds,避免边缘抖动
    private let iconStage = NSView()
    private let iconView = NSImageView()
    /// 图标外缘的一圈细描边(2026-10-12 UI 重构方向 B)。它不是卡片也不是 handle(SPEC §5 仍然成立):
    /// 不填充、不加宽入口,只让图标在和它同色的壁纸上也看得出边界;悬停 / 固定时加重。
    private let ring = CALayer()
    /// 悬停等待展开期间沿圆角轮廓推进的呼吸进度描边(仅 hoverDelayMS >= 80 且未开启减弱动态效果)
    private let progressRing = CAShapeLayer()
    /// 镜像固定常驻时的 6pt 状态角标点,让用户一眼分清哪枚边缘图标正在投射常驻镜像
    private let mirrorPip = CALayer()
    /// 序号微胶囊底托:保证多窗口序号在任意亮暗壁纸上都具备清晰对比度
    private let badgeBackdrop = CALayer()
    private let badge = NSTextField(labelWithString: "")
    /// Local coordinates inside the panel. The panel itself is sized to the
    /// transparent interaction frame; this frame is the independent visual
    /// icon frame supplied by the AX geometry owner.
    private var iconLayoutFrame = CGRect.zero
    private var localHovering = false
    private var combinedHovering = false
    private var pressed = false
    private var appliedIconSize: CGFloat = 0
    private var appliedShowTab = true
    var onIconSizeChanged: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    var edge: SnapEdge = .left { didSet { needsLayout = true } }
    /// 固定展开态:图标常亮,让用户看得出自己那一下点生效了
    var isPinned = false { didSet { applyAppearance(animated: true) } }
    /// 镜像固定常驻态:在图标外角标出一枚柔和取色圆点
    var isMirrorPersistent = false {
        didSet {
            guard isMirrorPersistent != oldValue else { return }
            if isMirrorPersistent { cancelAnticipationRing(animated: false) }
            applyAppearance(animated: true)
        }
    }
    /// 拖拽预览用:那一刻用户正把窗口往这条边送,等同于"手已经在这上面了"。
    /// 静息态的观感是按「平时不碍眼」调的(还能被用户调得更淡),
    /// 拿它当拖拽反馈会弱到看不出自己瞄准了没有
    var forcesActiveAppearance = false { didSet { applyAppearance(animated: false) } }
    var appIcon: NSImage? {
        didSet {
            iconView.image = appIcon
            applyAppearance(animated: false)
        }
    }
    /// 从 App 图标取的色。取不到(没有图标)时退回系统强调色
    var tint: IconTint? { didSet { applyAppearance(animated: false) } }
    /// 同 App 同边多窗口时的序号(SPEC §10);nil = 没有需要区分的兄弟,一个字都不画
    var ordinal: Int? {
        didSet {
            guard ordinal != oldValue else { return }
            badge.stringValue = ordinal.map(String.init) ?? ""
            applyAppearance(animated: false)
            needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true
        iconStage.wantsLayer = true
        addSubview(iconStage)

        // The icon panel intentionally has no material, fill, or outer card.
        // The physical-edge rail lives in a separate narrow panel so no
        // transparent top-level window bridges the gap and steals app events.
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageAlignment = .alignCenter
        iconView.imageFrameStyle = .none
        iconStage.addSubview(iconView)

        ring.backgroundColor = nil
        iconStage.layer?.addSublayer(ring)

        progressRing.fillColor = nil
        progressRing.lineWidth = 1.75
        progressRing.lineCap = .round
        progressRing.strokeStart = 0
        progressRing.strokeEnd = 0
        progressRing.opacity = 0
        iconStage.layer?.addSublayer(progressRing)

        mirrorPip.cornerCurve = .continuous
        mirrorPip.cornerRadius = Self.mirrorPipSize / 2
        mirrorPip.borderWidth = 1
        mirrorPip.isHidden = true
        iconStage.layer?.addSublayer(mirrorPip)

        badgeBackdrop.cornerCurve = .continuous
        badgeBackdrop.cornerRadius = Self.badgeHeight / 2
        badgeBackdrop.borderWidth = 0.5
        badgeBackdrop.isHidden = true
        layer?.addSublayer(badgeBackdrop)

        // 等宽数字:同一条边上的几段数字要对得齐,比例数字会让 1 明显窄一截
        badge.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .bold)
        badge.alignment = .center
        badge.textColor = .labelColor
        badge.drawsBackground = false
        badge.isBordered = false
        badge.isEditable = false
        badge.isSelectable = false
        badge.isHidden = true
        addSubview(badge)

        applyAppearance(animated: false)

        // 设置页改外观时,屏上可能正挂着几条指示条。走 `windowControlChanged` 会重建
        // 全部 session(拖一次滑块几十轮),纯持久化又到不了这里——所以单开一条通道。
        //
        // 用 selector 形式而不是 block 形式:前者的观察者是置零弱引用,随视图 dealloc
        // 自动注销(与 SessionCoordinator 同一姿态);block 形式要在 deinit 里手动注销,
        // 而 Swift 6 的 nonisolated deinit 够不到 MainActor 隔离的 token。
        NotificationCenter.default.addObserver(
            self, selector: #selector(indicatorAppearanceChanged),
            name: AppConfig.indicatorAppearanceChanged, object: nil
        )
    }

    @objc private func indicatorAppearanceChanged() {
        let oldIconSize = appliedIconSize
        let oldShowTab = appliedShowTab
        applyAppearance(animated: true)
        needsLayout = true
        if abs(oldIconSize - appliedIconSize) > 0.01 || oldShowTab != appliedShowTab {
            onIconSizeChanged?()
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Sets the visual icon frame in the panel's local AppKit coordinates.
    /// Keeping this separate from `bounds` prevents a full-height hit frame
    /// from changing the icon's apparent size or vertical position.
    func setIconLayoutFrame(_ frame: CGRect) {
        iconLayoutFrame = frame
        needsLayout = true
    }

    /// 由 `EdgeIndicatorPanel` 统一广播合并后的悬停态,保证贴边细轨与图标同步点亮与回弹。
    func setCombinedHover(_ active: Bool) {
        guard combinedHovering != active else { return }
        combinedHovering = active
        if active {
            startAnticipationRingIfNeeded()
        } else {
            pressed = false
            cancelAnticipationRing(animated: true)
        }
        applyAppearance(animated: true)
    }

    override func layout() {
        super.layout()

        guard !iconLayoutFrame.isEmpty else {
            iconStage.frame = .zero
            iconView.frame = .zero
            badge.frame = .zero
            badgeBackdrop.frame = .zero
            ring.frame = .zero
            progressRing.frame = .zero
            progressRing.path = nil
            mirrorPip.frame = .zero
            return
        }

        let frame = iconLayoutFrame
        let size = min(frame.width, frame.height)
        // The panel's interaction frame is wider than the icon by design: the
        // extra strip is transparent and only exists to make edge entry reliable.
        // The icon itself must fill its visual frame, otherwise the old card's
        // padding survives as a visible gap after the card is removed.
        let badgeReserve = ordinal == nil ? 0 : Self.badgeHeight
        let maxGlyphSize = max(1, size - badgeReserve)
        let glyphSize = min(
            maxGlyphSize,
            max(Self.minimumIconGlyphSize, size)
        )
        // Keep the number below the icon without adding an outer card around the icon.
        let iconCenterY = frame.midY + (ordinal == nil ? 0 : Self.badgeHeight / 2)
        let stageRect = CGRect(
            x: frame.midX - glyphSize / 2,
            y: iconCenterY - glyphSize / 2,
            width: glyphSize,
            height: glyphSize
        )
        // 先归零 transform 再写入 NSView.frame,避免带缩放矩阵时 AppKit 误算视图几何
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        iconStage.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        iconStage.frame = stageRect
        iconView.frame = CGRect(origin: .zero, size: stageRect.size)

        // 序号微胶囊按数字宽度收紧并居中于图标正下方,不越出图标布局范围
        let textWidth = badge.intrinsicContentSize.width
        let pillWidth = min(max(frame.width, 16), max(16, textWidth + 8))
        let pillHeight = min(Self.badgeHeight, max(0, frame.height))
        let pillRect = CGRect(
            x: frame.midX - pillWidth / 2,
            y: frame.minY,
            width: pillWidth,
            height: pillHeight
        )
        badge.frame = pillRect.offsetBy(dx: 0, dy: -0.5)

        // macOS 图标的圆角方形在画布里四周各留约 10% 透明边(824/1024),描边贴着可见形状走,
        // 不贴着画布外框——否则描边和图标之间会露出一圈缝,读起来又像一张卡片
        let inset = glyphSize * 0.098
        let shape = iconView.bounds.insetBy(dx: inset, dy: inset)
        let cornerRadius = shape.width * 0.225
        let pipX = edge == .left
            ? shape.maxX - Self.mirrorPipSize * 0.65
            : shape.minX - Self.mirrorPipSize * 0.35
        let pipY = shape.maxY - Self.mirrorPipSize * 0.65

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        badgeBackdrop.frame = pillRect
        badgeBackdrop.cornerRadius = pillHeight / 2
        ring.frame = shape
        ring.cornerRadius = cornerRadius
        ring.cornerCurve = .continuous
        progressRing.frame = shape
        if shape.width > 1, shape.height > 1 {
            let clampedRadius = min(cornerRadius, min(shape.width, shape.height) / 2)
            progressRing.path = CGPath(
                roundedRect: CGRect(origin: .zero, size: shape.size),
                cornerWidth: clampedRadius,
                cornerHeight: clampedRadius,
                transform: nil
            )
        } else {
            progressRing.path = nil
        }
        mirrorPip.frame = CGRect(
            x: pipX, y: pipY, width: Self.mirrorPipSize, height: Self.mirrorPipSize
        )
        CATransaction.commit()
        applyStageTransform(animated: false)
    }

    /// 取色的可读性是按当前外观算的(`IconTint.color(dark:)`),外观一变就得重算。
    /// 图标本身保持 App 原生颜色;颜色设置只用于序号/交互反馈,不再铺一层色板。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(animated: false)
    }

    private func currentAccent(dark: Bool) -> NSColor {
        AppConfig.shared.indicatorFixedColor ?? tint?.color(dark: dark) ?? .controlAccentColor
    }

    private func applyAppearance(animated: Bool) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let config = AppConfig.shared
        let reduceMotion = MotionPolicy.reduceMotion
        let reduceTransparency = MotionPolicy.reduceTransparency
        let duration: TimeInterval = (animated && !reduceMotion) ? Self.hoverDuration : 0

        appliedIconSize = configuredIconSize
        appliedShowTab = config.indicatorShowTab
        let accent = currentAccent(dark: dark)
        let active = combinedHovering || localHovering || isPinned || forcesActiveAppearance
        // 用户设的不透明度只作用于**静息态**。悬停与固定是"你这一下生效了"的回执,
        // 把它一起调暗等于让反馈也跟着消失——那不是"不碍眼",那是坏掉。
        let dim = active ? 1 : min(max(CGFloat(config.indicatorOpacity), 0), 1)
        let showsIcon = config.indicatorShowTab
        let hasIcon = appIcon != nil
        let iconVisible = showsIcon && hasIcon
        let iconAlpha = iconVisible ? dim : 0
        let badgeVisible = iconVisible && ordinal != nil
        let badgeAlpha = badgeVisible ? dim : 0
        let interactionHint = isPinned
            ? String(localized: "已固定展开 · 图钉取消固定 · 点击收起并取消固定")
            : String(localized: "靠近自动展开 · 点击展开或收起 · 图钉固定展开 · 右键更多")

        // `indicatorShowTab` only controls the visual icon entry; `EdgeTriggerView`
        // keeps the physical edge rail active even when the icon is turned off.
        iconStage.isHidden = !iconVisible
        badge.isHidden = !badgeVisible
        badgeBackdrop.isHidden = !badgeVisible
        badge.textColor = dark ? NSColor.white.withAlphaComponent(0.95) : NSColor.black.withAlphaComponent(0.88)

        let capsuleFill: NSColor
        let capsuleStroke: NSColor
        if reduceTransparency {
            capsuleFill = dark ? NSColor(white: 0.14, alpha: 1) : NSColor(white: 0.96, alpha: 1)
            capsuleStroke = dark ? NSColor.white.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.24)
        } else {
            capsuleFill = dark ? NSColor(white: 0.11, alpha: 0.86) : NSColor(white: 0.98, alpha: 0.90)
            capsuleStroke = accent.withAlphaComponent(active ? 0.72 : 0.42)
        }

        // 深色外观用米白、浅色外观用深炭灰,与 App 图标同源
        let ringInk = IconTint.brandInk(dark: dark)

        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(MotionPolicy.uiEaseOut)
        CATransaction.setDisableActions(duration == 0)
        ring.isHidden = !iconVisible
        ring.borderColor = ringInk.withAlphaComponent(active ? 0.78 : 0.32).cgColor
        ring.borderWidth = active ? 1.5 : 1
        ring.opacity = Float(iconAlpha)
        progressRing.strokeColor = accent.cgColor
        mirrorPip.isHidden = !(iconVisible && isMirrorPersistent)
        mirrorPip.backgroundColor = accent.cgColor
        mirrorPip.borderColor = (dark ? NSColor(white: 0.1, alpha: 0.95) : NSColor.white.withAlphaComponent(0.95)).cgColor
        badgeBackdrop.backgroundColor = capsuleFill.cgColor
        badgeBackdrop.borderColor = capsuleStroke.cgColor
        badgeBackdrop.opacity = Float(badgeAlpha)
        CATransaction.commit()

        applyStageTransform(animated: animated)

        if duration > 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = MotionPolicy.uiEaseOut
                iconStage.animator().alphaValue = iconAlpha
                badge.animator().alphaValue = badgeAlpha
            }
        } else {
            iconStage.alphaValue = iconAlpha
            badge.alphaValue = badgeAlpha
        }

        toolTip = interactionHint
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "边缘 App 图标"))
        setAccessibilityValue(interactionHint)
        setAccessibilityHelp(interactionHint)
    }

    private func applyStageTransform(animated: Bool) {
        guard let stageLayer = iconStage.layer else { return }
        let reduceMotion = MotionPolicy.reduceMotion
        let active = combinedHovering || localHovering || forcesActiveAppearance
        let scale: CGFloat
        let dx: CGFloat
        if reduceMotion {
            scale = 1
            dx = 0
        } else if pressed {
            scale = Self.pressScale
            dx = edge == .left ? Self.inwardNudge * 0.5 : -Self.inwardNudge * 0.5
        } else if active {
            scale = Self.hoverScale
            dx = edge == .left ? Self.inwardNudge : -Self.inwardNudge
        } else {
            scale = 1
            dx = 0
        }

        // 围绕图标几何中心缩放并向屏幕内轻推,不修改 anchorPoint 或 bounds
        let cx = iconStage.bounds.midX
        let cy = iconStage.bounds.midY
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, cx + dx, cy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        transform = CATransform3DTranslate(transform, -cx, -cy, 0)

        let duration: TimeInterval = (animated && !reduceMotion)
            ? (pressed ? Self.pressDuration : Self.hoverDuration)
            : 0
        MotionPolicy.animateTransform(of: stageLayer, to: transform, duration: duration)
    }

    private func startAnticipationRingIfNeeded() {
        let delayMS = AppConfig.shared.hoverDelayMS
        guard !MotionPolicy.reduceMotion,
              !isPinned,
              !isMirrorPersistent,
              AppConfig.shared.indicatorShowTab,
              appIcon != nil,
              delayMS >= 80 else {
            cancelAnticipationRing(animated: false)
            return
        }
        let duration = Double(delayMS) / 1000.0
        progressRing.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressRing.opacity = 0.95
        progressRing.strokeEnd = 1
        CATransaction.commit()

        let stroke = CABasicAnimation(keyPath: "strokeEnd")
        stroke.fromValue = 0.0
        stroke.toValue = 1.0
        stroke.duration = duration
        stroke.timingFunction = CAMediaTimingFunction(name: .linear)
        progressRing.add(stroke, forKey: "anticipationStroke")
    }

    private func cancelAnticipationRing(animated: Bool) {
        let currentEnd = progressRing.presentation()?.strokeEnd ?? progressRing.strokeEnd
        let currentOpacity = progressRing.presentation()?.opacity ?? progressRing.opacity
        progressRing.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressRing.strokeEnd = 0
        progressRing.opacity = 0
        CATransaction.commit()
        guard animated, !MotionPolicy.reduceMotion, currentOpacity > 0.01 else { return }

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = currentOpacity
        fade.toValue = Float(0)
        fade.duration = 0.12
        fade.timingFunction = MotionPolicy.uiEaseOut
        progressRing.add(fade, forKey: "cancelFade")

        let unwind = CABasicAnimation(keyPath: "strokeEnd")
        unwind.fromValue = currentEnd
        unwind.toValue = CGFloat(0)
        unwind.duration = 0.12
        unwind.timingFunction = MotionPolicy.uiEaseOut
        progressRing.add(unwind, forKey: "cancelStroke")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        pressed = false
        setHovering(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isPointInInteractiveArea(convert(event.locationInWindow, from: nil)) else { return }
        // AppKit 在透明 panel 上有时不会先交付 mouseEntered。所以
        // 点击可见图标/边缘触发带时补发一次 hover,保证点击与延迟展开走同一套状态链。
        pressed = true
        cancelAnticipationRing(animated: false)
        setHovering(true)
        applyStageTransform(animated: true)
        if event.modifierFlags.contains(.option) {
            delegate?.indicatorOptionClicked()
        } else {
            delegate?.indicatorClicked()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        applyStageTransform(animated: true)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard isPointInInteractiveArea(convert(event.locationInWindow, from: nil)) else { return }
        guard let menu = delegate?.indicatorMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    /// This panel is no larger than the visible icon plus its 8pt content-side
    /// tolerance, so every point inside it is intentionally interactive.
    private func isPointInInteractiveArea(_ point: CGPoint) -> Bool {
        AppConfig.shared.indicatorShowTab && bounds.contains(point)
    }

    private func updateHover(for event: NSEvent) {
        setHovering(isPointInInteractiveArea(convert(event.locationInWindow, from: nil)))
    }

    private func setHovering(_ value: Bool, notify: Bool = true) {
        guard localHovering != value else { return }
        localHovering = value
        if onHoverChanged == nil {
            combinedHovering = value
            if value {
                startAnticipationRingIfNeeded()
            } else {
                cancelAnticipationRing(animated: true)
            }
        }
        applyAppearance(animated: true)
        guard notify else { return }
        if let onHoverChanged {
            onHoverChanged(value)
        } else if value {
            delegate?.indicatorHoverBegan()
        } else {
            delegate?.indicatorHoverEnded()
            delegate?.indicatorPointerExited()
        }
    }

    @discardableResult
    func syncHoverToCurrentMouse(pointInWindow: NSPoint, notify: Bool = true) -> Bool {
        let inside = isPointInInteractiveArea(convert(pointInWindow, from: nil))
        setHovering(inside, notify: notify)
        return inside
    }

    func resetInteraction() {
        pressed = false
        localHovering = false
        combinedHovering = false
        cancelAnticipationRing(animated: false)
        applyAppearance(animated: false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isPointInInteractiveArea(point) ? self : nil
    }
}

final class EdgeTriggerView: NSView {
    weak var delegate: EdgeIndicatorDelegate?

    private static let hoverDuration: TimeInterval = 0.14
    private let rail = CALayer()
    private var localHovering = false
    private var combinedHovering = false
    private var appliedRailWidth: CGFloat = 0
    var onRailWidthChanged: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var tint: IconTint? { didSet { applyAppearance(animated: false) } }
    var isPinned = false { didSet { applyAppearance(animated: true) } }
    var forcesActiveAppearance = false { didSet { applyAppearance(animated: false) } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        rail.cornerCurve = .continuous
        layer?.addSublayer(rail)
        applyAppearance(animated: false)
        NotificationCenter.default.addObserver(
            self, selector: #selector(indicatorAppearanceChanged),
            name: AppConfig.indicatorAppearanceChanged, object: nil
        )
    }

    @objc private func indicatorAppearanceChanged() {
        let oldWidth = appliedRailWidth
        applyAppearance(animated: true)
        if abs(oldWidth - appliedRailWidth) > 0.01 { onRailWidthChanged?() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func setCombinedHover(_ active: Bool) {
        guard combinedHovering != active else { return }
        combinedHovering = active
        applyAppearance(animated: true)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rail.frame = bounds
        rail.cornerRadius = bounds.width / 2
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(animated: false)
    }

    private func applyAppearance(animated: Bool) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let config = AppConfig.shared
        appliedRailWidth = CGFloat(config.indicatorRailWidth)
        let accent = config.indicatorFixedColor ?? tint?.color(dark: dark) ?? .controlAccentColor
        let active = combinedHovering || localHovering || isPinned || forcesActiveAppearance
        let dim = active ? 1 : min(max(CGFloat(config.indicatorOpacity), 0), 1)
        let duration: TimeInterval = (animated && !MotionPolicy.reduceMotion) ? Self.hoverDuration : 0

        // 贴边触发线始终可见并可交互:关闭 App 图标只隐藏图标面板,不能把收纳窗口变成无法到达的孤岛
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(MotionPolicy.uiEaseOut)
        CATransaction.setDisableActions(duration == 0)
        rail.isHidden = false
        rail.backgroundColor = accent.withAlphaComponent((active ? 0.90 : 0.50) * dim).cgColor
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseMoved(with event: NSEvent) { setHovering(bounds.contains(convert(event.locationInWindow, from: nil))) }
    override func mouseExited(with event: NSEvent) {
        setHovering(false)
    }

    override func mouseDown(with event: NSEvent) {
        setHovering(true)
        if event.modifierFlags.contains(.option) {
            delegate?.indicatorOptionClicked()
        } else {
            delegate?.indicatorClicked()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = delegate?.indicatorMenu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func setHovering(_ value: Bool, notify: Bool = true) {
        guard localHovering != value else { return }
        localHovering = value
        if onHoverChanged == nil {
            combinedHovering = value
        }
        applyAppearance(animated: true)
        guard notify else { return }
        if let onHoverChanged {
            onHoverChanged(value)
        } else if value {
            delegate?.indicatorHoverBegan()
        } else {
            delegate?.indicatorHoverEnded()
            delegate?.indicatorPointerExited()
        }
    }

    @discardableResult
    func syncHoverToCurrentMouse(pointInWindow: NSPoint, notify: Bool = true) -> Bool {
        let inside = bounds.contains(convert(pointInWindow, from: nil))
        setHovering(inside, notify: notify)
        return inside
    }

    func resetInteraction() {
        localHovering = false
        combinedHovering = false
        applyAppearance(animated: false)
    }
}

@MainActor
final class EdgeIndicatorPanel {
    private let iconPanel: NSPanel
    private let iconView: EdgeIndicatorView
    private let edgePanel: NSPanel
    private let edgeView: EdgeTriggerView
    private var lastSourceAXFrame: CGRect?
    private var lastVisibleAXFrame: CGRect?
    private var lastScreenAXFrame: CGRect?
    private var lastAppKitScreenFrame: CGRect?
    private var hasAppIcon = false
    private var iconInside = false
    private var edgeInside = false
    private var pointerInside = false

    weak var delegate: EdgeIndicatorDelegate? {
        didSet {
            iconView.delegate = delegate
            edgeView.delegate = delegate
        }
    }

    var isMirrorPersistent: Bool {
        get { iconView.isMirrorPersistent }
        set { iconView.isMirrorPersistent = newValue }
    }

    init() {
        iconView = EdgeIndicatorView(frame: .zero)
        edgeView = EdgeTriggerView(frame: .zero)
        iconPanel = Self.makePanel(contentView: iconView)
        edgePanel = Self.makePanel(contentView: edgeView)
        iconView.onIconSizeChanged = { [weak self] in
            self?.resizeForCurrentIconSize()
        }
        edgeView.onRailWidthChanged = { [weak self] in
            self?.resizeForCurrentIconSize()
        }
        iconView.onHoverChanged = { [weak self] inside in
            self?.setIconInside(inside)
        }
        edgeView.onHoverChanged = { [weak self] inside in
            self?.setEdgeInside(inside)
        }
    }

    private static func makePanel(contentView: NSView) -> NSPanel {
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
        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = contentView
        return panel
    }

    /// 身份:图标 + 取自图标的颜色区分 App,序号区分同一个 App 的多个窗口
    func configure(
        edge: SnapEdge,
        appIcon: NSImage?,
        tint: IconTint?,
        ordinal: Int?,
        isPinned: Bool = false,
        isMirrorPersistent: Bool = false
    ) {
        iconView.edge = edge
        hasAppIcon = appIcon != nil
        iconView.appIcon = appIcon
        iconView.tint = tint
        iconView.ordinal = ordinal
        iconView.isPinned = isPinned
        iconView.isMirrorPersistent = isMirrorPersistent
        edgeView.tint = tint
        edgeView.isPinned = isPinned
    }

    /// 三个 frame 均为 AX 全局坐标:图标视觉、图标命中、物理边缘细条命中。
    /// 两个 panel 之间没有透明窗口,所以底下 App 的拖动/缩放事件可以正常穿透。
    func show(
        axFrame interactionAXFrame: CGRect,
        iconAXFrame: CGRect,
        edgeTriggerAXFrame: CGRect,
        screenAXFrame: CGRect? = nil,
        visibleAXFrame: CGRect? = nil,
        sourceAXFrame: CGRect? = nil,
        appKitScreenFrame: CGRect? = nil
    ) {
        guard let screenAXFrame, let appKitScreenFrame,
              !interactionAXFrame.isEmpty, !iconAXFrame.isEmpty, !edgeTriggerAXFrame.isEmpty else {
            hide()
            return
        }

        let appKitInteractionFrame = SnapGeometry.appKitFrame(
            forAXRect: interactionAXFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let appKitIconFrame = SnapGeometry.appKitFrame(
            forAXRect: iconAXFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let appKitEdgeFrame = SnapGeometry.appKitFrame(
            forAXRect: edgeTriggerAXFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        guard !appKitInteractionFrame.isEmpty, !appKitIconFrame.isEmpty, !appKitEdgeFrame.isEmpty else {
            hide()
            return
        }

        lastScreenAXFrame = screenAXFrame
        lastVisibleAXFrame = visibleAXFrame ?? screenAXFrame
        lastSourceAXFrame = sourceAXFrame ?? iconAXFrame
        lastAppKitScreenFrame = appKitScreenFrame

        let showIconPanel = AppConfig.shared.indicatorShowTab && hasAppIcon
        iconPanel.setFrame(appKitInteractionFrame, display: showIconPanel)
        iconView.setIconLayoutFrame(CGRect(
            x: appKitIconFrame.minX - appKitInteractionFrame.minX,
            y: appKitIconFrame.minY - appKitInteractionFrame.minY,
            width: appKitIconFrame.width,
            height: appKitIconFrame.height
        ))
        edgePanel.setFrame(appKitEdgeFrame, display: true)
        iconView.needsLayout = true
        edgeView.needsLayout = true

        if showIconPanel {
            iconPanel.orderFrontRegardless()
        } else {
            iconView.resetInteraction()
            iconPanel.orderOut(nil)
        }
        // 无论是否显示应用图标,物理贴边细轨始终保留并可触发展开(SPEC §5)
        edgePanel.orderFrontRegardless()
        iconView.layoutSubtreeIfNeeded()
        edgeView.layoutSubtreeIfNeeded()
        iconInside = showIconPanel && iconView.syncHoverToCurrentMouse(
            pointInWindow: iconPanel.mouseLocationOutsideOfEventStream, notify: false
        )
        edgeInside = edgeView.syncHoverToCurrentMouse(
            pointInWindow: edgePanel.mouseLocationOutsideOfEventStream, notify: false
        )
        updateCombinedHover()
    }

    private func setIconInside(_ inside: Bool) {
        iconInside = inside
        updateCombinedHover()
    }

    private func setEdgeInside(_ inside: Bool) {
        edgeInside = inside
        updateCombinedHover()
    }

    private func updateCombinedHover() {
        let combined = iconInside || edgeInside
        iconView.setCombinedHover(combined)
        edgeView.setCombinedHover(combined)
        guard combined != pointerInside else { return }
        pointerInside = combined
        if combined {
            delegate?.indicatorHoverBegan()
        } else {
            delegate?.indicatorHoverEnded()
            delegate?.indicatorPointerExited()
        }
    }

    private func resizeForCurrentIconSize() {
        guard let sourceAXFrame = lastSourceAXFrame,
              let visibleAXFrame = lastVisibleAXFrame,
              let screenAXFrame = lastScreenAXFrame,
              let appKitScreenFrame = lastAppKitScreenFrame else { return }
        let iconSize = CGFloat(AppConfig.shared.indicatorIconSize)
        let iconAXFrame = SnapGeometry.indicatorFrame(
            edge: iconView.edge,
            windowFrame: sourceAXFrame,
            visibleFrame: visibleAXFrame,
            iconSize: iconSize
        )
        let interactionAXFrame = SnapGeometry.indicatorHitFrame(
            edge: iconView.edge,
            windowFrame: sourceAXFrame,
            visibleFrame: visibleAXFrame,
            iconSize: iconSize
        )
        let edgeTriggerAXFrame = SnapGeometry.indicatorEdgeTriggerFrame(
            edge: iconView.edge,
            windowFrame: sourceAXFrame,
            visibleFrame: visibleAXFrame,
            physicalFrame: screenAXFrame,
            width: CGFloat(AppConfig.shared.indicatorRailWidth)
        )
        show(
            axFrame: interactionAXFrame,
            iconAXFrame: iconAXFrame,
            edgeTriggerAXFrame: edgeTriggerAXFrame,
            screenAXFrame: screenAXFrame,
            visibleAXFrame: visibleAXFrame,
            sourceAXFrame: sourceAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
    }

    func hide() {
        orderOutPanels(clearGeometry: true)
    }

    private func orderOutPanels(clearGeometry: Bool) {
        iconView.resetInteraction()
        edgeView.resetInteraction()
        iconInside = false
        edgeInside = false
        updateCombinedHover()
        iconView.setIconLayoutFrame(.zero)
        iconPanel.orderOut(nil)
        edgePanel.orderOut(nil)
        guard clearGeometry else { return }
        lastSourceAXFrame = nil
        lastVisibleAXFrame = nil
        lastScreenAXFrame = nil
        lastAppKitScreenFrame = nil
    }
}
