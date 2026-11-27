import AppKit

// 拖拽吸附预览(SPEC §4):拖入吸附区时在目标边缘亮起,松手即吸。
// 这是纯视觉反馈:吸附判定仍由 SnapDragController 负责,这个 panel 不参与鼠标事件。
// 预览保持轻量,只绘制贴边目标、柔和边缘光晕、窄 rail 与幽灵图标落点,不复制窗口内容。
// 所有进出场动效只驱动内部 CALayer 的 GPU transform/opacity,不逐帧调用 setFrame IPC,
// 并且可随时从 presentation() 层平滑打断重入。
@MainActor
final class SnapPreviewPanel {
    private static let slideOffset: CGFloat = 8
    private static let enterDuration: TimeInterval = 0.13
    private static let exitDuration: TimeInterval = 0.095
    private static let frameEpsilon: CGFloat = 0.5

    private let panel: NSPanel
    private let view = SnapPreviewView(frame: .zero)
    private var shownEdge: SnapEdge?
    private var lastTargetFrame: CGRect?
    private var transitionID: UInt64 = 0

    init() {
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = view
    }

    func show(
        edge: SnapEdge,
        axFrame: CGRect,
        pid: pid_t,
        screenAXFrame: CGRect?,
        appKitScreenFrame: CGRect?,
        proximity: CGFloat = 1.0,
        appIcon: NSImage? = nil
    ) {
        let app = NSRunningApplication(processIdentifier: pid)
        let clampedProximity = min(max(proximity, 0), 1)
        view.edge = edge
        view.tint = IconTint.of(app)
        view.proximity = clampedProximity
        view.appIcon = appIcon ?? app?.icon

        guard let screenAXFrame, let appKitScreenFrame else {
            hide()
            return
        }
        let target = SnapGeometry.appKitFrame(
            forAXRect: axFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let edgeChanged = shownEdge != edge
        let firstShow = !panel.isVisible || shownEdge == nil || edgeChanged
        transitionID &+= 1
        shownEdge = edge

        let frameChanged: Bool
        if let lastTargetFrame {
            frameChanged = abs(lastTargetFrame.minX - target.minX) >= Self.frameEpsilon
                || abs(lastTargetFrame.minY - target.minY) >= Self.frameEpsilon
                || abs(lastTargetFrame.width - target.width) >= Self.frameEpsilon
                || abs(lastTargetFrame.height - target.height) >= Self.frameEpsilon
        } else {
            frameChanged = true
        }

        if frameChanged || firstShow {
            panel.setFrame(target, display: true)
            lastTargetFrame = target
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }

        guard firstShow else { return }

        let wasHidden = !panel.isVisible
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        view.animateIn(
            edge: edge,
            slideOffset: Self.slideOffset,
            duration: Self.enterDuration,
            resetFromOutside: edgeChanged || wasHidden
        )
    }

    func hide() {
        transitionID &+= 1
        let currentTransition = transitionID
        guard panel.isVisible, let edge = shownEdge else {
            shownEdge = nil
            lastTargetFrame = nil
            view.resetHiddenState()
            panel.orderOut(nil)
            return
        }
        shownEdge = nil
        lastTargetFrame = nil
        view.animateOut(
            edge: edge,
            slideOffset: Self.slideOffset,
            duration: Self.exitDuration
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.transitionID == currentTransition, self.shownEdge == nil else { return }
                self.panel.orderOut(nil)
                self.view.resetHiddenState()
            }
        }
    }
}

private final class SnapPreviewView: NSView {
    private let targetInset: CGFloat = 1
    private let verticalInset: CGFloat = 8

    /// 所有可视子图层挂在单个 GPU 容器层内,进出场动画全程零 AppKit frame IPC
    private let contentContainer = CALayer()
    private let target = CALayer()
    private let aura = CAGradientLayer()
    private let rail = CALayer()
    private let ghostIconLayer = CALayer()

    var edge: SnapEdge = .left {
        didSet {
            guard edge != oldValue else { return }
            needsLayout = true
            applyAppearance()
        }
    }

    var tint: IconTint? {
        didSet {
            guard tint != oldValue else { return }
            applyAppearance()
        }
    }

    var proximity: CGFloat = 1.0 {
        didSet {
            guard abs(proximity - oldValue) > 0.01 else { return }
            needsLayout = true
            applyAppearance()
        }
    }

