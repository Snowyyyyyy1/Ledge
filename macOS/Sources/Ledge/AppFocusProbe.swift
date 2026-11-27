import AppKit
import ApplicationServices

/// A small cancellation barrier for AX writes whose caller owns a newer UI
/// generation. It cannot interrupt a setter already inside ApplicationServices,
/// but it prevents the next setter in the same operation from landing after the
/// owning session has changed state.
final class FocusWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func invalidate() {
        lock.lock()
        active = false
        lock.unlock()
    }
}

// 读一个 App 此刻的窗口全景,以及把键盘交给其中某一个。
//
// 拖拽路径只关心"焦点窗口是谁"(`SnapDragController.probeFocusedStandardWindow`,
// 每轮拖拽只做一次、时序敏感,不动它)。而交还前台、显式唤回、快捷键收纳这三条路要回答的是
// "这个 App 还有没有能接住键盘的窗口"——那必须看**全部**窗口,只看焦点那一个不够
// (判据见 `FocusOwnership`)。
//
// **枚举走 WindowServer 直读,不进目标进程**(2026-08-13,B 段二;与审计层 04bc108、
// 拖拽采样 d4902cd 同一条纪律)。旧的 AX 枚举对每个窗口发 4 次 IPC(subrole/windowID/
// position/size),窗口多或应答慢的 App(微信/Brave 实测 p95≈450ms)一次扫描能占住
// 它的 AX lane 半秒,而唤回与展开正排在同一条 lane 后面。切换前跑过交叉验证:
// 四 App 约 10 次采样,AX 标准窗口集合与 CG layer==0 集合逐一相等、零帧漂移
// (Brave 7707a93 那次的漂移在常规窗口未复现,原样本条件不明)。
//
// **subrole 校验没有丢,只是搬了地方**:CGWindowList 没有 subrole(sheet 也可能出现在
// layer==0),所以校验从"枚举时验 N 个"移到 `resolveStandardWindow`——真正要把键盘
// 交给某个窗口之前,对**那一个**做 AX 解析并验 `kAXStandardWindowSubrole`,不是标准
// 窗口就当不可用退回下一候选。正确性与 sheet 是否混入集合无关。
//
// 全部 static、不持状态,故不加 actor 隔离:AX 调用发生在 `AXExecutor` 的后台 PID lane 上。
enum AppFocusProbe {
    /// 纯几何描述,无 AX element——`FocusOwnership` 的裁决本来就只吃几何
    struct WindowInfo: Sendable {
        let id: CGWindowID
        /// 全局左上原点(CG bounds;与 AX 同一坐标空间,交叉验证零漂移)
        let frame: CGRect
    }

    struct Scan: Sendable {
        /// `AXFocusedWindow` 的 windowID。焦点在面板/工作表上时可能为 nil。
        let reported: CGWindowID?
        /// 前→后 z 序(CGWindowList onScreenOnly 的文档序;与旧 AX 枚举一致,
        /// 实测 2026-08-09)。"眼前那个窗口"就是第一个可用的。
        let windows: [WindowInfo]
        /// 本次 `CGWindowList([.optionOnScreenOnly])` 枚举到的全部屏上窗口 ID，
        /// 供调用方复用，避免紧接着再跑一次全系统 WindowServer 扫描。
        /// 任何行缺失 windowNumber 或空结果二次复核失败时为 nil（保守语义）。
        let onScreenWindowIDs: Set<CGWindowID>?

        init(
            reported: CGWindowID?,
            windows: [WindowInfo],
            onScreenWindowIDs: Set<CGWindowID>? = nil
        ) {
            self.reported = reported
            self.windows = windows
            self.onScreenWindowIDs = onScreenWindowIDs
        }

        func window(_ id: CGWindowID) -> WindowInfo? { windows.first { $0.id == id } }
    }

