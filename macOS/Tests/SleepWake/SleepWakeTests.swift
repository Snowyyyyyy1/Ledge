import XCTest

extension WindowSession {
    func hideMirrorIfLoaded() { mirror.hide() }
    func cancelProxyAnimationIfLoaded() { proxyAnimation.cancelAll() }
}

@MainActor final class SleepWakeTests: XCTestCase {
    func fixture() -> (SessionCoordinator, WindowSession) {
        NSRunningApplication.hidden = false
        WindowSurfaces.census = .present
        WindowSurfaces.frame = CGRect(x: 10, y: 100, width: 500, height: 400)
        WindowSurfaces.hiddenFrame = CGRect(x: 10, y: 100, width: 500, height: 400)
        ScreenGeometry.screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        AXExecutor.shared.result = .unavailable
        AXExecutor.shared.discoveries = 0
        AXExecutor.shared.raises = 0
        AXExecutor.shared.writePause = nil
        PrivateAPI.alphas = []
        let c = SessionCoordinator(), s = WindowSession()
        c.sessions[s.id] = s
        c.windowIndex[42] = s.id
        s.onWindowGone = { [weak c] session in c?.removeSession(session) }
        return (c,s)
    }

    func testPendingAuditCannotWriteAcrossSleepAndWake() async {
        let (c,s) = fixture()
        let pause = Pause()
        s.commitPause = pause
        let audit = Task { await c.runAudit(fullSweep: true) }
        await pause.waitUntilEntered()
        c.systemWillSleep()
        let sleepingGeneration = s.generation
        c.systemDidWake()
        await c.wakeAuditTask?.value
        XCTAssertFalse(s.isSuspendedForSleep)
        XCTAssertGreaterThan(s.generation, sleepingGeneration)
        let commits = s.commits
        pause.resume()
        await audit.value
        XCTAssertEqual(s.commits, commits)
        XCTAssertTrue(s.lastCorrectionLanded)
        XCTAssertNotNil(c.sessions[s.id])
        XCTAssertTrue(s.releaseRequests.isEmpty)
    }

    func testAuditCapturesTheWindowListOnlyWhenSomeWindowIsDue() async {
        let (c,s) = fixture()
        c.started = true
        WindowSurfaces.sweepSnapshotCaptures = 0
        // 平常 5 拍里的 4 拍:没有窗口在兼容轮询,这一拍什么都不审,不该先付一次全表枚举
        await c.runAudit(fullSweep: false)
        XCTAssertEqual(WindowSurfaces.sweepSnapshotCaptures, 0)
        // 有窗口要审(这里是等 AX 句柄恢复的,审计跳过它的几何,走不到交还):照常抓一次
        s.isAwaitingAXRecovery = true
        s.axRediscoveryAuditSkips = 100
        await c.runAudit(fullSweep: false)
        XCTAssertEqual(WindowSurfaces.sweepSnapshotCaptures, 1)
    }

