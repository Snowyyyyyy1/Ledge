import AppKit

// 显示器/Space/唤醒/⌘H 的生命周期处理(P3a)、一致性审计节拍(PLAN §3.1.3 / SPEC §11)、
// App 退出/启动与权限得失的救援接线(SPEC §8/§9)。
// 状态(settling/spaceRefreshTask/auditTask/auditInFlight/rescueReplayer)在核心文件;
// 全部通知注册也在核心(start/startLifecycleObservers),与拆除相邻。

extension SessionCoordinator {
    // MARK: - 显示器与 Space

    /// App 被 ⌘H 隐藏。窗口的几何一点没变(实测 ⌘H 后 `optionAll` 仍报收纳位 x=-2255),
    /// 变的是**屏上没有它了**——而指示条是这个窗口的代理(§11),被代理的窗口都不在屏上,
    /// 它不能还留在边上等人点:那一点展开的是一个隐藏 App 的窗口。
    ///
    /// 收纳态本身不动:窗口该待在收纳位,取消隐藏后它还得回到那里。
    @objc func appHidden(_ note: Notification) {  // ← 跨文件扩展所需
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let owned = sessions.values.filter { $0.pid == app.processIdentifier }
        guard !owned.isEmpty else { return }
        AppLog.info("🙈 [Coordinator] \(app.bundleIdentifier ?? "?") 已隐藏,收起 \(owned.count) 条指示条(窗口与收纳态不动)")
        for session in owned {
            session.indicator.hide()
            session.pinControl.hide()
        }
    }

    /// 取消隐藏。**AppKit 会在这一刻把出屏的窗口夹回屏内**(2026-08-10 实测:收纳在
    /// x=-2255 的窗口,取消隐藏后自己跑到了 x=-1600),状态与几何就此对不上。
    ///
    /// 不在这里直接重发位置:通知到达时窗口未必已经落定,写早了等于对着中间态写。
    /// 转入兼容轮询,让审计层用它现成的判据在 2s 内复核并纠正——那正是它存在的意义。
    @objc func appUnhidden(_ note: Notification) {  // ← 跨文件扩展所需
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let owned = sessions.values.filter { $0.pid == app.processIdentifier }
        guard !owned.isEmpty else { return }
        AppLog.info("👀 [Coordinator] \(app.bundleIdentifier ?? "?") 取消隐藏,恢复指示条并复核几何")
        for session in owned {
            // 指示条按 session 状态直接放回,不查屏上集合:窗口按定义正在回来,
            // 而这一刻它是否已经重新登记为 onScreen 并无保证,查了反而会判成"还不该显示"
            if let edge = session.placement.edge {
                session.showIndicator(edge: edge, ignoreAppHiddenCheck: true)
            }
            session.enterCompatPolling(reason: "App 取消隐藏")
        }
    }

