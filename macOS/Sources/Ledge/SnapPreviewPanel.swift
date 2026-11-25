import AppKit

// 拖拽吸附预览(SPEC §4):拖入吸附区时在目标边缘亮起,松手即吸。
// 这是纯视觉反馈:吸附判定仍由 SnapDragController 负责,这个 panel 不参与鼠标事件。
// 预览保持轻量,只绘制贴边目标和窄 rail,不复制窗口内容,也不创建代理窗口。
@MainActor
final class SnapPreviewPanel {
    private static let slideOffset: CGFloat = 8
    private static let enterDuration: TimeInterval = 0.12
    private static let exitDuration: TimeInterval = 0.10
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
            defer: false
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
        appKitScreenFrame: CGRect?
    ) {
        let app = NSRunningApplication(processIdentifier: pid)
        view.edge = edge
        view.tint = IconTint.of(app)

        guard let screenAXFrame, let appKitScreenFrame else {
            hide()
            return
        }
        let target = SnapGeometry.appKitFrame(
            forAXRect: axFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let firstShow = !panel.isVisible || shownEdge != edge
        transitionID &+= 1
        shownEdge = edge

        guard firstShow else {
            // 采样周期是 60ms,不能在每轮上叠加 100ms 的 AppKit frame animation。
            // 同边跟随直接提交最终位置,并忽略亚像素级抖动。
            if let lastTargetFrame,
               abs(lastTargetFrame.minX - target.minX) < Self.frameEpsilon,
               abs(lastTargetFrame.minY - target.minY) < Self.frameEpsilon,
               abs(lastTargetFrame.width - target.width) < Self.frameEpsilon,
               abs(lastTargetFrame.height - target.height) < Self.frameEpsilon {
                return
            }
            panel.setFrame(target, display: true)
            lastTargetFrame = target
            return
        }

        panel.alphaValue = 0
        panel.setFrame(offEdge(target, edge: edge), display: false)
        lastTargetFrame = target
        panel.orderFrontRegardless()
        view.needsLayout = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.enterDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
    }

    func hide() {
        transitionID &+= 1
        let currentTransition = transitionID
        guard panel.isVisible, let edge = shownEdge else {
            shownEdge = nil
            lastTargetFrame = nil
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }
        shownEdge = nil
        lastTargetFrame = nil
        let away = offEdge(panel.frame, edge: edge)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.exitDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(away, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.transitionID == currentTransition, self.shownEdge == nil else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        })
    }

    private func offEdge(_ frame: CGRect, edge: SnapEdge) -> CGRect {
        frame.offsetBy(dx: edge == .left ? -Self.slideOffset : Self.slideOffset, dy: 0)
    }

}

private final class SnapPreviewView: NSView {
    private let railWidth: CGFloat = 4
    private let targetInset: CGFloat = 1
    private let verticalInset: CGFloat = 8
    private let target = CALayer()
    private let rail = CALayer()

    var edge: SnapEdge = .left {
        didSet { needsLayout = true }
    }

    var tint: IconTint? {
        didSet { applyAppearance() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(target)
        layer?.addSublayer(rail)
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let height = max(0, bounds.height - verticalInset * 2)
        let targetWidth = max(0, bounds.width - railWidth + targetInset)
        let targetX = edge == .left ? railWidth - targetInset : 0
        let railX = edge == .left ? 0 : bounds.width - railWidth

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        target.frame = CGRect(x: targetX, y: verticalInset, width: targetWidth, height: height)
        target.cornerRadius = min(8, min(target.bounds.width, target.bounds.height) / 2)
        target.maskedCorners = edge == .left
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        rail.frame = CGRect(x: railX, y: 0, width: railWidth, height: bounds.height)
        rail.cornerRadius = railWidth / 2
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent = AppConfig.shared.indicatorFixedColor
            ?? tint?.color(dark: dark)
            ?? .controlAccentColor
        target.backgroundColor = accent.withAlphaComponent(dark ? 0.24 : 0.16).cgColor
        target.borderColor = accent.withAlphaComponent(dark ? 0.70 : 0.56).cgColor
        target.borderWidth = 1
        rail.backgroundColor = accent.withAlphaComponent(dark ? 0.96 : 0.88).cgColor
    }
}
