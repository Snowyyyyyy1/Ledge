import ApplicationServices
import CoreGraphics
import Foundation

// 关联表面发现(SPEC §3):多表面 App(Electron 阴影层/边框层等)的隐藏必须覆盖
// 与主窗口毗邻的全部 CGS 表面,否则留下可见"鬼影"。
// 采集在这里,判定在 `RelatedSurfacePolicy`(纯逻辑,可单测)。
enum WindowSurfaces {
    static func relatedWindowIDs(primary: CGWindowID?, pid: pid_t, frameHint: CGRect?) -> [CGWindowID] {
        let surfaces = currentSurfaces(for: pid)
        guard !surfaces.isEmpty else { return primary.map { [$0] } ?? [] }

        let primaryBounds = primary.flatMap { id in surfaces.first { $0.id == id }?.bounds }
        guard let target = primaryBounds ?? frameHint else { return primary.map { [$0] } ?? [] }

        let candidates = RelatedSurfacePolicy.geometricCandidates(
            primary: primary, target: target, surfaces: surfaces
        )
        // 只有主窗口时没什么可排除的,别为此去敲目标 App 一次 AX
        guard candidates.count > 1 else { return candidates }
        return RelatedSurfacePolicy.excludingAXWindows(
            candidates, primary: primary, axWindowIDs: axWindowIDs(of: pid)
        )
    }

