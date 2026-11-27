import AppKit
import ApplicationServices

// 拖拽吸附的采集与判定(SPEC §4)。
//
// 职责边界:这一层只回答"用户拖了哪个窗口、松手时落在哪儿",不碰 session。
// 落点的**含义**(新建吸附 / 换边 / 解除)由 coordinator 决定——它才知道这个窗口
// 是不是已经在管。两件事混在一起是 fork 那个 3879 行 WindowSession 的成因之一。
//
// HARDENING §1/§2:拖拽状态由 DragTracker(纯 reducer)裁决,每轮唯一 generation;
// 所有探测在 await 前后校验 generation,过期结果丢弃。

@MainActor
final class SnapDragController {
    /// 松手裁决:身份与几何都已确证,edge 为 nil 表示没落在吸附区
    struct Drop {
        let pid: pid_t
        let bundleID: String
        let windowID: CGWindowID
        let window: AXElementBox
        let frame: CGRect
        let screen: ScreenBox
        let edge: SnapEdge?
    }

    /// 一次探测的完整快照:只有 generation/pid/windowID 全匹配且足够新才可作为松手降级依据
    private struct Snapshot {
        let generation: UInt64
        let pid: pid_t
        let bundleID: String
        let windowID: CGWindowID
        let window: AXElementBox
        let frame: CGRect
        let screen: ScreenBox
        let edge: SnapEdge
        let sampledAt: Date
    }

    /// 快照可作为降级依据的最大年龄
    private static let snapshotStaleCutoff: TimeInterval = 0.4
    /// 帧探测周期:快速甩拖必须在松手前至少拿到一次 baseline,所以不能节流太狠
    private static let sampleInterval: Duration = .milliseconds(60)

    var onDrop: ((Drop) -> Void)?
    /// 已存在受管会话的 PID（如快捷键临时收纳的窗口）允许进入采样，
    /// 再由 `isManagedWindow` 按窗口级精确把关，避免同进程未受管兄弟窗亮起虚假预览。
    var hasManagedSession: @MainActor (pid_t) -> Bool = { _ in false }
    var isManagedWindow: @MainActor (CGWindowID) -> Bool = { _ in false }

    private var tracker = DragTracker()
    private var bundleID: String?
    private var dragAppIcon: NSImage?
    /// 本轮拖拽的窗口身份:首帧 AX 解析一次后缓存,之后所有几何读取都走 WindowServer
    private var window: (window: AXElementBox, windowID: CGWindowID)?
    private var watchTask: Task<Void, Never>?
    private var preview: Snapshot?
    private let previewPanel = SnapPreviewPanel()

    private func isDragAdmitted(bundleID: String, pid: pid_t) -> Bool {
        AppConfig.shared.allowedBundleIDs.contains(bundleID) || hasManagedSession(pid)
    }

    // MARK: - 轮次

    /// 拖拽进行中:allowlist 命中或存在受管会话才开轮次(HARDENING §2:任意 App 拖拽不再唤起循环)
    func noteDragInProgress() {
        guard !tracker.isActive else { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              let id = app.bundleIdentifier,
              isDragAdmitted(bundleID: id, pid: app.processIdentifier) else { return }
        bundleID = id
        dragAppIcon = app.icon
        window = nil
        let generation = tracker.begin(pid: app.processIdentifier)
        watchTask?.cancel()
        watchTask = Task { @MainActor [weak self] in
            // 首轮先立即尝试一次:快速拖到边缘时不能白等一个完整采样周期。
            // DragTracker 仍会拒绝未建立 baseline 或位移不足的样本。
            guard let self, self.tracker.generation == generation, self.tracker.isActive else { return }
            await self.sample(generation: generation)

            while !Task.isCancelled {
                try? await Task.sleep(for: Self.sampleInterval)
                guard self.tracker.generation == generation, self.tracker.isActive else { return }
                // 窗口拖拽期间 mouseUp 可能被 WindowServer 消费而不派发给全局监听,
                // 所以按钮状态轮询是第二条通道(SPEC §4)
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    self.handleDragEnd(reason: "release-poll")
                    return
                }
                await self.sample(generation: generation)
            }
        }
    }

    func handleDragEnd(reason: String) {
        let generation = tracker.generation
        let wasArmed = tracker.phase == .armed
        let baseline = tracker.baseline
        // finish 幂等:mouseUp 与释放轮询双通道只有一次生效
        guard tracker.finish(generation: generation) else {
            clearPreview()
            return
        }
        watchTask?.cancel()
        watchTask = nil

        let snapshot = preview
        clearPreview()
        // baseline 必须存在(一次成功探测即可);未 armed 时用最终 frame 补验位移,
        // 这样短促但真实的甩拖不会因为采样次数不够而被吞掉
        guard baseline != nil, let pid = tracker.pid, let windowID = tracker.windowID,
              let bundleID else { return }

        // 松手瞬间的鼠标位置必须同步取:后续 await 期间鼠标会移动
        let mouseAX = ScreenGeometry.mouseLocationAX()
        AppLog.info("🖱️ [Drag] 结束(\(reason)) app=\(bundleID) window=\(windowID) 鼠标x=\(Int(mouseAX.x))")

        resolve(
            generation: generation, pid: pid, bundleID: bundleID, windowID: windowID,
            armed: wasArmed, baseline: baseline, snapshot: snapshot, mouseAX: mouseAX
        )
    }