    func testUnavailableBeyondRetryBudgetNeverSurrenders() async {
        let (c,s) = fixture()
        s.readiness = .unavailable
        c.systemWillSleep(); c.systemDidWake()
        await c.wakeAuditTask?.value
        for _ in 0..<10 { await c.runAudit(fullSweep: true) }
        XCTAssertTrue(s.isSuspendedForSleep)
        XCTAssertTrue(s.commits.isEmpty)
        XCTAssertTrue(s.releaseRequests.isEmpty)
        XCTAssertNotNil(c.sessions[s.id])
        XCTAssertEqual(s.observerTeardowns, 0)
        s.readiness = .ready
        await c.runAudit(fullSweep: false)
        XCTAssertFalse(s.isSuspendedForSleep)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 42))
    }

    /// 审计兜底的重发现连续落空时按轮数退避(间隔 2s→4s→8s…),而不节流的调用
    /// (用户叫回/收起、唤醒、退出前等待)照常当场发起,并且一次成功就清零退避。
    func testAuditRediscoveryBacksOffButIntentBypassesIt() async {
        let (c,s) = fixture()
        s.isAwaitingAXRecovery = true
        var roundsPerAudit: [Int] = []
        for _ in 0..<16 {
            let before = AXExecutor.shared.discoveries
            await c.runAudit(fullSweep: false)
            await s.axRediscoveryTask?.value
            roundsPerAudit.append((AXExecutor.shared.discoveries - before) / 5)
        }
        // 第 1 轮落空后跳 0 次,第 2 轮后跳 1 次,第 3 轮后跳 3 次,第 4 轮后跳 7 次
        XCTAssertEqual(roundsPerAudit, [1, 1, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1])
        XCTAssertEqual(s.axRediscoveryFailedRounds, 5)
        XCTAssertTrue(s.isAwaitingAXRecovery)
        XCTAssertNotNil(c.sessions[s.id])

        let before = AXExecutor.shared.discoveries
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        s.retryAXRediscoveryIfNeeded()
        await s.axRediscoveryTask?.value
        XCTAssertEqual(AXExecutor.shared.discoveries - before, 1)
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 43))
        XCTAssertEqual(s.axRediscoveryFailedRounds, 0)
        XCTAssertEqual(s.axRediscoveryAuditSkips, 0)
    }

    // MARK: - 收起没落地:先复核句柄,再决定重发现还是退避

    /// 微信隐藏后重开:旧元素失效却没有销毁通知。收起失败后按窗口号枚举到的是另一个元素
    /// → 走统一失效入口,重发现落地后续上这次收起;看守不再重挂(否则就是 ~330ms 一轮的空转)
    func testCollapseNotLandedOnStaleHandleRediscoversAndResumesCollapse() async {
        let (_,s) = fixture()
        s.placement = .expanded(.left)
        s.activeCollapseToken = 7
        s.allowsRecoveryCollapse = true
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        let result = await s.collapseDidNotLand(edge: .left, expandedOrigin: .zero) { s.activeCollapseToken == 7 }
        await s.axRediscoveryTask?.value
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(s.watchStarts, 0)
        XCTAssertEqual(AXExecutor.shared.discoveries, 2)   // 复核 1 次 + 重发现 1 次
        XCTAssertEqual(s.windowBox, AXElementBox(id: 43))
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertEqual(s.recoveryCollapses, 1)
        XCTAssertEqual(s.observerTeardowns, 1)
        XCTAssertEqual(s.collapseNotLandedStreak, 0)
    }

    /// 句柄还是同一个(目标 App 真卡住)或枚举本身没答上:不重发现,只把下一次自动收起往后推
    func testCollapseNotLandedOnLiveHandleBacksOffWatchWithoutRediscovery() async {
        let (_,s) = fixture()
        for verdict in [AXExecutor.Result.found(AXElementBox(id: 42)), .found(AXElementBox(id: 42)), .unavailable,
                        .found(AXElementBox(id: 42)), .found(AXElementBox(id: 42)), .unavailable] {
            AXExecutor.shared.result = verdict
            s.placement = .expanded(.left)
            s.activeCollapseToken = 7
            let result = await s.collapseDidNotLand(edge: .left, expandedOrigin: .zero) { s.activeCollapseToken == 7 }
            XCTAssertEqual(result, .failed)
        }
        XCTAssertEqual(s.watchDelays, [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(8)])
        XCTAssertEqual(AXExecutor.shared.discoveries, 6)
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertNil(s.axRediscoveryTask)
        XCTAssertEqual(s.collapseNotLandedStreak, 6)
    }

    /// 窗口隐藏期间不在 AX 列表里:进恢复但**不带收起意图**——那次收起是隐藏推出来的,
    /// 不是用户要的。WindowServer 仍有它,所以只等待,不释放;重现后重挂看守,而不是强制收走
    func testCollapseNotLandedWhileHiddenDropsCollapseAndResumesWatchOnReturn() async {
        let (c,s) = fixture()
        s.placement = .expanded(.left)
        s.activeCollapseToken = 7
        s.allowsRecoveryCollapse = true
        AXExecutor.shared.result = .absent
        WindowSurfaces.census = .present
        let result = await s.collapseDidNotLand(edge: .left, expandedOrigin: .zero) { s.activeCollapseToken == 7 }
        await s.axRediscoveryTask?.value
        XCTAssertEqual(result, .failed)
        XCTAssertTrue(s.isAwaitingAXRecovery)
        XCTAssertNil(s.pendingAXRecovery)
        XCTAssertEqual(s.watchStarts, 0)
        XCTAssertTrue(s.releaseRequests.isEmpty)
        XCTAssertNotNil(c.sessions[s.id])

        // 用户把窗口重新打开:审计这一轮枚举到新元素
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        s.retryAXRediscoveryIfNeeded()
        await s.axRediscoveryTask?.value
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 43))
        XCTAssertEqual(s.recoveryCollapses, 0)
        XCTAssertEqual(s.watchStarts, 1)
    }

    /// 复核那次 await 期间被展开/交还接管:不碰看守,也不动句柄
    func testCollapseNotLandedSupersededDuringVerifyTouchesNothing() async {
        let (_,s) = fixture()
        s.placement = .expanded(.left)
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        let result = await s.collapseDidNotLand(edge: .left, expandedOrigin: .zero) { false }
        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(s.watchStarts, 0)
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 42))
    }

    // MARK: - 展开没落地 / 交还回读失败:同一个复核

    /// 死句柄下用户每点一次都回滚。句柄被替换 → 重发现后自动再展开一次(用户要的就是展开)
    func testExpandNotLandedOnReplacedHandleReExpandsAfterRediscovery() async {
        let (_,s) = fixture()
        s.placement = .snapped(.left)
        s.activeExpand = .pending(token: 3)
        s.allowsRecoveryExpand = true
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        await s.expandDidNotLand { s.activeExpand?.token == 3 }
        await s.axRediscoveryTask?.value
        XCTAssertEqual(AXExecutor.shared.discoveries, 2)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 43))
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertEqual(s.recoveryExpands, 1)
    }

    /// 窗口被隐藏:展开意图作废,窗口重现时不自己弹出来
    func testExpandNotLandedWhileHiddenDropsIntent() async {
        let (_,s) = fixture()
        s.placement = .snapped(.left)
        s.activeExpand = .pending(token: 3)
        s.allowsRecoveryExpand = true
        AXExecutor.shared.result = .absent
        await s.expandDidNotLand { s.activeExpand?.token == 3 }
        await s.axRediscoveryTask?.value
        XCTAssertTrue(s.isAwaitingAXRecovery)
        XCTAssertNil(s.pendingAXRecovery)
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        s.retryAXRediscoveryIfNeeded()
        await s.axRediscoveryTask?.value
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertEqual(s.recoveryExpands, 0)
    }

    /// 句柄还是同一个(App 真卡住)或枚举没答上:什么都不动,不重发现
    func testExpandNotLandedOnLiveHandleTouchesNothing() async {
        let (_,s) = fixture()
        for verdict in [AXExecutor.Result.found(AXElementBox(id: 42)), .unavailable] {
            s.placement = .snapped(.left)
            s.activeExpand = .pending(token: 3)
            AXExecutor.shared.result = verdict
            await s.expandDidNotLand { s.activeExpand?.token == 3 }
        }
        XCTAssertFalse(s.isAwaitingAXRecovery)
        XCTAssertNil(s.axRediscoveryTask)
        XCTAssertEqual(s.observerTeardowns, 0)
    }

    /// 退出时回读失败曾一律判"不可达",于是弹 stranded 确认框。按复核分流:
    /// 替换 → 换句柄重读;缺席 → 问 WindowServer;还活着/不知道 → 维持原判
    func testFailedReachabilityReadIsResolvedByHandleVerdict() async {
        let (_,s) = fixture()
        let usable = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        var r = await s.recoverFromFailedReachabilityRead(windowID: 42, usable: usable)
        XCTAssertEqual(r, .swappedHandle)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 43))

        // 缺席 = 被隐藏:屏上查询答 nil,只有含隐藏的查询知道它在哪
        AXExecutor.shared.result = .absent
        WindowSurfaces.frame = nil
        WindowSurfaces.hiddenFrame = CGRect(x: 10, y: 100, width: 500, height: 400)
        r = await s.recoverFromFailedReachabilityRead(windowID: 42, usable: usable)
        XCTAssertEqual(r, .windowServer(reachable: true))
        WindowSurfaces.hiddenFrame = CGRect(x: -499, y: 100, width: 500, height: 400)
        r = await s.recoverFromFailedReachabilityRead(windowID: 42, usable: usable)
        XCTAssertEqual(r, .windowServer(reachable: false))
        WindowSurfaces.hiddenFrame = nil
        r = await s.recoverFromFailedReachabilityRead(windowID: 42, usable: usable)
        XCTAssertEqual(r, .unresolved)

        for verdict in [AXExecutor.Result.found(AXElementBox(id: 43)), .unavailable] {
            AXExecutor.shared.result = verdict
            r = await s.recoverFromFailedReachabilityRead(windowID: 42, usable: usable)
            XCTAssertEqual(r, .unresolved)
        }
        XCTAssertFalse(s.isAwaitingAXRecovery)
    }

    func testQuitPromptCountsOnlyWindowsWindowServerPlacesOffScreen() {
        let (_,s) = fixture()
        let usable = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        // 被隐藏:屏上查询答 nil,只有含隐藏的查询知道它叫回来时在哪
        WindowSurfaces.frame = nil
        WindowSurfaces.hiddenFrame = CGRect(x: 10, y: 100, width: 500, height: 400)
        XCTAssertFalse(s.countsTowardQuitPrompt(.stranded, visibleFrames: usable))
        XCTAssertTrue(s.countsTowardQuitPrompt(.superseded, visibleFrames: usable))
        XCTAssertFalse(s.countsTowardQuitPrompt(.recovered, visibleFrames: usable))
        WindowSurfaces.hiddenFrame = CGRect(x: -499, y: 100, width: 500, height: 400)
        XCTAssertTrue(s.countsTowardQuitPrompt(.stranded, visibleFrames: usable))
        WindowSurfaces.hiddenFrame = nil
        XCTAssertTrue(s.countsTowardQuitPrompt(.stranded, visibleFrames: usable))
    }

    func testAXRediscoveryUnavailableRetainsPendingIntent() async {
        let (c,s) = fixture()
        s.isAwaitingAXRecovery = true
        s.pendingAXRecovery = .collapse
        c.systemWillSleep(); c.systemDidWake()
        await c.wakeAuditTask?.value
        await s.axRediscoveryTask?.value
        XCTAssertEqual(AXExecutor.shared.discoveries, 5)
        XCTAssertEqual(s.pendingAXRecovery, .collapse)
        XCTAssertTrue(s.isAwaitingAXRecovery)
        XCTAssertTrue(s.releaseRequests.isEmpty)
        AXExecutor.shared.result = .found(AXElementBox(id: 43))
        await c.runAudit(fullSweep: false)
        await s.axRediscoveryTask?.value
        XCTAssertEqual(s.pendingAXRecovery, .collapse)
        XCTAssertTrue(s.isSuspendedForSleep)
        await c.runAudit(fullSweep: false)
        XCTAssertFalse(s.isSuspendedForSleep)
        XCTAssertEqual(s.windowID, 42)
        XCTAssertEqual(s.windowBox, AXElementBox(id: 43))
    }

    func testRepeatedWakeAndSleepNotificationsAreIdempotent() async {
        let (c,s) = fixture()
        c.systemWillSleep()
        let gen = s.generation
        c.systemWillSleep()
        XCTAssertEqual(s.generation, gen)
        c.systemDidWake()
        await c.wakeAuditTask?.value
        let restored = s.generation, writes = s.commits.count
        c.systemDidWake()
        XCTAssertEqual(s.generation, restored)
        XCTAssertEqual(s.commits.count, writes)
    }

    func testUserRemovalWhileReadPendingDoesNotResurrectSession() async {
        let (c,s) = fixture()
        let pause = Pause(); s.readPause = pause
        c.systemWillSleep(); c.systemDidWake()
        let task = c.wakeAuditTask
        await pause.waitUntilEntered()
        c.removeSession(s)
        pause.resume(); await task?.value
        XCTAssertTrue(c.sessions.isEmpty)
        XCTAssertTrue(c.windowIndex.isEmpty)
        XCTAssertTrue(s.commits.isEmpty)
        XCTAssertEqual(s.observerSetups, 0)
    }

    func testAnotherSleepInvalidatesPendingWakeRead() async {
        let (c,s) = fixture()
        let pause = Pause(); s.readPause = pause
        c.systemWillSleep(); c.systemDidWake()
        let old = c.wakeAuditTask
        await pause.waitUntilEntered()
        c.systemWillSleep()
        pause.resume(); await old?.value
        XCTAssertTrue(s.isSuspendedForSleep)
        XCTAssertTrue(s.commits.isEmpty)
        s.readPause = nil
        c.systemDidWake(); await c.wakeAuditTask?.value
        XCTAssertFalse(s.isSuspendedForSleep)
    }

    func testPendingExpandPinPreservedUntilPassiveCommitSucceeds() async {
        let (c,s) = fixture()
        s.activeExpand = .init(token: 1, intent: .init(
            isPending: true, afterReveal: true, activate: true, pinOnSuccess: true
        ))
        s.placement = .expanded(.left)
        s.commitSucceeds = false
        c.systemWillSleep()
        let intent = s.pendingAXRecovery
        c.systemDidWake(); await c.wakeAuditTask?.value
        XCTAssertEqual(s.pendingAXRecovery, intent)
        XCTAssertTrue(s.isSuspendedForSleep)
        s.commitSucceeds = true
        await c.runAudit(fullSweep: false)
        XCTAssertTrue(s.isExpanded)
        XCTAssertTrue(s.isPinned)
        XCTAssertNil(s.pendingAXRecovery)
        XCTAssertFalse(s.isSuspendedForSleep)
        XCTAssertEqual(s.raiseStarts, 0)
        XCTAssertEqual(s.watchStarts, 1)
        XCTAssertTrue(s.watchAfterReveal)
        XCTAssertEqual(PrivateAPI.alphas.last, 1)
    }

    func testHiddenAndMinimizedWindowsAreNotMadeVisible() async {
        let (c,s) = fixture()
        NSRunningApplication.hidden = true
        c.systemWillSleep(); c.systemDidWake(); await c.wakeAuditTask?.value
        XCTAssertTrue(s.commits.isEmpty)
        NSRunningApplication.hidden = false
        s.readiness = .invisible
        await c.runAudit(fullSweep: false)
        XCTAssertTrue(s.commits.isEmpty)
        XCTAssertTrue(PrivateAPI.alphas.isEmpty)
        XCTAssertTrue(s.isSuspendedForSleep)
        s.readiness = .ready
        await c.runAudit(fullSweep: false)
        XCTAssertFalse(s.isSuspendedForSleep)
    }

    func testSleepInvalidatesExistingFocusAndRaiseGates() {
        let (c,s) = fixture()
        let focus = FocusWriteGate(), raise = FocusWriteGate(), coordinatorGate = c.lifecycleFocusGate
        s.focusHandoffGate = focus; s.pinnedRaiseGate = raise
        c.systemWillSleep()
        XCTAssertFalse(focus.isActive)
        XCTAssertFalse(raise.isActive)
        XCTAssertFalse(coordinatorGate.isActive)
        XCTAssertEqual(s.geometry.invalidations, 1)
        XCTAssertEqual(s.windowID, 42)
    }
    func testMissedTerminateNotificationReleasesButKeepsRescue() async {
        let (c,s) = fixture()
        c.systemWillSleep()
        s.ownerAlive = false
        c.systemDidWake(); await c.wakeAuditTask?.value
        XCTAssertTrue(c.sessions.isEmpty)
        XCTAssertTrue(c.windowIndex.isEmpty)
        XCTAssertTrue(s.rescueStore.removed.isEmpty)
        XCTAssertTrue(s.commits.isEmpty)
    }

    func testInvalidHandleThenConfirmedAbsentEventuallyReleases() async {
        let (c,s) = fixture()
        s.readiness = .invalidHandle
        WindowSurfaces.census = .absent
        AXExecutor.shared.result = .absent
        c.systemWillSleep(); c.systemDidWake(); await c.wakeAuditTask?.value
        await s.axRediscoveryTask?.value
        XCTAssertNotNil(c.sessions[s.id], "settling must protect absence")
        await s.resumeAfterDeviceWake(systemSettled: true)
        await s.axRediscoveryTask?.value
        XCTAssertTrue(c.sessions.isEmpty)
        XCTAssertEqual(s.rescueStore.removed, [42])
    }

    func testQueuedPinnedRaiseIsStoppedAtAXExecutionBoundary() async {
        let (c,s) = fixture()
        s.placement = .expanded(.left); s.isPinned = true
        let pause = Pause(); AXExecutor.shared.writePause = pause
        s.startPinnedRaise()
        let oldPulse = s.pinnedRaiseTask
        await pause.waitUntilEntered()
        c.systemWillSleep()
        pause.resume(); await oldPulse?.value
        XCTAssertEqual(AXExecutor.shared.raises, 0)
    }

    func testOldAuditDeferCannotUnlockNewWakeAudit() async {
        let (c,s) = fixture()
        let oldPause = Pause(), newPause = Pause()
        s.commitPause = oldPause
        let oldAudit = Task { await c.runAudit(fullSweep: true) }
        await oldPause.waitUntilEntered()
        c.systemWillSleep()
        s.commitPause = newPause
        c.systemDidWake()
        await newPause.waitUntilEntered()
        oldPause.resume(); await oldAudit.value
        XCTAssertTrue(c.auditInFlight)
        newPause.resume(); await c.wakeAuditTask?.value
        XCTAssertFalse(c.auditInFlight)
    }

    func testRemovalDuringPassiveCommitRejectsLateEffects() async {
        let (c,s) = fixture()
        let pause = Pause(); s.commitPause = pause
        c.systemWillSleep(); c.systemDidWake()
        let wake = c.wakeAuditTask
        await pause.waitUntilEntered()
        c.removeSession(s)
        pause.resume(); await wake?.value
        XCTAssertTrue(s.commits.isEmpty)
        XCTAssertTrue(PrivateAPI.alphas.isEmpty)
        XCTAssertEqual(s.records, 0)
        XCTAssertTrue(c.sessions.isEmpty)
    }

    func testPendingCollapseCompletesWithoutHandoff() async {
        let (c,s) = fixture()
        s.placement = .expanded(.left)
        s.activeCollapseToken = 1
        s.commitSucceeds = false
        c.systemWillSleep(); c.systemDidWake(); await c.wakeAuditTask?.value
        XCTAssertEqual(s.pendingAXRecovery, .collapse)
        XCTAssertTrue(s.isExpanded)
        s.commitSucceeds = true
        await c.runAudit(fullSweep: false)
        XCTAssertFalse(s.isExpanded)
        XCTAssertNil(s.pendingAXRecovery)
        XCTAssertEqual(PrivateAPI.alphas.last, 0.01)
    }

    func testCGAbsenceWithAXUnavailableIsNotConfirmedGone() async {
        let (_,s) = fixture()
        s.suspendForDeviceSleep()
        s.isAwaitingAXRecovery = true
        WindowSurfaces.census = .absent
        await s.resumeAfterDeviceWake(systemSettled: true)
        await s.axRediscoveryTask?.value
        XCTAssertTrue(s.isSuspendedForSleep)
        XCTAssertTrue(s.isAwaitingAXRecovery)
        XCTAssertTrue(s.rescueStore.removed.isEmpty)
        XCTAssertEqual(AXExecutor.shared.discoveries, 5)
    }

    func testGroupsRefreshOnlyAfterSuccessfulWakeRehome() async {
        let (c,s) = fixture()
        s.readiness = .unavailable
        c.systemWillSleep(); c.systemDidWake(); await c.wakeAuditTask?.value
        XCTAssertEqual(c.groupRefreshes, 0)
        ScreenGeometry.screens = [CGRect(x: 1600, y: 0, width: 1600, height: 1000)]
        s.readiness = .ready
        await c.runAudit(fullSweep: false)
        XCTAssertEqual(s.lockedScreenFrame, ScreenGeometry.screens[0])
        XCTAssertEqual(c.groupRefreshes, 1)
        c.systemDidWake()
        XCTAssertEqual(c.groupRefreshes, 1)
    }

    func testFailedHeartbeatKeepsLastSuccessAndRetriesAfterShortBackoff() {
        let (_, s) = fixture()
        s.rescueWriteResult = .failed
        let due: TimeInterval = 90000
        s.touchRescueRecordIfDue(now: due)
        XCTAssertEqual(s.lastRescueTouch, 0)
        XCTAssertEqual(s.records, 1)
        XCTAssertEqual(s.nextRescueTouchAttempt, due + WindowSession.rescueHeartbeatRetry)
        s.touchRescueRecordIfDue(now: due + WindowSession.rescueHeartbeatRetry - 1)
        XCTAssertEqual(s.records, 1)
        s.rescueWriteResult = .committed
        let retry = due + WindowSession.rescueHeartbeatRetry
        s.touchRescueRecordIfDue(now: retry)
        XCTAssertEqual(s.records, 2)
        XCTAssertEqual(s.lastRescueTouch, retry)
        XCTAssertEqual(s.nextRescueTouchAttempt, 0)
        s.touchRescueRecordIfDue(now: retry + WindowSession.rescueHeartbeat - 1)
        XCTAssertEqual(s.records, 2)
        s.touchRescueRecordIfDue(now: retry + WindowSession.rescueHeartbeat)
        XCTAssertEqual(s.records, 3)
    }

    func testHeartbeatSkipsWithoutAdvancingSuccessOrRetryWhenIdentityUnavailable() {
        let (_, s) = fixture()
        s.windowID = nil
        s.touchRescueRecordIfDue(now: 90000)
        XCTAssertEqual(s.records, 0)
        XCTAssertEqual(s.lastRescueTouch, 0)
        XCTAssertEqual(s.nextRescueTouchAttempt, 0)
    }

    /// 两个睡眠会话中，若 A 因旧句柄失效转入 isAwaitingAXRecovery，
    /// B 仍处于 .unavailable 等待就绪，唤醒重试通道必须继续重试直到 B 恢复，
    /// 只有当所有剩余睡眠会话都在等 AX 恢复时才提前退出。
    func testWakeRetriesContinueForUnavailableSessionWhenSiblingAwaitsAXRecovery() async {
        let (c, a) = fixture()
        a.readiness = .invalidHandle
        let b = WindowSession()
        b.windowID = 43
        b.windowBox = AXElementBox(id: 43)
        b.readiness = .unavailable
        b.onWindowGone = { [weak c] session in c?.removeSession(session) }
        c.sessions[b.id] = b
        c.windowIndex[43] = b.id

        let firstWakeRead = Pause()
        b.readPause = firstWakeRead
        c.systemWillSleep()
        c.systemDidWake()
        await firstWakeRead.waitUntilEntered()
        b.readPause = nil
        firstWakeRead.resume()
        // 第一拍唤醒扫描里 A 进入 isAwaitingAXRecovery，B 返回 .unavailable；
        // 随后 B 就绪，第二拍唤醒退避必须继续运行并恢复 B，然后因仅剩 A 在等 AX 恢复而退出。
        b.readiness = .ready
        await c.wakeAuditTask?.value
        XCTAssertTrue(a.isAwaitingAXRecovery)
        XCTAssertTrue(a.isSuspendedForSleep)
        XCTAssertFalse(b.isSuspendedForSleep)
        XCTAssertFalse(b.isAwaitingAXRecovery)
    }

}
