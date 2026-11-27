import AppKit
// @preconcurrency:`SCShareableContent` 在 macOS 15 SDK 里还没有 Sendable 标注,
// 26/27 SDK 才补上。不加的话本机(新 SDK)编译得过、CI(Xcode 16.4 / SDK 15.5)直接报
// "non-sendable result type cannot be sent from nonisolated context"——而我们声明支持
// macOS 15,就得在 15 的 SDK 上编译得过(2026-08-09 CI 实测撞到)。
@preconcurrency import ScreenCaptureKit
import CoreMedia

// 镜像固定(P6 Mirror Pin 的能力落地)。
//
// 前置问题已由 spike 回答(2026-08-06):**SCStream 能持续捕获 alpha≈0 的窗口**——
// 实测隐藏态 30 帧全部有真实内容。WindowServer 仍在合成该窗口,alpha 只影响呈现。
//
// `⌥` 点击指示条后,在边上显示这个窗口的**实时画面**,而真窗口一动不动。
// 镜像面板可拖动并持续更新,用于"我要一直看着它"——日志、聊天、监控面板。
// 悬停常驻镜像会柔和显现画中画玻璃控制条(应用标识、实时点、叫回真窗与取消固定按钮),
// 双击镜像可直接叫回真窗口;静息时零遮挡。
//
// 隐私(PLAN §6 的要求):帧数据只进图层,不落盘;停流即断;权限缺失即整体禁用。
// 采样率 10fps —— 认出内容够用,没必要为它烧 GPU。

@MainActor
final class MirrorPreviewPanel {
    enum PersistentShowResult {
        case started
        case failed
        case superseded
    }

    private static let requestFlagKey = "LedgeScreenCaptureAccessRequested"
    /// 复用单条串行捕获队列,避免每次镜像启流都新建 DispatchQueue
    private static let captureQueue = DispatchQueue(label: "ledge.mirror", qos: .userInteractive)

    /// 屏幕录制权限是否已授予。没有就别每次请求镜像时都去撞一次 TCC——
    /// 那既刷日志又白等一次异步往返
    static var isScreenCaptureAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    /// 请求过一次就保留这个事实,这样设置页重建后仍能给出正确的重启提示。
    static var didRequestScreenCaptureAccess: Bool {
        guard let value = ConfigBounds.bool(UserDefaults.standard, forKey: requestFlagKey) else {
            UserDefaults.standard.removeObject(forKey: requestFlagKey)
            return false
        }
        return value
    }