    func cancel() {
        let generation = tracker.generation
        _ = tracker.finish(generation: generation)
        watchTask?.cancel()
        watchTask = nil
        clearPreview()
        bundleID = nil
        dragAppIcon = nil
        window = nil
    }

    // MARK: - 松手判定

    /// 按 windowID 重读最终 frame(权威);读不到时才降级用足够新的预览快照(HARDENING §1)
    private func resolve(
        generation: UInt64, pid: pid_t, bundleID: String, windowID: CGWindowID,
        armed: Bool, baseline: CGRect?, snapshot: Snapshot?, mouseAX: CGPoint
    ) {
        let resolved: (window: AXElementBox, frame: CGRect)
        if let cached = window, cached.windowID == windowID,
           let serverBounds = WindowSurfaces.bounds(of: windowID) {
            resolved = (cached.window, serverBounds)
        } else if let snapshot, snapshot.generation == generation, snapshot.pid == pid,
                  snapshot.windowID == windowID,
                  Date().timeIntervalSince(snapshot.sampledAt) < Self.snapshotStaleCutoff {
            resolved = (snapshot.window, snapshot.frame)
            AppLog.info("🖱️ [Drag] 最终重读失败,降级使用预览快照")
        } else {
            AppLog.info("🖱️ [Drag] 判定终止: 松手时窗口身份不可得")
            return
        }

        // 采样期未 armed(拖拽过短)时用最终 frame 对 baseline 补验位移,语义与 armed 一致
        if !armed {
            guard let baseline,
                  abs(resolved.frame.origin.x - baseline.origin.x) >= SnapGeometry.minimumDragDistance ||
                  abs(resolved.frame.origin.y - baseline.origin.y) >= SnapGeometry.minimumDragDistance else {
                AppLog.info("🖱️ [Drag] 窗口未被拖动(位移<\(Int(SnapGeometry.minimumDragDistance))pt),忽略")
                return
            }
        }

        guard let screen = ScreenGeometry.boxAX(containing: resolved.frame) else {
            AppLog.info("🖱️ [Drag] 判定终止: 找不到窗口所在屏幕 frame=\(resolved.frame)")
            return
        }
        let edge = ScreenGeometry.snapEdge(
            windowFrame: resolved.frame, screen: screen, mouseLocation: mouseAX
        )
        if edge == nil {
            AppLog.info("🖱️ [Drag] 无吸附意图: 窗口 x=[\(Int(resolved.frame.minX)),\(Int(resolved.frame.maxX))]"
                + " 屏可用 x=[\(Int(screen.visible.minX)),\(Int(screen.visible.maxX))]"
                + "(需距边≤\(Int(SnapGeometry.edgeProximity)))")
        }
        onDrop?(Drop(
            pid: pid, bundleID: bundleID, windowID: windowID, window: resolved.window,
            frame: resolved.frame, screen: screen, edge: edge
        ))
    }

    // MARK: - 实时预览(SPEC §4:所见即所得)

    private func sample(generation: UInt64) async {
        guard let pid = tracker.pid, let bundleID else { return }

        // 身份已解析 → 后续每帧只读 WindowServer 侧 bounds,零 AX IPC(HARDENING §5)
        if let cached = window {
            guard let frame = WindowSurfaces.bounds(of: cached.windowID) else { return clearPreview() }
            evaluate(generation: generation, pid: pid, bundleID: bundleID,
                     window: cached.window, windowID: cached.windowID, frame: frame)
            return
        }

        // 首帧:AX 解析焦点标准窗口。整轮拖拽只做这一次(拖拽中前台不会变)
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier == pid,
              frontmost.bundleIdentifier == bundleID,
              isDragAdmitted(bundleID: bundleID, pid: pid) else { return clearPreview() }
        let probe = await Self.probeFocusedStandardWindow(pid: pid)
        // await 后重校验:轮次已结束或已换轮 → 结果作废,且不得复活预览
        guard tracker.generation == generation, tracker.isActive else { return }
        guard let probe else { return clearPreview() }
        window = (probe.window, probe.windowID)

        // 首帧交叉验证:确认两个来源描述的是同一窗口、同一坐标系。
        // 只比 y/size——AX 读与 CG 读之间隔着 await,水平拖拽中 x 必然有位移差,不能作判据。
        if let serverBounds = WindowSurfaces.bounds(of: probe.windowID),
           abs(serverBounds.origin.y - probe.frame.origin.y) > 2 ||
           abs(serverBounds.width - probe.frame.width) > 2 ||
           abs(serverBounds.height - probe.frame.height) > 2 {
            AppLog.warning("⚠️ [Drag] AX/CGWindow 描述的不是同一几何 ax=\(probe.frame) cg=\(serverBounds)")
        }
        evaluate(generation: generation, pid: pid, bundleID: bundleID,
                 window: probe.window, windowID: probe.windowID, frame: probe.frame)
    }

