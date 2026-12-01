import AppKit
import ApplicationServices

// 运行时协调器(PLAN §3):allowlist 管理、拖拽吸附检测(实时预览 + 松手确认,SPEC §4)、
// session 生命周期、启动救援重放。
// HARDENING §1/§2:拖拽状态由 DragTracker(纯 reducer)裁决,每轮唯一 generation;
// 所有探测在 await 前后校验 generation,过期结果丢弃。
// HARDENING §3:sessions 以稳定 SessionID 为主键,windowID 只是可更新的二级索引。

@MainActor
final class SessionCoordinator {
    let rescueStore = RescueStore()  // ← 跨文件扩展所需
    let updateHandoffStore = UpdateHandoffStore()
    lazy var rescueReplayer = RescueReplayer(store: rescueStore) { [weak self] windowID in  // ← 跨文件扩展所需
        self?.windowIndex[windowID] != nil
    }
    var sessions: [UUID: WindowSession] = [:] {  // ← 跨文件扩展所需
        didSet {
            EdgeTerritoryPublisher.shared.setNeedsPublish()
            if oldValue.isEmpty, !sessions.isEmpty, started, !isSystemSleeping, !isShuttingDown {
                startAudit()
            }
        }
    }
    var windowIndex: [CGWindowID: UUID] = [:]  // ← 跨文件扩展所需
    private var eventMonitor: Any?
    private var updateHandoffReplayTask: Task<Void, Never>?
    private var windowControlReconcileTask: Task<Void, Never>?
    /// `windowControlChanged` 也由滑块共用;只在 EUI 开关真的变化时重放所有权。
    private var lastEnhancedUIOwnershipSetting: Bool?
    /// A settings event that arrives while the drain task is awaiting AX or a
    /// geometry transaction must trigger another pass instead of being lost.
    private var windowControlOwnershipReconcileRequested = false
    private var windowControlReconcileGeneration: UInt64 = 0
    var started = false
    var isShuttingDown = false
    /// `setNeedsEdgeGroupRefresh` 已登记、还没跑
    var edgeGroupRefreshScheduled = false  // ← 跨文件扩展所需
    var isSystemSleeping = false
    var lifecycleEpoch: UInt64 = 0
    // Shared only by coordinator-originated focus writes, not session handoffs.
    var lifecycleFocusGate = FocusWriteGate()

    // MARK: - 生命周期