    /// 触发系统授权提示。
    ///
    /// 坑:现代 macOS 上真正会弹提示的是 **SCShareableContent 的首次调用**,
    /// 而不是 `CGRequestScreenCaptureAccess()`——后者在从未登记过的 App 上会直接返回 false、
    /// 连"待授权"条目都不会出现在系统设置列表里。所以这里必须真的去问一次可共享内容。
    ///
    /// 更隐蔽的是:`isScreenCaptureAuthorized` 那道 preflight 闸门本意是避免每次悬停都撞 TCC,
    /// 却会把这次**唯一能触发弹窗的调用**也挡掉——权限于是永远拿不到。所以申请路径
    /// 必须绕过 preflight,直接调 SCShareableContent。
    @discardableResult
    static func requestScreenCaptureAccess() async -> Bool {
        UserDefaults.standard.set(true, forKey: requestFlagKey)
        if isScreenCaptureAuthorized { return true }
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            let ns = error as NSError
            AppLog.info("🎥 [Mirror] 授权请求返回: \(ns.domain) code=\(ns.code) — \(ns.localizedDescription)")
        }
        return isScreenCaptureAuthorized
    }

    /// 缩略图宽度;高度按窗口比例推导
    private static let thumbnailWidth: CGFloat = 300
    private static let gap: CGFloat = 10
    fileprivate static let cornerRadius: CGFloat = 10
    private static let enterDuration: TimeInterval = 0.16
    private static let exitDuration: TimeInterval = 0.09
    private static let frameInterval = CMTime(value: 1, timescale: 10)
    private static let firstFrameTimeout: Duration = .milliseconds(500)
    private static let captureStallTimeout: TimeInterval = 1.0
    private static let captureWatchdogInterval: Duration = .milliseconds(200)
    private static let stopTimeout: Duration = .milliseconds(250)

    /// 常驻镜像里点击「叫回窗口」或双击画面时的回调
    var onExpandRequest: (() -> Void)? {
        didSet { hostView.canExpand = onExpandRequest != nil }
    }
    /// 镜像隐藏时的回调,供调用方同步清除边缘图标上的常驻圆点
    var onDidHide: (() -> Void)?

    private let panel: NSPanel
    private let hostView: MirrorHostView
    private var stream: SCStream?
    private var output: SurfaceFrameSink?
    private var lastEdge: SnapEdge = .left
    /// 常驻生命周期。三态互斥,"已常驻"与"常驻启流中"不可能同时成立。
    private enum PersistenceMode { case transient, pending, persistent }
    private var persistenceMode = PersistenceMode.transient
    /// 常驻模式:不随悬停结束而消失,且接受鼠标(可拖动)
    var isPersistent: Bool { persistenceMode == .persistent }
    /// 常驻启流进行中:悬停结束不能把用户刚发起的固定请求当成瞬态预览清掉。
    var isPersistentPending: Bool { persistenceMode == .pending }
    /// 每次 show 唯一;异步启流回来时若已换轮或已隐藏,必须丢弃
    private var generation: UInt64 = 0
    private var firstFrameWaiter: (
        generation: UInt64,
        continuation: CheckedContinuation<Bool, Never>
    )?
    private var firstFrameGeneration: UInt64?
    private var hasDisplayableFrame = false
    private var captureWatchdogTask: Task<Void, Never>?
    private var stoppingStreams: [ObjectIdentifier: Task<Void, Never>] = [:]

    init() {
        hostView = MirrorHostView(frame: .zero)
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: true
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // 预览是"看"的,不该抢鼠标——否则鼠标一移上去就把指示条的 tracking 打断了
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = hostView

        hostView.onExpand = { [weak self] in
            self?.onExpandRequest?()
        }
        hostView.onClose = { [weak self] in
            self?.hide()
        }
    }

    /// 在指示条旁边亮起实时预览。`anchorAX` 为指示条所在 frame(AX 坐标)。
    func show(
        windowID: CGWindowID,
        windowSize: CGSize,
        anchorAX: CGRect,
        edge: SnapEdge,
        screenAXFrame: CGRect? = nil,
        appKitScreenFrame: CGRect? = nil
    ) {
        guard persistenceMode == .transient else { return }
        generation += 1
        let gen = generation
        prepareForShow()
        Task { @MainActor [weak self] in
            guard let self, self.generation == gen, !self.isPersistent else { return }
            _ = await self.start(
                windowID: windowID, windowSize: windowSize,
                anchorAX: anchorAX,
                edge: edge,
                screenAXFrame: screenAXFrame,
                appKitScreenFrame: appKitScreenFrame,
                persistent: false,
                appIcon: nil,
                tint: nil,
                generation: gen
            )
        }
    }

    /// 预占一次常驻启流请求。必须在创建异步 Task 前调用,这样鼠标立刻离开或再次
    /// Option-click 时,生命周期已经能区分“正在固定”与“瞬态预览”。
    @discardableResult
    func reservePersistentShow() -> UInt64? {
        guard persistenceMode == .transient else { return nil }
        generation += 1
        persistenceMode = .pending
        prepareForShow()
        return generation
    }

    /// 启动并固定镜像。只有 ScreenCaptureKit 真正启流后才进入常驻状态,
    /// 调用方因此可以区分“固定成功”和“权限/窗口/捕获服务失败”。
    func showPersistent(
        windowID: CGWindowID, windowSize: CGSize, anchorAX: CGRect, edge: SnapEdge,
        reservation: UInt64,
        screenAXFrame: CGRect? = nil,
        appKitScreenFrame: CGRect? = nil,
        appIcon: NSImage? = nil,
        tint: IconTint? = nil
    ) async -> PersistentShowResult {
        guard persistenceMode == .pending, generation == reservation else {
            return .superseded
        }
        defer {
            // 启流失败时退回瞬态;成功时 makePersistent 已切到 .persistent
            if generation == reservation, persistenceMode == .pending {
                persistenceMode = .transient
            }
        }
        return await start(
            windowID: windowID,
            windowSize: windowSize,
            anchorAX: anchorAX,
            edge: edge,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame,
            persistent: true,
            appIcon: appIcon,
            tint: tint,
            generation: reservation
        )
    }

    private func start(
        windowID: CGWindowID, windowSize: CGSize, anchorAX: CGRect,
        edge: SnapEdge,
        screenAXFrame: CGRect?,
        appKitScreenFrame: CGRect?,
        persistent: Bool,
        appIcon: NSImage?,
        tint: IconTint?,
        generation gen: UInt64
    ) async -> PersistentShowResult {
        // 常驻面板的位置由用户决定。悬停路径不能覆盖它,否则每次经过指示条
        // 都会把固定画面重排并重启一条 ScreenCaptureKit 流。
        guard !isPersistent, generation == gen else { return .superseded }
        guard await waitForPreviousStops() else {
            AppLog.warning("[Mirror] 上一条屏幕捕获未及时停止,放弃本次镜像")
            return .failed
        }
        guard !isPersistent, generation == gen else { return .superseded }
        guard windowSize.width > 0, windowSize.height > 0, Self.isScreenCaptureAuthorized else {
            return .failed
        }

        let scale = Self.thumbnailWidth / windowSize.width
        let size = CGSize(width: Self.thumbnailWidth, height: (windowSize.height * scale).rounded())
        guard layout(
            size: size,
            anchorAX: anchorAX,
            edge: edge,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        ) else {
            AppLog.warning("[Mirror] 缺少成对的屏幕映射,暂不显示镜像")
            return .failed
        }
        lastEdge = edge

        guard let started = await Self.startStream(windowID: windowID, size: size) else {
            return .failed
        }
        // 启流是异步的,回来时用户可能早已移开、展开真窗口或开始另一轮固定。
        guard generation == gen else {
            await discard(started, generation: gen)
            return .superseded
        }

        let resolvedApp = started.ownerPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        hostView.configureIdentity(
            appIcon: appIcon ?? resolvedApp?.icon,
            tint: tint ?? IconTint.of(resolvedApp),
            canExpand: onExpandRequest != nil
        )

        firstFrameGeneration = gen
        hasDisplayableFrame = false
        started.sink.setHandler(
            onFrame: { [weak self] box in
                guard let self, self.generation == gen else { return }
                self.hasDisplayableFrame = true
                self.hostView.setSurface(box.surface)
                self.resolveFirstFrame(true, generation: gen)
            },
            onStop: { [weak self] message in
                guard let self, self.generation == gen else { return }
                AppLog.warning("[Mirror] 屏幕捕获提前停止: \(message)")
                self.resolveFirstFrame(false, generation: gen)
                self.hide()
            }
        )
        stream = started.stream
        output = started.sink
        do {
            try await started.stream.startCapture()
        } catch {
            await discard(started, generation: gen)
            AppLog.warning("[Mirror] 启动屏幕捕获失败: \(error.localizedDescription)")
            return .failed
        }
        guard generation == gen else {
            await discard(started, generation: gen)
            return .superseded
        }
        guard await waitForFirstFrame(generation: gen) else {
            await discard(started, generation: gen)
            AppLog.warning("[Mirror] 首帧未在 500ms 内到达")
            return .failed
        }
        guard generation == gen else {
            await discard(started, generation: gen)
            return .superseded
        }
        startCaptureWatchdog(generation: gen)
        if persistent { makePersistent() }
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        hostView.animateEnter(from: lastEdge, duration: Self.enterDuration)
        return .started
    }

    /// 在启动任务创建前清空上一轮的画面和流,让随后立即发生的 `hide()` 能通过
    /// generation 把这一轮标记为过期,而不是等到异步任务真正开始后才发现。
    private func prepareForShow() {
        stopStream()
        hostView.setPersistent(false)
        hostView.clearSurface()
        panel.orderOut(nil)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
    }

    /// 切到常驻:面板留在屏上、接受拖动。只由 `start(...persistent: true)` 在启流成功后调用。
    private func makePersistent() {
        persistenceMode = .persistent
        panel.ignoresMouseEvents = false
        panel.level = .floating          // 常驻的东西不该压在屏保层
        panel.hasShadow = true
        hostView.setPersistent(true)
    }

    /// 旧的瞬态调用方结束时使用:常驻模式下什么都不做
    func hideIfTransient() {
        guard persistenceMode == .transient else { return }
        hide()
    }

    func hide() {
        let wasVisible = panel.isVisible
        let exitEdge = lastEdge
        persistenceMode = .transient
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        hostView.setPersistent(false)
        generation += 1
        let closeGeneration = generation
        stopStream()
        onDidHide?()

        guard wasVisible, !MotionPolicy.reduceMotion else {
            panel.orderOut(nil)
            panel.alphaValue = 0
            hostView.clearSurface()
            return
        }

        // 状态与停流已同步落定;画面沿屏幕边缘锚点做 90ms 轻推淡出退场
        hostView.animateExit(to: exitEdge, duration: Self.exitDuration) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == closeGeneration else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 0
                self.hostView.clearSurface()
            }
        }
    }

    /// 停掉当前流并清引用。**不阻塞调用方**:移开鼠标不该等 SCStream 收尾。
    /// 留在 MainActor 上——SCStream 没有 Sendable 标注,跨隔离域传它是错的。
    private func stopStream() {
        stopCaptureWatchdog()
        clearFirstFrameState()
        let stopping = stream
        stream = nil
        let stoppingOutput = output
        output = nil
        stoppingOutput?.disconnect()
        guard let stopping else { return }
        beginStop(stopping)
    }

    private func discard(_ started: Started, generation frameGeneration: UInt64? = nil) async {
        let isCurrent = stream === started.stream
        if isCurrent {
            stream = nil
            output = nil
            stopCaptureWatchdog()
        }
        clearFirstFrameState(generation: frameGeneration)
        let stopTask = beginStop(started.stream, sink: started.sink)
        await waitForStop(stopTask)
    }

    private func startCaptureWatchdog(generation gen: UInt64) {
        captureWatchdogTask?.cancel()
        captureWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: Self.captureWatchdogInterval)
                } catch {
                    return
                }
                guard let self,
                      self.generation == gen,
                      self.stream != nil else { return }
                guard let captureActivityAt = self.output?.captureActivityTimestamp(),
                      WindowProxyFrameHealth.isStalled(
                          lastFrameAt: captureActivityAt,
                          now: CACurrentMediaTime(),
                          timeout: Self.captureStallTimeout
                      ) else { continue }
                AppLog.warning("[Mirror] 屏幕捕获持续无帧,隐藏冻结画面")
                self.hide()
                return
            }
        }
    }

    private func stopCaptureWatchdog() {
        captureWatchdogTask?.cancel()
        captureWatchdogTask = nil
    }

    private func waitForFirstFrame(generation frameGeneration: UInt64) async -> Bool {
        guard generation == frameGeneration,
              firstFrameGeneration == frameGeneration else { return false }
        if hasDisplayableFrame { return true }

        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: Self.firstFrameTimeout) } catch { return }
            self?.resolveFirstFrame(false, generation: frameGeneration)
        }
        let result = await withCheckedContinuation { continuation in
            guard self.generation == frameGeneration,
                  self.firstFrameGeneration == frameGeneration else {
                continuation.resume(returning: false)
                return
            }
            guard !self.hasDisplayableFrame else {
                continuation.resume(returning: true)
                return
            }
            self.firstFrameWaiter = (frameGeneration, continuation)
        }
        timeout.cancel()
        return result
    }

    private func clearFirstFrameState(generation frameGeneration: UInt64? = nil) {
        resolveFirstFrame(false, generation: frameGeneration)
        guard frameGeneration == nil || firstFrameGeneration == frameGeneration else { return }
        firstFrameGeneration = nil
        hasDisplayableFrame = false
    }

    private func resolveFirstFrame(_ result: Bool, generation frameGeneration: UInt64?) {
        guard let waiter = firstFrameWaiter else { return }
        if let frameGeneration, waiter.generation != frameGeneration { return }
        firstFrameWaiter = nil
        waiter.continuation.resume(returning: result)
    }

    @discardableResult
    private func beginStop(
        _ stopping: SCStream,
        sink: SurfaceFrameSink? = nil
    ) -> Task<Void, Never> {
        sink?.disconnect()
        let key = ObjectIdentifier(stopping)
        if let existing = stoppingStreams[key] { return existing }
        let task = Task { @MainActor [weak self] in
            do {
                try await stopping.stopCapture()
            } catch {
                AppLog.warning("[Mirror] 停止屏幕捕获失败: \(error.localizedDescription)")
            }
            self?.stoppingStreams.removeValue(forKey: key)
        }
        stoppingStreams[key] = task
        return task
    }

    private func waitForStop(_ task: Task<Void, Never>) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = MirrorStopWaiter(continuation: continuation)
            let timeoutTask = Task { @MainActor in
                do { try await Task.sleep(for: Self.stopTimeout) } catch { return }
                if waiter.resolve() {
                    AppLog.warning("[Mirror] 停止屏幕捕获超过 250ms,后台继续清理")
                }
            }
            Task { @MainActor in
                await task.value
                timeoutTask.cancel()
                _ = waiter.resolve()
            }
        }
    }

    private func waitForPreviousStops() async -> Bool {
        let tasks = Array(stoppingStreams.values)
        guard !tasks.isEmpty else { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let waiter = MirrorStopResultWaiter(continuation: continuation)
            let timeoutTask = Task { @MainActor in
                do { try await Task.sleep(for: Self.stopTimeout) } catch { return }
                if waiter.resolve(false) {
                    AppLog.warning("[Mirror] 等待上一条屏幕捕获停止超过 250ms")
                }
            }
            Task { @MainActor in
                for task in tasks { await task.value }
                timeoutTask.cancel()
                _ = waiter.resolve(true)
            }
        }
    }

    private func layout(
        size: CGSize,
        anchorAX: CGRect,
        edge: SnapEdge,
        screenAXFrame: CGRect?,
        appKitScreenFrame: CGRect?
    ) -> Bool {
        guard let screenAXFrame, let appKitScreenFrame else { return false }
        let anchor = SnapGeometry.appKitFrame(
            forAXRect: anchorAX,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let x = edge == .left
            ? anchor.maxX + Self.gap
            : anchor.minX - Self.gap - size.width
        var y = anchor.midY - size.height / 2
        y = min(
            max(y, appKitScreenFrame.minY),
            max(appKitScreenFrame.minY, appKitScreenFrame.maxY - size.height)
        )
        panel.setFrame(
            CGRect(x: x, y: y, width: size.width, height: size.height),
            display: false
        )
        hostView.frame = CGRect(origin: .zero, size: size)
        hostView.needsLayout = true
        hostView.layoutSubtreeIfNeeded()
        return true
    }

    // MARK: - SCStream

    private struct Started {
        let stream: SCStream
        let sink: SurfaceFrameSink
        let ownerPID: pid_t?
    }

    /// 权限缺失或窗口不可共享时返回 nil —— 预览整体禁用,其余功能照常(与 PrivateAPI 同一纪律)
    private static func startStream(windowID: CGWindowID, size: CGSize) async -> Started? {
        do {
            // onScreenWindowsOnly=false:收纳后的窗口在屏幕外,按"在屏"过滤会直接找不到
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false
            )
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }
            let config = SCStreamConfiguration()
            config.width = Int(size.width)
            config.height = Int(size.height)
            config.minimumFrameInterval = frameInterval
            // SurfaceFrameSink already keeps only the newest frame. Keep the
            // ScreenCaptureKit queue shallow as well so a transiently busy
            // main actor cannot accumulate stale IOSurfaces behind it.
            config.queueDepth = 2
            config.showsCursor = false
            config.scalesToFit = true

            let sink = SurfaceFrameSink()
            let stream = SCStream(
                filter: SCContentFilter(desktopIndependentWindow: window),
                configuration: config,
                delegate: sink
            )
            try stream.addStreamOutput(
                sink, type: .screen, sampleHandlerQueue: Self.captureQueue
            )
            return Started(
                stream: stream,
                sink: sink,
                ownerPID: window.owningApplication?.processID
            )
        } catch {
            AppLog.warning("⚠️ [Mirror] 启流失败(多半是缺少屏幕录制权限): \(error.localizedDescription)")
            return nil
        }
    }
}

