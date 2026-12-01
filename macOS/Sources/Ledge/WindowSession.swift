import AppKit
import ApplicationServices

private let sessionLifecycleTraceEnabled = ProcessInfo.processInfo.environment["LEDGE_TRACE_LIFECYCLE"] == "1"

private func sessionLifecycleTrace(_ message: @autoclosure () -> String) {
    guard sessionLifecycleTraceEnabled else { return }
    AppLog.info("[LifecycleTrace] " + message())
}

private func sessionScalarDescription(_ value: CGFloat) -> String {
    guard value.isFinite else { return String(describing: value) }
    return String(format: "%.1f", Double(value))
}

private func sessionPointDescription(_ point: CGPoint) -> String {
    "x=\(sessionScalarDescription(point.x)),y=\(sessionScalarDescription(point.y))"
}

// 每个受控窗口一个会话:placement 状态 + 事务化 effect(SPEC §2-§5, §7;HARDENING §3/§4)。
// AX 注册与几何调用经 PID lane;观察者移除经独立后台清理,主线程零同步 AX IPC。
// 隐藏/显示遵循 prepare → effects → verify → commit;失败统一回滚为可见。

/// 观察者回调经注册表 token 路由,不持有 unretained session 指针(防悬空)
@MainActor
enum SessionObserverRegistry {
    private static var map: [UInt64: WindowSession] = [:]
    private static var nextToken: UInt64 = 1

    static func register(_ session: WindowSession) -> UInt64 {
        let token = nextToken
        nextToken += 1
        map[token] = session
        return token
    }

    static func unregister(_ token: UInt64) {
        map.removeValue(forKey: token)
    }

    static func lookup(_ token: UInt64) -> WindowSession? {
        map[token]
    }
}

let sessionWindowEventCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let name = notification as String
    let token = UInt64(UInt(bitPattern: refcon))
    Task { @MainActor in
        SessionObserverRegistry.lookup(token)?.handleWindowEvent(name)
    }
}

@MainActor
final class WindowSession: EdgeIndicatorDelegate {
    /// 稳定身份(coordinator 的主键;windowID 是可变的二级索引)
    let id = UUID()
    let pid: pid_t
    let bundleID: String
    /// AX 元素句柄由几何驱动持有(它是唯一按句柄发 AX 的地方);
    /// 目标 App 重建 AX 树时换成重发现到的新元素(HARDENING §3)
    var windowBox: AXElementBox {
        get { geometry.windowBox }
        set { geometry.windowBox = newValue }
    }
    var windowID: CGWindowID? {  // ← 跨文件扩展所需
        // 几何驱动自己不认识 windowID(它只按句柄发 AX),但它的日志同样要能归因,
        // 所以身份一变就推给它一份。两处各自格式化必然会漂移成两种写法。
        //
        // 落地观测也要它:目标 App 自己补间时,驱动拿 CGWindowList 看它停稳没有,
        // 那是零 AX IPC 的观测,前提是知道 windowID(`awaitTargetAppSettle`)。
        didSet {
            geometry.tag = tag
            geometry.windowID = windowID
            if windowID != oldValue {
                resumeAXRecoveryWaiters()
            }
        }
    }
    // 这几项决定 Ledge 公布的边缘占用(EdgeTerritory.swift):变了就登记一次重新发布
    var placement: Placement = .floating {  // ← 跨文件扩展所需
        didSet { if placement != oldValue { EdgeTerritoryPublisher.shared.setNeedsPublish() } }
    }

    /// 日志归因标签(SPEC §12)。
    ///
    /// 此前每一行都只有 bundleID:同一条边收着 TextEdit 的两个窗口时,`[Session]
    /// com.apple.TextEdit 折叠` 出现两次,分不清说的是哪一个——而多窗口正是最需要
    /// 取证的场景(§10 的融合分段、§5 的焦点归属都是在那里出的问题)。
    ///
    /// 用 windowID 而不是 `id`:后者是 UUID,一行日志被它占掉半屏;而 windowID 是现成的
    /// 数字,且**跨 AX 元素重建稳定**(HARDENING §3 的重发现就靠它),换句话说它在
    /// 句柄失效那一刻仍然指着同一个窗口——那恰恰是最需要把前后日志接起来的时候。
    /// 它会迁移(见 `commitWindowID`),迁移那一行同时打新旧两个 tag,grep 才接得上。
    var tag: String { Self.logTag(bundleID: bundleID, windowID: windowID) }

    /// `#?` = 身份还没解析出来。只可能出现在首次吸附解析失败那一行
    nonisolated static func logTag(bundleID: String, windowID: CGWindowID?) -> String {
        "\(bundleID)#\(windowID.map(String.init) ?? "?")"
    }

    var isExpanded: Bool {
        if case .expanded = placement { return true }
        return false
    }

    /// 目标 App 是否还活着。**顺带校验 bundleID**:PID 会被系统复用,只问"这个 pid 还在吗"
    /// 会把一个新 App 认成旧的(SPEC §8 的删除判据依赖它,认错就是删错记录)。
    var ownerAlive: Bool {
        let owner = NSRunningApplication(processIdentifier: pid)
        return owner?.bundleIdentifier == bundleID && !(owner?.isTerminated ?? true)
    }

    /// 收纳窗口的纵向位置:快捷键轮转按它排序,顺序固定则连按结果可预期
    var snappedTop: CGFloat { snappedY }
    var snappedHeight: CGFloat { snappedWindowSize.height }

    /// 融合分段(SPEC §10):同边缘有多个窗口时,由 coordinator 指定指示条纵向范围。
    /// nil = 独占该边,用窗口自身跨度。
    var indicatorSegment: (top: CGFloat, height: CGFloat)?
    /// 同 App 同边多窗口时的序号(SPEC §10);nil = 这条边上没有需要与之区分的同 App 兄弟
    var indicatorOrdinal: Int?

    /// `ordinal` 不给默认值:漏传会静默变成"没有序号",而那正是这个通道现在要保证的东西之一
    func applyIndicatorSegment(_ segment: (top: CGFloat, height: CGFloat)?, ordinal: Int?) {
        let changed = segment?.top != indicatorSegment?.top
            || segment?.height != indicatorSegment?.height
            || ordinal != indicatorOrdinal
        indicatorSegment = segment
        indicatorOrdinal = ordinal
        guard changed else { return }
        EdgeTerritoryPublisher.shared.setNeedsPublish()
        switch placement {
        case .snapped(let edge):
            showIndicator(edge: edge)
        case .expanded:
            // 展开态没有收纳代理图标。分段/序号变化也不能把它重新带回来。
            indicator.hide()
        default:
            break
        }
    }

    /// 该 session 的事件通道已被证明不可靠,需要 coordinator 用更高频率审计(PLAN §3.1.3)
    var needsCompatPolling = false  // ← 审计扩展所需(Swift 无"跨文件同类型可见",只能放宽到 internal)
    /// 连续无漂移的审计轮数;够了就退出兼容轮询
    var cleanAuditStreak = 0
    /// 位置对抗的连续失败次数;有界,超了就不再对抗(SPEC §3 有界补正)
    /// 审计的两本账:抢不抢得过(关于对方)、搞不搞得定(关于自己)。
    /// 分开的理由写在 `SnapGeometry.nextTally`,那是一次自伤换来的区分。
    var auditTally = SnapGeometry.AuditTally.clean
    /// 上一轮审计的补正到底有没有落地——只有它决定 `fights` 记不记,不影响 `unresolved`。
    var lastCorrectionLanded = true
    /// 窗口"存在但不在屏上"(最小化 / App 被 ⌘H 隐藏)这件事已经说过一次了。
    /// 审计在这种状态下什么都判不了,只能跳过;跳过要可被发现,但不必每 2s 说一遍
    var invisibleReported = false

    /// 展开前的让位:同边缘同时只允许一个展开(SPEC §10)
    var onWillExpand: ((WindowSession) async -> Void)?

    /// 固定展开(SPEC §2 的 pinMode):由展开态图钉按钮提交,移出不再收起。
    /// 这是"临时瞥一眼"和"我要用一会儿"的分界。
    var isPinned = false  // ← 跨文件扩展所需
    /// 点击边缘条收起后,鼠标仍可能停在同一条上。离开前不允许 hover 立即重开,
    /// 但第二次显式点击仍可展开。
    var indicatorClickCollapseLock = false

    /// 窗口消失(销毁/最小化)时由 coordinator 注入的清理回调
    var onWindowGone: ((WindowSession) -> Void)?
    /// 收纳位的高度或纵向位置变了。分段是 coordinator 取的快照,得重排一次(SPEC §10)
    var onSegmentInputsChanged: (() -> Void)?
    /// 用户主动要求放回并停止接管(指示条右键菜单)。**不复用 `onWindowGone`**:
    /// 那条日志写的是"窗口消失",而这是用户按下去的,归因链上必须分得开(SPEC §12)
    var onNeedsRelease: ((WindowSession) -> Void)?

    /// 交还失败:session 即将被拆,而窗口可能还在屏外。协调器据此立刻重放救援记录——
    /// 不这么做的话,当前进程里就再没有任何东西管这个窗口了(2026-08-16 Codex 复审)
    var onStrandedAfterRelease: ((WindowSession) -> Void)?
    /// windowID 变化时通知 coordinator 更新二级索引
    var onWindowIDChanged: ((WindowSession, CGWindowID?, CGWindowID) -> Void)?

    /// 吸附时锁定的屏幕**物理** frame(SPEC §3:窗口离屏后动态检测必然失败,必须锁定)。
    /// 锁物理而非可用区:它同时是融合分组的哈希键,而可用区会随 Dock 移动/自动隐藏而变,
    /// 缓存下来会让同一条边的分组静默裂成两组。
    var lockedScreenFrame: CGRect? {  // ← 跨文件扩展所需
        didSet { if lockedScreenFrame != oldValue { EdgeTerritoryPublisher.shared.setNeedsPublish() } }
    }