    func start() {
        guard !started, !isShuttingDown else { return }
        started = true
        isShuttingDown = false
        isSystemSleeping = false
        lastEnhancedUIOwnershipSetting = AppConfig.shared.ownsEnhancedUserInterface
        windowControlOwnershipReconcileRequested = false
        lifecycleFocusGate = FocusWriteGate()
        let territory = EdgeTerritoryPublisher.shared
        territory.source = { [weak self] in
            self?.sessions.values.compactMap(\.edgeTerritoryRail) ?? []
        }
        territory.railWidth = { AppConfig.shared.indicatorRailWidth }
        territory.startObserving([
            NSApplication.didChangeScreenParametersNotification, AppConfig.indicatorAppearanceChanged,
        ])
        territory.setNeedsPublish()
        let neighbor = EaveTerritoryReader.shared
        neighbor.onChange = { [weak self] in self?.refreshEdgeGroups() }
        neighbor.onPanelOpened = { [weak self] panel in self?.collapseExpanded(beside: panel) }
        neighbor.start()
        rescueReplayer.replay()
        // 拖拽吸附:释放为权威触发(SPEC §4)。窗口拖拽期间 mouseUp 可能被 WindowServer
        // 消费而不派发给全局监听,故用 dragged 事件驱动 + 按钮释放短促轮询双保险;
        // 空闲时(无拖拽)零轮询。
        dragController.hasManagedSession = { [weak self] pid in
            self?.sessions.values.contains(where: { $0.pid == pid }) ?? false
        }
        dragController.isManagedWindow = { [weak self] windowID in
            self?.windowIndex[windowID] != nil
        }
        dragController.onDrop = { [weak self] drop in
            guard let self, !self.isSystemSleeping else { return }
            let epoch = self.lifecycleEpoch
            Task { @MainActor [weak self] in
                guard let self, !self.isSystemSleeping, self.lifecycleEpoch == epoch else { return }
                await self.applyDrop(drop)
            }
        }
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .leftMouseDragged]) { event in
            let isDrag = event.type == .leftMouseDragged
            MainActor.assumeIsolated {
                guard let owner = SessionCoordinatorHolder.shared, !owner.isSystemSleeping else { return }
                let controller = owner.dragController
                if isDrag {
                    controller.noteDragInProgress()
                } else {
                    controller.handleDragEnd(reason: "mouseUp")
                }
            }
        }
        SessionCoordinatorHolder.shared = self
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        // 崩溃后重启的 App 会把窗口恢复到收纳位(SPEC §8,2026-08-10 实测)
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appLaunched(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        // 外部唤回(SPEC §6.1):别的 App 明说要哪个窗口(契约见 ExternalReveal.swift)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(externalRevealRequested(_:)),
            name: ExternalReveal.notificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        // 显式唤回(SPEC §6):激活是结果,原因要靠意图采样回溯
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        // 播种激活历史。刚启动时它是空的,而拖拽吸附又会把目标 App 自己顶到前台——
        // 于是历史里只有它一个,第一次吸附找不到可交还的对象,键盘照样落进屏外窗口(实测)。
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            FrontYieldPolicy.record(front, into: &activationHistory)
        }
        intentCenter.hasManagedSessions = { [weak self] in
            !(self?.sessions.isEmpty ?? true)
        }
        intentCenter.onDockClickOnFrontmostApp = { [weak self] bundleID in
            guard let self, !self.isSystemSleeping else { return }
            self.revealFromDockWithoutActivation(bundleID)
        }
        intentCenter.start()
        startLifecycleObservers()
        hotkey.onTrigger = { [weak self] binding in
            guard self?.isSystemSleeping == false else { return }
            switch binding {
            case .reveal: self?.handleHotkey()
            case .stow: self?.stowFrontmostWindow()
            }
        }
        hotkey.reload()
        NotificationCenter.default.addObserver(
            self, selector: #selector(hotkeySettingsChanged),
            name: AppConfig.hotkeyChanged, object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowControlSettingsChanged),
            name: AppConfig.windowControlChanged,
            object: nil
        )
        // SPEC §8:重放时机 = 启动 + 权限恢复。上一轮保留待重试的记录在这里得到第二次机会
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(axPermissionRestored),
            name: AXExecutor.permissionRestored,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(axPermissionLost),
            name: AXExecutor.permissionLost,
            object: nil
        )
        scheduleUpdateHandoffReplay()
        startAudit()
        let initialScreens = ScreenGeometry.allFramesAX()
        let screenSummary = initialScreens.enumerated().map { index, frame in
            "screen[\(index)]=x:\(Int(frame.minX)),y:\(Int(frame.minY)),w:\(Int(frame.width)),h:\(Int(frame.height))"
        }.joined(separator: " ")
        AppLog.info("[Coordinator] 启动时显示器拓扑 count=\(initialScreens.count) \(screenSummary)")
        AppLog.info("🟢 [Coordinator] 已启动,allowlist: \(allowedBundleIDs.sorted())")
    }

    /// 返回**没能放回屏内**的窗口数。退出时它必须传上去:Ledge 一走,
    /// 就再没有任何东西能把那个窗口弄回来了,只剩下次启动的救援重放——
    /// 而用户可能根本不打算再启动它(2026-08-16 产品复审)。
    @discardableResult
    func shutdown() async -> Int {
        guard started, !isShuttingDown else { return 0 }
        // 先封住生命周期入口,再开始任何 await。否则 restoreAndRelease 的等待窗口里
        // 仍可收到屏幕通知,重新创建 rehome task 并推进 session generation。
        isShuttingDown = true
        lifecycleEpoch &+= 1
        invalidateAuditFlight()
        lifecycleFocusGate.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        if let monitor = eventMonitor { NSEvent.removeMonitor(monitor) }
        eventMonitor = nil
        SessionCoordinatorHolder.shared = nil
        hotkey.stop()
        intentCenter.stop()
        auditTask?.cancel()
        auditTask = nil
        updateHandoffReplayTask?.cancel()
        updateHandoffReplayTask = nil
        if let task = windowControlReconcileTask {
            task.cancel()
            windowControlReconcileTask = nil
            await task.value
        }
        rescueReplayer.cancel()
        wakeAuditGeneration &+= 1
        wakeAuditTask?.cancel()
        wakeAuditTask = nil
        spaceRefreshGeneration &+= 1
        spaceRefreshTask?.cancel()
        spaceRefreshTask = nil
        screenTopologyGeneration &+= 1
        screenRehomeTask?.cancel()
        screenRehomeTask = nil
        dragController.cancel()
        var stranded = 0
        for session in Array(sessions.values) {
            // AX 重建的 follow-up 可能在 restore 的等待点接管一轮,这不是已交还。
            // 退出时没有用户新意图,有限重试让最新一轮真正完成交还;仍被接管则按
            // stranded 计数,不能静默清掉 session 和唯一的救援线索。
            var outcome = WindowSession.DetachOutcome.superseded
            for attempt in 0..<3 where outcome == .superseded {
                if attempt > 0 {
                    AppLog.warning("⚠️ [Coordinator] \(session.tag) 退出交还被新轮次接管,重试第 \(attempt + 1) 次")
                }
                outcome = await session.restoreAndRelease()
            }
            if session.countsTowardQuitPrompt(outcome, visibleFrames: ScreenGeometry.allVisibleFramesAX()) {
                stranded += 1
            }
        }
        // 动画所有权:必须在这里**等着**还回去。这条路径绕过了 `removeSession`,
        // 而它那个游离 Task 在即将退出的进程里跑不完(见 `releaseAll` 注释)。
        await EnhancedUIOwnership.shared.releaseAll()
        sessions.removeAll()
        windowIndex.removeAll()
        // 退出时把指标汇总写进 AppLog(SPEC §12)。日志镜像在所有构建都可用,事后取证
        // 读文件即可,不必为了看收尾数据去开设置页——而且那时进程往往已经不在了。
        for line in CallMetrics.summaryLines(CallMetrics.shared.snapshot()) {
            AppLog.info("📊 [Metrics] " + line)
        }
        started = false
        isShuttingDown = false
        return stranded
    }

    /// Capture the update boundary before the normal shutdown path restores windows.
    /// A partial handoff is worse than no handoff: the installer must not quit if any
    /// managed snapped/expanded session cannot be represented durably.
    func prepareUpdateHandoff() -> Bool {
        let candidates = sessions.values
            .filter {
                switch $0.placement {
                case .snapped, .expanded: return true
                case .floating: return false
                }
            }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let records = candidates.compactMap { session -> UpdateHandoffRecord? in
            session.captureUpdateHandoff(isTemporary: temporarySessionIDs.contains(session.id))
        }
        guard records.count == candidates.count else {
            _ = updateHandoffStore.clear()
            AppLog.warning("❌ [Coordinator] 更新布局接力捕获失败:存在无法稳定表示的受控窗口,拒绝更新退出")
            return false
        }
        switch updateHandoffStore.save(records) {
        case .success:
            AppLog.info("✅ [Coordinator] 更新布局接力已原子写入,记录数=\(records.count)")
            return true
        case .failure(let error):
            AppLog.warning("❌ [Coordinator] 更新布局接力写入失败: \(error),拒绝更新退出")
            return false
        }
    }

    func cancelUpdateHandoff() {
        if case .failure(let error) = updateHandoffStore.clear() {
            AppLog.warning("⚠️ [Coordinator] 取消更新接力记录失败: \(error)")
        }
    }

    /// Schedule a retryable replay. Permission restoration can happen after the
    /// normal startup pass, so update handoff is retried through the same entry
    /// point instead of being treated as a one-shot startup probe.
    func scheduleUpdateHandoffReplay() {
        updateHandoffReplayTask?.cancel()
        updateHandoffReplayTask = Task { @MainActor [weak self] in
            await self?.replayUpdateHandoff()
        }
    }

    private func replayUpdateHandoff() async {
        guard started, !isShuttingDown, !isSystemSleeping, !Task.isCancelled else { return }
        let epoch = lifecycleEpoch
        let topology = screenTopologyGeneration
        let result = updateHandoffStore.loadResult()
        let records: [UpdateHandoffRecord]
        switch result {
        case .missing:
            return
        case .records(let loaded):
            records = loaded
        case .corrupt(let reason, let backupURL):
            AppLog.warning("⚠️ [Coordinator] 更新接力记录损坏,已隔离: \(reason) \(backupURL?.path ?? "")")
            return
        case .unsupportedVersion(let version, let backupURL):
            AppLog.warning("⚠️ [Coordinator] 更新接力版本不支持 v\(version),已隔离: \(backupURL?.path ?? "")")
            return
        case .ioError(let reason):
            AppLog.warning("⚠️ [Coordinator] 更新接力记录读取失败,保留原文件: \(reason)")
            return
        }

        for record in records {
            guard started, !isShuttingDown, !isSystemSleeping, !Task.isCancelled,
                  lifecycleEpoch == epoch, screenTopologyGeneration == topology else { return }
            guard NSRunningApplication(processIdentifier: record.pid)?.bundleIdentifier == record.bundleID else {
                AppLog.warning("⚠️ [Coordinator] 更新接力身份不匹配,保留记录: \(record.bundleID)#\(record.windowID)")
                continue
            }
            guard windowIndex[record.windowID] == nil,
                  let screen = ScreenGeometry.allBoxesAX().first(where: { $0.full == record.screenFrame }),
                  let element = await AppFocusProbe.resolveStandardWindow(id: record.windowID, pid: record.pid) else {
                AppLog.warning("⚠️ [Coordinator] 更新接力窗口或物理屏幕未严格匹配,保留记录: \(record.bundleID)#\(record.windowID)")
                continue
            }
            // Resolution suspends: another intent may have claimed this window,
            // or shutdown/sleep/display changes may have invalidated the screen.
            guard started, !isShuttingDown, !isSystemSleeping, !Task.isCancelled,
                  lifecycleEpoch == epoch, screenTopologyGeneration == topology else { return }
            guard windowIndex[record.windowID] == nil,
                  NSRunningApplication(processIdentifier: record.pid)?.bundleIdentifier == record.bundleID,
                  ScreenGeometry.allBoxesAX().contains(where: { $0.full == record.screenFrame }) else { continue }
            let session = WindowSession(
                pid: record.pid, bundleID: record.bundleID,
                window: element, rescueStore: rescueStore
            )
            wireSession(session)
            sessions[session.id] = session
            // Reserve before restore's first AX read, not only when it later
            // commits its rescue identity. Otherwise two intents can own one ID.
            windowIndex[record.windowID] = session.id
            if record.isTemporary { temporarySessionIDs.insert(session.id) }
            let restoreGeneration = session.generation + 1
            let restored = await session.restoreFromUpdateHandoff(record, screen: screen) { [weak self, weak session] in
                guard let self, let session else { return false }
                return self.started && !self.isShuttingDown && !self.isSystemSleeping
                    && self.lifecycleEpoch == epoch && self.screenTopologyGeneration == topology
                    && self.sessions[session.id] === session && self.windowIndex[record.windowID] == session.id
            }
            guard restored, started, !isShuttingDown, !isSystemSleeping, !Task.isCancelled,
                  lifecycleEpoch == epoch, screenTopologyGeneration == topology,
                  sessions[session.id] === session, windowIndex[record.windowID] == session.id,
                  session.generation == restoreGeneration else {
                // A canceled replay still owes cleanup for effects it owns. A
                // fresh task lets existing teardown run despite that cancellation.
                await Task { @MainActor in
                    await self.cleanupUpdateHandoff(
                        session, windowID: record.windowID,
                        generation: restoreGeneration, epoch: epoch
                    )
                }.value
                continue
            }
            switch updateHandoffStore.remove(record) {
            case .success:
                AppLog.info("✅ [Coordinator] 更新接力已重放并消费: \(record.bundleID)#\(record.windowID)")
            case .failure(let error):
                AppLog.warning("⚠️ [Coordinator] 更新接力已重放但单条记录删除失败,保留待诊断: \(error)")
            }
        }
        refreshEdgeGroups()
    }

    /// Only the same restoration may be rolled back. Shutdown/sleep and newer
    /// session intents own their own recovery; never tear them down or unindex them.
    private func cleanupUpdateHandoff(
        _ session: WindowSession, windowID: CGWindowID, generation: Int, epoch: UInt64
    ) async {
        guard started, !isShuttingDown, !isSystemSleeping, lifecycleEpoch == epoch,
              sessions[session.id] === session, windowIndex[windowID] == session.id,
              session.generation == generation else { return }
        let outcome = await session.restoreAndRelease()
        guard outcome != .superseded, session.generation == generation + 1,
              started, !isShuttingDown, !isSystemSleeping, lifecycleEpoch == epoch,
              sessions[session.id] === session, windowIndex[windowID] == session.id else { return }
        // restoreAndRelease restores alpha/reachability and retains rescue data
        // if stranded; removeSession releases EUI ownership and temporary metadata.
        removeSession(session)
        refreshEdgeGroups()
    }

    // MARK: - Allowlist

    var allowedBundleIDs: Set<String> { AppConfig.shared.allowedBundleIDs }

    func toggleFrontmostApp() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier else { return }
        AppConfig.shared.toggle(bundleID: bundleID)
        if AppConfig.shared.allowedBundleIDs.contains(bundleID) {
            AppLog.info("🟢 [Coordinator] 启用 \(bundleID) — 把它的窗口拖到屏幕左/右边缘即可吸附")
        } else {
            AppLog.info("🔴 [Coordinator] 停用 \(bundleID)")
        }
    }

    // MARK: - 拖拽(落点语义在 +Drag)

    let dragController = SnapDragController()

    // MARK: - Session 索引(HARDENING §3:稳定主键 + 可更新二级索引)

    func wireSession(_ session: WindowSession) {  // ← 跨文件扩展所需
        session.onWindowIDChanged = { [weak self] session, oldID, newID in
            guard let self else { return }
            if let oldID, self.windowIndex[oldID] == session.id {
                self.windowIndex.removeValue(forKey: oldID)
            }
            self.windowIndex[newID] = session.id
        }
        session.onWindowGone = { [weak self] gone in
            guard let self else { return }
            self.removeSession(gone)
            self.refreshEdgeGroups()
            AppLog.info("🗑️ [Coordinator] \(gone.tag) 窗口消失,session 已移除")
        }
        session.onSegmentInputsChanged = { [weak self] in self?.setNeedsEdgeGroupRefresh() }
        session.onWillExpand = { [weak self] expanding in
            // 轮转游标记在这里:点指示条、显式唤回、快捷键——所有展开路径都必经此处,
            // 而"上一次展开的是谁"正是轮转要接着往下数的起点(`StowRotation`)
            self?.rotationCursor = expanding.id
            await self?.collapseSiblings(of: expanding)
        }
        session.onWillScheduleKeyboardHandOff = { [weak self] session in
            guard let self else { return nil }
            return FrontYieldPolicy.HandoffSnapshot(
                stowedPID: session.pid,
                history: self.activationHistory,
                activationEpoch: self.activationEpoch
            )
        }
        session.onNeedsKeyboardHandOff = { [weak self, weak session] snapshot in
            guard let self, let session else { return }
            await self.handOffKeyboard(from: session, snapshot: snapshot)
        }
        session.onWillSelfActivate = { [weak self] pid in
            self?.selfInducedActivationMark = (pid, Self.monotonicNow())
        }
        session.onStrandedAfterRelease = { [weak self] stranded in
            // 指示条菜单放回、审计交还管理权——都可能留下一个还在屏外的窗口
            self?.retryStranded(count: 1, context: "交还失败 \(stranded.tag)")
        }
        session.onNeedsRelease = { [weak self] released in
            guard let self else { return }
            self.removeSession(released)
            self.refreshEdgeGroups()
            AppLog.info("↩️ [Coordinator] \(released.tag) 用户从指示条菜单放回,已停止接管")
        }
    }

    func removeSession(_ session: WindowSession) {  // ← 跨文件扩展所需
        session.cancelSleepRecovery()
        temporarySessionIDs.remove(session.id)
        sessions.removeValue(forKey: session.id)
        windowIndex = windowIndex.filter { $0.value != session.id }
        // 动画所有权按 PID 引用计数,最后一个窗口离开才把 EUI 还给目标 App。
        // 挂在这里是因为它是所有回收路径(拖离、快捷键、审计交还、App 退出、
        // 退出清理)唯一的汇合点——散到各处必然漏一条。
        EnhancedUIOwnership.shared.release(pid: session.pid, sessionID: session.id)
    }

    // MARK: - 快捷键状态(方法在 +Hotkeys;注册在 start(),与拆除相邻)

    let hotkey = GlobalHotkeys()  // ← 跨文件扩展所需

    /// 由快捷键临时收纳、**没有**进受管列表的窗口。
    ///
    /// 存在的理由只有一个:`windowControlSettingsChanged` 会把"bundleID 不在受管列表里"的
    /// session 一律释放。临时收纳的窗口按定义就不在列表里,于是用户随便动一下设置滑块,
    /// 刚收好的窗口就自己弹回来了。这个集合把它们从那次清扫里摘出去。
    var temporarySessionIDs: Set<UUID> = []  // ← 跨文件扩展所需

    /// 最近一次由快捷键收纳的窗口与时刻,供"再按一次放回"回指(`StowToggleWindow`)
    var lastHotkeyStow: (id: UUID, at: TimeInterval)?  // ← 跨文件扩展所需

    /// 上一次展开的是谁。轮转的起点取它而不是"此刻正展开的那一个"——
    /// 展开态只活 2.5s(§7 的宽限),过后每次按键都会退回 ordered[0](实测)。
    var rotationCursor: UUID?  // ← 跨文件扩展所需

    // MARK: - 显示器与 Space 生命周期(P3a)

    /// 系统物理不稳定期:期间审计照常纠正位置,但**不累计对抗次数**(见 SettlingWindow)。
    /// 刻意从启动就不算沉降期:刚启动没理由认为系统不稳定,算了只会漏掉开头 20s 的真实对抗
    var settling = SettlingWindow(duration: 20, now: SessionCoordinator.monotonicNow())  // ← 跨文件扩展所需

    /// settling 跑在这个单调钟上,两者是一个概念,住在一起
    static func monotonicNow() -> TimeInterval {  // ← 跨文件扩展所需
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private func startLifecycleObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        // ⌘H:窗口还在,但屏上不再有它——指示条与几何各要处置一次(见下面两个方法)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appHidden(_:)),
            name: NSWorkspace.didHideApplicationNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appUnhidden(_:)),
            name: NSWorkspace.didUnhideApplicationNotification, object: nil
        )
    }

    var spaceRefreshTask: Task<Void, Never>?  // ← 跨文件扩展所需(处理器在 +Lifecycle)
    var spaceRefreshGeneration: UInt64 = 0
    /// 屏幕拓扑通知可能在一次迁屏尚未完成时连续到达。旧轮次不能继续处理剩余 session,
    /// 否则它会把新拓扑重新覆盖回救援记录和窗口几何。
    var screenRehomeTask: Task<Void, Never>?
    var screenTopologyGeneration: UInt64 = 0

    // MARK: - 显式唤回状态(方法在 +Reveal;通知注册在 start(),与拆除相邻)

    let intentCenter = RevealIntentCenter()  // ← 跨文件扩展所需

    /// 前台激活历史(最近的在前)。收纳窗口时要把前台交还给"用户上一个在用的 App",
    /// 而这件事只有连续观察激活才知道——`FrontYieldPolicy` 的输入就是它。
    var activationHistory: [pid_t] = []  // ← 跨文件扩展所需

    /// 外部前台激活的单调世代。收起后的延迟交还带着它的快照;期间只要用户激活
    /// 另一个 App,这次交还就失效,不再拿新意图去撞旧事务。
    var activationEpoch: UInt64 = 0  // ← 跨文件扩展所需

    /// 键盘交还刚刚激活了谁(pid, 时刻)。它引发的那次 didActivate 不是用户意图,
    /// 不该再走意图分流/焦点扫描——判定在 `FrontYieldPolicy.isSelfInduced`,
    /// 主闸一次性消费,时间窗仅作陈旧阀(300ms)。
    var selfInducedActivationMark: (pid: pid_t, at: TimeInterval)?  // ← 跨文件扩展所需

    // MARK: - 一致性审计状态(节拍与判定在 +Lifecycle)

    var auditTask: Task<Void, Never>?  // ← 跨文件扩展所需
    var wakeAuditTask: Task<Void, Never>?
    var wakeAuditGeneration: UInt64 = 0
    /// 语义注释随 runAudit 在 +Lifecycle:审计内部有 await,这一轮没跑完就跳过下一轮
    var auditInFlight = false  // ← 跨文件扩展所需
    /// 身份化审计闸门。生命周期边界会使旧任务失效,避免旧 defer 清掉新任务状态。
    var auditGeneration: UInt64 = 0

    func invalidateAuditFlight() {
        auditGeneration &+= 1
        auditInFlight = false
    }

    // MARK: - 清理

    /// 设置变化:同步动画所有权,并恢复已被移出 allowlist 的应用。
    ///
    /// `ownsEnhancedUserInterface` 的变化不能只靠下一次吸附才生效:打开开关要让
    /// 已有 session 进入 EUI holders,关闭开关则必须及时恢复目标 App 的属性。实际
    /// 引用计数与 AX 串行化仍由 `EnhancedUIOwnership` 统一负责。同步会等当前几何
    /// 事务结束,避免在目标 App 或 Ledge 的补间中途切换动画所有权。
    @objc private func windowControlSettingsChanged() {
        guard started, !isShuttingDown else { return }
        let config = AppConfig.shared
        let allowed = config.allowedBundleIDs
        let ownershipChanged = lastEnhancedUIOwnershipSetting != config.ownsEnhancedUserInterface
        lastEnhancedUIOwnershipSetting = config.ownsEnhancedUserInterface
        // 快捷键临时收纳的窗口按定义就不在受管列表里。不摘出去的话,用户随手动一下
        // 设置滑块,刚收好的窗口就自己弹回来了。
        let hasOrphanedSessions = sessions.values.contains {
            !allowed.contains($0.bundleID) && !temporarySessionIDs.contains($0.id)
        }
        guard ownershipChanged || hasOrphanedSessions else { return }

        windowControlReconcileGeneration &+= 1
        if ownershipChanged {
            windowControlOwnershipReconcileRequested = true
        }
        // Keep one persistent drain task. Cancelling a pass for every slider or
        // allowlist event can strand sessions that were later in its snapshot.
        guard windowControlReconcileTask == nil else { return }

        let epoch = lifecycleEpoch
        windowControlReconcileTask = Task { @MainActor [weak self] in
            guard let self, self.started, !self.isShuttingDown else { return }
            defer { self.windowControlReconcileTask = nil }

            while !Task.isCancelled {
                guard self.started, !self.isShuttingDown,
                      self.lifecycleEpoch == epoch else { return }

                let passGeneration = self.windowControlReconcileGeneration
                let shouldReconcileOwnership = self.windowControlOwnershipReconcileRequested
                self.windowControlOwnershipReconcileRequested = false

                if shouldReconcileOwnership {
                    let allowed = AppConfig.shared.allowedBundleIDs
                    let orphanedIDs = Set(
                        self.sessions.values
                            .filter {
                                !allowed.contains($0.bundleID)
                                    && !self.temporarySessionIDs.contains($0.id)
                            }
                            .map(\.id)
                    )
                    let candidates = self.sessions.values
                        .filter { !orphanedIDs.contains($0.id) }

                    for session in candidates {
                        guard !Task.isCancelled, self.started, !self.isShuttingDown,
                              self.lifecycleEpoch == epoch else { return }
                        guard self.sessions[session.id] === session else { continue }

                        let currentlyOrphaned =
                            !AppConfig.shared.allowedBundleIDs.contains(session.bundleID)
                                && !self.temporarySessionIDs.contains(session.id)
                        guard !currentlyOrphaned else { continue }

                        await session.waitForGeometryTransition()
                        guard !Task.isCancelled, self.started, !self.isShuttingDown,
                              self.lifecycleEpoch == epoch else { return }
                        // A session may have been removed while waiting for its
                        // geometry token. Its teardown already owns the release.
                        guard self.sessions[session.id] === session else { continue }

                        await EnhancedUIOwnership.shared.reconcile(
                            pid: session.pid,
                            bundleID: session.bundleID,
                            sessionID: session.id
                        )

                        let stillManaged = self.sessions[session.id] === session
                        let ownershipEnabled = AppConfig.shared.ownsEnhancedUserInterface
                        if !stillManaged || !ownershipEnabled {
                            if let task = EnhancedUIOwnership.shared.release(
                                pid: session.pid, sessionID: session.id
                            ) {
                                await task.value
                            }
                        }

                        guard !Task.isCancelled, self.started, !self.isShuttingDown,
                              self.lifecycleEpoch == epoch else { return }
                    }
                }

                let allowed = AppConfig.shared.allowedBundleIDs
                let orphaned = self.sessions.values.filter {
                    !allowed.contains($0.bundleID)
                        && !self.temporarySessionIDs.contains($0.id)
                }

                var stranded = 0
                for session in orphaned {
                    guard !Task.isCancelled, self.started, !self.isShuttingDown,
                          self.lifecycleEpoch == epoch else { return }

                    let outcome = await session.restoreAndRelease()
                    guard outcome != .superseded else { continue }   // 归新接管的那一轮,不回收
                    if outcome == .stranded { stranded += 1 }
                    self.removeSession(session)
                }
                self.retryStranded(count: stranded, context: "移出受管列表")

                // A notification that arrived during an await must be drained
                // by another pass instead of being lost behind this task.
                guard self.windowControlReconcileGeneration == passGeneration,
                      !self.windowControlOwnershipReconcileRequested else {
                    continue
                }
                return
            }
        }
    }

}

/// 全局 monitor 回调 → coordinator 的桥(monitor 闭包无法直接捕获 @MainActor 实例)
@MainActor
enum SessionCoordinatorHolder {
    static var shared: SessionCoordinator?
}
