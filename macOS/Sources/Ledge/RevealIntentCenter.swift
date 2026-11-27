import AppKit
import ApplicationServices

// 显式唤回的意图系统(SPEC §6):用户点 Dock 图标 / 点通知 / 按 cmd-tab 时,
// 表达的是"我要这个窗口"——吸附窗口必须自动展开,否则 App 激活了却什么都看不见。
//
// 难点是**归因**:"App 激活了"这件事本身不带原因。所以做法是先采样用户动作
// (时刻 + 位置),等 App 激活时再回头问"刚才那一下是不是冲着它去的"。
//
// 主线程路径零 AX(SPEC §12):mouse-down 回调只记时刻和坐标;
// 精确命中(Dock 图标 / 通知横幅)放到后台 lane 做完再**原位补正**样本。
// 样本带 generation:补正回来时若已有更新的样本,旧补正必须丢弃。
@MainActor
final class RevealIntentCenter {
    enum Trigger: String {
        case dock = "Dock 图标"
        case notification = "通知"
        case commandTab = "cmd-tab"

        /// 动作时刻 → 应用激活的最大间隔(SPEC §6 实测校准)
        var lifetime: TimeInterval {
            switch self {
            case .dock, .commandTab: return 0.55
            case .notification: return 1.2   // 横幅消失动画让激活显著滞后
            }
        }
    }

    private struct Sample {
        let generation: UInt64
        let at: Date
        let location: CGPoint      // AX 坐标(左上原点)
        var trigger: Trigger?      // nil = 尚未命中/不是唤回意图
        /// 诊断:后台命中耗时与实际读到的角色。唤回失败是静默的,不留这两个数就无从归因。
        var hitElapsedMS: Int?
        var dockRole: String?
        /// 点的是谁的图标。**归属判定靠它**,不只是诊断(见 `RevealIntentPolicy`)
        var dockBundleID: String?
        /// 命中了通知进程但被 `NotificationHitPolicy` 判否时的现场。
        /// 这条判定唯一怕的是把**真**通知点击挡掉,而那种失败对用户完全静默——
        /// 不把判否的元素几何留下来,回归了也没人知道。
        var notificationMiss: String?
    }

    /// 命中区域候选:通知在不同 macOS 版本由不同进程呈现,一并探
    private static let notificationBundleIDs = [
        "com.apple.notificationcenterui",
        "com.apple.UserNotificationCenter",
    ]

    /// 点击的是**已在前台**的那个 App 的 Dock 图标。前台没有变化,`didActivateApplication`
    /// 永远不会到达,`awaitIntent` 那条路也就永远不会被调用——这一种情形只能由点击本身直接触发。
    var onDockClickOnFrontmostApp: ((String) -> Void)?

    /// 当前是否有受管窗口。无任何收纳/展开窗口时不可能发生唤回,直接跳过全局点击的 AX hit-test。
    var hasManagedSessions: @MainActor () -> Bool

    private var sample: Sample?
    private var generation: UInt64 = 0
    /// 最近一次键盘按下的时刻:鼠标样本必须晚于它,否则可能是键盘引发的激活(SPEC §6)
    private var lastKeyDownAt = Date.distantPast
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    /// 按 bundleID 缓存系统进程 PID；Dock/NotificationCenter 是 LSUIElement 进程，
    /// 不会发 NSWorkspace launch/terminate 通知，每次复用前通过 PID 校验实时存活。
    private var cachedSystemPIDs: [String: pid_t] = [:]

    init(hasManagedSessions: @escaping @MainActor () -> Bool = { true }) {
        self.hasManagedSessions = hasManagedSessions
    }

    func start() {
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { _ in
            MainActor.assumeIsolated { RevealIntentCenterHolder.shared?.noteMouseDown() }
        }
        // cmd-tab 的时刻由键盘事件起算;同时维护 lastKeyDownAt 供鼠标样本排除误判
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { event in
            let isTab = event.keyCode == 48
            let hasCommand = event.modifierFlags.contains(.command)
            MainActor.assumeIsolated {
                RevealIntentCenterHolder.shared?.noteKeyDown(isCommandTab: isTab && hasCommand)
            }
        }
        RevealIntentCenterHolder.shared = self
    }