    /// 锁定屏的两个矩形。`visible` 每次现查:Dock 刚换到左边,下一次显示指示条就该躲开它。
    var lockedScreenBox: ScreenBox? {  // ← 跨文件扩展所需
        guard let full = lockedScreenFrame else { return nil }
        return ScreenBox(full: full, visible: ScreenGeometry.visibleFrameAX(for: full))
    }
    /// 同时锁定 NSScreen:动画节拍要用该屏幕的实际刷新率(存放在几何驱动里)
    var lockedScreen: NSScreen? {  // ← 跨文件扩展所需
        get { geometry.screen }
        set { geometry.screen = newValue }
    }
    /// 首选尺寸(吸附时采集;尺寸协调见 reconcileSize)
    var preferredSize: CGSize = .zero  // ← 跨文件扩展所需
    var snappedWindowSize: CGSize = .zero {  // ← 审计扩展所需(Swift 无"跨文件同类型可见",只能放宽到 internal)
        didSet { if snappedWindowSize != oldValue { segmentInputsChanged() } }
    }
    var snappedY: CGFloat = 0 {  // ← 审计扩展所需(Swift 无"跨文件同类型可见",只能放宽到 internal)
        didSet { if snappedY != oldValue { segmentInputsChanged() } }
    }
    private func segmentInputsChanged() {
        EdgeTerritoryPublisher.shared.setNeedsPublish()
        onSegmentInputsChanged?()
    }
    /// 尺寸协调失败后进入兼容模式:接受目标 App 的自选尺寸,不再对抗
    var sizeCompatMode = false  // ← 跨文件扩展所需