    /// App 的 AX 窗口列表 → CGWindowID 集合;附属层不在其中,独立窗口一定在。
    ///
    /// **任何一项解析不出就整体作废**:少一个 ID 意味着少排除一个真窗口,而这条判据
    /// 存在的意义正是不许漏。`_AXUIElementGetWindow` 符号缺失时 compactMap 会得到空集,
    /// 那是"什么都不排除",恰好是最危险的结果。
    ///
    /// 本函数在主线程被调用时(首次吸附的 `prime`、崩溃救援重放)直接给"判不了":
    /// 主线程不做同步 AX IPC(SPEC §12)。吸附路径不受影响——`prime` 之后紧跟的那次
    /// 后台刷新会把附属层补上;救援重放则退化成只恢复主窗口的 alpha,
    /// 代价是崩溃后可能留下一层看不见的阴影,比"把用户的窗口写成隐形"轻得多。
    ///
    /// 不走 `AXExecutor` 的 PID lane,是因为调用方 `RelatedSurfaceController.prime`
    /// 是同步的,签名改不动。结果照常上报 `noteResult`,风暴检测不受影响。
    /// 超时用 `discoveryTimeout` 而非帧超时:读 `kAXWindowsAttribute` 用 80ms 的教训
    /// 在救援重放上吃过一次(见 AXExecutor 注释),而这里超时的代价是整条隐藏能力失效。
    private static func axWindowIDs(of pid: pid_t) -> Set<CGWindowID>? {
        guard !Thread.isMainThread, AXExecutor.shared.isTrustedCached else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXExecutor.configureTimeout(appEl, seconds: AXExecutor.discoveryTimeout)
        var ref: CFTypeRef?
        let r = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &ref)
        AXExecutor.shared.noteResult(r, pid: pid, context: "relatedSurfaces")
        guard r == .success, let windows = ref as? [AXUIElement] else { return nil }
        let ids = windows.compactMap { PrivateAPI.windowID(for: $0) }
        guard ids.count == windows.count else { return nil }
        return Set(ids)
    }

    /// 当前 Space 里正在显示的窗口 ID 集合(零 AX IPC)。
    ///
    /// 实测(2026-08-07,单窗口三态探针):该判定**不受窗口几何与 alpha 影响**——
    /// 窗口整个移到屏幕外、alpha 压到 0.01,都仍算 onScreen。它反映的纯粹是
    /// "这个窗口属于当前 Space 且已显示",正是收纳窗口的指示条该跟随的东西。
    /// 全系统枚举 6–21ms,调用方应枚举一次供所有 session 共用,不要逐个查。
    enum CensusResult: Equatable {
        case available(Set<CGWindowID>)
        case unavailable
    }

    /// The legacy set-returning API remains for callers that can tolerate a best-effort answer.
    /// Lifecycle code must use `onScreenWindowIDsResult()` so a failed query cannot hide indicators.
    static func onScreenWindowIDs() -> Set<CGWindowID> {
        guard case .available(let ids) = onScreenWindowIDsResult() else { return [] }
        return ids
    }

    static func onScreenWindowIDsResult() -> CensusResult {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              let ids = windowIDs(from: list) else {
            return .unavailable
        }
        // CGWindowList has no success flag. Confirm an empty answer before treating it as
        // a real empty census; a failed bridge commonly presents as nil/empty to callers.
        guard !ids.isEmpty else {
            guard let retry = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                    as? [[String: Any]],
                  let retryIDs = windowIDs(from: retry) else { return .unavailable }
            return .available(retryIDs)
        }
        return .available(ids)
    }

    /// A missing window number makes the census incomplete, not empty.
    private static func windowIDs(from list: [[String: Any]]) -> Set<CGWindowID>? {
        let ids = Set(list.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        guard ids.count == list.count else { return nil }
        return ids
    }

    /// 按 windowID 直读 WindowServer 侧几何(AX 左上原点坐标系),零 AX IPC。
    /// 拖拽期每帧探测走这里:不进目标 App 进程,慢 App 也不会拖住采样。
    ///
    /// **它只答屏上的窗口**(2026-08-10 实测):窗口被最小化、或 App 被 ⌘H 隐藏时一律返回 nil,
    /// 而窗口分明还在——`optionIncludingWindow` 这个名字容易读成"连屏外的也给",实际不是。
    /// 因此 nil ≠ 窗口不存在,想区分请用 `presence`。
    static func bounds(of windowID: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let b = list.first?[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
    }

    /// 含"存在但不在屏上"的几何。`bounds(of:)` 用 `optionIncludingWindow`,窗口被隐藏后
    /// 答 nil(2026-10-12 实测:微信按关闭按钮后 nil,`optionAll` 仍报 x=10)。
    /// 只给"窗口看不见时还要知道它在哪"的路径用——全表枚举比单窗口查询贵。
    static func boundsIncludingHidden(of windowID: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]],
              let entry = list.first(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == windowID }),
              let b = entry[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
    }

    /// Settle polling must not spend a frame's main-thread budget on a synchronous
    /// WindowServer round trip. Each caller awaits one query before scheduling another.
    static func boundsAsync(of windowID: CGWindowID) async -> CGRect? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: bounds(of: windowID))
            }
        }
    }

    /// 这个窗口是否还存在——**含"存在但不在屏上"**:最小化(在 Dock 里)、App 被 ⌘H 隐藏。
    /// `optionAll` 在这两种状态下都答得出来(实测:⌘H 后 `optionAll` 仍报 x=-2255,
    /// 同一刻 `optionIncludingWindow` 已经是 nil),且同样零 AX IPC。
    ///
    /// 审计据此把"看不见"和"不存在"分开:后者才允许删救援记录,前者删了就是把用户
    /// 唯一的线索丢掉(SPEC §8)。
    enum Presence: Equatable {
        case present
        case absent
        case unavailable
    }

    /// 一次全系统 `CGWindowListCopyWindowInfo([.optionAll])` 的只读快照，
    /// 供整轮审计在所有 session 间共享。
    struct WindowListSnapshot: Sendable {
        fileprivate struct Entry: Sendable {
            let ownerPID: pid_t?
            let windowID: CGWindowID?
        }

        /// 表示本轮全表枚举本身失败/不可用；传入 `presence(..., in:)` 会直接返回 `.unavailable`。
        static let unavailable = WindowListSnapshot(entries: nil, capturedAt: ContinuousClock.now)

        fileprivate let entries: [Entry]?
        fileprivate let capturedAt: ContinuousClock.Instant
    }

    /// 审计快照的正向复用上限：只在 250ms 内作为 `.present` 证据复用，避免泄露到延迟任务中产生过期判断。
    private static let sweepSnapshotPositiveTTL: Duration = .milliseconds(250)

    /// 单轮审计通过 `withSweepSnapshot` 注入的共享全表快照；未在作用域内时为 nil。
    @TaskLocal private static var sweepSnapshot: WindowListSnapshot?

    /// 后台抓取一次全系统 `optionAll` 快照并在整个异步调用树内共享给 `presence(windowID:pid:)` 的正向存在判定。
    @MainActor
    static func withSweepSnapshot(_ body: @MainActor () async -> Void) async {
        let snapshot = await captureAllSnapshotAsync() ?? .unavailable
        await $sweepSnapshot.withValue(snapshot) {
            await body()
        }
    }

    static func captureAllSnapshot() -> WindowListSnapshot? {
        let capturedAt = ContinuousClock.now
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        // CGWindowList has no success flag. An empty census is therefore confirmed once
        // before it becomes negative evidence. This is intentionally conservative: a
        // transient empty/failed bridge retains the session and its rescue record.
        let effective: [[String: Any]]
        if list.isEmpty {
            guard let retry = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
                    as? [[String: Any]],
                  !retry.isEmpty else { return nil }
            effective = retry
        } else {
            effective = list
        }
        let entries = effective.map { info in
            WindowListSnapshot.Entry(
                ownerPID: info[kCGWindowOwnerPID as String] as? pid_t,
                windowID: info[kCGWindowNumber as String] as? CGWindowID
            )
        }
        return WindowListSnapshot(entries: entries, capturedAt: capturedAt)
    }

    /// 在后台队列抓取全系统快照，避免把 6–21ms 的 WindowServer 枚举放在主线程。
    static func captureAllSnapshotAsync() async -> WindowListSnapshot? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: captureAllSnapshot())
            }
        }
    }

    static func presence(windowID: CGWindowID, pid: pid_t, in snapshot: WindowListSnapshot) -> Presence {
        guard let entries = snapshot.entries else { return .unavailable }
        // 存在性只问身份,不经过几何候选过滤:缺 bounds 或非 layer 0 都不等于窗口消失。
        // 某项身份读不全时,除非已知字段排除了目标,否则不能把整张列表当作否定证据。
        var result = Presence.absent
        for entry in entries {
            if let owner = entry.ownerPID, owner != pid { continue }
            if let number = entry.windowID, number != windowID { continue }
            if entry.ownerPID != nil, entry.windowID != nil { return .present }
            result = .unavailable
        }
        return result
    }

    static func presence(windowID: CGWindowID, pid: pid_t) -> Presence {
        // 仅将 250ms 内的共享快照作为正向存在证据；任何 .absent / .unavailable 都走实时重读，
        // 绝不用缓存快照作为删除救援记录的否定依据。
        if let snapshot = sweepSnapshot,
           snapshot.capturedAt.duration(to: ContinuousClock.now) <= sweepSnapshotPositiveTTL,
           presence(windowID: windowID, pid: pid, in: snapshot) == .present {
            return .present
        }
        guard let snapshot = captureAllSnapshot() else { return .unavailable }
        return presence(windowID: windowID, pid: pid, in: snapshot)
    }

    /// 某进程的普通层窗口(layer 0)及几何。崩溃救援换了身份之后靠它列几何认领的候选(SPEC §8)。
    static func normalWindows(of pid: pid_t) -> [RescueClaim.Candidate] {
        currentSurfaces(for: pid).map { RescueClaim.Candidate(windowID: $0.id, frame: $0.bounds) }
    }

    private static func currentSurfaces(for pid: pid_t) -> [RelatedSurfacePolicy.Surface] {
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            let bounds = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            return RelatedSurfacePolicy.Surface(id: number, bounds: bounds)
        }
    }
}