/// 镜像预览宿主视图:深浅双圈高光边框 + 常驻态悬停显现的画中画玻璃 HUD。
private final class MirrorHostView: NSView {
    var onExpand: (() -> Void)?
    var onClose: (() -> Void)?
    var canExpand = false {
        didSet { updateHUDLayout() }
    }

    private let stageView = NSView()
    private let contentLayer = CALayer()
    private let innerSpecularRim = CALayer()
    private let outerShadowRim = CALayer()

    private let hudContainer = NSView()
    private let scrimLayer = CAGradientLayer()
    private let appIconView = NSImageView()
    private let liveDot = CALayer()
    private let expandButton = MirrorHUDButton(
        symbol: "arrow.up.left.and.arrow.down.right",
        accessibilityTitle: String(localized: "叫回窗口")
    )
    private let closeButton = MirrorHUDButton(
        symbol: "xmark",
        accessibilityTitle: String(localized: "取消固定")
    )

    private var isPersistent = false
    private var hovering = false
    private var tint: IconTint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        // 独立子视图承载圆角与入场 transform,不碰顶层 contentView.layer.transform
        stageView.wantsLayer = true
        stageView.layer?.cornerCurve = .continuous
        stageView.layer?.cornerRadius = MirrorPreviewPanel.cornerRadius
        stageView.layer?.masksToBounds = true
        addSubview(stageView)