    /// 显示器插拔 / 分辨率变化。最危险的情形:收纳窗口所在的屏被拔掉——
    /// 窗口正躺在一块不存在的屏幕外面,既看不见也拉不回来。
    @objc func screenParametersChanged() {  // ← 跨文件扩展所需
        guard started, !isSystemSleeping, !isShuttingDown else { return }
        settling.noteEvent(at: Self.monotonicNow())
        screenTopologyGeneration &+= 1
        let topologyGeneration = screenTopologyGeneration
        screenRehomeTask?.cancel()
        screenRehomeTask = nil
        let screens = ScreenGeometry.allFramesAX()
        AppLog.info("🖥️ [Coordinator] 显示器拓扑变化,当前 \(screens.count) 块屏")
        guard !screens.isEmpty else { return }
        screenRehomeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.screenTopologyGeneration == topologyGeneration {
                    self.screenRehomeTask = nil
                }
            }
            guard !self.isShuttingDown, !screens.isEmpty else { return }   // 全部断开(合盖):等下一次事件,别乱搬
            for session in Array(self.sessions.values) {
                guard !Task.isCancelled, !self.isShuttingDown,
                      self.screenTopologyGeneration == topologyGeneration else { return }
                guard let previous = session.lockedScreenFrame else { continue }
                guard let home = SnapGeometry.rehomeScreen(previous: previous, screens: screens) else { continue }
                if home == previous, screens.contains(previous) {
                    // 物理屏未变：仅对收纳态检查 visibleFrame（Dock/菜单栏变化）；
                    // Y 需重夹时走完整 rehome，否则只刷新指示条，避免打断展开态动画或拖移中的窗口。
                    if case .snapped(let edge) = session.placement {
                        let visible = ScreenGeometry.visibleFrameAX(for: home)
                        let clamped = SnapGeometry.clampY(
                            session.snappedY,
                            height: session.snappedWindowSize.height,
                            visibleFrame: visible
                        )
                        if abs(clamped - session.snappedY) > 0.5 {
                            _ = await session.rehome(to: home)
                            guard !Task.isCancelled, !self.isShuttingDown,
                                  self.screenTopologyGeneration == topologyGeneration else { return }
                        } else {
                            session.showIndicator(edge: edge)
                        }
                    }
                    continue
                }
                _ = await session.rehome(to: home)
                guard !Task.isCancelled, !self.isShuttingDown,
                      self.screenTopologyGeneration == topologyGeneration else { return }
            }
            self.refreshEdgeGroups()
        }
    }

    /// Space 切换:展开态的窗口用户已经看不见了,收起来回到干净状态,
    /// 免得他切回来时发现一个自己没打开过的窗口浮在那里。
    /// 同时重新裁决指示条归属——全屏 App 进入/退出走的也是这条通知。
    @objc func activeSpaceChanged() {  // ← 跨文件扩展所需
        guard started, !isSystemSleeping, !isShuttingDown else { return }
        spaceRefreshGeneration &+= 1
        let refreshGeneration = spaceRefreshGeneration
        // 先一律收起。Space 刚切过去的瞬间枚举到的可能还是旧 Space 的窗口集合,
        // 与其让一条属于别处的指示条先闪一下再消失,不如先收干净再裁决。
        for session in sessions.values {
            session.refreshIndicatorVisibility(onScreenWindows: [])
        }
        spaceRefreshTask?.cancel()
        spaceRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.spaceRefreshGeneration == refreshGeneration {
                    self.spaceRefreshTask = nil
                }
            }
            for session in Array(self.sessions.values) {
                guard !Task.isCancelled, self.started, !self.isShuttingDown,
                      self.spaceRefreshGeneration == refreshGeneration else { return }
                if session.isSuspendedForSleep { continue }
                await session.collapseIfExpanded()
                guard !Task.isCancelled, self.started, !self.isShuttingDown,
                      self.spaceRefreshGeneration == refreshGeneration else { return }
            }
            // 等 Space 切换动画落定再问 WindowServer,否则问到的是切换途中的中间态
            do { try await Task.sleep(for: Self.spaceSettleDelay) } catch { return }
            guard !Task.isCancelled, self.started, !self.isShuttingDown,
                  self.spaceRefreshGeneration == refreshGeneration else { return }
            self.refreshIndicatorVisibility()
        }
    }

    /// Space 切换动画约 0.5s;连切时后一次取消前一次,不叠加
    private static let spaceSettleDelay: Duration = .milliseconds(500)

    /// 一次全系统枚举供所有 session 共用:逐个查会把 6–21ms 的同步 WindowServer 通信乘以 session 数
    private func refreshIndicatorVisibility() {
        guard case .available(let onScreen) = WindowSurfaces.onScreenWindowIDsResult() else {
            // Unknown is not absent: never hide indicators on a failed WindowServer census.
            AppLog.warning("⚠️ [Coordinator] WindowServer 屏上窗口查询不可用,保留现有指示条")
            return
        }
        for session in sessions.values {
            session.refreshIndicatorVisibility(onScreenWindows: onScreen)
        }
    }

    /// Device sleep only. Do not use display sleep or user-session switching as this boundary.
    @objc func systemWillSleep() {
        guard started, !isShuttingDown, !isSystemSleeping else { return }
        isSystemSleeping = true
        lifecycleEpoch &+= 1
        activationEpoch &+= 1
        lifecycleFocusGate.invalidate()
        wakeAuditGeneration &+= 1
        wakeAuditTask?.cancel()
        wakeAuditTask = nil
        // The regular audit clock must sleep with the device.  The in-flight
        // audit is still protected by lifecycleEpoch/generation, while
        // cancelling the clock avoids a 2s wakeup loop for the whole sleep.
        auditTask?.cancel()
        auditTask = nil
        spaceRefreshGeneration &+= 1
        spaceRefreshTask?.cancel()
        screenTopologyGeneration &+= 1
        screenRehomeTask?.cancel()
        dragController.cancel()
        // A stale audit's defer must not own a new wake audit's lock.
        invalidateAuditFlight()
        for session in Array(sessions.values) {
            session.suspendForDeviceSleep()
            // No CG identity means initial enrollment had not yet moved the window.
            if session.windowID == nil { removeSession(session) }
        }
        AppLog.info("🌙 [Coordinator] 设备睡眠,暂停受控窗口事务并保留恢复意图")
    }

    @objc func systemDidWake() {  // ← 跨文件扩展所需
        guard started, !isShuttingDown else { return }
        // A missed willSleep notification must not permanently disable wake
        // reconciliation. Ignore only duplicate wake notifications while the
        // current bounded recovery lane is still active.
        guard isSystemSleeping || wakeAuditTask == nil else { return }
        let recoveredFromKnownSleep = isSystemSleeping
        isSystemSleeping = false
        if !recoveredFromKnownSleep {
            // Treat an unmatched wake as a lifecycle reconciliation boundary:
            // invalidate stale work even though sessions were not explicitly
            // suspended by the missed sleep notification.
            lifecycleEpoch &+= 1
            activationEpoch &+= 1
            invalidateAuditFlight()
            AppLog.warning("⚠️ [Coordinator] 收到唤醒但未观察到睡眠通知,执行保守恢复审计")
        }
        lifecycleFocusGate = FocusWriteGate()
        settling.noteEvent(at: Self.monotonicNow())
        // didWake is not readiness. The existing audit cadence retries each
        // suspended window until its own AX read and geometry commit succeed.
        let epoch = lifecycleEpoch
        wakeAuditGeneration &+= 1
        let wakeGeneration = wakeAuditGeneration
        if auditTask == nil {
            startAudit()
        }
        wakeAuditTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.wakeAuditGeneration == wakeGeneration { self.wakeAuditTask = nil }
            }
            // didWake is only a lifecycle edge, not a readiness signal. Use a short,
            // bounded retry lane instead of turning the normal audit clock into a wake
            // poller. Epoch + generation make late attempts harmless after re-sleep.
            for delay in Self.wakeRecoveryBackoff {
                guard !Task.isCancelled, self.lifecycleEpoch == epoch,
                      self.wakeAuditGeneration == wakeGeneration,
                      !self.isSystemSleeping else { return }
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, self.lifecycleEpoch == epoch,
                      self.wakeAuditGeneration == wakeGeneration,
                      !self.isSystemSleeping else { return }
                await self.runAudit(fullSweep: true)
                let suspended = self.sessions.values.filter { $0.isSuspendedForSleep }
                guard !suspended.isEmpty else { return }
                // A session with an invalid AX handle owns its own bounded
                // rediscovery budget. Stop the wake retry lane only when every
                // remaining suspended session is already awaiting AX recovery,
                // so other suspended sessions still benefit from wake retries.
                guard !suspended.allSatisfy(\.isAwaitingAXRecovery) else { return }
            }
        }
        AppLog.info("☀️ [Coordinator] 设备唤醒,按成功观测恢复原窗口,不激活应用")
    }

    // MARK: - 一致性审计(PLAN §3.1.3 / SPEC §11)

    /// 节拍间隔 = 兼容轮询的频率;全量审计每 N 拍跑一次。单一定时器驱动两级频率,
    /// 常态下只有低频那一档在跑(SPEC §12:无 10Hz 级常驻轮询,低频审计允许存在)。
    private static let auditTick: Duration = .seconds(2)
    private static let idleAuditTick: Duration = .seconds(30)
    private static let wakeRecoveryBackoff: [Duration] = [
        .milliseconds(250), .seconds(1), .seconds(2), .seconds(4)
    ]
    private static let fullSweepEveryTicks = 5   // 2s × 5 = 10s 全量

    /// 事件驱动覆盖 ~90% 的 App(Spike3),剩下的靠这里兜底。
    /// 无受管窗口时放宽到低频节拍(idleAuditTick),首个窗口收纳时立即切回 2s 常规节拍。
    func startAudit() {  // ← 跨文件扩展所需
        auditTask?.cancel()
        auditTask = Task { @MainActor [weak self] in
            var tick = 0
            while true {
                let delay: Duration
                if let self {
                    guard !Task.isCancelled, self.started, !self.isShuttingDown else { return }
                    delay = self.sessions.isEmpty ? Self.idleAuditTick : Self.auditTick
                } else {
                    return
                }
                // 不用 `try?`:它在 Task 已取消时立即返回并吞掉错误,会把节流退化成空转
                // (SPEC §5 记录的自造 bug)。这里显式 return。
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled, self.started, !self.isShuttingDown else { return }
                if self.sessions.isEmpty {
                    tick = 0
                    await self.runAudit(fullSweep: false)
                    continue
                }
                tick += 1
                let isFullSweep = tick % Self.fullSweepEveryTicks == 0
                await self.runAudit(fullSweep: isFullSweep)
            }
        }
    }

    /// 审计内部有 await(重发位置、放弃管理),两个节拍会在 await 点交错跑同一个 session
    /// 并重复补正——`auditInFlight`(核心文件)的存在理由:这一轮没跑完就跳过下一轮。
    func runAudit(fullSweep: Bool) async {  // ← 跨文件扩展所需
        guard started, !isSystemSleeping, !isShuttingDown, !Task.isCancelled else { return }
        // 权限撤销的**唯一**检测点。审计是刻意零 AX IPC 的,窗口静静收着时不会有任何
        // AX 调用去撞 apiDisabled——不在这里主动问一句,撤销就永远发现不了,
        // 窗口一直透明地躺在屏外直到用户去碰它。AXIsProcessTrusted 只读本进程的 TCC 缓存,
        // 不进目标进程,挂在现成节拍上零额外成本,也就不必为它单开一个看门狗定时器。
        // 即使当前没有 session 也要执行:用户可能在这段空窗期恢复了授权,
        // 下一次新建 session 需要拿到最新状态。
        let epoch = lifecycleEpoch
        AXExecutor.shared.evaluateTrust(source: "audit")
        guard started, !isSystemSleeping, !isShuttingDown, !Task.isCancelled, !sessions.isEmpty else { return }
        guard !auditInFlight else { return }
        let due = sessions.values.filter {
            fullSweep || $0.needsCompatPolling || $0.isAwaitingAXRecovery || $0.isSuspendedForSleep
        }
        guard !due.isEmpty else { return }
        auditGeneration &+= 1
        let auditToken = auditGeneration
        auditInFlight = true
        defer {
            if auditGeneration == auditToken { auditInFlight = false }
        }
        let wallClock = Date().timeIntervalSince1970
        // A slow AX correction must not stall unrelated applications. Keep whole
        // session transactions in PID order, with at most four PID batches in flight.
        var pidOrder: [pid_t] = []
        var byPID: [pid_t: [WindowSession]] = [:]
        for session in due {
            if byPID[session.pid] == nil { pidOrder.append(session.pid) }
            byPID[session.pid, default: []].append(session)
        }
        var pending = pidOrder.map { byPID[$0]! }.makeIterator()
        // 全表快照在这里才抓:平常 5 拍里有 4 拍没有窗口要审,先抓再判等于每 2s 白付一次
        // 约 4ms 的 WindowServer 全表枚举。快照只给 `presence` 当正向证据(见 WindowSurfaces)。
        await WindowSurfaces.withSweepSnapshot {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<min(4, pidOrder.count) {
                    guard let batch = pending.next() else { break }
                    group.addTask {
                        await self.auditSessions(batch, epoch: epoch, wallClock: wallClock)
                    }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled, started, !isShuttingDown,
                          !isSystemSleeping, lifecycleEpoch == epoch else {
                        group.cancelAll()
                        return
                    }
                    guard let batch = pending.next() else { continue }
                    group.addTask {
                        await self.auditSessions(batch, epoch: epoch, wallClock: wallClock)
                    }
                }
            }
        }
    }

    private func auditSessions(_ due: [WindowSession], epoch: UInt64, wallClock: TimeInterval) async {
        for session in due {
            // 审计中途 session 可能已被上一次审计释放
            guard !Task.isCancelled, started, !isShuttingDown,
                  !isSystemSleeping, lifecycleEpoch == epoch else { return }
            guard sessions[session.id] === session else { continue }
            if session.isSuspendedForSleep {
                await session.resumeAfterDeviceWake(
                    systemSettled: !settling.isSettling(at: Self.monotonicNow())
                )
                guard !Task.isCancelled, started, !isShuttingDown,
                      !isSystemSleeping, lifecycleEpoch == epoch else { return }
                if sessions[session.id] === session, !session.isSuspendedForSleep {
                    // Passive rehome may have moved the window to a different
                    // display. Rebuild derived segments only after recovery.
                    refreshEdgeGroups()
                }
                // A readiness attempt never counts as a failed geometry audit.
                continue
            }
            session.retryAXRediscoveryIfNeeded(throttled: true)
            // 救援记录心跳:长期收着没动的窗口不该被 TTL 当成陈旧记录丢掉
            session.touchRescueRecordIfDue(now: wallClock)
            let outcome = await session.auditSnappedGeometry(
                systemSettled: !settling.isSettling(at: Self.monotonicNow())
            )
            guard !Task.isCancelled, started, !isShuttingDown,
                  !isSystemSleeping, lifecycleEpoch == epoch else { return }
            guard sessions[session.id] === session else { continue }
            switch outcome {
            case .windowGone:
                removeSession(session)
                refreshEdgeGroups()
            case .surrendered(let recovered):
                // 一轮 sweep 里多个 session 同时交还时,这里会调 N 次 retryStranded(count: 1)。
                // 不漏救(每次都会重放),但会重复 N 次;replay 自身对已恢复的记录是幂等的,
                // 代价只是日志噪音,留着不改胜过为它多引入一个累加状态(2026-08-16 Codex 第五轮)
                // **先删 session,再补救。** 反过来的话救援重放看见窗口"仍被管理"就跳过,
                // 补救一次都不会生效(2026-08-16 Codex 第四轮)
                removeSession(session)
                refreshEdgeGroups()
                retryStranded(count: recovered ? 0 : 1, context: "审计放弃管理 \(session.tag)")
            case .skipped, .ok, .corrected:
                break
            }
        }
    }

    // MARK: - App 退出/启动与权限得失(救援接线)

    @objc func appTerminated(_ note: Notification) {  // ← 跨文件扩展所需
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        // 别把前台交给一个已经不在的进程
        FrontYieldPolicy.forget(pid, from: &activationHistory)
        let dead = sessions.values.filter { session in
            guard session.pid == pid else { return false }
            // PID 可能被快速复用。通知带 bundle 时必须同时匹配身份;
            // bundle 缺失才退回旧的 PID-only 兼容路径。
            return app.bundleIdentifier == nil || session.bundleID == app.bundleIdentifier
        }
        guard !dead.isEmpty else {
            // 即使 session 已被审计/释放,旧 lane 也可能还在排队。但若同一 PID 已被
            // 新进程复用且存在存活 session,绝不能释放新进程的 AX lane。
            if !sessions.values.contains(where: { $0.pid == pid }) {
                AXExecutor.shared.releaseLane(for: pid)
            }
            return
        }
        // `dropRescueRecord: false` 是这次修复的要点(2026-08-10 实测更正)。
        // 原先在这里无条件 `rescueStore.remove`,依据是 SPEC §8 那句"窗口随 App 一同消失"——
        // 实测推翻了它:TextEdit 收纳在 x=1727 时 kill -9,重开后窗口**原样回到 x=1727**,
        // 屏内仍只剩 1pt。消失的是句柄,不是几何。记录一删,这个窗口就再没有任何线索,
        // 永久滞留屏外。留着,等 App 起来时由 `replayAfterLaunch` 按几何收编。
        //
        // 走 `releaseAfterWindowGone` 而不是直接 `removeSession`:后者只清索引,
        // 指示条会留在屏上指着一个已经不存在的窗口(同日实测到 id=2789 残留)。
        for session in dead {
            session.releaseAfterWindowGone(reason: "App 退出", dropRescueRecord: false)
        }
        if !sessions.values.contains(where: { $0.pid == pid }) {
            AXExecutor.shared.releaseLane(for: pid)
        }
        AppLog.info("🗑️ [Coordinator] \(app.bundleIdentifier ?? "?") 退出,释放 \(dead.count) 个 session(救援记录保留待收编)")
    }

    /// App 重新起来了:它很可能把窗口恢复到上次保存的位置,而那正是收纳位。
    /// 这是崩溃救援唯一能赶在用户发现之前介入的时机——只在启动时重放的话,
    /// 窗口得等到 Ledge 下次启动才回得来。
    @objc func appLaunched(_ note: Notification) {  // ← 跨文件扩展所需
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier else { return }
        rescueReplayer.replayAfterLaunch(bundleID: bundleID)
    }

    @objc func axPermissionRestored() {  // ← 跨文件扩展所需
        AppLog.info("🔓 [Coordinator] 辅助功能权限恢复,重放救援记录")
        rescueReplayer.replay()
        scheduleUpdateHandoffReplay()
    }

    /// 权限在运行时被撤销:受控窗口正躺在屏外且透明,而唯一能撤销这两件事的 AX 已经没了。
    /// 退到 WindowServer 通道把窗口还给用户,session 全部释放——
    /// 救援记录**不删**,等权限回来由重放补一次权威的 AX 提交(见 evacuate)。
    @objc func axPermissionLost() {  // ← 跨文件扩展所需
        guard !isSystemSleeping, !sessions.isEmpty else { return }
        AppLog.info("🔒 [Coordinator] 辅助功能权限失效,经 WindowServer 通道交还 \(sessions.count) 个受控窗口")
        for session in Array(sessions.values) {
            session.evacuate()
            removeSession(session)
        }
        refreshEdgeGroups()
    }
}
