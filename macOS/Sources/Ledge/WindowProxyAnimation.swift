import AppKit
// @preconcurrency keeps this source buildable with the macOS 15 SDK, where
// ScreenCaptureKit's shareable-content types are not fully Sendable annotated.
@preconcurrency import ScreenCaptureKit
import CoreMedia
import CoreImage

enum WindowProxyAnimationPrepareResult {
    case ready(WindowProxyAnimationLease)
    case unavailable
    case failed
    case superseded
}

enum WindowProxyAnimationResult: Equatable {
    case finished
    case cancelled
    case superseded
}

struct WindowProxyAnimationLease: Equatable {
    let generation: UInt64
    let id: UInt64
    let sourceFrame: CGRect
    let targetFrame: CGRect
}

/// Owns the short-lived panel and SCStream used during one window handoff.
///
/// This type deliberately knows nothing about WindowSession placement or AX
/// state. It only reports whether it has a real frame to show and whether its
/// own visual pass completed. WindowSession remains the owner of the handoff
/// protocol and the recovery decision.
@MainActor
final class WindowProxyAnimation {
    private static let captureFrameInterval = CMTime(value: 1, timescale: 60)
    private static let prepareTimeout: Duration = .milliseconds(800)
    private static let firstFrameTimeout: Duration = .milliseconds(500)
    private static let stopTimeout: Duration = .milliseconds(250)
    private static let fadeDuration: TimeInterval = 0.06
    private static let shadowPadding: CGFloat = 36
    private static let presentationStallTimeout: TimeInterval = 0.20
    private static let presentationUpdateBudget: TimeInterval = 0.04

    #if DEBUG
    private let contentMode = WindowProxyContentMode(
        environment: ProcessInfo.processInfo.environment, diagnosticsEnabled: true
    )
    private let tracing = ProcessInfo.processInfo.environment["LEDGE_PROXY_TRACE"] == "1"
    #else
    private let contentMode = WindowProxyContentMode.live
    private let tracing = false
    #endif
    private lazy var snapshotContext = CIContext(options: [.cacheIntermediates: false])
    private let captureQueue = DispatchQueue(label: "ledge.proxy.capture")
    private var captureWindowID: CGWindowID?

    private let panel: NSPanel
    private let contentLayer = CALayer()
    private let frameClock = DisplayFrameClock()

    private var stream: SCStream?
    private var output: SurfaceFrameSink?
    private var generation: UInt64 = 0
    private var nextLeaseID: UInt64 = 0
    private var activeLease: WindowProxyAnimationLease?
    private var firstFrameWaiter: (
        generation: UInt64,
        continuation: CheckedContinuation<Bool, Never>
    )?
    private var firstFrameGeneration: UInt64?
    private var hasDisplayableFrame = false
    private var fixedPanelAppKitFrame: CGRect?
    private var cachedShadowSize: CGSize = .zero
    private var fadeWaiter: (
        generation: UInt64,
        gate: FadeCompletionGate
    )?
    private var prepareWaiter: (
        generation: UInt64,
        continuation: CheckedContinuation<WindowProxyAnimationPrepareResult, Never>
    )?
    private var prepareCaptureTask: Task<Void, Never>?
    private var prepareTimeoutTask: Task<Void, Never>?
    private var prepareTaskGeneration: UInt64?
    private var stoppingStreams: [ObjectIdentifier: Task<Void, Never>] = [:]

    init() {
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .screenSaver
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let host = NSView()
        host.wantsLayer = true
        host.layer?.masksToBounds = true
        contentLayer.contentsGravity = .resize
        // desktopIndependentWindow captures rounded corners without window drop shadow (SPEC §5);
        // supply a matched GPU shadowPath on the moving layer to avoid a handoff shadow pop.
        contentLayer.shadowColor = NSColor.black.cgColor
        contentLayer.shadowOpacity = 0.24
        contentLayer.shadowRadius = 16
        contentLayer.shadowOffset = CGSize(width: 0, height: -6)
        host.layer?.addSublayer(contentLayer)
        panel.contentView = host
    }

