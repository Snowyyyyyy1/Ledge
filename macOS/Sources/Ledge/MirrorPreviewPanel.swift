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
// 真窗口始终收着,不占屏幕位置。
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
    private static let cornerRadius: CGFloat = 10
    private static let frameInterval = CMTime(value: 1, timescale: 10)
    private static let firstFrameTimeout: Duration = .milliseconds(500)
    private static let captureStallTimeout: TimeInterval = 1.0
    private static let captureWatchdogInterval: Duration = .milliseconds(200)
    private static let stopTimeout: Duration = .milliseconds(250)

    private let panel: NSPanel
    private let contentLayer = CALayer()
    private var stream: SCStream?
    private var output: SurfaceFrameSink?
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
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // 预览是"看"的,不该抢鼠标——否则鼠标一移上去就把指示条的 tracking 打断了
        panel.ignoresMouseEvents = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let host = NSView()
        host.wantsLayer = true
        host.layer?.cornerCurve = .continuous
        host.layer?.cornerRadius = Self.cornerRadius
        host.layer?.masksToBounds = true
        host.layer?.borderWidth = 0.5
        host.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        contentLayer.contentsGravity = .resizeAspect
        contentLayer.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        host.layer?.addSublayer(contentLayer)
        panel.contentView = host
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
        appKitScreenFrame: CGRect? = nil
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
            generation: reservation
        )
    }

    private func start(
        windowID: CGWindowID, windowSize: CGSize, anchorAX: CGRect,
        edge: SnapEdge,
        screenAXFrame: CGRect?,
        appKitScreenFrame: CGRect?,
        persistent: Bool,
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

        guard let started = await Self.startStream(windowID: windowID, size: size) else {
            return .failed
        }
        // 启流是异步的,回来时用户可能早已移开、展开真窗口或开始另一轮固定。
        guard generation == gen else {
            await discard(started, generation: gen)
            return .superseded
        }

        firstFrameGeneration = gen
        hasDisplayableFrame = false
        started.sink.setHandler(
            onFrame: { [weak self] box in
                guard let self, self.generation == gen else { return }
                self.hasDisplayableFrame = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.contentLayer.contents = box.surface
                CATransaction.commit()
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
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        // 显式 grouping:async 上下文里 runAnimationGroup 会解析到 async 重载
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0.14
        panel.animator().alphaValue = 1
        NSAnimationContext.endGrouping()
        return .started
    }

    /// 在启动任务创建前清空上一轮的画面和流,让随后立即发生的 `hide()` 能通过
    /// generation 把这一轮标记为过期,而不是等到异步任务真正开始后才发现。
    private func prepareForShow() {
        stopStream()
        panel.orderOut(nil)
        panel.alphaValue = 0
        contentLayer.contents = nil
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
    }

    /// 切到常驻:面板留在屏上、接受拖动。只由 `start(...persistent: true)` 在启流成功后调用。
    private func makePersistent() {
        persistenceMode = .persistent
        panel.ignoresMouseEvents = false
        panel.level = .floating          // 常驻的东西不该压在屏保层
        panel.hasShadow = true
    }

    /// 旧的瞬态调用方结束时使用:常驻模式下什么都不做
    func hideIfTransient() {
        guard persistenceMode == .transient else { return }
        hide()
    }

    func hide() {
        persistenceMode = .transient
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        generation += 1
        panel.orderOut(nil)
        panel.alphaValue = 0
        contentLayer.contents = nil
        stopStream()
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
            Task { @MainActor in
                await task.value
                _ = waiter.resolve()
            }
            Task { @MainActor in
                do { try await Task.sleep(for: Self.stopTimeout) } catch { return }
                if waiter.resolve() {
                    AppLog.warning("[Mirror] 停止屏幕捕获超过 250ms,后台继续清理")
                }
            }
        }
    }

    private func waitForPreviousStops() async -> Bool {
        let tasks = Array(stoppingStreams.values)
        guard !tasks.isEmpty else { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let waiter = MirrorStopResultWaiter(continuation: continuation)
            Task { @MainActor in
                for task in tasks { await task.value }
                _ = waiter.resolve(true)
            }
            Task { @MainActor in
                do { try await Task.sleep(for: Self.stopTimeout) } catch { return }
                if waiter.resolve(false) {
                    AppLog.warning("[Mirror] 等待上一条屏幕捕获停止超过 250ms")
                }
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
        contentLayer.frame = CGRect(origin: .zero, size: size)
        return true
    }

    // MARK: - SCStream

    private struct Started {
        let stream: SCStream
        let sink: SurfaceFrameSink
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
                sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "ledge.mirror")
            )
            return Started(stream: stream, sink: sink)
        } catch {
            AppLog.warning("⚠️ [Mirror] 启流失败(多半是缺少屏幕录制权限): \(error.localizedDescription)")
            return nil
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