    var appIcon: NSImage? {
        didSet {
            guard appIcon !== oldValue else { return }
            updateGhostIconContents()
            needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        contentContainer.opacity = 0
        layer?.addSublayer(contentContainer)

        target.cornerCurve = .continuous
        target.masksToBounds = true
        contentContainer.addSublayer(target)

        aura.type = .axial
        target.addSublayer(aura)

        ghostIconLayer.contentsGravity = .resizeAspect
        target.addSublayer(ghostIconLayer)

        rail.cornerCurve = .continuous
        contentContainer.addSublayer(rail)

        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        ghostIconLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    override func layout() {
        super.layout()
        let baseRailWidth = max(2, CGFloat(AppConfig.shared.indicatorRailWidth))
        let railWidth = min(bounds.width, baseRailWidth + 2 * proximity)
        let height = max(0, bounds.height - verticalInset * 2)
        let targetWidth = max(0, bounds.width - railWidth + targetInset)
        let targetX = edge == .left ? railWidth - targetInset : 0
        let railX = edge == .left ? 0 : bounds.width - railWidth

        let showIcon = AppConfig.shared.indicatorShowTab && appIcon != nil
        let maxIconWidth = max(0, targetWidth - 3)
        let maxIconHeight = max(0, height - 8)
        let desiredIcon = min(CGFloat(AppConfig.shared.indicatorIconSize), min(maxIconWidth, maxIconHeight))
        let iconSide = showIcon && desiredIcon >= 10 ? desiredIcon : 0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentContainer.frame = bounds
        target.frame = CGRect(x: targetX, y: verticalInset, width: targetWidth, height: height)
        target.cornerRadius = min(8, min(target.bounds.width, target.bounds.height) / 2)
        target.maskedCorners = edge == .left
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        aura.frame = target.bounds
        aura.startPoint = edge == .left ? CGPoint(x: 0, y: 0.5) : CGPoint(x: 1, y: 0.5)
        aura.endPoint = edge == .left ? CGPoint(x: 1, y: 0.5) : CGPoint(x: 0, y: 0.5)

        if iconSide > 0 {
            let scale = 0.90 + 0.10 * proximity
            ghostIconLayer.isHidden = false
            ghostIconLayer.frame = CGRect(
                x: (target.bounds.width - iconSide) / 2,
                y: (target.bounds.height - iconSide) / 2,
                width: iconSide,
                height: iconSide
            )
            ghostIconLayer.transform = MotionPolicy.reduceMotion
                ? CATransform3DIdentity
                : CATransform3DMakeScale(scale, scale, 1)
        } else {
            ghostIconLayer.isHidden = true
        }

        rail.frame = CGRect(x: railX, y: 0, width: railWidth, height: bounds.height)
        rail.cornerRadius = railWidth / 2
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    func animateIn(edge: SnapEdge, slideOffset: CGFloat, duration: TimeInterval, resetFromOutside: Bool) {
        let reduceMotion = MotionPolicy.reduceMotion
        let offX: CGFloat = edge == .left ? -slideOffset : slideOffset
        let startTransform: CATransform3D
        let startOpacity: Float

        if !resetFromOutside, let live = contentContainer.presentation() {
            startTransform = live.transform
            startOpacity = live.opacity
        } else {
            startTransform = reduceMotion ? CATransform3DIdentity : CATransform3DMakeTranslation(offX, 0, 0)
            startOpacity = 0
        }

        contentContainer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentContainer.transform = CATransform3DIdentity
        contentContainer.opacity = 1
        CATransaction.commit()

        guard !reduceMotion else { return }

        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = startTransform
        move.toValue = CATransform3DIdentity
        move.duration = duration
        move.timingFunction = MotionPolicy.uiEaseOut

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = startOpacity
        fade.toValue = Float(1)
        fade.duration = duration
        fade.timingFunction = MotionPolicy.uiEaseOut

        contentContainer.add(move, forKey: "snapEnterTransform")
        contentContainer.add(fade, forKey: "snapEnterOpacity")
    }

    func animateOut(
        edge: SnapEdge,
        slideOffset: CGFloat,
        duration: TimeInterval,
        completion: @escaping @Sendable () -> Void
    ) {
        let reduceMotion = MotionPolicy.reduceMotion
        guard !reduceMotion else {
            resetHiddenState()
            completion()
            return
        }
        let offX: CGFloat = edge == .left ? -slideOffset : slideOffset
        let endTransform = CATransform3DMakeTranslation(offX, 0, 0)
        let startTransform = contentContainer.presentation()?.transform ?? contentContainer.transform
        let startOpacity = contentContainer.presentation()?.opacity ?? contentContainer.opacity

        contentContainer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setCompletionBlock { completion() }

        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = startTransform
        move.toValue = endTransform
        move.duration = duration
        move.timingFunction = MotionPolicy.uiEaseOut

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = startOpacity
        fade.toValue = Float(0)
        fade.duration = duration
        fade.timingFunction = MotionPolicy.uiEaseOut

        contentContainer.transform = endTransform
        contentContainer.opacity = 0
        contentContainer.add(move, forKey: "snapExitTransform")
        contentContainer.add(fade, forKey: "snapExitOpacity")
        CATransaction.commit()
    }

    func resetHiddenState() {
        contentContainer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentContainer.transform = CATransform3DIdentity
        contentContainer.opacity = 0
        CATransaction.commit()
    }

    private func updateGhostIconContents() {
        ghostIconLayer.contents = appIcon
        ghostIconLayer.contentsScale = window?.backingScaleFactor ?? 2
    }

    private func applyAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent = AppConfig.shared.indicatorFixedColor
            ?? tint?.color(dark: dark)
            ?? .controlAccentColor
        let p = proximity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        target.backgroundColor = accent.withAlphaComponent((dark ? 0.16 : 0.11) + 0.08 * p).cgColor
        target.borderColor = accent.withAlphaComponent((dark ? 0.56 : 0.44) + 0.20 * p).cgColor
        target.borderWidth = 1
        aura.colors = [
            accent.withAlphaComponent((dark ? 0.34 : 0.24) * p).cgColor,
            accent.withAlphaComponent(0).cgColor
        ]
        rail.backgroundColor = accent.withAlphaComponent((dark ? 0.76 : 0.68) + 0.22 * p).cgColor
        ghostIconLayer.opacity = Float(0.45 + 0.40 * p)
        CATransaction.commit()
    }
}