        contentLayer.contentsGravity = .resizeAspect
        stageView.layer?.addSublayer(contentLayer)

        // 双圈微边框:内圈高光 + 外圈深色收口,无论浅色文档还是深色终端背景都边界利落
        innerSpecularRim.cornerCurve = .continuous
        innerSpecularRim.cornerRadius = MirrorPreviewPanel.cornerRadius - 0.5
        innerSpecularRim.borderWidth = 0.5
        innerSpecularRim.backgroundColor = nil
        stageView.layer?.addSublayer(innerSpecularRim)

        outerShadowRim.cornerCurve = .continuous
        outerShadowRim.cornerRadius = MirrorPreviewPanel.cornerRadius
        outerShadowRim.borderWidth = 0.5
        outerShadowRim.backgroundColor = nil
        stageView.layer?.addSublayer(outerShadowRim)

        hudContainer.wantsLayer = true
        hudContainer.alphaValue = 0
        hudContainer.isHidden = true
        stageView.addSubview(hudContainer)

        scrimLayer.colors = [
            NSColor.black.withAlphaComponent(0.42).cgColor,
            NSColor.black.withAlphaComponent(0).cgColor
        ]
        scrimLayer.startPoint = CGPoint(x: 0.5, y: 1)
        scrimLayer.endPoint = CGPoint(x: 0.5, y: 0)
        hudContainer.layer?.addSublayer(scrimLayer)