    static func scan(pid: pid_t) async -> Scan? {
        // 焦点是唯一必须问 AX 的事(WindowServer 不知道 key window 是谁)——单点读,
        // 慢 App 最多占 lane 一次 discoveryTimeout,不再是 4N 次。
        // 这里**不校验 subrole**且无害:reported 只用于 FocusOwnership 的集合成员判定,
        // sheet/面板的 ID 不在 layer==0 集合里,与 nil 走同一条路(见 FocusOwnership:57)。
        // 唤回路径的焦点读在 SnapDragController.probeFocusedStandardWindow,自带校验,与此无关。
        let reported = await AXExecutor.shared.perform(pid: pid, label: "scanReportedFocus") { () -> CGWindowID? in
            let appEl = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(appEl, seconds: AXExecutor.discoveryTimeout)
            var focusRef: CFTypeRef?
            let r = AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusRef)
            AXExecutor.shared.noteResult(r, pid: pid, context: "scanReportedFocus")
            guard r == .success, let focusRef else { return nil }
            guard CFGetTypeID(focusRef) == AXUIElementGetTypeID() else { return nil }
            let focusWindow = unsafeDowncast(focusRef, to: AXUIElement.self)
            return PrivateAPI.windowID(for: focusWindow)
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var windows: [WindowInfo] = []
        var onScreenIDs = Set<CGWindowID>()
        onScreenIDs.reserveCapacity(list.count)
        var complete = true
        for w in list {
            guard let num = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                complete = false
                continue
            }
            let id = CGWindowID(num)
            onScreenIDs.insert(id)
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let b = w[kCGWindowBounds as String] as? [String: Double] else { continue }
            windows.append(WindowInfo(
                id: id,
                frame: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            ))
        }
        let resolvedOnScreen: Set<CGWindowID>?
        if !complete {
            resolvedOnScreen = nil
        } else if onScreenIDs.isEmpty {
            // Mirror WindowSurfaces.onScreenWindowIDsResult: confirm an empty census once.
            if let retry = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
                var retryIDs = Set<CGWindowID>()
                var retryComplete = true
                for w in retry {
                    guard let num = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value else {
                        retryComplete = false
                        break
                    }
                    retryIDs.insert(CGWindowID(num))
                }
                resolvedOnScreen = retryComplete ? retryIDs : nil
            } else {
                resolvedOnScreen = nil
            }
        } else {
            resolvedOnScreen = onScreenIDs
        }
        return Scan(reported: reported ?? nil, windows: windows, onScreenWindowIDs: resolvedOnScreen)
    }

    /// 把选中的窗口解析回 AX element,并当场校验标准 subrole(07a358f:焦点落在
    /// 面板/工作表上会被误判,这条校验不能丢)。解析不到或非标准窗口 → nil = 不可用,
    /// 调用方退回下一候选。这是整条交还链里唯一按窗口计价的 AX 操作,且只做一次。
    static func resolveStandardWindow(id: CGWindowID, pid: pid_t) async -> AXElementBox? {
        await AXExecutor.shared.perform(pid: pid, label: "resolveStandardWindow") { () -> AXElementBox? in
            let appEl = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(appEl, seconds: AXExecutor.discoveryTimeout)
            var listRef: CFTypeRef?
            let r = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &listRef)
            AXExecutor.shared.noteResult(r, pid: pid, context: "resolveStandardWindow")
            guard r == .success, let list = listRef as? [AXUIElement] else { return nil }
            for window in list {
                AXExecutor.configureTimeout(window, seconds: AXExecutor.frameTimeout)
                guard PrivateAPI.windowID(for: window) == id else { continue }
                var subroleRef: CFTypeRef?
                let subroleResult = AXUIElementCopyAttributeValue(
                    window, kAXSubroleAttribute as CFString, &subroleRef
                )
                AXExecutor.shared.noteResult(subroleResult, pid: pid, context: "resolveStandardWindow")
                guard subroleResult == .success else { return nil }
                guard (subroleRef as? String) == kAXStandardWindowSubrole else { return nil }
                return AXElementBox(element: window)
            }
            return nil
        }
    }

    /// 把键盘交给这个窗口。收纳把焦点留在了屏外,只有显式写回来才救得回来。
    ///
    /// **返回的是语义上的成功,不是 setter 成功。** AX setter 返回 `.success` 只说明
    /// 目标 App 接受了请求,不代表它已经把这个窗口设为 focused window。因此写入后还要
    /// 回读目标 App 的 `kAXFocusedWindowAttribute`,确认 windowID 真的是本次目标。
    @discardableResult
    static func focus(
        _ window: AXElementBox,
        pid: pid_t,
        expectedWindowID: CGWindowID,
        gate: FocusWriteGate? = nil
    ) async -> Bool {
        // 可放弃:迟到的焦点写会让一个**已经收起**的屏外窗口重新拿到键盘,
        // 正是 SPEC §5 要消灭的现象。写不成就如实返回 false,由调用方说出来。
        let wrote = await AXExecutor.shared.perform(pid: pid, label: "focusWindow") { () -> Bool in
            guard gate?.isActive ?? true else { return false }
            AXExecutor.configureTimeout(window.element, seconds: AXExecutor.commitTimeout)
            let main = AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXExecutor.shared.noteResult(main, pid: pid, context: "focusWindow")
            guard gate?.isActive ?? true else { return false }
            let focused = AXUIElementSetAttributeValue(window.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXExecutor.shared.noteResult(focused, pid: pid, context: "focusWindow")
            // 两条都得成:kAXMain 决定"哪个是主窗口",kAXFocused 决定键盘去哪,
            // 只成一半时键盘未必跟过来
            return (gate?.isActive ?? true) && main == .success && focused == .success
        } ?? false
        guard wrote else { return false }

        // AppKit/目标 App 可能在 setter 返回后才更新 focused window。只给它一个很短、
        // 有界的回读窗口,避免把语义验证变成新的卡顿来源。
        for attempt in 0..<2 {
            guard gate?.isActive ?? true else { return false }
            if await verifyFocusedWindow(pid: pid, expectedWindowID: expectedWindowID, gate: gate) {
                return true
            }
            if attempt == 0 {
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        AppLog.warning(
            "⚠️ [AX] focusWindow setter succeeded but semantic focus did not land "
                + "pid=\(pid) expectedWindow=\(expectedWindowID)"
        )
        return false
    }

    private static func verifyFocusedWindow(
        pid: pid_t, expectedWindowID: CGWindowID, gate: FocusWriteGate?
    ) async -> Bool {
        let result = await AXExecutor.shared.perform(pid: pid, label: "verifyFocusWindow") { () -> Bool in
            guard gate?.isActive ?? true else { return false }
            let appElement = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(appElement, seconds: AXExecutor.commitTimeout)
            var focusRef: CFTypeRef?
            let response = AXUIElementCopyAttributeValue(
                appElement, kAXFocusedWindowAttribute as CFString, &focusRef
            )
            AXExecutor.shared.noteResult(response, pid: pid, context: "verifyFocusWindow")
            guard response == .success,
                  let focusRef,
                  CFGetTypeID(focusRef) == AXUIElementGetTypeID() else { return false }
            let focusedWindow = unsafeDowncast(focusRef, to: AXUIElement.self)
            return PrivateAPI.windowID(for: focusedWindow) == expectedWindowID
        }
        return result ?? false
    }
}