    func stop() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        mouseMonitor = nil
        keyMonitor = nil
        cachedSystemPIDs.removeAll()
        sample = nil
        RevealIntentCenterHolder.shared = nil
    }

    // MARK: - 采样(主线程,零 AX)

    private func resolvedPID(for bundleID: String) -> pid_t? {
        if let cached = cachedSystemPIDs[bundleID],
           let app = NSRunningApplication(processIdentifier: cached),
           !app.isTerminated,
           app.bundleIdentifier == bundleID {
            return cached
        }
        cachedSystemPIDs.removeValue(forKey: bundleID)
        guard let fresh = Self.runningPID(of: bundleID) else { return nil }
        cachedSystemPIDs[bundleID] = fresh
        return fresh
    }

    private func noteMouseDown() {
        guard hasManagedSessions() else {
            if sample != nil { sample = nil }
            return
        }
        generation += 1
        let gen = generation
        let location = ScreenGeometry.mouseLocationAX()
        // 通知区域判定要用到点所在那块屏的物理 frame。NSScreen 只能在主线程读,
        // 而 `hitTest` 是 nonisolated 的后台路径——所以在这里就取好带过去。
        let screen = ScreenGeometry.boxAX(containing: CGRect(origin: location, size: .zero))?.full
        // 前台归属必须取**按下这一刻**的:它早于本次点击可能引发的任何激活,
        // 于是"点的是已在前台的 App"与"点击导致了激活"由构造互斥,两条路不会重复触发。
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let dockPID = resolvedPID(for: "com.apple.dock")
        let notificationTargets: [(bundleID: String, pid: pid_t)] = Self.notificationBundleIDs.compactMap { id in
            resolvedPID(for: id).map { (id, $0) }
        }
        sample = Sample(generation: gen, at: Date(), location: location, trigger: nil)
        // 精确命中放后台:主线程做 AX hit-test 会把点击回调卡住(PLAN §2 的教训清单)
        Task { @MainActor [weak self] in
            let began = Date()
            let hit = await Self.hitTest(
                at: location,
                screen: screen,
                dockPID: dockPID,
                notificationTargets: notificationTargets
            )
            let elapsed = Int(Date().timeIntervalSince(began) * 1000)
            guard let self, self.sample?.generation == gen else { return }   // 已有更新样本 → 丢弃补正
            self.sample?.hitElapsedMS = elapsed
            self.sample?.dockRole = hit.dockRole
            self.sample?.dockBundleID = hit.dockBundleID
            self.sample?.notificationMiss = hit.notificationMiss
            guard let trigger = hit.trigger else { return }
            self.sample?.trigger = trigger
            if trigger == .dock, let clicked = hit.dockBundleID, clicked == frontmost {
                self.onDockClickOnFrontmostApp?(clicked)
            }
        }
    }

    private func noteKeyDown(isCommandTab: Bool) {
        lastKeyDownAt = Date()
        guard isCommandTab else { return }
        generation += 1
        sample = Sample(generation: generation, at: lastKeyDownAt, location: .zero, trigger: .commandTab)
    }

    // MARK: - 消费

    private static let hitTestWaitSlice: Duration = .milliseconds(25)
    private static let hitTestWaitSlices = 8   // 最多等 200ms

    /// 采样与 App 激活之间只隔几十毫秒,后台命中很可能还没回来。
    /// 样本仍在意图窗口内就短暂等一下——一次竞态不该吃掉用户的唤回动作。
    /// `bundleID` = 此刻被激活、正在问"这次激活是不是冲我来的"的那个 App。
    /// 它是归属判定的输入(`RevealIntentPolicy`),不是日志装饰。
    func awaitIntent(for bundleID: String?) async -> Trigger? {
        if let trigger = consumeIntent(for: bundleID) { return trigger }
        guard let pending = sample, pending.trigger == nil else {
            AppLog.info("🔎 [Intent] 放弃唤回:\(diagnosis(for: bundleID))")
            return nil
        }
        let gen = pending.generation
        for _ in 0..<Self.hitTestWaitSlices {
            do { try await Task.sleep(for: Self.hitTestWaitSlice) } catch { return nil }
            guard sample?.generation == gen else {
                AppLog.info("🔎 [Intent] 放弃唤回:等待命中期间样本被新动作取代")
                return nil
            }
            if let trigger = consumeIntent(for: bundleID) { return trigger }
        }
        AppLog.info("🔎 [Intent] 放弃唤回:\(diagnosis(for: bundleID))")
        return nil
    }

    /// 唤回失败的归因。三种失败今天都收敛成同一个静默 `return`,不拆开就永远查不出是哪一种。
    private func diagnosis(for bundleID: String?) -> String {
        guard let s = sample else { return "没有鼠标/键盘样本——这次激活不是点击或 cmd-tab 引起的" }
        let age = Int(Date().timeIntervalSince(s.at) * 1000)
        if let trigger = s.trigger {
            if !RevealIntentPolicy.canConsume(dockItemBundleID: dockOwner(of: s), activatedBundleID: bundleID) {
                return "样本属于 \(s.dockBundleID ?? "?") 的 Dock 图标,不归 \(bundleID ?? "?")"
            }
            if age > Int(trigger.lifetime * 1000) {
                return "样本已命中「\(trigger.rawValue)」但已过期(\(age)ms > \(Int(trigger.lifetime * 1000))ms)"
            }
            return "样本已命中「\(trigger.rawValue)」但样本时刻早于最近一次按键,按键盘引发的激活排除"
        }
        let hit = s.hitElapsedMS.map { "命中判定 \($0)ms 返回 dockRole=\(s.dockRole ?? "nil")" }
            ?? "命中判定 200ms 内没返回"
        return "样本年龄 \(age)ms,未判定为唤回意图(\(hit))"
            + (s.notificationMiss.map { ";\($0)" } ?? "")
    }

    /// App 激活时回头判定:这次激活是不是由一次显式唤回动作引起的。
    /// 消费即作废——同一个动作不能唤回两次。
    func consumeIntent(for bundleID: String?, at moment: Date = Date()) -> Trigger? {
        guard let current = sample, let trigger = current.trigger else { return nil }
        // 归属先于寿命:点 A 的图标永远不该让 B 弹出来,这跟隔了多久无关。
        // 原先只有寿命这一道,于是"够快"就能串门(SPEC §6)。
        guard RevealIntentPolicy.canConsume(
            dockItemBundleID: dockOwner(of: current), activatedBundleID: bundleID
        ) else { return nil }
        guard moment.timeIntervalSince(current.at) <= trigger.lifetime else { return nil }
        // 鼠标样本必须晚于最近一次键盘按下,排除"键盘操作引发激活"被误算成点击唤回
        if trigger != .commandTab, current.at < lastKeyDownAt { return nil }
        sample = nil
        return trigger
    }

    /// 仅 Dock 触发才带得出"点的是谁的图标";命中读不到 URL 时退回不设限,保持原行为
    private func dockOwner(of sample: Sample) -> String? {
        sample.trigger == .dock ? sample.dockBundleID : nil
    }

    // MARK: - AX 精确命中(后台 lane)

    private struct Hit: Sendable {
        var trigger: Trigger?
        /// Dock 实际读到的角色,仅供失败归因
        var dockRole: String?
        /// 命中的 Dock 图标属于哪个 App。前台态唤回靠它回答"点的是不是**这一个**"
        var dockBundleID: String?
        /// 命中了通知进程却被判否时的现场,仅供失败归因
        var notificationMiss: String?
    }

    private static func hitTest(
        at point: CGPoint,
        screen: CGRect?,
        dockPID: pid_t?,
        notificationTargets: [(bundleID: String, pid: pid_t)]
    ) async -> Hit {
        var hit = Hit()
        if let dockPID {
            let dock = await dockHit(at: point, pid: dockPID)
            hit.dockRole = dock.role
            hit.dockBundleID = dock.bundleID
            if dock.role == "AXDockItem" {
                hit.trigger = .dock
                return hit
            }
        }
        for (bundleID, pid) in notificationTargets {
            // 通知横幅的元素角色跨版本不稳定,不拿角色当判据;位置与元素几何才是(`NotificationHitPolicy`)
            guard let element = await elementHit(at: point, pid: pid) else { continue }
            guard NotificationHitPolicy.isNotificationHit(
                point: point, elementFrame: element.frame, screen: screen
            ) else {
                // 判否只 continue 不 return:横幅由哪个进程呈现跨版本会变,
                // 第一个进程的否决不该替第二个进程做决定
                hit.notificationMiss = "通知区域判否:\(bundleID) role=\(element.role ?? "nil")"
                    + " 元素=\(describe(element.frame)) 点=(\(Int(point.x)),\(Int(point.y)))"
                    + " 屏=\(describe(screen))"
                continue
            }
            hit.trigger = .notification
            return hit
        }
        return hit
    }

    private static func describe(_ rect: CGRect?) -> String {
        guard let rect else { return "读不到" }
        return "(\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height)))"
    }

    private static func runningPID(of bundleID: String) -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
    }

    /// Dock 专用命中:除角色外还读出图标所属 App。
    /// `AXURL` 指向 App bundle(实测 `file:///Applications/WeChat.app/`),比 `AXTitle` 可靠——
    /// 标题是本地化显示名,同名不同 App、改过名的 App 都会对不上。
    private struct DockHit: Sendable {
        var role: String?
        var bundleID: String?
    }

    private static func dockHit(at point: CGPoint, pid: pid_t) async -> DockHit {
        await AXExecutor.shared.perform(pid: pid, label: "intentHitTest") { () -> DockHit in
            let appEl = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(appEl)
            var element: AXUIElement?
            let r = AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &element)
            AXExecutor.shared.noteResult(r, pid: pid, context: "intentHitTest")
            guard r == .success, let element else { return DockHit() }
            // 命中到的是子元素,app 元素上的超时不传播到它(AXUIElement.h)
            AXExecutor.configureTimeout(element)
            var roleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success else {
                return DockHit()
            }
            var urlRef: CFTypeRef?
            AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &urlRef)
            let bundleID = (urlRef as? URL).flatMap { Bundle(url: $0)?.bundleIdentifier }
            return DockHit(role: roleRef as? String, bundleID: bundleID)
        } ?? DockHit()
    }

    /// 命中到的元素本身(不是它所属的窗口):横幅可能自成一个窗口,也可能画在通知中心
    /// 那个铺满整屏的宿主窗口里——只有元素**自己**的几何在两种结构下都说得准。
    private struct ElementHit: Sendable {
        var role: String?
        var frame: CGRect?
    }

    private static func elementHit(at point: CGPoint, pid: pid_t) async -> ElementHit? {
        await AXExecutor.shared.perform(pid: pid, label: "intentHitTest") { () -> ElementHit? in
            let appEl = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(appEl)
            var element: AXUIElement?
            let r = AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &element)
            AXExecutor.shared.noteResult(r, pid: pid, context: "intentHitTest")
            guard r == .success, let element else { return nil }
            // 同上:命中到的子元素不继承 app 元素的超时,而这之后还要读 role 与几何
            AXExecutor.configureTimeout(element)
            var roleRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success else {
                return nil
            }
            return ElementHit(role: roleRef as? String, frame: frame(of: element))
        }
    }

    /// 在 AX lane 的 @Sendable 闭包里读,不能带 MainActor 隔离
    private nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else { return nil }
        guard CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        var s = CGSize.zero
        let posValue = unsafeBitCast(posRef, to: AXValue.self)
        let sizeValue = unsafeBitCast(sizeRef, to: AXValue.self)
        guard AXValueGetValue(posValue, .cgPoint, &p),
              AXValueGetValue(sizeValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }
}

/// 全局 monitor 闭包无法直接捕获 @MainActor 实例,经此桥接(与 SessionCoordinatorHolder 同构)
@MainActor
enum RevealIntentCenterHolder {
    static var shared: RevealIntentCenter?
}