        appIconView.imageScaling = .scaleProportionallyUpOrDown
        appIconView.imageAlignment = .alignCenter
        appIconView.imageFrameStyle = .none
        hudContainer.addSubview(appIconView)

        liveDot.cornerCurve = .continuous
        liveDot.cornerRadius = 3
        hudContainer.layer?.addSublayer(liveDot)

        expandButton.onClick = { [weak self] in self?.onExpand?() }
        closeButton.onClick = { [weak self] in self?.onClose?() }
        hudContainer.addSubview(expandButton)
        hudContainer.addSubview(closeButton)

        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configureIdentity(appIcon: NSImage?, tint: IconTint?, canExpand: Bool) {
        appIconView.image = appIcon
        appIconView.isHidden = appIcon == nil
        self.tint = tint
        self.canExpand = canExpand
        applyAppearance()
        needsLayout = true
    }

    func setPersistent(_ persistent: Bool) {
        isPersistent = persistent
        if !persistent {
            hovering = false
            hudContainer.alphaValue = 0
            hudContainer.isHidden = true
        }
        updateHUDLayout()
    }

    func setSurface(_ surface: IOSurface) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contents = surface
        CATransaction.commit()
    }

    func clearSurface() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contents = nil
        CATransaction.commit()
    }

    func animateEnter(from edge: SnapEdge, duration: TimeInterval) {
        guard let stageLayer = stageView.layer else { return }
        stageLayer.removeAllAnimations()
        let reduceMotion = MotionPolicy.reduceMotion
        if reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stageLayer.transform = CATransform3DIdentity
            stageLayer.opacity = 1
            CATransaction.commit()
            return
        }

        let offX: CGFloat = edge == .left ? -10 : 10
        let anchorX: CGFloat = edge == .left ? 0 : bounds.width
        let anchorY = bounds.midY
        var start = CATransform3DIdentity
        start = CATransform3DTranslate(start, anchorX + offX, anchorY, 0)
        start = CATransform3DScale(start, 0.95, 0.95, 1)
        start = CATransform3DTranslate(start, -anchorX, -anchorY, 0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageLayer.transform = CATransform3DIdentity
        stageLayer.opacity = 1
        CATransaction.commit()

        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = start
        move.toValue = CATransform3DIdentity
        move.duration = duration
        move.timingFunction = MotionPolicy.uiEaseOut

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(0)
        fade.toValue = Float(1)
        fade.duration = duration
        fade.timingFunction = MotionPolicy.uiEaseOut

        stageLayer.add(move, forKey: "mirrorEnterTransform")
        stageLayer.add(fade, forKey: "mirrorEnterOpacity")
    }

    func animateExit(
        to edge: SnapEdge,
        duration: TimeInterval,
        completion: @escaping @Sendable () -> Void
    ) {
        guard let stageLayer = stageView.layer else {
            completion()
            return
        }
        let startTransform = stageLayer.presentation()?.transform ?? stageLayer.transform
        let startOpacity = stageLayer.presentation()?.opacity ?? stageLayer.opacity
        let offX: CGFloat = edge == .left ? -8 : 8
        let anchorX: CGFloat = edge == .left ? 0 : bounds.width
        let anchorY = bounds.midY
        var end = CATransform3DIdentity
        end = CATransform3DTranslate(end, anchorX + offX, anchorY, 0)
        end = CATransform3DScale(end, 0.96, 0.96, 1)
        end = CATransform3DTranslate(end, -anchorX, -anchorY, 0)

        stageLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stageLayer.transform = end
        stageLayer.opacity = 0
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setCompletionBlock { completion() }
        let move = CABasicAnimation(keyPath: "transform")
        move.fromValue = startTransform
        move.toValue = end
        move.duration = duration
        move.timingFunction = MotionPolicy.uiEaseOut

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = startOpacity
        fade.toValue = Float(0)
        fade.duration = duration
        fade.timingFunction = MotionPolicy.uiEaseOut

        stageLayer.add(move, forKey: "mirrorExitTransform")
        stageLayer.add(fade, forKey: "mirrorExitOpacity")
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        if stageView.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            stageView.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            stageView.frame = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentLayer.frame = stageView.bounds
            outerShadowRim.frame = stageView.bounds
            innerSpecularRim.frame = stageView.bounds.insetBy(dx: 0.5, dy: 0.5)
            CATransaction.commit()
        }
        updateHUDLayout()
    }

    private func updateHUDLayout() {
        let hudHeight: CGFloat = 36
        hudContainer.frame = CGRect(
            x: 0,
            y: max(0, bounds.height - hudHeight),
            width: bounds.width,
            height: min(hudHeight, bounds.height)
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrimLayer.frame = hudContainer.bounds
        CATransaction.commit()

        let centerY = hudContainer.bounds.height - 16
        let hasIcon = appIconView.image != nil
        appIconView.frame = CGRect(x: 8, y: centerY - 7, width: 14, height: 14)
        let dotX: CGFloat = hasIcon ? 26 : 10
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        liveDot.frame = CGRect(x: dotX, y: centerY - 3, width: 6, height: 6)
        CATransaction.commit()

        let buttonSize: CGFloat = 28
        let closeX = max(0, hudContainer.bounds.width - buttonSize - 4)
        closeButton.frame = CGRect(x: closeX, y: centerY - buttonSize / 2, width: buttonSize, height: buttonSize)
        expandButton.isHidden = !canExpand
        expandButton.frame = CGRect(
            x: max(0, closeX - buttonSize - 2),
            y: centerY - buttonSize / 2,
            width: buttonSize,
            height: buttonSize
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent = AppConfig.shared.indicatorFixedColor
            ?? tint?.color(dark: true)
            ?? .controlAccentColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.backgroundColor = dark
            ? NSColor.black.withAlphaComponent(0.28).cgColor
            : NSColor.white.withAlphaComponent(0.14).cgColor
        innerSpecularRim.borderColor = (dark
            ? NSColor.white.withAlphaComponent(0.18)
            : NSColor.white.withAlphaComponent(0.60)).cgColor
        outerShadowRim.borderColor = (dark
            ? NSColor.black.withAlphaComponent(0.45)
            : NSColor.black.withAlphaComponent(0.22)).cgColor
        liveDot.backgroundColor = accent.cgColor
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        guard isPersistent else { return }
        setHUDVisible(true)
    }

    override func mouseExited(with event: NSEvent) {
        guard isPersistent else { return }
        setHUDVisible(false)
    }

    override func mouseDown(with event: NSEvent) {
        if isPersistent, event.clickCount == 2, canExpand {
            onExpand?()
            return
        }
        super.mouseDown(with: event)
    }

    private func setHUDVisible(_ visible: Bool) {
        guard hovering != visible else { return }
        hovering = visible
        if visible { hudContainer.isHidden = false }
        let targetAlpha: CGFloat = visible ? 1 : 0
        guard !MotionPolicy.reduceMotion else {
            hudContainer.alphaValue = targetAlpha
            hudContainer.isHidden = !visible
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = visible ? 0.14 : 0.11
            context.timingFunction = MotionPolicy.uiEaseOut
            hudContainer.animator().alphaValue = targetAlpha
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.hovering else { return }
                self.hudContainer.isHidden = true
            }
        })
    }
}