    /// 几何驱动:所有按句柄发出的 AX 读写与滑动动画都经它(SPEC §5 的时序约束收在那一层)
    let geometry: WindowGeometryDriver  // ← 跨文件扩展所需
    let indicator = EdgeIndicatorPanel()  // ← 跨文件扩展所需
    /// 展开态浮在窗口外侧的固定按钮。显示与定位挂在展开监视循环上——
    /// 那个循环本来就每 100ms 采一次几何和鼠标,再开一条并行的更新通路只会多一份会漂的状态
    let pinControl = PinControlPanel()
    private var _mirror: MirrorPreviewPanel?
    /// 按需创建镜像面板:普通收纳/悬停/退出的会话不分配 ScreenCaptureKit 与面板资源
    var mirror: MirrorPreviewPanel {  // ← 跨文件扩展所需
        if let _mirror { return _mirror }
        let panel = MirrorPreviewPanel()
        panel.onExpandRequest = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.expand(afterReveal: true)
            }
        }
        panel.onDidHide = { [weak self] in
            self?.indicator.isMirrorPersistent = false
        }
        _mirror = panel
        return panel
    }
    private var _proxyAnimation: WindowProxyAnimation?
    /// Opt-in visual handoff. It never owns placement or AX state.
    var proxyAnimation: WindowProxyAnimation {
        if let _proxyAnimation { return _proxyAnimation }
        let proxy = WindowProxyAnimation()
        _proxyAnimation = proxy
        return proxy
    }
    func hideMirrorIfLoaded() {
        _mirror?.hide()
        indicator.isMirrorPersistent = false
    }
    func hideTransientMirrorIfLoaded() { _mirror?.hideIfTransient() }
    var isMirrorPersistent: Bool { _mirror?.isPersistent ?? false }
    var isMirrorPersistentPending: Bool { _mirror?.isPersistentPending ?? false }
    var isMirrorPersistentOrPending: Bool { isMirrorPersistent || isMirrorPersistentPending }
    func cancelProxyAnimationIfLoaded() { _proxyAnimation?.cancelAll() }

    private var geometryTransitionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private func resumeGeometryTransitionWaitersIfIdle() {
        guard !geometryTransitionInFlight, !geometryTransitionWaiters.isEmpty else { return }
        let waiters = Array(geometryTransitionWaiters.values)
        geometryTransitionWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
    let rescueStore: RescueStore  // ← 跨文件扩展所需
    var hoverTask: Task<Void, Never>?  // ← 跨文件扩展所需
    /// Hover 的意图轮次。离开指示条时递增,使尚未提交的异步展开失效。
    var hoverIntentToken: UInt64 = 0
    /// 固定窗口的短时 AXRaise 脉冲。每次固定或收到外部激活时重启,
    /// 取消固定、交还和权限恢复时必须使旧脉冲失效。
    var pinnedRaiseTask: Task<Void, Never>?
    var pinnedRaiseEpoch: UInt64 = 0
    var expandedWatchTask: Task<Void, Never>?  // ← 跨文件扩展所需
    /// AX 句柄失效且尚未重发现时,禁止所有依赖旧句柄的控制/审计写入。
    var isSuspendedForSleep = false
    // Initial enrollment has not committed placement yet when its animation awaits.
    var activeManagementEdge: SnapEdge? {
        didSet { resumeGeometryTransitionWaitersIfIdle() }
    }
    var pinnedRaiseGate: FocusWriteGate?
    var isAwaitingAXRecovery = false {
        didSet {
            if isAwaitingAXRecovery != oldValue { resumeAXRecoveryWaiters() }
        }
    }
    var pendingAXRecovery: AXRecoveryTransition?
    var axRediscoveryTask: Task<Void, Never>?
    var axRediscoveryEpoch: UInt64 = 0 {
        didSet {
            if axRediscoveryEpoch != oldValue { resumeAXRecoveryWaiters() }
        }
    }
    /// 审计兜底的重发现连续落空了几轮,以及下一轮之前还要跳过几次审计。
    /// 窗口在别的 Space、或 App 长时间不重建 AX 树时,每 2s 一轮 × 5 次 AX 枚举会一直跑
    /// (2026-10 实测日志:微信/AyuGram 单段连续落空上千轮,占满整份日志)。
    var axRediscoveryFailedRounds = 0
    var axRediscoveryAuditSkips = 0
    /// 看守发起的收起连续没落地几次(句柄复核为"还活着"时才计)。决定下一次自动收起推迟多久,
    /// 见 `collapseDidNotLand`。任何一次收起/展开落地或句柄重发现都清零。
    var collapseNotLandedStreak = 0
    /// AX 恢复期间显示器拓扑可能继续变化,只保留最后一个有效目标。
    var pendingRehomeScreenFrame: CGRect?
    /// 迁屏提交跨越 AX await 时仍保留目标。若句柄在提交期间再次重建,
    /// `handleWindowEvent` 会把它重新排入 pending,不能让窗口回到旧屏坐标。
    var activeRehomeScreenFrame: CGRect?
    /// rehome 允许在 AX await 处交错;同一个 frame 也可能属于不同事务。
    /// 旧事务的 defer 只能清理自己持有的 epoch,不能清掉新一轮的活动目标。
    var activeRehomeEpoch: UInt64 = 0
    /// 展开监视的纯状态快照。AX 句柄或显示器拓扑重建后,宽限期和按下起点仍需连续。
    var expandedWatchSnapshot: ExpandedWatchPolicy.Snapshot?
    /// 展开监视的轮次凭据。**带凭据关按钮**,与 `WindowGeometryDriver` 里带凭据关帧时钟
    /// 同一个道理:被顶掉的旧循环退出时拿的是过期凭据,不会把新循环刚亮起的按钮关掉
    private var expandedWatchEpoch: UInt64 = 0
    /// 键盘交接只在当前收纳轮次有效。generation 变化时同步失效,
    /// 防止旧 handoff 在展开/重发现后把焦点写给别的 App。
    private var focusHandoffGate: FocusWriteGate?
    var generation = 0 {  // ← 跨文件扩展所需
        didSet {
            guard generation != oldValue else { return }
            // Do this synchronously with the session generation change so a
            // queued AX write cannot outlive the state transition that made
            // it stale.
            geometry.invalidatePendingWrites()
            focusHandoffGate?.invalidate()
            resumeAXRecoveryWaiters()
        }
    }
    private var axRecoveryWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func resumeAXRecoveryWaiters() {
        guard !axRecoveryWaiters.isEmpty else { return }
        let waiters = Array(axRecoveryWaiters.values)
        axRecoveryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func registerAXRecoveryWaiter(id: UUID, continuation: CheckedContinuation<Void, Never>) {
        axRecoveryWaiters[id] = continuation
    }

    func cancelAXRecoveryWaiter(id: UUID) {
        axRecoveryWaiters.removeValue(forKey: id)?.resume()
    }
    /// 窗口已挪到屏外,键盘得另找归宿。落到谁头上由 coordinator 裁决——
    /// 只有它同时看得到全部 session 与激活历史(`FrontYieldPolicy` + `FocusOwnership`)
    var onWillScheduleKeyboardHandOff: ((WindowSession) -> FrontYieldPolicy.HandoffSnapshot?)?
    var onNeedsKeyboardHandOff: ((FrontYieldPolicy.HandoffSnapshot) async -> Void)?
    /// 同一 session 只允许一个展开事务。并发入口在第一个 await 前会合并到这一轮,
    /// 防止多个动画争用同一个 DisplayFrameClock。
    /// 令牌与合并后的意图同生同灭:不存在"令牌已清、意图还留着"的中间态。
    private struct ActiveExpand {
        let token: UInt64
        var intent: ExpandRecoveryIntent
    }
    private var activeExpand: ActiveExpand? {
        didSet { resumeGeometryTransitionWaitersIfIdle() }
    }
    private var nextExpandToken: UInt64 = 0
    /// 只在令牌守卫通过后读;事务不在时退回 `.none`(activate 默认 true)
    private var activeExpandIntent: ExpandRecoveryIntent { activeExpand?.intent ?? .none }
    private var activeCollapseToken: UInt64? {
        didSet { resumeGeometryTransitionWaitersIfIdle() }
    }
    private var nextCollapseToken: UInt64 = 0

    struct ExpandRecoveryIntent: Equatable {
        let isPending: Bool
        let afterReveal: Bool
        let activate: Bool
        let pinOnSuccess: Bool
        /// 外部唤回(SPEC §6.1):宽限期不限时,等用户移进来、点窗外或切走焦点
        var untimedReveal: Bool = false

        static let none = ExpandRecoveryIntent(
            isPending: false, afterReveal: false, activate: true, pinOnSuccess: false
        )

        func merged(with other: Self) -> Self {
            ExpandRecoveryIntent(
                isPending: isPending || other.isPending,
                afterReveal: afterReveal || other.afterReveal,
                activate: activate || other.activate,
                pinOnSuccess: pinOnSuccess || other.pinOnSuccess,
                untimedReveal: untimedReveal || other.untimedReveal
            )
        }
    }

    enum AXRecoveryTransition: Equatable {
        case expand(ExpandRecoveryIntent)
        case collapse
    }

    func queueAXExpand(
        activate: Bool, afterReveal: Bool, pinOnSuccess: Bool, untimedReveal: Bool = false
    ) {
        let incoming = ExpandRecoveryIntent(
            isPending: true,
            afterReveal: afterReveal,
            activate: activate,
            pinOnSuccess: pinOnSuccess,
            untimedReveal: untimedReveal
        )
        guard case .expand(let current)? = pendingAXRecovery else {
            pendingAXRecovery = .expand(incoming)
            return
        }
        pendingAXRecovery = .expand(current.merged(with: incoming))
    }

    /// 让释放、换边和重新吸附接管当前展开。调用方通常同时会递增 generation;
    /// token 额外防住旧任务在 await 期间已经被新一轮重新置回 `.snapped` 的情况。
    @discardableResult
    func invalidateActiveExpand() -> ExpandRecoveryIntent {
        guard let active = activeExpand else { return .none }
        cancelProxyAnimationIfLoaded()
        activeExpand = nil
        return active.intent
    }

    @discardableResult
    func invalidateActiveCollapse() -> Bool {
        guard activeCollapseToken != nil else { return false }
        cancelProxyAnimationIfLoaded()
        activeCollapseToken = nil
        return true
    }

    /// Pin controls are disabled while collapse owns the session. Without this
    /// gate, a click can race the collapse transaction and leave pin intent
    /// inconsistent with the visible state.
    var collapseInFlight: Bool { activeCollapseToken != nil }

    /// EUI ownership changes must not land in the middle of a geometry
    /// transaction. The management edge covers the initial snap/resnap path;
    /// the expand/collapse tokens cover both AX and proxy-backed motion.
    var geometryTransitionInFlight: Bool {
        activeManagementEdge != nil || activeExpand != nil || activeCollapseToken != nil
    }

    /// Wait until the current geometry transaction has released its token.
    /// This reuses the existing generation/token lifecycle instead of adding a
    /// second animation state machine. All callers are already on MainActor.
    func waitForGeometryTransition() async {
        while geometryTransitionInFlight, !Task.isCancelled {
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard geometryTransitionInFlight, !Task.isCancelled else {
                        continuation.resume()
                        return
                    }
                    geometryTransitionWaiters[waiterID] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.geometryTransitionWaiters.removeValue(forKey: waiterID)?.resume()
                }
            }
        }
    }

    /// 用户重新拖拽后,旧的显示器拓扑目标不再代表当前意图。
    /// 单独换代 rehome,不能塞进通用 AX 取消路径:展开/收起仍可能需要保留迁屏目标。
    func invalidateRehomeIntent() {
        activeRehomeEpoch &+= 1
        activeRehomeScreenFrame = nil
        pendingRehomeScreenFrame = nil
    }

    /// 本 session 即将**自己**把目标 App 顶到前台。协调器据此打上自致激活标记,
    /// 否则那次激活会被当成用户操作,触发一整轮 `handleActivation` 焦点扫描——
    /// 结论必然是"已在屏上,放弃唤回"(纯白跑),却正好压在滑动那几百毫秒里抢同一条 AX 串行道。
    var onWillSelfActivate: ((pid_t) -> Void)?
    var observerRegistration: AXObserverRegistration<AXWindowObserverResource>?  // ← 跨文件扩展所需
    var observerToken: UInt64?  // ← 跨文件扩展所需
    /// 关联表面(Electron 类的阴影/边框层):只对主窗口设 alpha 会留下可见鬼影
    let relatedSurfaces: RelatedSurfaceController  // ← 跨文件扩展所需

    /// 本次展开发生的时刻
    private(set) var expandedAt: CFTimeInterval?
    /// 上次刷新救援记录时间戳的时刻(Unix 时间);0 = 本次运行还没刷过
    var lastRescueTouch: TimeInterval = 0  // ← 审计扩展所需
    /// A failed durable heartbeat retries soon without writing on every audit tick.
    var nextRescueTouchAttempt: TimeInterval = 0
    /// 救援记录心跳间隔。远小于 7 天的 TTL,又疏到一天只写一次盘
    static let rescueHeartbeat: TimeInterval = 24 * 3600
    static let rescueHeartbeatRetry: TimeInterval = 30

    // SPEC §5 时序参数——全部来自 AppConfig(设置页可调)
    static var hoverDelay: Duration { AppConfig.shared.hoverDelay }
    static var collapseDwell: TimeInterval { AppConfig.shared.collapseDwell }
    static var hoverToleranceX: CGFloat { AppConfig.shared.hoverToleranceX }
    static var hoverToleranceY: CGFloat { AppConfig.shared.hoverToleranceY }
    /// 显式唤回后的宽限期(SPEC §7):松手后给用户这么久把鼠标移过来
    static let revealGrace: TimeInterval = 2.5
    /// 外部唤回不限时(SPEC §6.1):用户在别的 App 里点的,鼠标离这里很远,手多半直接去打字
    static func revealGrace(untimed: Bool) -> TimeInterval { untimed ? .infinity : revealGrace }
    /// 交还前台前先等这一拍,让用户那次点击引发的激活先落地(实测激活约 50ms 到位)
    static let frontYieldSettle: Duration = .milliseconds(180)
    /// 窗口查不到之后等这一拍再判进程死活。用来分辨"用户关掉了这一个窗口"与
    /// "整个 App 正在退出"——两者在窗口刚消失的那一刻观测完全相同(SPEC §8)
    static let windowGoneSettle: Duration = .milliseconds(400)
    static let observedNotifications = [kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification]

    init(pid: pid_t, bundleID: String, window: AXElementBox, rescueStore: RescueStore) {
        self.pid = pid
        self.bundleID = bundleID
        self.geometry = WindowGeometryDriver(pid: pid, bundleID: bundleID, windowBox: window)
        self.relatedSurfaces = RelatedSurfaceController(pid: pid)
        self.rescueStore = rescueStore
        // Convert the storage-layer typed result into the session's small state result.
        // A failed write must stop enrollment before any off-screen movement or alpha change.
        self.rescueWriteAdapter = { [weak self] intent in
            guard let self else { return .failed }
            let result: Result<Void, RescueStore.MutationError>
            switch intent {
            case .upsert(let record):
                result = self.rescueStore.upsert(record)
            case .migrate(let oldWindowID, let oldPID, let record):
                result = self.rescueStore.migrate(
                    oldWindowID: oldWindowID, oldPID: oldPID, to: record
                )
            }
            switch result {
            case .success:
                return .committed
            case .failure:
                return .failed
            }
        }
        indicator.delegate = self
        pinControl.onToggle = { [weak self] in
            guard let self, self.isExpanded, !self.collapseInFlight else { return }
            self.togglePinned(source: "button")
        }
    }

    /// 所有固定入口共用这一条状态提交,确保指示条和图钉按钮立即一致。
    /// `placement` 仍可能在展开/收起动画中,所以这里按状态决定入口是否可见,
    /// 不依赖下一次 `expandedWatchTask` 采样来修正视觉状态。
    @discardableResult
    func applyPinnedState(_ pinned: Bool) -> Bool {
        let changed = isPinned != pinned
        isPinned = pinned
        pinControl.setPinned(pinned)
        if pinned {
            startPinnedRaise()
        } else {
            cancelPinnedRaise()
        }

        guard case .snapped(let edge) = placement else {
            // The icon represents a stowed window. Never leave a stale icon
            // visible while the real window is expanded or floating.
            indicator.hide()
            return changed
        }
        // 固定状态只改变图钉与自动收起策略;收纳态才显示边缘图标。
        showIndicator(edge: edge)
        return changed
    }

    func cancelPinnedRaise() {
        pinnedRaiseGate?.invalidate()
        pinnedRaiseGate = nil
        pinnedRaiseEpoch &+= 1
        pinnedRaiseTask?.cancel()
        pinnedRaiseTask = nil
    }

    enum CollapseReason {
        case automatic
        case explicit
        case lifecycle
        case recovery

        var mayOverridePin: Bool {
            switch self {
            case .lifecycle, .recovery: return true
            case .automatic, .explicit: return false
            }
        }
    }

    enum CollapseResult: Equatable {
        case completed
        case notStarted
        case deferred
        case failed
        case superseded
    }

    func togglePinned(source: String, collapseOnUnpin: Bool = false) {
        let pinned = !isPinned
        let changed = applyPinnedState(pinned)
        guard changed else { return }
        AppLog.info("[Session] \(tag) \(pinned ? "固定展开" : "取消固定")(\(source))")
        if !pinned, collapseOnUnpin, isExpanded {
            Task { @MainActor [weak self] in await self?.collapse() }
        }
    }

    // MARK: - 吸附 / 换边

    /// 吸附结果。**"失败"与"被取代"必须分开。**
    ///
    /// 调用方对 `false` 的处理是 `removeSession`,而被新一轮取代时这个 session 正归新一轮所有:
    /// 删掉它等于把一个**已经藏起来的窗口**从账本上抹掉——窗口还在屏外、alpha 还是 0.01,
    /// 却再没有任何东西管它,连退出时的交还都轮不到它。
    /// 触发路径不刁钻:同一个窗口连着拖两次,第一次的动画(约 350ms)还没跑完第二次就来了
    /// (2026-08-15 Codex 审查发现)。
    enum RescueWriteResult: Equatable {
        case committed
        case failed
    }

    /// 把 RescueStore 的 typed result 接入 session，避免失败写入被当成成功。
    /// 失败时接管路径保持 fail-closed；旧调用方不需要感知存储层错误类型。
    enum RescueWriteIntent {
        case upsert(RescueRecord)
        case migrate(oldWindowID: CGWindowID, oldPID: pid_t, record: RescueRecord)
    }

    var rescueWriteAdapter: ((RescueWriteIntent) -> RescueWriteResult)?

    enum SnapOutcome {
        case snapped
        /// 这一轮自己没做成(解析不到 windowID 等),session 该由调用方回收
        case failed
        /// 被更新的一轮接管,本轮的结论作废;**调用方不得回收 session**
        case superseded
    }

    func snap(to edge: SnapEdge, windowFrame: CGRect, screen: ScreenBox) async -> SnapOutcome {
        guard !isSuspendedForSleep else { return .superseded }
        guard case .floating = placement else { return .failed }
        return await beginManagement(edge: edge, windowFrame: windowFrame, screen: screen)
    }

    /// 已管理窗口重新吸附(换边/重贴):同一 session 内原子完成,身份与救援记录连续
    func resnap(
        to edge: SnapEdge, windowFrame: CGRect, screen: ScreenBox, window: AXElementBox? = nil
    ) async -> SnapOutcome {
        cancelSleepRecovery()
        if isAwaitingAXRecovery {
            // 拖拽采样带来的句柄是这一拍重新解析的,可以安全接管恢复中的旧句柄。
            guard let window else { return .failed }
            windowBox = window
        }
        invalidateRehomeIntent()
        invalidateActiveExpand()
        invalidateActiveCollapse()
        cancelAXRediscovery()
        generation += 1
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        hideMirrorIfLoaded()
        indicator.hide()
        placement = .floating
        applyPinnedState(false)
        return await beginManagement(edge: edge, windowFrame: windowFrame, screen: screen)
    }

    private func beginManagement(edge: SnapEdge, windowFrame: CGRect, screen: ScreenBox) async -> SnapOutcome {
        // prepare
        activeManagementEdge = edge
        let managementGeneration = generation
        defer { if generation == managementGeneration { activeManagementEdge = nil } }
        lockedScreenFrame = screen.full
        lockedScreen = WindowGeometryDriver.screen(forAXFrame: screen.full)
        preferredSize = windowFrame.size
        snappedWindowSize = windowFrame.size
        snappedY = windowFrame.origin.y
        sizeCompatMode = false
        // 期望收纳位是从上面这几个字段算出来的,它们一换,之前累计的轮次就是**针对旧基准**的。
        // 不复位的话:一个正在漂移的窗口被用户拖到另一条边,新基准下的第一次漂移就会把
        // `unresolved` 顶过边界,当场"连续 3 轮没能收回,放弃管理"——而新基准下只过了一轮。
        // 会去重新拖的,恰恰就是那些不服从摆位的 App(`rehome` 一直有这道复位,这条路漏了)
        auditTally = .clean
        lastCorrectionLanded = true

        // 轮次必须在**任何 await 之前**取:下面解析 windowID 要挂起,
        // 期间第二次 resnap 会再把 generation 加一;在挂起之后才读的话,
        // 两轮都会读到同一个新值,于是两个动画同时认为自己是当前轮,一起写位置。
        let gen = generation

        let box = windowBox
        let resolvedID = await AXExecutor.shared.perform(pid: pid, label: "resolveWindowID") {
            PrivateAPI.windowID(for: box.element)
        }
        guard generation == gen else { return .superseded }
        guard let resolvedID else {
            AppLog.warning("⚠️ [Session] \(tag): 无法解析 windowID,放弃吸附")
            return .failed
        }
        // 先记录后隐藏(SPEC §3/§8;含 windowID 迁移)。
        // 写盘失败时必须在任何几何/alpha/placement effect 之前退出。
        guard commitWindowID(resolvedID, frame: windowFrame, screen: screen, edge: edge) == .committed else {
            AppLog.warning("⚠️ [Session] \(tag): 救援记录未落盘,保持窗口可见并放弃接管")
            return .failed
        }

        // effects + verify
        let target = SnapGeometry.collapsedOrigin(edge: edge, windowFrame: windowFrame, screen: screen)
        let landed = await animatePosition(from: windowFrame.origin, to: target, generation: gen)
        guard generation == gen else { return .superseded }
        // 同上:移动没落地就不能把窗口设成隐形。这里更狠——吸附失败会让一个**用户刚拖到
        // 边缘的可见窗口**当场消失,而他并不知道发生了什么。返回 .failed,协调器回收 session,
        // 窗口原样留在他放的位置(2026-08-16 自查)。
        guard landed else {
            AppLog.warning("⚠️ [Session] \(tag) 吸附未落地(目标 App 无响应),放弃接管")
            return .failed
        }
        await reconcileSize(edge: edge, expected: windowFrame.size, screen: screen)
        // `reconcileSize` 里有最多四次 await(读帧、写尺寸、再读、补正提交)。少了这道闸,
        // 期间发生的 detach/resnap 拦不住下面那几行:alpha 会被按回 0.01、placement 会被写成
        // .snapped——而那个窗口此刻可能已经被交还给用户了,于是当场变隐形(同批审查发现)。
        guard generation == gen else { return .superseded }

        relatedSurfaces.prime(primary: resolvedID, visibleFrame: windowFrame)
        // 顺手回读确认 alpha 到底有没有生效(SPEC §3)。**不据此回滚**:
        // 隐藏的真正依据是几何——窗口此刻已经在物理屏之外,alpha 只是去掉那 1pt 的余味。
        // 实测 macOS 27 上跨进程 alpha 是空操作,若因此拒绝吸附,等于把整个功能关掉。
        PrivateAPI.setWindowAlphaVerified(windowID: resolvedID, alpha: 0.01)
        applyRelatedAlpha(0.01)
        setupWindowObserver()

        // 动画所有权:收编成功之后取一次,整个受管期间保持。
        // 放在这里而不是动画之前——第一次吸附的动画由谁做无关紧要,而失败路径
        // 就不必各自记得归还了(取得与 `removeSession` 的归还一一对应)。
        await EnhancedUIOwnership.shared.acquire(pid: pid, bundleID: bundleID, sessionID: id)
        guard generation == gen else { return .superseded }

        // commit
        placement = .snapped(edge)
        showIndicator(edge: edge)
        // 拖拽全程本 App 都在前台,吸附完它仍在前台——而窗口已经不在屏上了
        handOffKeyboardAfterStow()
        AppLog.info("📌 [Session] \(tag) 吸附到 \(edge.rawValue)")
        return .snapped
    }

    /// 尺寸协调(HARDENING §3):尝试恢复一次首选尺寸;目标 App 拒绝则接受实测尺寸并入兼容模式
    func reconcileSize(edge: SnapEdge, expected: CGSize, screen: ScreenBox) async {
        // 本函数里最多四次 await。账本是**跨轮次存活**的状态,写它之前必须确认轮次没翻——
        // 调用方的闸在返回之后才生效,那时污染已经写进去了(2026-08-16 Codex 第九轮)
        let gen = generation
        let isCurrent = { [weak self] in self?.generation == gen }
        guard let verified = await readFrame(), abs(verified.width - expected.width) > 2 else { return }
        guard generation == gen else { return }
        if !sizeCompatMode {
            await writeSize(preferredSize)
            guard generation == gen else { return }
            if let recheck = await readFrame(), abs(recheck.width - preferredSize.width) <= 2 {
                guard generation == gen else { return }   // 尺寸也是期望位的基准,同样不能跨轮次写
                snappedWindowSize = preferredSize
                let corrected = SnapGeometry.collapsedOrigin(
                    edge: edge,
                    windowFrame: CGRect(origin: CGPoint(x: 0, y: snappedY), size: preferredSize),
                    screen: screen
                )
                let landed = await commitPosition(corrected, isCurrent: isCurrent)
                guard generation == gen else { return }
                lastCorrectionLanded = landed
                if landed {
                    AppLog.info("🔧 [Session] \(tag) 首选尺寸已恢复")
                } else {
                    // 尺寸改了但补正位没落地 = 窗口按**旧宽度**算的收纳位停着,多出来的那截
                    // 直接留在屏上。转兼容轮询让审计早一拍接手,别等常规节拍
                    enterCompatPolling(reason: "首选尺寸恢复后补正位未落地")
                    AppLog.warning("⚠️ [Session] \(tag) 首选尺寸已恢复,但补正收纳位未落地")
                }
                return
            }
            sizeCompatMode = true
            AppLog.info("🔧 [Session] \(tag) 拒绝首选尺寸,进入尺寸兼容模式")
        }
        // 兼容模式:接受实测尺寸,按新宽度重发隐藏位(一次,不无限对抗)
        if let observed = await readFrame() {
            guard generation == gen else { return }
            snappedWindowSize = observed.size
            let corrected = SnapGeometry.collapsedOrigin(
                edge: edge,
                windowFrame: CGRect(origin: CGPoint(x: 0, y: snappedY), size: observed.size),
                screen: screen
            )
            AppLog.info("🔧 [Session] \(tag) 接受实测宽度 \(Int(observed.width)),补正隐藏位")
            // 这里也要记进账本:审计下一轮看见的漂移,起因是**我们刚推的这一下没送到**,
            // 不是有人在跟我们抢。少记只会推迟"判成外部意图",那是保守方向;
            // 多记会把用户没要求过的窗口交还出去,那才是伤人的方向
            let landed = await commitPosition(corrected, isCurrent: isCurrent)
            guard generation == gen else { return }
            lastCorrectionLanded = landed
            if !landed {
                enterCompatPolling(reason: "兼容模式补正位未落地")
                AppLog.warning("⚠️ [Session] \(tag) 补正隐藏位未落地,窗口可能露出一截")
            }
        }
    }

    // MARK: - 展开 / 折叠

    func expand(
        activate: Bool = true, afterReveal: Bool = false, pinOnSuccess: Bool = false,
        untimedReveal: Bool = false
    ) async {
        guard !isSuspendedForSleep else {
            queueAXExpand(activate: activate, afterReveal: afterReveal, pinOnSuccess: pinOnSuccess,
                          untimedReveal: untimedReveal)
            generation += 1
            return
        }
        guard !isAwaitingAXRecovery else {
            queueAXExpand(activate: activate, afterReveal: afterReveal, pinOnSuccess: pinOnSuccess,
                          untimedReveal: untimedReveal)
            // 用户此刻就在等这个窗口:当场重发现,不等下一拍审计(也不吃审计的退避)
            retryAXRediscoveryIfNeeded()
            return
        }
        if case .expanded(let collapsingEdge) = placement, invalidateActiveCollapse() {
            generation += 1
            placement = .snapped(collapsingEdge)
        }
        guard case .snapped = placement else { return }
        // 显式叫回真窗口时,镜像不再是主视图;立即停掉常驻镜像,
        // 不要等身份刷新和其它 await 结束后才清理。
        hideMirrorIfLoaded()
        let incoming = ExpandRecoveryIntent(
            isPending: true, afterReveal: afterReveal, activate: activate, pinOnSuccess: pinOnSuccess,
            untimedReveal: untimedReveal
        )
        if let active = activeExpand {
            activeExpand?.intent = active.intent.merged(with: incoming)
            return
        }
        nextExpandToken &+= 1
        let expandToken = nextExpandToken
        activeExpand = ActiveExpand(token: expandToken, intent: incoming)
        defer {
            if activeExpand?.token == expandToken { activeExpand = nil }
        }
        // 同边缘的其他窗口先收起来:两个展开的窗口会叠在一起,谁也用不成
        await onWillExpand?(self)
        guard activeExpand?.token == expandToken else { return }
        guard case .snapped(let edge) = placement, let screen = lockedScreenBox else { return }
        generation += 1
        let gen = generation
        relatedSurfaces.invalidate()
        // 展开过程中指示条仍在边缘作为稳定入口。它不能在
        // AX 刷新前被隐藏,否则 orderOut 会产生 mouseExited,取消本次 hover 展开。
        showIndicator(edge: edge)

        await refreshWindowIdentity(edge: edge)
        // 身份刷新里有两次 await;期间 detach/resnap 会换轮次,而那时 refreshWindowIdentity
        // 自己已经提前返回了。少了这道闸,旧的 expand 会继续把 placement 写成
        // .expanded,随后动画因轮次过期不再写入并提前返回——留下"状态说展开、没有看守、
        // 窗口没动"的三重不一致(2026-08-16 Codex 第六轮)
        guard generation == gen, activeExpand?.token == expandToken else { return }
        guard let windowID else {
            // 身份不可得:回滚为收纳态并恢复指示条入口
            applyPinnedState(false)
            showIndicator(edge: edge)
            return
        }

        placement = .expanded(edge)
        // 上面那次 showIndicator 发生在 placement 仍为 snapped 时,这里只收起
        // 收纳代理;展开后的透明区域必须让真实窗口穿透,不能留下图标。
        indicator.hide()
        let currentFrame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        let target = SnapGeometry.expandedOrigin(edge: edge, windowFrame: currentFrame, visibleFrame: screen.visible)
        let fallbackOrigin = SnapGeometry.collapsedOrigin(edge: edge, windowFrame: currentFrame, screen: screen)
        let origin = WindowSurfaces.bounds(of: windowID)
            .flatMap { let p = $0.origin; return p.x.isFinite && p.y.isFinite ? p : nil } ?? fallbackOrigin
        let backend = AppConfig.shared.windowAnimationBackend
        let slideAnimationEnabled = AppConfig.shared.isSlideAnimationEnabled
        let animationPlan = await geometry.resolveAnimationPlan(
            backend: backend,
            slideAnimationEnabled: slideAnimationEnabled
        )
        guard generation == gen, activeExpand?.token == expandToken else { return }
        if !animationPlan.usesProxy {
            PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
            applyRelatedAlpha(1.0)
        }

        // **前台切换在滑动之前。** 原先它排在 `animatePosition` 之后,于是整段滑动期间
        // App 都没被激活——用户唤起一个窗口,要等它滑完(慢 App 上可达一秒)前台才跟过来。
        //
        // `activate()` 不碰 AX,提前不占滑动的预算;窗口级的 kAXMain/kAXFocused 仍留在
        // 滑完之后写——那一下要走 AX 串行道,提到前面会给每一帧的位置写让路。
        sessionLifecycleTrace(
            "expand.begin tag=\(tag) gen=\(gen) token=\(expandToken) window=\(windowID) edge=\(edge.rawValue) origin=\(sessionPointDescription(origin)) target=\(sessionPointDescription(target)) plan=\(String(describing: animationPlan))"
        )
        if activeExpandIntent.activate {
            onWillSelfActivate?(pid)
            NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        }
        let landed: Bool
        if animationPlan.usesProxy {
            landed = await animateWithProxy(
                windowID: windowID,
                from: origin,
                to: target,
                size: currentFrame.size,
                screen: screen,
                generation: gen,
                revealing: true,
                animationPlan: animationPlan,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.generation == gen && self.activeExpand?.token == expandToken
                }
            )
        } else {
            landed = await animatePosition(
                from: origin,
                to: target,
                generation: gen,
                plan: animationPlan
            )
        }
        sessionLifecycleTrace(
            "expand.result tag=\(tag) gen=\(gen) token=\(expandToken) window=\(windowID) landed=\(landed) current=\(generation == gen && activeExpand?.token == expandToken)"
        )
        // 滑动期间被反向操作/释放抢走(collapse、detach、窗口消失)→ 交给新持有者收尾
        guard generation == gen, activeExpand?.token == expandToken else { return }
        // **终点没落地就不能说自己展开了。** lane 卡死时那次权威提交会被放弃,窗口留在
        // 收起位;若照旧把 placement 记成 .expanded 并起看守,就成了"状态说开着、
        // 窗口在屏外",而这种不一致连救援都不会触发(2026-08-16 Codex 第四轮 → 第五轮改法)。
        // 回滚成收纳态并把指示条放回来:用户至少还有那条可以再点一次。
        guard landed else {
            placement = .snapped(edge)
            applyPinnedState(false)
            if animationPlan.usesProxy {
                PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
                applyRelatedAlpha(1.0)
            }
            // **alpha 故意不按回 0.01。** 滑动开始前它已被设成 1.0,而此刻窗口多半停在
            // 半路上——把它按回接近全透明,等于在屏幕上留一块看不见却占着位置的区域,
            // 比"卡住但看得见"糟得多。收纳态的几何由审计层纠正(它本来就负责把偏离
            // 收纳位的窗口推回去),纠正到位后那 1pt 是不透明还是半透明,用户分辨不出。
            // 诚实优先于状态整洁:一个没能打开的窗口应当看得见,而不是隐身(2026-08-16 自查)。
            showIndicator(edge: edge)
            // **前台已经切过去了,得交还。** 这条路径在滑动之前就 `activate()` 了目标 App
            // (为了让唤回一开始就切前台),而现在窗口没能出来——于是前台停在一个
            // 窗口还在屏外的 App 上,用户此刻打的字正落进那个看不见的窗口。
            // 收纳的两条出口都调了这个交还,这条新的回滚路径当初漏了(2026-08-16 自查)。
            if activeExpandIntent.activate { handOffKeyboardAfterStow() }
            AppLog.warning("⚠️ [Session] \(tag) 展开未落地(目标 App 无响应),已回到收纳态")
            await expandDidNotLand { self.generation == gen && self.activeExpand?.token == expandToken }
            return
        }
        collapseNotLandedStreak = 0
        // 几何落地不等于用户意图仍然有效。展开期间如果用户已经切到另一个 App,
        // 只完成窗口移动,不要在动画尾部把焦点抢回目标 App;否则会出现"先切走、
        // 动画结束又被拉回来"的双跳。generation/token 只能保护 Ledge 自己的任务,
        // 这里还必须检查用户此刻的 frontmost 选择。
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if activeExpandIntent.activate,
           FocusIntentPolicy.shouldWriteExpandFocus(expectedPID: pid, frontmostPID: frontmostPID) {
            // Protect the queued setters, not just the state updates after
            // the await. Collapse/resnap invalidates this gate synchronously.
            let focusGate = beginFocusHandoff()
            defer { endFocusHandoff(focusGate) }
            let focused = await AppFocusProbe.focus(
                windowBox, pid: pid, expectedWindowID: windowID, gate: focusGate
            )
            guard generation == gen, activeExpand?.token == expandToken else { return }
            if !focused {
                // 上一轮把 focus 改成返回真实结果,却只接了 SessionCoordinator+Reveal 那两处,
                // 这第三处照旧丢弃——窗口已经滑出来、日志报"展开"成功,而键盘可能还留在
                // 屏外那个收纳窗口里,用户打的字看不见(2026-08-16 Codex 第四轮抓到:
                // "只修一半"这个形状我今天已经犯过两次)
                AppLog.warning("⚠️ [Session] \(tag) 已展开,但键盘焦点没能交过来,输入可能仍进屏外窗口")
            }
        } else if activeExpandIntent.activate {
            sessionLifecycleTrace(
                "expand.focus.skip tag=\(tag) expectedPID=\(pid) frontmostPID=\(frontmostPID.map(String.init) ?? "nil")"
            )
            AppLog.info("ℹ️ [Session] \(tag) 展开完成,用户已切换前台,跳过焦点回写")
        }
        // focus 是展开末尾最后一个异步边界。期间若换边/重吸附/释放,旧任务不得取消新一轮
        // 的 expanded watch,否则窗口虽然可见,离开检测和 pin 按钮会一起失效。
        guard generation == gen, activeExpand?.token == expandToken else { return }
        if activeExpandIntent.pinOnSuccess {
            applyPinnedState(true)
        }
        expandedAt = CACurrentMediaTime()
        startExpandedWatch(
            edge: edge, expandedOrigin: target, size: snappedWindowSize,
            afterReveal: activeExpandIntent.afterReveal,
            untimedReveal: activeExpandIntent.untimedReveal
        )
        AppLog.info(
            "📖 [Session] \(tag) 展开"
                + (activeExpandIntent.untimedReveal ? "(外部唤回,宽限不限时)"
                   : activeExpandIntent.afterReveal ? "(显式唤回,宽限 \(Self.revealGrace)s)" : "")
        )
    }

    /// 时长只认设置页那一个值(经距离系数折算)。曾经按"手势有多急"再乘一道
    /// ×1.0–1.5(`GestureUrgency`,已删):同一个 220ms 设定,甩得慢就变成 330ms,
    /// 再叠上距离系数能到 528ms。用户设了一个数却拿不到那个数,而且快慢取决于
    /// 鼠标怎么挥——不可预测本身就是问题,再"跟手"也补不回来(2026-08-15 用户判定)。
    @discardableResult
    func collapse(reason: CollapseReason = .automatic) async -> CollapseResult {
        guard case .expanded(let edge) = placement else { return .notStarted }
        guard !isPinned || reason.mayOverridePin else { return .notStarted }
        guard !isSuspendedForSleep else {
            pendingAXRecovery = .collapse
            generation += 1
            return .deferred
        }
        guard !isAwaitingAXRecovery else {
            pendingAXRecovery = .collapse
            retryAXRediscoveryIfNeeded()
            return .deferred
        }
        guard let screen = lockedScreenBox else { return .failed }
        guard activeCollapseToken == nil else { return .notStarted }
        nextCollapseToken &+= 1
        let collapseToken = nextCollapseToken
        activeCollapseToken = collapseToken
        defer {
            if activeCollapseToken == collapseToken {
                activeCollapseToken = nil
            }
        }
        // 折叠接管正在进行的展开;旧展开的 defer 通过 token 校验,不会清掉新请求的状态。
        invalidateActiveExpand()
        cancelAXRediscovery()
        // 只有真正执行收起时才解除固定。普通入口不能越过上面的 pinned 闸门;
        // 生命周期/AX 恢复的强制收起则必须先清掉固定状态,再提交收起事务。
        // 同时立即同步两个取消固定入口,不等下一次 watch 采样。
        applyPinnedState(false)
        pinControl.hide()
        expandedWatchSnapshot = nil
        generation += 1
        let gen = generation
        relatedSurfaces.invalidate()
        // 不能 cancel expandedWatchTask:collapse 正是从它内部调用的,取消等于自杀,
        // 会让后续所有 Task.sleep 立即抛 CancellationError。generation 变化已足够让它退出。
        await refreshWindowIdentity(edge: edge)
        guard generation == gen, activeCollapseToken == collapseToken else { return .superseded }
        let currentFrame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        let expandedOrigin = SnapGeometry.expandedOrigin(edge: edge, windowFrame: currentFrame, visibleFrame: screen.visible)
        guard let windowID else {
            // 身份不可得:保持展开态并恢复离开检测,不得盲目隐藏
            startExpandedWatch(edge: edge, expandedOrigin: expandedOrigin, size: snappedWindowSize)
            return .failed
        }

        let target = SnapGeometry.collapsedOrigin(edge: edge, windowFrame: currentFrame, screen: screen)
        let collapseOrigin = WindowSurfaces.bounds(of: windowID)
            .flatMap { let p = $0.origin; return p.x.isFinite && p.y.isFinite ? p : nil } ?? expandedOrigin
        let backend = AppConfig.shared.windowAnimationBackend
        let slideAnimationEnabled = AppConfig.shared.isSlideAnimationEnabled
        let animationPlan = await geometry.resolveAnimationPlan(
            backend: backend,
            slideAnimationEnabled: slideAnimationEnabled
        )
        guard generation == gen, activeCollapseToken == collapseToken else { return .superseded }
        sessionLifecycleTrace(
            "collapse.begin tag=\(tag) gen=\(gen) token=\(collapseToken) window=\(windowID) edge=\(edge.rawValue) origin=\(sessionPointDescription(collapseOrigin)) target=\(sessionPointDescription(target)) plan=\(String(describing: animationPlan))"
        )
        let landed: Bool
        if animationPlan.usesProxy {
            landed = await animateWithProxy(
                windowID: windowID,
                from: collapseOrigin,
                to: target,
                size: currentFrame.size,
                screen: screen,
                generation: gen,
                revealing: false,
                animationPlan: animationPlan,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.generation == gen && self.activeCollapseToken == collapseToken
                }
            )
        } else {
            landed = await animatePosition(
                from: collapseOrigin,
                to: target,
                generation: gen,
                plan: animationPlan,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return self.generation == gen && self.activeCollapseToken == collapseToken
                }
            )
        }
        sessionLifecycleTrace(
            "collapse.result tag=\(tag) gen=\(gen) token=\(collapseToken) window=\(windowID) landed=\(landed) current=\(generation == gen && activeCollapseToken == collapseToken)"
        )
        // 滑动期间被反向操作/释放抢走(expand、detach、窗口消失)→ 绝不能继续把窗口设成透明
        guard generation == gen, activeCollapseToken == collapseToken else { return .superseded }
        // **没落地就绝不能设透明。** 下面那段注释的前提是"隐藏已经由几何完成——窗口早就
        // 去了物理屏外";目标 App 卡住、权威提交被放弃时这个前提不成立,窗口还在屏幕中间,
        // 而 alpha 0.01 会当场把它变成一块看不见却占位的区域——比不收起糟得多。
        // 保持展开态并把看守挂回去:用户看得见它,也还能再收一次(2026-08-16 自查,
        // 与 expand 的回滚同一形状;那处修了,这处当时漏了)。
        guard landed else {
            return await collapseDidNotLand(edge: edge, expandedOrigin: expandedOrigin) {
                self.generation == gen && self.activeCollapseToken == collapseToken
            }
        }
        collapseNotLandedStreak = 0
        await reconcileSize(edge: edge, expected: currentFrame.size, screen: screen)
        // `reconcileSize` 里最多四次 await。少了这道闸,期间发生的 expand/detach 拦不住下面
        // 那几行:窗口刚被展开或交还,旧的 collapse 却把它设成 alpha 0.01、placement 写成
        // .snapped——`beginManagement` 那条路早就补过同一道闸,这条一直漏着
        // (2026-08-16 Codex 第八轮)
        guard generation == gen, activeCollapseToken == collapseToken else { return .superseded }

        // alpha 是尽力而为,**不作为收起成不成立的依据**(SPEC §3)。
        // 隐藏此刻已经由几何完成——窗口早在上面那次滑动里去了物理屏外。
        // 旧代码在这里失败即回滚成展开态,那是"alpha 是主链路"时代的规则:
        // 它会把一个已经收好的窗口又跳回屏幕中间。实测该分支从未触发(跨进程 alpha
        // 恒返回成功,只是不生效),留着只是个会伤人的死角。
        _ = PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 0.01)
        applyRelatedAlpha(0.01)
        placement = .snapped(edge)
        showIndicator(edge: edge)
        handOffKeyboardAfterStow()
        AppLog.info("📕 [Session] \(tag) 折叠")
        return .completed
    }

    /// 窗口刚被挪到屏外。此时若本 App 仍在前台,它那个已经看不见的 key window 依然收着键盘——
    /// 用户吸附完顺手打字,字就无声无息地进了屏幕外面(2026-08-08 实测)。
    ///
    /// 收纳的每条出口都必须调用它:`collapse()` 与首次吸附都会让窗口消失,漏一条就漏一种情形。
    func handOffKeyboardAfterStow() { // ← Teardown 扩展的恢复失败路径也需要交还前台
        guard !isSuspendedForSleep else { return }
        let gen = generation
        guard let snapshot = onWillScheduleKeyboardHandOff?(self) else {
            sessionLifecycleTrace("handoff.skip tag=\(tag) reason=noSnapshot")
            return
        }
        sessionLifecycleTrace(
            "handoff.schedule tag=\(tag) gen=\(gen) epoch=\(snapshot.activationEpoch) "
                + "history=\(snapshot.history) placement=\(String(describing: placement)) "
                + "frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")"
        )
        Task { @MainActor [weak self] in
            // 等一拍再判定。收起常常正是"用户点了别的 App"引发的,而那一次点击的激活
            // 要几十毫秒才落地——此刻前台名义上还是本 App。抢在它落地之前交还,
            // 会把用户送到**历史里的**那个 App 而不是他刚点的那个(实测点 X 却落到 Brave)。
            do { try await Task.sleep(for: Self.frontYieldSettle) } catch { return }
            guard let self, self.generation == gen else {
                sessionLifecycleTrace("handoff.cancelled tag=\(self?.tag ?? "deallocated") gen=\(gen)")
                return
            }   // 期间又展开了 → 不该交还
            sessionLifecycleTrace(
                "handoff.fire tag=\(self.tag) gen=\(gen) epoch=\(snapshot.activationEpoch) "
                    + "placement=\(String(describing: self.placement)) "
                    + "frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil")"
            )
            await self.onNeedsKeyboardHandOff?(snapshot)
        }
    }

    /// Begin a focus write tied to this session generation (expand or handoff).
    /// The caller owns the await; the session invalidates it when its state moves.
    func beginFocusHandoff() -> FocusWriteGate {
        focusHandoffGate?.invalidate()
        let gate = FocusWriteGate()
        focusHandoffGate = gate
        return gate
    }

    func endFocusHandoff(_ gate: FocusWriteGate) {
        if focusHandoffGate === gate {
            focusHandoffGate = nil
        }
        gate.invalidate()
    }

    // MARK: - 展开态离开检测(鼠标位置轮询仅存在于 expanded 生命周期内,SPEC §5)

    /// `afterReveal` = 本次展开由显式唤回触发,走 SPEC §7 的三段式:
    /// 用户点 Dock 时鼠标停在屏幕下方、离窗口十万八千里,普通移出规则会让窗口立刻缩回去。
    /// 决策全在 ExpandedWatchPolicy(纯 reducer,可单测),这里只负责采样与执行。
    func startExpandedWatch(
        edge: SnapEdge,
        expandedOrigin: CGPoint,
        size: CGSize,
        afterReveal: Bool = false,
        untimedReveal: Bool = false,
        snapshot: ExpandedWatchPolicy.Snapshot? = nil,
        startDelay: Duration = .zero
    ) {
        guard !isSuspendedForSleep else { return }
        expandedWatchTask?.cancel()
        expandedWatchEpoch += 1
        let epoch = expandedWatchEpoch
        let gen = generation
        let initialRect = CGRect(origin: expandedOrigin, size: size)
        var policy = ExpandedWatchPolicy(
            afterReveal: afterReveal,
            grace: Self.revealGrace(untimed: untimedReveal),
            dwell: Self.collapseDwell,
            snapshot: snapshot
        )
        policy.setPinned(isPinned)
        expandedWatchSnapshot = policy.snapshot
        let ownPID = pid
        // 一个 session 的 App 是固定的,取色也就固定。留在循环里的话每 100ms
        // 新建一次 NSRunningApplication 并取一次图标,只为拿回同一个缓存值
        let tint = IconTint.of(NSRunningApplication(processIdentifier: pid))
        expandedWatchTask = Task { @MainActor [weak self] in
            // 循环退出 = 不再是展开态(收起、换轮、交还、被顶掉),按钮此刻必须消失。
            // 写在这一处而不是散在八个 `expandedWatchTask?.cancel()` 和十个
            // `indicator.hide()` 旁边:那种"加一个状态就要记得在 N 个地方同步"的形状,
            // 今天已经现形过两次(改签名漏调用点),这里不再复制一次
            defer { if self?.expandedWatchEpoch == epoch { self?.pinControl.hide() } }
            // 收起连续落空后的推迟(`collapseDidNotLand`):这段时间不采样,也就不会再发起收起
            if startDelay > .zero {
                do { try await Task.sleep(for: startDelay) } catch { return }
            }
            var lastBounds: CGRect?
            var boostUntil: TimeInterval = 0
            while let self, !Task.isCancelled, self.generation == gen {
                let tickInterval: Duration = Self.monotonicNow() < boostUntil
                    ? .milliseconds(16)
                    : .milliseconds(100)
                do { try await Task.sleep(for: tickInterval) } catch { return }
                guard self.generation == gen else { return }
                // 固定状态可能在等待期间被用户改掉
                policy.setPinned(self.isPinned)
                // 用**当前**几何,不是展开那一刻的:用户可能把展开的窗口拖走或改了大小,
                // 拿旧矩形算"鼠标在不在窗内"会得出反的结论。单窗口直读,零 AX IPC。
                // AX 句柄重建可能迁移 windowID;每拍读取当前身份,避免图钉继续追旧窗口。
                let now = Self.monotonicNow()
                let liveBounds = self.windowID.flatMap { WindowSurfaces.bounds(of: $0) }
                if let liveBounds {
                    if let previous = lastBounds, previous != liveBounds {
                        boostUntil = now + 0.30
                    }
                    lastBounds = liveBounds
                }
                let rect = liveBounds ?? initialRect
                let mouseAX = ScreenGeometry.mouseLocationAX()
                let screenBox = self.lockedScreenBox
                let appKitScreenFrame = self.lockedScreen?.frame
                // 窗口被隐藏/最小化/切到别的 Space 时 liveBounds 为 nil，不得把图钉悬空画在初始位置上
                let pinFrames = liveBounds != nil
                    ? screenBox.flatMap { SnapGeometry.pinControlLayout(edge: edge, window: rect, screen: $0.visible) }
                    : nil
                // 展开态只保留真实窗口和固定按钮的安全区;收纳图标已在状态提交时隐藏。
                let inside = SnapGeometry.isWithinExpandedReach(
                    mouseAX, window: rect, indicator: nil,
                    edgeTrigger: nil,
                    pinControlSafe: pinFrames?.safe,
                    toleranceX: Self.hoverToleranceX, toleranceY: Self.hoverToleranceY
                )
                if let pinFrames {
                    // 标签整个展开期都露着一小截;靠近才伸出图钉。已固定的伸出由标签自己保持
                    // 安全区比触发区小一圈,落在触发区里就够了
                    let extended = pinFrames.trigger.contains(mouseAX)
                    self.pinControl.update(
                        frames: pinFrames,
                        window: rect,
                        extended: extended,
                        isPinned: self.isPinned,
                        // 窗口宽到外侧挂不下标签时 pinFrames 为 nil,描边也一起不画:
                        // 那种窗口几乎贴满整屏,一圈描边也看不出什么
                        outline: self.isPinned && AppConfig.shared.pinnedWindowOutline,
                        tint: tint,
                        edge: edge,
                        screenAXFrame: screenBox?.full,
                        appKitScreenFrame: appKitScreenFrame
                    )
                } else {
                    self.pinControl.hide()
                }
                let decision = policy.step(
                    now: now, mouseInside: inside,
                    mouseDown: Self.isPrimaryMouseDown,
                    appActive: NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID
                )
                self.expandedWatchSnapshot = policy.snapshot
                if decision == .collapse {
                    await self.collapse()
                    return
                }
            }
        }
    }

    private static func monotonicNow() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    // MARK: - AX effect 工具

    /// 关联表面统一走这里:主窗口身份与当前收纳几何都在 session 手里,
    /// 每个调用点各自拼一遍参数只会拼错
    func applyRelatedAlpha(_ alpha: Float) {
        guard let windowID else { return }
        relatedSurfaces.apply(
            alpha, primary: windowID,
            frameHint: CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        )
    }

    /// 滑动委托给几何驱动;动画的生命周期仍由 session 的 generation 决定
    /// 返回终点提交是否落地。丢帧无所谓,终点没到却报成功不行。
    @discardableResult
    func animatePosition(
        from origin: CGPoint,
        to target: CGPoint,
        generation gen: Int,
        plan: WindowAnimationPlan? = nil,
        isCurrent: (() -> Bool)? = nil
    ) async -> Bool {
        await geometry.animate(
            from: origin, to: target,
            isCurrent: isCurrent ?? { [weak self] in self?.generation == gen },
            plan: plan
        )
    }

    /// 回报落地与否——包装层吞掉它,上面每一处判断就都建立在意图而非真相上。
    /// `patient` 给无人等待的救援路径用:那里重发该做到底,不受手感时限约束。
    @discardableResult
    func commitPosition(
        _ point: CGPoint,
        patient: Bool = false,
        isCurrent: (() -> Bool)? = nil
    ) async -> Bool {
        (await geometry.commit(
            point,
            resendBudget: patient
                ? WindowGeometryDriver.patientResendBudget
                : WindowGeometryDriver.gestureResendBudget,
            isCurrent: isCurrent
        )).landed
    }  // ← 审计扩展所需(Swift 无"跨文件同类型可见",只能放宽到 internal)
    func writeSize(_ size: CGSize) async { await geometry.writeSize(size) }
    func readFrame() async -> CGRect? { await geometry.readFrame() }

    /// 计算镜像面板的输入;悬停和镜像固定必须共用同一套锚点。
    private func mirrorPreviewParameters(
        edge: SnapEdge
    ) -> (
        windowID: CGWindowID,
        windowSize: CGSize,
        anchorAX: CGRect,
        screenAXFrame: CGRect,
        appKitScreenFrame: CGRect?
    )? {
        guard let windowID, let screen = lockedScreenBox else { return nil }
        let windowRect = indicatorSegment.map {
            CGRect(x: 0, y: $0.top, width: snappedWindowSize.width, height: $0.height)
        } ?? CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        let anchorAX = SnapGeometry.indicatorFrame(
            edge: edge,
            windowFrame: windowRect,
            visibleFrame: screen.visible,
            iconSize: CGFloat(AppConfig.shared.indicatorIconSize)
        )
        return (
            windowID: windowID,
            windowSize: snappedWindowSize,
            anchorAX: anchorAX,
            screenAXFrame: screen.full,
            appKitScreenFrame: lockedScreen?.frame
        )
    }

    /// Option-click 的常驻路径:只有捕获流真正启动后才把面板视为已固定。
    func pinMirrorPreview(edge: SnapEdge) {
        guard let preview = mirrorPreviewParameters(edge: edge) else { return }
        guard let reservation = mirror.reservePersistentShow() else { return }
        let app = NSRunningApplication(processIdentifier: pid)
        let appIcon = app?.icon
        let tint = IconTint.of(app)
        let sessionGeneration = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.mirror.showPersistent(
                windowID: preview.windowID,
                windowSize: preview.windowSize,
                anchorAX: preview.anchorAX,
                edge: edge,
                reservation: reservation,
                screenAXFrame: preview.screenAXFrame,
                appKitScreenFrame: preview.appKitScreenFrame,
                appIcon: appIcon,
                tint: tint
            )
            guard self.generation == sessionGeneration, case .snapped = self.placement else {
                if case .started = result { self.mirror.hide() }
                self.indicator.isMirrorPersistent = false
                return
            }
            switch result {
            case .started:
                self.indicator.isMirrorPersistent = true
                AppLog.info("🪟 [Mirror] \(self.tag) 镜像已固定(真窗口保持收纳)")
            case .failed:
                self.indicator.isMirrorPersistent = false
                AppLog.warning("⚠️ [Mirror] \(self.tag) 镜像固定失败(窗口不可捕获或权限已失效)")
            case .superseded:
                self.indicator.isMirrorPersistent = self.isMirrorPersistent
            }
        }
    }

    /// 指示器的源几何(AX 坐标):融合分段优先,否则用窗口自身跨度。
    /// 面板在用户拖动尺寸滑块时用它重新夹图标,不能只记已经缩小后的 icon frame。
    private func indicatorSourceRectAX() -> CGRect? {
        guard lockedScreenBox != nil else { return nil }
        // 融合分段优先:同边缘多窗口时各占一段,否则用窗口自身跨度
        return indicatorSegment.map {
            CGRect(x: 0, y: $0.top, width: snappedWindowSize.width, height: $0.height)
        } ?? CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
    }

    /// 指示器几何共用同一套分段输入,但窗口层面必须分开:
    /// 图标命中区贴可用边,细 rail 贴物理边,两者之间不创建透明顶层窗口。
    private func indicatorFramesAX(
        edge: SnapEdge
    ) -> (icon: CGRect, interaction: CGRect, edgeTrigger: CGRect)? {
        guard let screen = lockedScreenBox,
              let windowRect = indicatorSourceRectAX() else { return nil }
        let icon = SnapGeometry.indicatorFrame(
            edge: edge,
            windowFrame: windowRect,
            visibleFrame: screen.visible,
            iconSize: CGFloat(AppConfig.shared.indicatorIconSize)
        )
        let interaction = SnapGeometry.indicatorHitFrame(
            edge: edge,
            windowFrame: windowRect,
            visibleFrame: screen.visible,
            iconSize: CGFloat(AppConfig.shared.indicatorIconSize)
        )
        let edgeTrigger = SnapGeometry.indicatorEdgeTriggerFrame(
            edge: edge,
            windowFrame: windowRect,
            visibleFrame: screen.visible,
            physicalFrame: screen.full,
            width: CGFloat(AppConfig.shared.indicatorRailWidth)
        )
        return (icon: icon, interaction: interaction, edgeTrigger: edgeTrigger)
    }

    /// 收纳态透明交互区的 AX 矩形。展开态没有收纳代理,因此不参与离开判定。
    func indicatorRectAX() -> CGRect? {
        guard case .snapped(let edge) = placement else { return nil }
        return indicatorFramesAX(edge: edge)?.interaction
    }

    /// 公布给其他 App 的占用段:收着和展开时都是这段贴边触发区。展开时指示条收起来了,
    /// 但窗口仍贴着这段边,所以照样算 Ledge 的
    var edgeTerritoryRail: EdgeTerritoryRail? {
        guard let edge = placement.edge,
              let frame = indicatorFramesAX(edge: edge)?.edgeTrigger,
              !frame.isEmpty else { return nil }
        return EdgeTerritoryRail(edge: edge, expanded: isExpanded, frame: frame, windowID: windowID)
    }

    private func indicatorEdgeTriggerRectAX() -> CGRect? {
        guard case .snapped(let edge) = placement else { return nil }
        return indicatorFramesAX(edge: edge)?.edgeTrigger
    }

    func showIndicator(edge: SnapEdge, ignoreAppHiddenCheck: Bool = false) {
        guard !isSuspendedForSleep else {
            indicator.hide()
            return
        }
        guard case .snapped(let currentEdge) = placement, currentEdge == edge else {
            // The indicator is a proxy for a stowed window. Keep this guard at
            // the single rendering entry point so lifecycle/rehome callbacks
            // cannot resurrect it after expansion.
            indicator.hide()
            return
        }
        guard let frames = indicatorFramesAX(edge: edge),
              let sourceAXFrame = indicatorSourceRectAX(),
              let screen = lockedScreenBox else { return }
        let app = NSRunningApplication(processIdentifier: pid)
        guard ignoreAppHiddenCheck || app?.isHidden != true else {
            indicator.hide()
            return
        }
        indicator.configure(
            edge: edge, appIcon: app?.icon, tint: IconTint.of(app),
            ordinal: indicatorOrdinal, isPinned: isPinned,
            isMirrorPersistent: isMirrorPersistent
        )
        indicator.show(
            axFrame: frames.interaction,
            iconAXFrame: frames.icon,
            edgeTriggerAXFrame: frames.edgeTrigger,
            screenAXFrame: lockedScreenFrame,
            visibleAXFrame: screen.visible,
            sourceAXFrame: sourceAXFrame,
            appKitScreenFrame: lockedScreen?.frame
        )
    }

    /// Snapshot the stable state needed across an update process boundary.
    /// Expanded records keep the exact visible frame; snapped records keep the
    /// pre-hide RescueStore frame when WindowServer no longer reports the hidden
    /// window. The update handoff never replaces RescueStore.
    func captureUpdateHandoff(isTemporary: Bool) -> UpdateHandoffRecord? {
        let handoffPlacement: UpdateHandoffPlacement
        switch placement {
        case .snapped:
            handoffPlacement = .snapped
        case .expanded:
            handoffPlacement = .expanded
        case .floating:
            return nil
        }
        guard let edge = placement.edge,
              let windowID,
              let screenFrame = lockedScreenFrame,
              !isSuspendedForSleep,
              activeManagementEdge == nil,
              activeExpand == nil,
              activeCollapseToken == nil,
              snappedWindowSize.width > 0,
              snappedWindowSize.height > 0,
              snappedWindowSize.width.isFinite,
              snappedWindowSize.height.isFinite,
              snappedY.isFinite else {
            return nil
        }

        let currentFrame = WindowSurfaces.bounds(of: windowID)
        let rescueFrame = rescueStore.load().first {
            $0.windowID == windowID && $0.pid == pid && $0.bundleID == bundleID
        }?.visibleFrame
        let visibleFrame: CGRect
        if handoffPlacement == .expanded {
            guard let currentFrame, Self.isUsable(frame: currentFrame) else { return nil }
            visibleFrame = currentFrame
        } else {
            visibleFrame = rescueFrame ?? currentFrame
                ?? CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        }
        guard Self.isUsable(frame: screenFrame), Self.isUsable(frame: visibleFrame) else {
            return nil
        }
        return UpdateHandoffRecord(
            bundleID: bundleID,
            windowID: windowID,
            pid: pid,
            edge: edge,
            placement: handoffPlacement,
            isPinned: handoffPlacement == .expanded && isPinned,
            screenFrame: screenFrame,
            windowSize: snappedWindowSize,
            snappedY: snappedY,
            visibleFrame: visibleFrame,
            updatedAt: Date().timeIntervalSince1970,
            isTemporary: isTemporary
        )
    }

    /// Rehydrate a single handoff after the old process has visibly returned the
    /// window. Identity and physical-screen checks happen before this method.
    /// Movement is no-activate and the handoff record is consumed by the caller
    /// only after this method returns true.
    func restoreFromUpdateHandoff(
        _ record: UpdateHandoffRecord, screen: ScreenBox, isOwned: @escaping () -> Bool
    ) async -> Bool {
        // Own this restoration before the first suspension. Teardown, sleep and
        // newer intents advance generation and invalidate queued geometry writes.
        generation += 1
        let gen = generation
        guard !Task.isCancelled, isOwned(),
              record.bundleID == bundleID,
              record.pid == pid,
              record.windowID != 0,
              record.screenFrame == screen.full,
              !isSuspendedForSleep,
              Self.isUsable(frame: record.screenFrame),
              Self.isUsable(frame: record.visibleFrame),
              record.windowSize.width > 0,
              record.windowSize.height > 0,
              record.windowSize.width.isFinite,
              record.windowSize.height.isFinite,
              record.snappedY.isFinite else {
            return false
        }

        let isCurrent = { [weak self] in
            guard let self else { return false }
            return self.generation == gen && !self.isSuspendedForSleep && !Task.isCancelled && isOwned()
        }
        let currentFrame = await readFrame()
        guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned(),
              let currentFrame, Self.isUsable(frame: currentFrame) else { return false }

        lockedScreenFrame = record.screenFrame
        lockedScreen = ScreenGeometry.screen(forAXFrame: record.screenFrame)
        snappedWindowSize = record.windowSize
        preferredSize = record.windowSize
        snappedY = record.snappedY
        guard commitWindowID(record.windowID, frame: currentFrame, screen: screen, edge: record.edge) == .committed else {
            return false
        }

        switch record.placement {
        case .snapped:
            await writeSize(record.windowSize)
            guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned() else { return false }
            let stowedOrigin = SnapGeometry.collapsedOrigin(
                edge: record.edge,
                windowFrame: CGRect(origin: CGPoint(x: 0, y: record.snappedY), size: record.windowSize),
                screen: screen
            )
            let landed = await commitPosition(stowedOrigin, patient: true, isCurrent: isCurrent)
            guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned(), landed else { return false }
            placement = .snapped(record.edge)
            isPinned = false
            PrivateAPI.setWindowAlpha(windowID: record.windowID, alpha: 0.01)
            applyRelatedAlpha(0.01)
            setupWindowObserver()
            await EnhancedUIOwnership.shared.acquire(pid: pid, bundleID: bundleID, sessionID: id)
            guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned() else { return false }
            showIndicator(edge: record.edge)
            return true

        case .expanded:
            await writeSize(record.visibleFrame.size)
            guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned() else { return false }
            let landed = await commitPosition(record.visibleFrame.origin, patient: true, isCurrent: isCurrent)
            guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned(), landed else { return false }
            placement = .expanded(record.edge)
            setupWindowObserver()
            PrivateAPI.setWindowAlpha(windowID: record.windowID, alpha: 1.0)
            applyRelatedAlpha(1.0)
            await EnhancedUIOwnership.shared.acquire(pid: pid, bundleID: bundleID, sessionID: id)
            guard generation == gen, !Task.isCancelled, !isSuspendedForSleep, isOwned() else { return false }
            applyPinnedState(record.isPinned)
            startExpandedWatch(
                edge: record.edge,
                expandedOrigin: record.visibleFrame.origin,
                size: record.visibleFrame.size
            )
            showIndicator(edge: record.edge)
            return true
        }
    }

    private static func isUsable(frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.width.isFinite && frame.height.isFinite
            && frame.width > 0 && frame.height > 0
    }

    static var isPrimaryMouseDown: Bool {
        NSEvent.pressedMouseButtons & 1 != 0
    }
}