    /// Captures and presents the source frame. Success means the panel is
    /// already frontmost with a real IOSurface frame, so the caller may move
    /// the real window underneath it.
    func prepare(
        windowID: CGWindowID,
        sourceFrame: CGRect,
        targetFrame: CGRect,
        screenAXFrame: CGRect,
        appKitScreenFrame: CGRect,
        screen: NSScreen?
    ) async -> WindowProxyAnimationPrepareResult {
        cancelAll()
        generation &+= 1
        let proxyGeneration = generation

        guard await waitForPreviousStops() else {
            AppLog.warning("[Proxy] 上一条屏幕捕获未及时停止,本次回退经典 AX")
            return .failed
        }
        guard generation == proxyGeneration else { return .superseded }

        guard sourceFrame.width > 0, sourceFrame.height > 0,
              targetFrame.width > 0, targetFrame.height > 0,
              let screen,
              MirrorPreviewPanel.isScreenCaptureAuthorized else {
            return MirrorPreviewPanel.isScreenCaptureAuthorized ? .failed : .unavailable
        }

        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<WindowProxyAnimationPrepareResult, Never>) in
            prepareWaiter = (proxyGeneration, continuation)
            prepareTaskGeneration = proxyGeneration
            prepareCaptureTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let result = await self.prepareCapture(
                    windowID: windowID,
                    sourceFrame: sourceFrame,
                    targetFrame: targetFrame,
                    screenAXFrame: screenAXFrame,
                    appKitScreenFrame: appKitScreenFrame,
                    screen: screen,
                    generation: proxyGeneration
                )
                self.resolvePrepare(result, generation: proxyGeneration)
            }
            prepareTimeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: Self.prepareTimeout) } catch { return }
                self?.expirePrepare(generation: proxyGeneration)
            }
        }
        clearPrepareTasks(generation: proxyGeneration)
        return result
    }

    private func prepareCapture(
        windowID: CGWindowID,
        sourceFrame: CGRect,
        targetFrame: CGRect,
        screenAXFrame: CGRect,
        appKitScreenFrame: CGRect,
        screen: NSScreen,
        generation proxyGeneration: UInt64
    ) async -> WindowProxyAnimationPrepareResult {
        guard generation == proxyGeneration else { return .superseded }

        captureWindowID = windowID
        traceHandoff("capture_begin")
        let sourceSize = sourceFrame.size
        let captureScale = max(screen.backingScaleFactor, 1)
        guard let started = await makeStream(
            windowID: windowID,
            size: sourceSize,
            scale: captureScale
        ) else {
            return .failed
        }
        guard generation == proxyGeneration else {
            detachAndStop(started)
            return .superseded
        }

        let lease = WindowProxyAnimationLease(
            generation: proxyGeneration,
            id: nextLeaseID &+ 1,
            sourceFrame: sourceFrame,
            targetFrame: targetFrame
        )
        nextLeaseID = lease.id

        firstFrameGeneration = proxyGeneration
        hasDisplayableFrame = false
        guard layout(
            sourceFrame: sourceFrame,
            targetFrame: targetFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        ) else {
            detachAndStop(started)
            return .failed
        }
        contentLayer.contentsScale = captureScale
        contentLayer.contents = nil
        panel.alphaValue = 0
        panel.orderOut(nil)

        started.sink.setHandler(
            onFrame: { [weak self] surface in
                self?.receive(surface, generation: proxyGeneration)
            },
            onStop: { [weak self] message in
                self?.handleStreamStop(message, generation: proxyGeneration)
            }
        )
        stream = started.stream
        output = started.sink

        do {
            try await started.stream.startCapture()
        } catch {
            detachAndStop(started)
            AppLog.warning("[Proxy] 启动屏幕捕获失败: \(error.localizedDescription)")
            return .failed
        }

        guard generation == proxyGeneration else {
            detachAndStop(started)
            return .superseded
        }
        guard await waitForFirstFrame(generation: proxyGeneration) else {
            detachAndStop(started)
            AppLog.warning("[Proxy] 首帧未在 500ms 内到达")
            return .failed
        }
        guard generation == proxyGeneration else {
            detachAndStop(started)
            return .superseded
        }

        activeLease = lease
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        // This is a submission marker, not proof that the compositor has
        // displayed the cover. Pixel recording must validate that boundary.
        traceHandoff("cover_ordered", lease: lease)
        return .ready(lease)
    }

    /// Moves the captured content inside one fixed proxy panel. The panel
    /// remains visible with the content at the target frame when this returns,
    /// allowing the caller to finish the real-window handoff before removing
    /// the cover.
    func animate(
        _ lease: WindowProxyAnimationLease,
        style: WindowAnimationStyle,
        direction: WindowAnimationDirection = .expand,
        duration: TimeInterval,
        screen: NSScreen,
        screenAXFrame: CGRect,
        appKitScreenFrame: CGRect,
        isCurrent: @escaping () -> Bool
    ) async -> WindowProxyAnimationResult {
        guard activeLease == lease, generation == lease.generation else { return .superseded }
        traceHandoff("motion_begin", lease: lease)
        guard duration > 0 else {
            guard isCurrent() else { return .superseded }
            setContentLayerFrame(
                lease.targetFrame,
                screenAXFrame: screenAXFrame,
                appKitScreenFrame: appKitScreenFrame
            )
            return .finished
        }

        let clockEpoch = frameClock.start(on: screen)
        defer { frameClock.stop(epoch: clockEpoch) }

        let startedAt = CACurrentMediaTime()
        var lastPresentedAt = startedAt
        while generation == lease.generation,
              activeLease == lease,
              isCurrent() {
            guard let timestamp = await frameClock.nextFrame() else {
                return generation == lease.generation ? .cancelled : .superseded
            }
            // The frame clock suspension is an await point. A newer session
            // generation or a canceled lease may arrive while waiting, so do
            // not present one stale frame before the loop condition runs again.
            guard !Task.isCancelled,
                  generation == lease.generation,
                  activeLease == lease,
                  isCurrent() else {
                return generation == lease.generation ? .cancelled : .superseded
            }
            let presentationStartedAt = CACurrentMediaTime()
            let presentationGap = presentationStartedAt - lastPresentedAt
            guard presentationGap < Self.presentationStallTimeout else {
                AppLog.warning("[Proxy] 主线程呈现间隔超过 \(Int(Self.presentationStallTimeout * 1000))ms,安全结束代理动画")
                return .cancelled
            }
            if let captureActivityAt = output?.captureActivityTimestamp(),
               WindowProxyFrameHealth.isStalled(
                   lastFrameAt: captureActivityAt,
                   now: CACurrentMediaTime()
               ) {
                AppLog.warning("[Proxy] 屏幕捕获首帧后持续无活动,提前结束代理动画")
                return .cancelled
            }
            let progress = min(max((timestamp - startedAt) / duration, 0), 1)
            let eased = style.progress(at: progress, direction: direction)
            let frame = interpolate(lease.sourceFrame, lease.targetFrame, progress: eased)
            setContentLayerFrame(
                frame,
                screenAXFrame: screenAXFrame,
                appKitScreenFrame: appKitScreenFrame
            )
            let presentationDuration = CACurrentMediaTime() - presentationStartedAt
            lastPresentedAt = CACurrentMediaTime()
            guard presentationDuration < Self.presentationUpdateBudget else {
                AppLog.warning("[Proxy] 单帧呈现更新耗时超过 \(Int(Self.presentationUpdateBudget * 1000))ms,安全结束代理动画")
                return .cancelled
            }
            if progress >= 1 {
                traceHandoff("motion_end", lease: lease)
                return .finished
            }
        }

        return generation == lease.generation ? .cancelled : .superseded
    }

    /// Removes the cover after the caller has made the real window visible.
    func finish(_ lease: WindowProxyAnimationLease, fadeOut: Bool) async {
        guard activeLease == lease else { return }
        traceHandoff("cover_finish_begin", lease: lease)
        guard fadeOut, !MotionPolicy.reduceMotion else {
            await clearCurrentLease(waitForStop: true)
            return
        }

        let currentGeneration = generation
        let fallbackMS = Int((Self.fadeDuration * 1000).rounded()) + 50
        await withTaskCancellationHandler {
            var timeoutTask: Task<Void, Never>?
            defer { timeoutTask?.cancel() }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let gate = FadeCompletionGate(continuation: continuation)
                self.fadeWaiter = (currentGeneration, gate)
                timeoutTask = Task { @MainActor in
                    do { try await Task.sleep(for: .milliseconds(fallbackMS)) } catch { return }
                    gate.resolve()
                }
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = Self.fadeDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 0
                }, completionHandler: {
                    gate.resolve()
                })
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.fadeWaiter?.generation == currentGeneration {
                    self?.fadeWaiter?.gate.resolve()
                }
            }
        }
        if fadeWaiter?.generation == currentGeneration {
            fadeWaiter = nil
        }
        guard generation == currentGeneration, activeLease == lease else { return }
        await clearCurrentLease(waitForStop: true)
    }

    /// Cancels only the matching lease. A late completion from an old session
    /// must not hide a newer proxy pass.
    func cancel(_ lease: WindowProxyAnimationLease) {
        guard activeLease == lease else { return }
        cancelAll()
    }

    /// Invalidates any in-flight proxy pass. Called when WindowSession hands
    /// ownership to collapse, rehome, teardown, or a newer transaction.
    func cancelAll() {
        cancelPrepareTasks()
        resolvePrepare(.superseded, generation: nil)
        traceHandoff("cancel", lease: activeLease)
        generation &+= 1
        resetVisualState()
    }

    private func expirePrepare(generation prepareGeneration: UInt64) {
        guard generation == prepareGeneration,
              resolvePrepare(.failed, generation: prepareGeneration) else { return }
        cancelPrepareTasks(generation: prepareGeneration)
        generation &+= 1
        resetVisualState()
        AppLog.warning("[Proxy] 代理准备超过 800ms,回退经典 AX")
    }

    private func cancelPrepareTasks() {
        prepareCaptureTask?.cancel()
        prepareTimeoutTask?.cancel()
        prepareCaptureTask = nil
        prepareTimeoutTask = nil
        prepareTaskGeneration = nil
    }

    private func cancelPrepareTasks(generation taskGeneration: UInt64) {
        guard prepareTaskGeneration == taskGeneration else { return }
        cancelPrepareTasks()
    }

    private func clearPrepareTasks(generation taskGeneration: UInt64) {
        guard prepareTaskGeneration == taskGeneration else { return }
        prepareTimeoutTask?.cancel()
        prepareCaptureTask = nil
        prepareTimeoutTask = nil
        prepareTaskGeneration = nil
    }

    /// Wait briefly for old streams to stop. A timeout is a proxy failure, not
    /// permission to overlap capture sessions: the caller can fall back to
    /// classic AX while the old stream finishes cleaning up in the background.
    private func waitForPreviousStops() async -> Bool {
        let tasks = Array(stoppingStreams.values)
        guard !tasks.isEmpty else { return true }
        var timeoutTask: Task<Void, Never>?
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let waiter = StopResultWaiter(continuation: continuation)
            timeoutTask = Task { @MainActor in
                do { try await Task.sleep(for: Self.stopTimeout) } catch { return }
                if waiter.resolve(false) {
                    AppLog.warning("[Proxy] 等待上一条屏幕捕获停止超过 250ms,放弃代理并回退经典 AX")
                }
            }
            Task { @MainActor in
                for task in tasks { await task.value }
                _ = waiter.resolve(true)
            }
        }
        timeoutTask?.cancel()
        return result
    }

    private func resetVisualState() {
        resolveFirstFrame(false, generation: nil)
        fadeWaiter?.gate.resolve()
        fadeWaiter = nil
        firstFrameGeneration = nil
        hasDisplayableFrame = false
        frameClock.stop()
        activeLease = nil
        panel.orderOut(nil)
        panel.alphaValue = 0
        contentLayer.contents = nil
        fixedPanelAppKitFrame = nil
        cachedShadowSize = .zero
        stopCurrentStream()
    }

    private func makeStream(windowID: CGWindowID, size: CGSize, scale: CGFloat) async -> Started? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false
            )
            guard !Task.isCancelled else { return nil }
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }

            let configuration = SCStreamConfiguration()
            configuration.width = max(1, Int((size.width * scale).rounded()))
            configuration.height = max(1, Int((size.height * scale).rounded()))
            configuration.minimumFrameInterval = Self.captureFrameInterval
            configuration.queueDepth = 2
            configuration.showsCursor = false
            configuration.scalesToFit = true

            let sink = SurfaceFrameSink()
            let stream = SCStream(
                filter: SCContentFilter(desktopIndependentWindow: window),
                configuration: configuration,
                delegate: sink
            )
            try stream.addStreamOutput(
                sink,
                type: .screen,
                sampleHandlerQueue: captureQueue
            )
            return Started(stream: stream, sink: sink)
        } catch {
            AppLog.warning("[Proxy] 查找可捕获窗口失败: \(error.localizedDescription)")
            return nil
        }
    }

    private struct Started {
        let stream: SCStream
        let sink: SurfaceFrameSink
    }

    private func receive(_ surface: SurfaceBox, generation frameGeneration: UInt64) {
        guard generation == frameGeneration,
              firstFrameGeneration == frameGeneration,
              contentMode.shouldUpdate(hasDisplayableFrame: hasDisplayableFrame) else { return }
        let contents: Any
        if contentMode == .frozen {
            // Retaining an IOSurface alone is not a snapshot: the capture pool
            // can reuse its storage. Render an independent CGImage instead.
            let image = CIImage(ioSurface: surface.surface)
            guard let snapshot = snapshotContext.createCGImage(image, from: image.extent) else {
                traceHandoff("snapshot_failed")
                return  // Keep waiting within the existing first-frame deadline.
            }
            contents = snapshot
        } else {
            contents = surface.surface
        }
        let isFirstFrame = !hasDisplayableFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contents = contents
        CATransaction.commit()
        hasDisplayableFrame = true
        if isFirstFrame { traceHandoff("first_texture_assigned") }
        resolveFirstFrame(true, generation: frameGeneration)
    }

    /// Debug-only, sparse stage markers. No per-frame logging or additional
    /// AX queries: tracing must not be mistaken for pixel presentation evidence.
    func traceHandoff(_ phase: String, lease: WindowProxyAnimationLease? = nil) {
        guard tracing else { return }
        if let lease, activeLease != lease { return }
        var event: [String: Any] = [
            "schema_version": 1,
            "event": phase,
            "monotonic_seconds": CACurrentMediaTime(),
            "generation": generation,
            "content_mode": contentMode.rawValue,
            "evidence": "stage_marker_not_pixel_presentation"
        ]
        if let captureWindowID { event["window_id"] = captureWindowID }
        if let lease = lease ?? activeLease { event["lease_id"] = lease.id }
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return }
        AppLog.info("[ProxyTrace] \(text)")
    }

    private func handleStreamStop(_ message: String, generation streamGeneration: UInt64) {
        guard generation == streamGeneration,
              firstFrameGeneration == streamGeneration || activeLease?.generation == streamGeneration
        else { return }
        AppLog.warning("[Proxy] 屏幕捕获提前停止: \(message)")
        _ = resolvePrepare(.failed, generation: streamGeneration)
        cancelPrepareTasks(generation: streamGeneration)
        generation &+= 1
        resetVisualState()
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
            guard self.generation == frameGeneration else {
                continuation.resume(returning: false)
                return
            }
            guard self.firstFrameGeneration == frameGeneration else {
                continuation.resume(returning: false)
                return
            }
            if self.hasDisplayableFrame {
                continuation.resume(returning: true)
                return
            }
            self.firstFrameWaiter = (frameGeneration, continuation)
        }
        timeout.cancel()
        return result
    }

    private func resolveFirstFrame(_ result: Bool, generation frameGeneration: UInt64?) {
        guard let waiter = firstFrameWaiter else { return }
        if let frameGeneration, waiter.generation != frameGeneration { return }
        firstFrameWaiter = nil
        waiter.continuation.resume(returning: result)
    }

    @discardableResult
    private func resolvePrepare(
        _ result: WindowProxyAnimationPrepareResult,
        generation prepareGeneration: UInt64?
    ) -> Bool {
        guard let waiter = prepareWaiter else { return false }
        if let prepareGeneration, waiter.generation != prepareGeneration { return false }
        prepareWaiter = nil
        waiter.continuation.resume(returning: result)
        return true
    }

    @discardableResult
    private func layout(
        sourceFrame: CGRect,
        targetFrame: CGRect,
        screenAXFrame: CGRect,
        appKitScreenFrame: CGRect
    ) -> Bool {
        let sourceAppKitFrame = SnapGeometry.appKitFrame(
            forAXRect: sourceFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let targetAppKitFrame = SnapGeometry.appKitFrame(
            forAXRect: targetFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        let unionFrame = sourceAppKitFrame.union(targetAppKitFrame)
        guard unionFrame.width > 0, unionFrame.height > 0 else { return false }
        let fixedFrame = unionFrame.insetBy(dx: -Self.shadowPadding, dy: -Self.shadowPadding)
        panel.setFrame(fixedFrame, display: true)
        fixedPanelAppKitFrame = panel.frame
        cachedShadowSize = .zero
        setContentLayerFrame(sourceAppKitFrame: sourceAppKitFrame)
        return true
    }

    private func setContentLayerFrame(
        _ frame: CGRect,
        screenAXFrame: CGRect,
        appKitScreenFrame: CGRect
    ) {
        let appKitFrame = SnapGeometry.appKitFrame(
            forAXRect: frame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame
        )
        setContentLayerFrame(sourceAppKitFrame: appKitFrame)
    }

    private func setContentLayerFrame(sourceAppKitFrame: CGRect) {
        guard let fixedPanelAppKitFrame else { return }
        let localRect = CGRect(
            x: sourceAppKitFrame.minX - fixedPanelAppKitFrame.minX,
            y: sourceAppKitFrame.minY - fixedPanelAppKitFrame.minY,
            width: sourceAppKitFrame.width,
            height: sourceAppKitFrame.height
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = localRect
        if cachedShadowSize != localRect.size {
            cachedShadowSize = localRect.size
            let preferredRadius: CGFloat
            if #available(macOS 26, *) {
                preferredRadius = 16
            } else {
                preferredRadius = 10
            }
            let cornerRadius = min(preferredRadius, min(localRect.width, localRect.height) / 2)
            contentLayer.shadowPath = CGPath(
                roundedRect: CGRect(origin: .zero, size: localRect.size),
                cornerWidth: cornerRadius,
                cornerHeight: cornerRadius,
                transform: nil
            )
        }
        CATransaction.commit()
    }

    private func interpolate(_ source: CGRect, _ target: CGRect, progress: Double) -> CGRect {
        let p = CGFloat(progress)
        return CGRect(
            x: source.minX + (target.minX - source.minX) * p,
            y: source.minY + (target.minY - source.minY) * p,
            width: source.width + (target.width - source.width) * p,
            height: source.height + (target.height - source.height) * p
        )
    }

    private func clearCurrentLease(waitForStop: Bool) async {
        traceHandoff("cover_remove")
        activeLease = nil
        panel.orderOut(nil)
        panel.alphaValue = 0
        contentLayer.contents = nil
        fixedPanelAppKitFrame = nil
        firstFrameGeneration = nil
        hasDisplayableFrame = false
        if waitForStop {
            await stopCurrentStreamAndWait()
        } else {
            stopCurrentStream()
        }
    }

    private func detachAndStop(_ started: Started) {
        if stream === started.stream {
            stream = nil
            output = nil
        }
        beginStop(started.stream, sink: started.sink)
    }

    @discardableResult
    private func beginStop(_ stream: SCStream, sink: SurfaceFrameSink? = nil) -> Task<Void, Never> {
        sink?.disconnect()
        let key = ObjectIdentifier(stream)
        if let existing = stoppingStreams[key] { return existing }
        let task = Task { @MainActor [weak self] in
            do {
                try await stream.stopCapture()
            } catch {
                AppLog.warning("[Proxy] 停止屏幕捕获失败: \(error.localizedDescription)")
            }
            self?.stoppingStreams.removeValue(forKey: key)
        }
        stoppingStreams[key] = task
        return task
    }

    private func stopCurrentStream() {
        guard let current = stream else {
            output = nil
            return
        }
        stream = nil
        let currentOutput = output
        output = nil
        beginStop(current, sink: currentOutput)
    }

    private func stopCurrentStreamAndWait() async {
        guard let current = stream else {
            output = nil
            return
        }
        stream = nil
        let currentOutput = output
        output = nil
        let stopTask = beginStop(current, sink: currentOutput)
        var timeoutTask: Task<Void, Never>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = StopWaiter(continuation: continuation)
            timeoutTask = Task { @MainActor in
                do { try await Task.sleep(for: Self.stopTimeout) } catch { return }
                if waiter.resolve() {
                    AppLog.warning("[Proxy] 停止屏幕捕获超过 250ms,后台继续清理")
                }
            }
            Task { @MainActor in
                await stopTask.value
                _ = waiter.resolve()
            }
        }
        timeoutTask?.cancel()
    }
}

private final class FadeCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(continuation: CheckedContinuation<Void, Never>) {
        self.continuation = continuation
    }

    func resolve() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}

@MainActor
private final class StopWaiter {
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
private final class StopResultWaiter {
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