/// 画中画 HUD 圆形毛玻璃图标按钮:28×28pt 命中区,带 0.96 按下回弹。
private final class MirrorHUDButton: NSView {
    var onClick: (() -> Void)?

    /// 防止 `panel.isMovableByWindowBackground = true` 吞掉按钮点击
    override var mouseDownCanMoveWindow: Bool { false }

    private let circle = CALayer()
    private let glyph = CALayer()
    private let symbolName: String
    private var hovering = false
    private var trackingPress = false
    private var pressed = false

    init(symbol: String, accessibilityTitle: String) {
        self.symbolName = symbol
        super.init(frame: .zero)
        wantsLayer = true

        circle.cornerCurve = .continuous
        circle.borderWidth = 0.5
        circle.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        layer?.addSublayer(circle)

        glyph.contentsGravity = .resizeAspect
        circle.addSublayer(glyph)

        toolTip = accessibilityTitle
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityTitle)
        applyVisualState(animated: false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func layout() {
        super.layout()
        let visualSize: CGFloat = 20
        let circleRect = CGRect(
            x: (bounds.width - visualSize) / 2,
            y: (bounds.height - visualSize) / 2,
            width: visualSize,
            height: visualSize
        )
        let iconSize: CGFloat = 10
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        circle.frame = circleRect
        circle.cornerRadius = visualSize / 2
        glyph.frame = CGRect(
            x: (visualSize - iconSize) / 2,
            y: (visualSize - iconSize) / 2,
            width: iconSize,
            height: iconSize
        )
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        glyph.contentsScale = window?.backingScaleFactor ?? 2
    }

    private func applyVisualState(animated: Bool) {
        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .bold)
            .applying(.init(paletteColors: [NSColor.white.withAlphaComponent(0.95)]))
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(config)
        let reduceTransparency = MotionPolicy.reduceTransparency
        let bgAlpha: CGFloat
        if reduceTransparency {
            bgAlpha = pressed ? 0.94 : (hovering ? 0.88 : 0.80)
        } else {
            bgAlpha = pressed ? 0.62 : (hovering ? 0.52 : 0.36)
        }
        let borderAlpha: CGFloat = reduceTransparency ? 0.42 : 0.24
        let scale: CGFloat = (pressed && !MotionPolicy.reduceMotion) ? 0.96 : 1.0
        let duration: TimeInterval = (animated && !MotionPolicy.reduceMotion) ? 0.11 : 0

        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(MotionPolicy.uiEaseOut)
        CATransaction.setDisableActions(duration == 0)
        circle.backgroundColor = NSColor.black.withAlphaComponent(bgAlpha).cgColor
        circle.borderColor = NSColor.white.withAlphaComponent(borderAlpha).cgColor
        circle.transform = CATransform3DMakeScale(scale, scale, 1)
        glyph.contents = image
        glyph.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        if trackingPress { pressed = true }
        applyVisualState(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        pressed = false
        applyVisualState(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        trackingPress = true
        pressed = true
        applyVisualState(animated: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard trackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        guard pressed != inside else { return }
        pressed = inside
        applyVisualState(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let shouldFire = trackingPress && inside
        trackingPress = false
        pressed = false
        applyVisualState(animated: true)
        if shouldFire {
            onClick?()
        }
    }
}

/// IOSurface 是线程安全的 CF 类型但未标注 Sendable;经此盒子跨隔离域传递(同 AXElementBox 手法)
struct SurfaceBox: @unchecked Sendable {
    let surface: IOSurface
}

@MainActor
private final class MirrorStopWaiter {
    private let continuation: CheckedContinuation<Void, Never>
    private var resolved = false

    init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resolve() -> Bool {
        guard !resolved else { return false }
        resolved = true
        continuation.resume()
        return true
    }
}

@MainActor
private final class MirrorStopResultWaiter {
    private let continuation: CheckedContinuation<Bool, Never>
    private var resolved = false

    init(continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
    }

    func resolve(_ result: Bool) -> Bool {
        guard !resolved else { return false }
        resolved = true
        continuation.resume(returning: result)
        return true
    }
}