    private func evaluate(
        generation: UInt64, pid: pid_t, bundleID: String,
        window element: AXElementBox, windowID: CGWindowID, frame: CGRect
    ) {
        // 窗口级准入:仅放行受管列表应用或已受管的临时窗口，同进程其他未受管兄弟窗不得显示预览或触发触感
        guard AppConfig.shared.allowedBundleIDs.contains(bundleID) || isManagedWindow(windowID) else {
            return clearPreview()
        }
        // baseline 必须建立且位移达标才 armed(堵住"贴边窗口内选文字误预览";HARDENING §2)
        guard tracker.acceptSample(
            generation: generation, pid: pid, windowID: windowID,
            frame: frame, minimumDrag: SnapGeometry.minimumDragDistance
        ) else { return clearPreview() }

        guard let screen = ScreenGeometry.boxAX(containing: frame),
              let appKitScreen = WindowGeometryDriver.screen(forAXFrame: screen.full)
        else { return clearPreview() }
        let mouseAX = ScreenGeometry.mouseLocationAX()
        guard let edge = ScreenGeometry.snapEdge(
            windowFrame: frame, screen: screen, mouseLocation: mouseAX
        ) else { return clearPreview() }

        if preview?.edge != edge {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            AppLog.info("💡 [Drag] 吸附预览亮起: \(edge.rawValue)")
        }
        preview = Snapshot(
            generation: generation, pid: pid, bundleID: bundleID, windowID: windowID,
            window: element, frame: frame, screen: screen,
            edge: edge, sampledAt: Date()
        )
        let edgeDistance: CGFloat = edge == .left
            ? max(0, frame.minX - screen.visible.minX)
            : max(0, screen.visible.maxX - frame.maxX)
        let proximity = min(max(1 - edgeDistance / max(SnapGeometry.edgeProximity, 1), 0), 1)
        previewPanel.show(
            edge: edge,
            axFrame: SnapGeometry.indicatorPreviewFrame(
                edge: edge, windowFrame: frame, visibleFrame: screen.visible
            ),
            pid: pid,
            screenAXFrame: screen.full,
            appKitScreenFrame: appKitScreen.frame,
            proximity: proximity,
            appIcon: dragAppIcon
        )
    }

    private func clearPreview() {
        // SnapPreviewPanel.hide() 本身幂等,这里无条件调用可修复状态不同步时的残留面板。
        previewPanel.hide()
        preview = nil
    }

    // MARK: - AX 探测

    /// 快捷键收纳也要读焦点窗口,与拖拽用的是同一件事,不再抄一份 AX 代码
    struct WindowProbe {
        let window: AXElementBox
        let windowID: CGWindowID
        let frame: CGRect
    }

    /// 后台 lane 读取焦点标准窗口(元素 + windowID + frame);任一项缺失即视为不可用。
    /// 超时用 commitTimeout 而非帧超时:每轮只做一次,慢 App 也该给出预览的机会,
    /// 但不能久到拖垮 60ms 采样循环。
    static func probeFocusedStandardWindow(pid: pid_t) async -> WindowProbe? {
        await AXExecutor.shared.perform(pid: pid, label: "probeFocusedWindow") { () -> WindowProbe? in
            let appEl = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(appEl, seconds: AXExecutor.commitTimeout)
            var winRef: CFTypeRef?
            let r = AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef)
            AXExecutor.shared.noteResult(r, pid: pid, context: "probeFocusedWindow")
            guard r == .success, let winRef else { return nil }
            guard CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
            let window = unsafeBitCast(winRef, to: AXUIElement.self)
            // 新 ref 要单独配:app 元素上的超时不传播到子元素(AXUIElement.h)。
            // 这之后还要在它身上读 subrole/位置/尺寸四次,不配就是四次无界等待,
            // 而这里是拖拽松手的权威判定路径,卡住等于丢一次吸附。
            AXExecutor.configureTimeout(window, seconds: AXExecutor.commitTimeout)
            var subroleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subroleRef)
            guard (subroleRef as? String) == kAXStandardWindowSubrole else { return nil }
            guard let windowID = PrivateAPI.windowID(for: window) else { return nil }
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posRef, let sizeRef else { return nil }
            guard CFGetTypeID(posRef) == AXValueGetTypeID(),
                  CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
            var p = CGPoint.zero
            var s = CGSize.zero
            let posValue = unsafeBitCast(posRef, to: AXValue.self)
            let sizeValue = unsafeBitCast(sizeRef, to: AXValue.self)
            guard AXValueGetValue(posValue, .cgPoint, &p),
                  AXValueGetValue(sizeValue, .cgSize, &s) else { return nil }
            return WindowProbe(window: AXElementBox(element: window), windowID: windowID, frame: CGRect(origin: p, size: s))
        }
    }
}
