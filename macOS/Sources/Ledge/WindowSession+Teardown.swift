import AppKit
import ApplicationServices

private let lifecycleTraceEnabled = ProcessInfo.processInfo.environment["LEDGE_TRACE_LIFECYCLE"] == "1"

private func lifecycleTrace(_ message: @autoclosure () -> String) {
    guard lifecycleTraceEnabled else { return }
    AppLog.info("[LifecycleTrace] " + message())
}

private func lifecycleScalarDescription(_ value: CGFloat) -> String {
    guard value.isFinite else { return String(describing: value) }
    return String(format: "%.1f", Double(value))
}

private func lifecycleFrameDescription(_ frame: CGRect?) -> String {
    guard let frame else { return "nil" }
    return "x=\(lifecycleScalarDescription(frame.origin.x)),y=\(lifecycleScalarDescription(frame.origin.y)),w=\(lifecycleScalarDescription(frame.size.width)),h=\(lifecycleScalarDescription(frame.size.height))"
}

// 解除管理与窗口消失(SPEC §2/§8;HARDENING §4)。
//
// 这一段的共同点是**都在把窗口交还给用户**——主动解除、被移出 allowlist、
// 窗口被销毁或最小化、App 退出。每条路径都必须先确认窗口真的可见了才删救援记录:
// 先删后恢复,恢复失败就是永久丢窗口(SPEC §8)。

@MainActor
extension WindowSession {

    /// 交还管理权(拖离解除/换边前置/审计放弃)。返回是否确认窗口已回到用户手里。
    ///
    /// **交还的契约是"用户拿得到",不是"我撒手了"**。两条调用路径对此的需求截然不同:
    /// 拖离边缘时窗口正在用户手上,不动它才对;而审计放弃管理的触发条件恰恰是
    /// "窗口跑到了我不认识的地方"——它很可能还在屏外,原地撒手等于把它扔了,
    /// 还顺手删掉唯一的线索。与其在放弃分支上打补丁,不如让这里自己判可达:
    /// 正常拖离时判定必然通过(一次 WindowServer 直读,零 AX IPC),代价可忽略。
    /// 交还的三种结局。曾经是 `Bool`,而 `true` 同时表示"救回来了"和"中途被新一轮接管"——
    /// 后者被调用方一律当成前者,紧接着 `removeSession`。于是"拖离边缘后立刻拖回来"会把
    /// **新接管那一轮的 session 删掉**:窗口重新收好了,却没有任何东西在管它。
    /// 三态是把两件不同的事分开说,不是为了好看(2026-08-16 Codex 第八轮)。
    enum DetachOutcome {
        /// 交还完成,窗口用户够得着,救援记录已删
        case recovered
        /// 交还完成,但窗口没能回到可达位置,救援记录保留,调用方应补救
        case stranded
        /// 中途被新一轮接管:这个 session 归新持有者,**调用方不得回收,也不必补救**
        case superseded
    }

    func detachInPlace() async -> DetachOutcome {
        cancelSleepRecovery()
        lifecycleTrace(
            "detach.begin tag=\(tag) gen=\(generation) window=\(windowID.map { String($0) } ?? "nil") placement=\(String(describing: placement))"
        )
        if isAwaitingAXRecovery {
            // 下面只等 2s:当场发起一轮,不能指望这段时间里恰好赶上一拍(可能已退避的)审计
            retryAXRediscoveryIfNeeded()
            let waitGeneration = generation
            let waitWindowID = windowID
            let waitEpoch = axRediscoveryEpoch
            switch await waitForAXRecovery(
                generation: waitGeneration, windowID: waitWindowID, epoch: waitEpoch
            ) {
            case .ready:
                break
            case .superseded:
                return .superseded
            case .timedOut:
                return abandonAXRecovery(reason: "拖离期间 AX 句柄重发现超时")
            }
        }
        invalidateActiveExpand()
        invalidateActiveCollapse()
        cancelAXRediscovery()
        cancelPinnedRaise()
        generation += 1
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        teardownWindowObserver()
        hideMirrorIfLoaded()
        indicator.hide()
        guard let windowID else {
            placement = .floating
            return .recovered
        }
        let gen = generation
        let reachable = await ensureReachable(windowID: windowID, generation: gen)
        lifecycleTrace(
            "detach.reachability tag=\(tag) gen=\(gen) window=\(windowID) reachable=\(reachable) placement=\(String(describing: placement))"
        )
        // 拖离边缘后**立刻又拖回来**时,新的 resnap 已经在跑;旧的 detach 若继续走完,
        // 会把 placement 按回 .floating,而调用方紧接着 removeSession——窗口重新收好了,
        // 却没有任何东西管它(2026-08-16 Codex 第六轮)。轮次变了就把收尾交给新持有者。
        guard isCurrentTeardown(generation: gen, windowID: windowID) else {
            return .superseded
        }
        PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
        applyRelatedAlpha(1.0)
        // 判据只有"够得着"。alpha 的返回码进不了判据:跨进程 CGS 写恒返回成功(SPEC §3),
        // 拿它当条件时恒真、等于没写;而符号哪天缺失它又恒假,变成记录永不删除、
        // 每次启动白搬一次窗口——两头都不对(SPEC §8)。
        if reachable {
            rescueStore.remove(windowID: windowID, pid: pid)
        } else {
            AppLog.warning("⚠️ [Session] \(tag) 交还未确认(窗口仍不可达),保留救援记录")
        }
        placement = .floating
        return reachable ? .recovered : .stranded
    }

    /// 窗口已经够得着就不动它——交还不该顺手改变用户看到的位置。
    /// 够不着才拉回屏内,并回读确认(判据见 SPEC §8:够得着,不是坐标相等)。
    private func ensureReachable(windowID: CGWindowID, generation gen: Int) async -> Bool {
        guard isCurrentTeardown(generation: gen, windowID: windowID) else {
            lifecycleTrace("reachability.stale_before_read tag=\(tag) gen=\(gen) window=\(windowID)")
            return false
        }
        let boxes = ScreenGeometry.allBoxesAX()
        let usable = boxes.map(\.visible)
        // **这一读必须走 AX,不能用 WindowServer 直读。** 曾经用的是 `WindowSurfaces.bounds`,
        // 理由写在下面那段:"那时窗口静止已久,两个源一致"。这条路径上那个前提不成立——
        // 交还常常紧跟一次 collapse,而那次提交可能还在 AX 串行道上没落地。WindowServer
        // 侧读到的是**旧位置**(下面实测差 20ms),于是判成"够得着"、跳过纠正写、删掉救援记录,
        // 紧接着那次陈旧的 AX 写才落地,把窗口搬回屏外——alpha 已恢复但只剩 1pt 在屏内,
        // 记录也没了,再没有任何恢复路径(2026-08-15 Codex 审查发现,机制经代码核对确认)。
        //
        // 走 AX 读还顺带解决了排序:它和那次陈旧的写在同一条 per-PID 串行道上,
        // 排在后面就一定读得到写之后的结果。代价是一次 IPC,只在交还路径上付。
        var read = await readFrame()
        if read == nil {
            switch await recoverFromFailedReachabilityRead(windowID: windowID, usable: usable) {
            case .swappedHandle:
                guard isCurrentTeardown(generation: gen, windowID: windowID) else { return false }
                read = await readFrame()
            case .windowServer(let reachable):
                lifecycleTrace("reachability.window_server tag=\(tag) gen=\(gen) window=\(windowID) reachable=\(reachable)")
                return reachable && isCurrentTeardown(generation: gen, windowID: windowID)
            case .unresolved:
                break
            }
        }
        guard let actual = read else {
            lifecycleTrace("reachability.read_failed tag=\(tag) gen=\(gen) window=\(windowID)")
            return false
        }
        guard isCurrentTeardown(generation: gen, windowID: windowID) else {
            lifecycleTrace(
                "reachability.stale_after_read tag=\(tag) gen=\(gen) window=\(windowID) actual=\(lifecycleFrameDescription(actual))"
            )
            return false
        }
        let actualReachable = SnapGeometry.isReachable(actual, visibleFrames: usable)
        lifecycleTrace(
            "reachability.read tag=\(tag) gen=\(gen) window=\(windowID) actual=\(lifecycleFrameDescription(actual)) usable=\(usable.map { lifecycleFrameDescription($0) }.joined(separator: ";")) locked=\(lifecycleFrameDescription(lockedScreenFrame)) reachable=\(actualReachable) screens=\(usable.count)"
        )
        if actualReachable { return true }
        let target = SnapGeometry.rescueOrigin(
            safeOrigin: actual.origin, size: actual.size,
            recordedDisplay: lockedScreenFrame ?? .zero, screens: boxes
        )
        AppLog.info("🛟 [Session] \(tag) 交还前窗口不可达,拉回 \(Int(target.x)),\(Int(target.y))")
        lifecycleTrace(
            "reachability.rescue_target tag=\(tag) gen=\(gen) window=\(windowID) target=x=\(lifecycleScalarDescription(target.x)),y=\(lifecycleScalarDescription(target.y)) locked=\(lifecycleFrameDescription(lockedScreenFrame))"
        )
        let rescueCommitted = await commitPositionIfCurrent(
            target, generation: gen, windowID: windowID, patient: true
        )
        lifecycleTrace(
            "reachability.rescue_commit tag=\(tag) gen=\(gen) window=\(windowID) committed=\(rescueCommitted)"
        )
        guard rescueCommitted else { return false }
        // 回读换成 AX,不能沿用上面那次 WindowServer 直读。**两个源在这一刻不同步**:
        // AX 写返回只代表指令已投递(SPEC §5),WindowServer 侧几何要再过一拍才更新。
        // 实测(2026-08-09,双源逐拍采样):拉回刚落地时 WS 仍报旧的 x=3327、AX 已是 2742,
        // 20ms 后 WS 才跟上。按 WS 判就是"救援失败"——记录留着,下次启动 RescueReplayer
        // 又把一个本来好好的窗口搬一次(真机连续复现)。
        // 上面那次直读不用改:那时窗口静止已久,两个源一致,而它换来零 AX IPC。
        guard let verified = await readFrame() else {
            lifecycleTrace("reachability.verify_read_failed tag=\(tag) gen=\(gen) window=\(windowID)")
            return false
        }
        guard isCurrentTeardown(generation: gen, windowID: windowID) else {
            lifecycleTrace(
                "reachability.stale_after_verify tag=\(tag) gen=\(gen) window=\(windowID) verified=\(lifecycleFrameDescription(verified))"
            )
            return false
        }
        let verifiedReachable = SnapGeometry.isReachable(verified, visibleFrames: usable)
        lifecycleTrace(
            "reachability.verify tag=\(tag) gen=\(gen) window=\(windowID) verified=\(lifecycleFrameDescription(verified)) usable=\(usable.map { lifecycleFrameDescription($0) }.joined(separator: ";")) reachable=\(verifiedReachable)"
        )
        return verifiedReachable
    }

    /// 解除吸附并恢复窗口到贴边可见位(正常退出/停用时;SPEC §8)。
    ///
    /// 返回**用户此刻是否真的够得着这个窗口**。曾经是 `Void`,于是"没救回来"只表现为
    /// 一行警告,紧接着还无条件打印"已恢复并解除吸附"——两句自相矛盾,而调用方
    /// 拿不到任何可据以行动的东西(2026-08-16 产品复审)。退出路径上这个区别是要命的:
    /// Ledge 一走,就再没有任何东西能把那个窗口弄回来,只剩下次启动的救援重放。
    @discardableResult
    func restoreAndRelease() async -> DetachOutcome {
        cancelSleepRecovery()
        if isAwaitingAXRecovery {
            // 下面只等 2s:当场发起一轮,不能指望这段时间里恰好赶上一拍(可能已退避的)审计
            retryAXRediscoveryIfNeeded()
            let waitGeneration = generation
            let waitWindowID = windowID
            let waitEpoch = axRediscoveryEpoch
            switch await waitForAXRecovery(
                generation: waitGeneration, windowID: waitWindowID, epoch: waitEpoch
            ) {
            case .ready:
                break
            case .superseded:
                return .superseded
            case .timedOut:
                return abandonAXRecovery(reason: "放回期间 AX 句柄重发现超时")
            }
        }
        invalidateActiveExpand()
        invalidateActiveCollapse()
        cancelAXRediscovery()
        cancelPinnedRaise()
        generation += 1
        let gen = generation
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        teardownWindowObserver()
        hideMirrorIfLoaded()
        indicator.hide()
        guard let windowID else {
            placement = .floating
            return .recovered   // 没有窗口可还,不算失败
        }
        guard isCurrentTeardown(generation: gen, windowID: windowID) else {
            return .superseded
        }
        // **alpha 先无条件恢复,再谈位置。** 原先这三个条件绑在同一个 guard 上,少任何一个
        // 就直接返回——而 `resnap()` 的过渡态恰恰满足"placement 已是 .floating、alpha 还是 0.01":
        // 退出或移出 allowlist 撞进那几百毫秒,窗口就永久隐形地留在那儿(2026-08-15 Codex 审查发现)。
        // 位置能不能摆正是次要的,用户至少得先能看见它。
        PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
        applyRelatedAlpha(1.0)
        if let screen = lockedScreenBox, let edge = placement.edge {
            let currentFrame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
            _ = await commitPositionIfCurrent(
                SnapGeometry.expandedOrigin(
                    edge: edge, windowFrame: currentFrame, visibleFrame: screen.visible
                ), generation: gen, windowID: windowID, patient: true
            )
        }
        // 判据是"够得着",不是 alpha 的返回码。跨进程 CGS 写**恒返回成功**(SPEC §3 实测),
        // 拿它当条件等于无条件删记录——而这里若位置没落地(App 卡住、退出竞速),
        // 删掉的就是一个还在屏外的窗口的唯一线索(SPEC §8)。`detachInPlace` 一直是这么把关的。
        let recovered = await ensureReachable(windowID: windowID, generation: gen)
        // 与 `detachInPlace` 同一道闸:这两次 await 期间用户可能又把窗口拖到边缘吸上了
        // (菜单「放回」「全部放回」两条路都不动受管列表,resnap 复用的正是这个 session)。
        // 旧的放回若继续走完,会把 placement 按回 .floating,而调用方紧接着 removeSession——
        // 窗口重新收好了,却没有任何东西管它。姊妹函数第六轮就补了这道闸,这条一直漏着
        guard isCurrentTeardown(generation: gen, windowID: windowID) else {
            return .superseded
        }
        if recovered {
            rescueStore.remove(windowID: windowID, pid: pid)
        }
        placement = .floating
        lockedScreenFrame = nil
        lockedScreen = nil
        // 两条日志分开写。原先是"仍不可达"之后无条件再打一句"已恢复并解除吸附",
        // 两句互相打脸,而读日志的人会信后一句(级别也分开:没救回是 warning)
        if recovered {
            AppLog.info("↩️ [Session] \(tag) 已恢复并解除吸附")
        } else {
            AppLog.warning("⚠️ [Session] \(tag) 解除吸附,但窗口仍不在屏内——救援记录保留,下次启动重试")
        }
        return recovered ? .recovered : .stranded
    }

    // MARK: - 权限失效逃生(SPEC §9)

    /// 辅助功能权限在运行时被撤销:AX 已经不能用了,而窗口正躺在屏外、还是透明的。
    ///
    /// "没权限就只能干看着"是不成立的——隐藏用到的两样东西各有一条**不依赖 AX 授权**的
    /// 通道:`CGSSetWindowAlpha` 与 `SLSMoveWindow` 都直接对 WindowServer 说话。
    /// 撤销 AX 撤不掉它们,所以该走的路是退到这条通道,把窗口原样还给用户。
    ///
    /// 但表面移动只改 WindowServer 侧几何,目标 App 自己仍认为窗口在屏外(见 PrivateAPI
    /// 的说明),下一次重绘或用户交互就可能把它弹回那个幻影位置。所以**救援记录必须保留**:
    /// 权限恢复后由重放路径补一次权威的 AX 提交,那时才算真正落定。
    func evacuate() {
        cancelSleepRecovery()
        invalidateActiveExpand()
        invalidateActiveCollapse()
        cancelAXRediscovery()
        cancelPinnedRaise()
        generation += 1
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        teardownWindowObserver()
        indicator.hide()
        hideMirrorIfLoaded()
        guard let windowID else {
            placement = .floating
            return
        }
        PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
        applyRelatedAlpha(1.0)
        relatedSurfaces.invalidate()

        let boxes = ScreenGeometry.allBoxesAX()
        if let actual = WindowSurfaces.bounds(of: windowID),
           !SnapGeometry.isReachable(actual, visibleFrames: boxes.map(\.visible)) {
            let target = SnapGeometry.rescueOrigin(
                safeOrigin: actual.origin, size: actual.size,
                recordedDisplay: lockedScreenFrame ?? .zero, screens: boxes
            )
            // 试一把,但**不能据此宣称拉回了**:`SLSMoveWindow` 跨进程同样是空操作
            // (SPEC §3 三重互证),返回码恒 0,那个"移动失败"分支永远不会打印——
            // 日志会一直宣称已经救回一个纹丝不动的窗口。真正兜底的是**保留下来的救援记录**:
            // 权限恢复后由重放补一次权威的 AX 提交,那时才算落定(SPEC §9)。
            PrivateAPI.moveWindowSurface(windowID: windowID, to: target)
            AppLog.info("🛟 [Session] \(tag) 权限失效,已试 WindowServer 通道拉回"
                + " \(Int(target.x)),\(Int(target.y));跨进程写多半无效,救援记录已保留待权限恢复")
        }
        placement = .floating
    }

    // MARK: - 窗口消失处理(SPEC §2)

    /// AX 句柄重建可能发生在展开动画把 `placement` 提前提交为 `.expanded` 之后。
    /// 这时旧展开任务已经被 generation 淘汰,必须把真实窗口重新落到展开位,
    /// 再挂上离开检测和图钉按钮;否则状态会说展开,窗口却可能停在收纳位或动画中间。
    private func resumePendingExpandIfNeeded(
        _ recovery: ExpandRecoveryIntent, generation expectedGeneration: Int
    ) async {
        guard recovery.isPending,
              generation == expectedGeneration,
              case .snapped = placement else { return }
        await expand(
            activate: recovery.activate,
            afterReveal: recovery.afterReveal,
            pinOnSuccess: recovery.pinOnSuccess,
            untimedReveal: recovery.untimedReveal
        )
    }

    private func resumeExpandedWatchIfNeeded(
        generation expectedGeneration: Int? = nil,
        recovery: ExpandRecoveryIntent = .none,
        repairPosition: Bool = false,
        snapshot: ExpandedWatchPolicy.Snapshot? = nil,
        restartPinnedPulse: Bool = true
    ) async {
        guard let edge = placement.edge, let screen = lockedScreenBox else { return }
        let gen = expectedGeneration ?? generation
        guard generation == gen else { return }
        if recovery.isPending, case .snapped = placement {
            // AX 恢复成功但位置尚未能确认时,只能保留安全的收纳态。
            // 固定意图不应在没有真实展开位置的情况下提交。
            applyPinnedState(false)
            showIndicator(edge: edge)
            enterCompatPolling(reason: "AX 句柄重建后展开位置未确认")
            AppLog.warning("⚠️ [Session] \(tag) AX 句柄重建后展开位置未确认,保留收纳态")
            return
        }
        guard case .expanded = placement else { return }
        let frame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        let origin = SnapGeometry.expandedOrigin(
            edge: edge, windowFrame: frame, visibleFrame: screen.visible
        )
        if repairPosition {
            guard let expectedID = windowID else {
                placement = .snapped(edge)
                applyPinnedState(false)
                showIndicator(edge: edge)
                if recovery.activate { handOffKeyboardAfterStow() }
                return
            }
            let landed = await commitPosition(
                origin,
                patient: true,
                isCurrent: { [weak self] in
                    self?.generation == gen && self?.windowID == expectedID
                }
            )
            guard generation == gen, windowID == expectedID else { return }
            guard landed else {
                placement = .snapped(edge)
                applyPinnedState(false)
                showIndicator(edge: edge)
                enterCompatPolling(reason: "AX 句柄重建后展开位未落地")
                if recovery.activate { handOffKeyboardAfterStow() }
                AppLog.warning("⚠️ [Session] \(tag) AX 句柄重建后展开位未落地,已回到收纳态")
                return
            }
            PrivateAPI.setWindowAlpha(windowID: expectedID, alpha: 1.0)
            applyRelatedAlpha(1.0)
        }
        if recovery.isPending, recovery.activate {
            guard generation == gen, let expectedID = windowID else { return }
            onWillSelfActivate?(pid)
            NSRunningApplication(processIdentifier: pid)?.activate(options: [])
            let focusGate = beginFocusHandoff()
            defer { endFocusHandoff(focusGate) }
            if await AppFocusProbe.focus(windowBox, pid: pid, expectedWindowID: expectedID, gate: focusGate) == false {
                AppLog.warning("⚠️ [Session] \(tag) AX 句柄重建后已恢复展开,但键盘焦点交接失败")
            }
            guard generation == gen, windowID != nil else { return }
        }
        // 展开动画被句柄重建打断时,固定意图属于这一轮事务,成功恢复后再提交。
        if recovery.pinOnSuccess {
            applyPinnedState(true)
        } else if isPinned, restartPinnedPulse {
            // 既有固定态也会在句柄重建时失去旧 pulse,恢复后必须重新挂上。
            startPinnedRaise()
        }
        // AX 恢复后的展开态仍没有收纳代理;固定入口由图钉看守。
        indicator.hide()
        startExpandedWatch(
            edge: edge,
            expandedOrigin: origin,
            size: snappedWindowSize,
            afterReveal: recovery.afterReveal,
            untimedReveal: recovery.untimedReveal,
            snapshot: snapshot
        )
    }

    private static let axRediscoveryAttempts = 5
    private static let axRediscoveryDelay: Duration = .milliseconds(180)
    private static let axRecoveryWaitTimeout: TimeInterval = 2.0

    private enum AXRecoveryWaitResult {
        case ready
        case superseded
        case timedOut
    }

    private func waitForAXRecovery(
        generation expectedGeneration: Int,
        windowID expectedWindowID: CGWindowID?,
        epoch expectedEpoch: UInt64
    ) async -> AXRecoveryWaitResult {
        let deadline = CACurrentMediaTime() + Self.axRecoveryWaitTimeout
        while isAwaitingAXRecovery {
            guard isCurrentAXRecoveryWait(
                generation: expectedGeneration,
                windowID: expectedWindowID,
                epoch: expectedEpoch
            ) else { return .superseded }
            let remaining = deadline - CACurrentMediaTime()
            guard remaining > 0 else { return .timedOut }
            let waiterID = UUID()
            let timeoutTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                self?.cancelAXRecoveryWaiter(id: waiterID)
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard isAwaitingAXRecovery,
                          isCurrentAXRecoveryWait(
                              generation: expectedGeneration,
                              windowID: expectedWindowID,
                              epoch: expectedEpoch
                          ) else {
                        continuation.resume()
                        return
                    }
                    registerAXRecoveryWaiter(id: waiterID, continuation: continuation)
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelAXRecoveryWaiter(id: waiterID)
                }
            }
            timeoutTask.cancel()
        }
        guard isCurrentAXRecoveryWait(
            generation: expectedGeneration,
            windowID: expectedWindowID,
            epoch: expectedEpoch
        ) else { return .superseded }
        return .ready
    }

    private func isCurrentAXRecoveryWait(
        generation expectedGeneration: Int,
        windowID expectedWindowID: CGWindowID?,
        epoch expectedEpoch: UInt64
    ) -> Bool {
        generation == expectedGeneration
            && windowID == expectedWindowID
            && axRediscoveryEpoch == expectedEpoch
            && !Task.isCancelled
    }

    /// 交还路径不能在 AX 句柄失效时碰旧元素。WindowServer 能确认窗口当前可见时
    /// 可以安全完成交还;否则保留救援记录,让下次启动用新句柄重试。
    private func abandonAXRecovery(reason: String) -> DetachOutcome {
        cancelAXRediscovery()
        cancelPinnedRaise()
        generation += 1
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        teardownWindowObserver()
        hideMirrorIfLoaded()
        indicator.hide()

        var visible = false
        if let windowID {
            PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
            applyRelatedAlpha(1.0)
            // 走到这里多半是窗口被隐藏了,只查屏上窗口的 `bounds(of:)` 会永远答 nil
            visible = windowServerShowsReachable(visibleFrames: ScreenGeometry.allVisibleFramesAX())
        }
        placement = .floating
        AppLog.warning("⚠️ [Session] \(tag) \(reason)"
            + (visible
                ? ",WindowServer 当前在屏内,仍保留救援记录等待 AX 确认"
                : ",保留救援记录"))
        // WindowServer 的读数不能证明旧 AX 写入已经排空。即使当前看起来可达,
        // 迟到的 collapse/expand 仍可能随后把窗口移回屏外;只有新句柄上的 AX 回读
        // 才能允许删除记录。返回 stranded 让 coordinator 走已有的重放路径。
        return .stranded
    }

    func cancelAXRediscovery() {
        axRediscoveryEpoch &+= 1
        axRediscoveryTask?.cancel()
        axRediscoveryTask = nil
        isAwaitingAXRecovery = false
        pendingAXRecovery = nil
        axRediscoveryFailedRounds = 0
        axRediscoveryAuditSkips = 0
    }

    // MARK: - Device sleep suspension

    /// Pause effects, not ownership or AX identity. The same intent queue used
    /// by AX/rehome recovery retains unfinished expand/collapse requests.
    func suspendForDeviceSleep() {
        let queued = pendingAXRecovery
        let expand = invalidateActiveExpand()
        let collapse = invalidateActiveCollapse()
        if collapse || queued == .collapse {
            pendingAXRecovery = .collapse
        } else if expand.isPending {
            if case .expand(let previous)? = queued {
                pendingAXRecovery = .expand(previous.merged(with: expand))
            } else {
                pendingAXRecovery = .expand(expand)
            }
        }
        if let edge = activeManagementEdge, windowID != nil {
            placement = .snapped(edge)
        }
        activeManagementEdge = nil
        pendingRehomeScreenFrame = activeRehomeScreenFrame ?? pendingRehomeScreenFrame
        isSuspendedForSleep = true
        generation += 1 // also invalidates queued geometry and focus writes
        axRediscoveryEpoch &+= 1
        axRediscoveryTask?.cancel()
        axRediscoveryTask = nil
        cancelPinnedRaise()
        hoverIntentToken &+= 1
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        hideMirrorIfLoaded()
        indicator.hide()
        pinControl.hide()
        auditTally = .clean
        lastCorrectionLanded = true
        // Keep good handles and observers. Only an actual invalid-element
        // result or destroyed event opts into AX rediscovery.
    }

    /// Explicit removal/resnap takes ownership; a late wake may never revive it.
    func cancelSleepRecovery() {
        guard isSuspendedForSleep else { return }
        isSuspendedForSleep = false
        generation += 1
        pendingRehomeScreenFrame = nil
    }

    enum WakeReadiness: Sendable { case ready, invisible, invalidHandle, unavailable }

    func probeWakeReadiness(windowID expectedID: CGWindowID) async -> WakeReadiness {
        let box = windowBox
        return await AXExecutor.shared.perform(pid: pid, label: "wakeReadiness") {
            AXExecutor.configureTimeout(box.element, seconds: AXExecutor.discoveryTimeout)
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(
                box.element, kAXMinimizedAttribute as CFString, &value
            )
            if result == .invalidUIElement { return WakeReadiness.invalidHandle }
            guard result == .success, let minimized = value as? Bool else {
                return WakeReadiness.unavailable
            }
            if minimized { return WakeReadiness.invisible }
            guard let actualID = PrivateAPI.windowID(for: box.element) else {
                return WakeReadiness.unavailable
            }
            return actualID == expectedID ? WakeReadiness.ready : WakeReadiness.invalidHandle
        } ?? .unavailable
    }

    func resumeAfterDeviceWake(systemSettled: Bool) async {
        guard isSuspendedForSleep, !Task.isCancelled, let expectedID = windowID else { return }
        guard ownerAlive else {
            // A missed terminate notification is not AX unavailability. Keep
            // the record for the App's possible state restoration on relaunch.
            releaseAfterWindowGone(reason: "wake-owner-exited", dropRescueRecord: false)
            return
        }
        if isAwaitingAXRecovery {
            retryAXRediscoveryIfNeeded(allowAbsentRelease: systemSettled)
            return
        }
        guard NSRunningApplication(processIdentifier: pid)?.isHidden == false else { return }
        let gen = generation
        let readiness = await probeWakeReadiness(windowID: expectedID)
        guard isSuspendedForSleep, isCurrentTeardown(generation: gen, windowID: expectedID) else { return }
        switch readiness {
        case .invalidHandle:
            teardownWindowObserver()
            isAwaitingAXRecovery = true
            retryAXRediscoveryIfNeeded(allowAbsentRelease: systemSettled)
            return
        case .invisible, .unavailable:
            return // no retry deadline can surrender a sleeping/unready window
        case .ready:
            break
        }
        guard NSRunningApplication(processIdentifier: pid)?.isHidden == false,
              WindowSurfaces.presence(windowID: expectedID, pid: pid) == .present,
              let previous = lockedScreenFrame,
              let home = SnapGeometry.rehomeScreen(previous: previous, screens: ScreenGeometry.allFramesAX()) else { return }
        // Reuse the existing geometry transaction. Passive completion preserves
        // expand/collapse/pin intent but does not replay pre-sleep focus authority.
        let afterReveal: Bool
        let untimedReveal: Bool
        if case .expand(let intent)? = pendingAXRecovery {
            afterReveal = intent.afterReveal
            untimedReveal = intent.untimedReveal
        } else {
            afterReveal = false
            untimedReveal = false
        }
        let landed = await rehome(to: home, passiveWake: true)
        guard landed, isSuspendedForSleep,
              isCurrentTeardown(generation: gen + 1, windowID: expectedID) else { return }
        isSuspendedForSleep = false
        pendingRehomeScreenFrame = nil
        setupWindowObserver()
        // Sleep time is not mouse dwell or evidence of a new focus choice.
        expandedWatchSnapshot = nil
        if let edge = placement.edge { showIndicator(edge: edge) }
        let watchIntent = ExpandRecoveryIntent(
            isPending: false, afterReveal: afterReveal, activate: false, pinOnSuccess: false,
            untimedReveal: untimedReveal
        )
        await resumeExpandedWatchIfNeeded(
            generation: generation, recovery: watchIntent, restartPinnedPulse: false
        )
        AppLog.info("♻️ [Session] \(tag) 唤醒后原窗口已恢复受控(不激活、不写焦点)")
    }

    /// 在 AX 句柄失效后有限重试。旧句柄不能重新注册 observer,也不能继续拿来做审计或写位置;
    /// 找不到替代句柄时保留 session 和救援记录,下一轮审计再触发同样的有限尝试。
    ///
    /// `throttled` 只给审计兜底用:连续落空后按轮数退避(见 `noteAXRediscoveryRoundFailed`)。
    /// 用户叫回/收起、唤醒、退出前的等待都不节流——那些时刻有人在等结果。
    func retryAXRediscoveryIfNeeded(allowAbsentRelease: Bool = true, throttled: Bool = false) {
        guard isAwaitingAXRecovery, axRediscoveryTask == nil else { return }
        if throttled, axRediscoveryAuditSkips > 0 {
            axRediscoveryAuditSkips -= 1
            return
        }
        guard let expectedWindowID = windowID else {
            isAwaitingAXRecovery = false
            pendingAXRecovery = nil
            releaseAfterWindowGone(reason: "AX 句柄失效且窗口身份不可得", dropRescueRecord: ownerAlive)
            return
        }
        scheduleAXRediscovery(generation: generation, windowID: expectedWindowID, allowAbsentRelease: allowAbsentRelease)
    }

    private func scheduleAXRediscovery(generation expectedGeneration: Int, windowID expectedWindowID: CGWindowID, allowAbsentRelease: Bool = true) {
        axRediscoveryEpoch &+= 1
        let rediscoveryEpoch = axRediscoveryEpoch
        axRediscoveryTask?.cancel()
        axRediscoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.axRediscoveryEpoch == rediscoveryEpoch {
                    self.axRediscoveryTask = nil
                }
            }
            for attempt in 0..<Self.axRediscoveryAttempts {
                guard self.isCurrentTeardown(
                    generation: expectedGeneration, windowID: expectedWindowID
                ) else { return }
                if attempt > 0 {
                    do { try await Task.sleep(for: Self.axRediscoveryDelay) } catch { return }
                }
                switch await AXExecutor.findWindow(
                    pid: self.pid, windowID: expectedWindowID, label: "rediscoverWindow"
                ) {
                case .found(let replacement):
                    guard self.isCurrentTeardown(
                        generation: expectedGeneration, windowID: expectedWindowID
                    ) else { return }
                    self.windowBox = replacement
                    self.isAwaitingAXRecovery = false
                    self.axRediscoveryFailedRounds = 0
                    self.axRediscoveryAuditSkips = 0
                    self.collapseNotLandedStreak = 0
                    self.setupWindowObserver()
                    if self.isSuspendedForSleep { return }
                    if let screenFrame = self.pendingRehomeScreenFrame {
                        self.pendingRehomeScreenFrame = nil
                        // 迁屏优先于恢复展开/收起意图,否则恢复动作会先按旧屏坐标落地。
                        let rehomeLanded = await self.rehome(to: screenFrame)
                        guard rehomeLanded,
                              !Task.isCancelled,
                              self.axRediscoveryEpoch == rediscoveryEpoch,
                              !self.isAwaitingAXRecovery,
                              self.windowID == expectedWindowID else { return }
                        if self.isPinned, self.isExpanded {
                            // rehome 会抢新 generation,因此不能依赖前一条恢复分支
                            // 的 pulse;迁屏完成后按新句柄重新挂上。
                            self.startPinnedRaise()
                        }
                        return
                    }
                    let recovery = self.pendingAXRecovery
                    let followUpGeneration: Int
                    switch recovery {
                    case .expand(let intent)? where intent.isPending:
                        if case .snapped = self.placement {
                            followUpGeneration = expectedGeneration + 1
                            await self.resumePendingExpandIfNeeded(
                                intent, generation: expectedGeneration
                            )
                        } else {
                            followUpGeneration = expectedGeneration
                            await self.resumeExpandedWatchIfNeeded(
                                generation: expectedGeneration,
                                recovery: intent,
                                repairPosition: true,
                                snapshot: self.expandedWatchSnapshot
                            )
                        }
                    case .collapse? where self.isExpanded:
                        followUpGeneration = expectedGeneration + 1
                        await self.collapse(reason: .recovery)
                    default:
                        followUpGeneration = expectedGeneration
                        await self.resumeExpandedWatchIfNeeded(
                            generation: expectedGeneration,
                            recovery: .none,
                            repairPosition: false,
                            snapshot: self.expandedWatchSnapshot
                        )
                    }
                    guard self.generation == followUpGeneration,
                          self.windowID == expectedWindowID,
                          !self.isAwaitingAXRecovery,
                          !Task.isCancelled else { return }
                    if let recovery, self.pendingAXRecovery == recovery {
                        self.pendingAXRecovery = nil
                    }
                    AppLog.info("♻️ [Session] \(self.tag) AX 元素被重建,句柄已重发现,保持受控")
                    return
                case .absent:
                    guard allowAbsentRelease else { continue }
                    // AX 列表可能过滤掉别的 Space/隐藏窗口;CG 存在或不可用都先重试。
                    guard WindowSurfaces.presence(windowID: expectedWindowID, pid: self.pid) == .absent else {
                        continue
                    }
                    guard attempt == Self.axRediscoveryAttempts - 1 else { continue }
                    do { try await Task.sleep(for: Self.windowGoneSettle) } catch { return }
                    guard self.isCurrentTeardown(
                        generation: expectedGeneration, windowID: expectedWindowID
                    ) else { return }
                    guard WindowSurfaces.presence(windowID: expectedWindowID, pid: self.pid) == .absent else {
                        if self.noteAXRediscoveryRoundFailed() {
                            AppLog.warning("⚠️ [Session] \(self.tag) AX 重发现暂未成功(连续 \(self.axRediscoveryFailedRounds) 轮),WindowServer 未确认窗口消失,保留受控等待下次审计")
                        }
                        return
                    }
                    self.isAwaitingAXRecovery = false
                    self.pendingAXRecovery = nil
                    self.releaseAfterWindowGone(reason: "AX 重发现后窗口消失", dropRescueRecord: self.ownerAlive)
                    return
                case .unavailable:
                    // 权限短路或目标 App 卡住时不能据此判定窗口消失,继续有限重试。
                    continue
                }
            }
            guard self.isCurrentTeardown(
                generation: expectedGeneration, windowID: expectedWindowID
            ) else { return }
            if self.noteAXRediscoveryRoundFailed() {
                AppLog.warning("⚠️ [Session] \(self.tag) AX 句柄重发现暂未成功(连续 \(self.axRediscoveryFailedRounds) 轮),不使用旧句柄,保留救援记录等待下次审计")
            }
        }
    }

    /// 一轮重发现落空。审计兜底的下一轮按轮数指数退避:跳过 0、1、3、7、15 次 2s 审计,
    /// 即间隔 2s → 4s → 8s → 16s → 32s 封顶。返回值决定是否写日志:只在第 1、2、4、8… 轮
    /// 留一行——其余是同一句话的复读,却把真正有用的行挤出了日志。
    private func noteAXRediscoveryRoundFailed() -> Bool {
        axRediscoveryFailedRounds += 1
        let rounds = axRediscoveryFailedRounds
        axRediscoveryAuditSkips = (1 << min(rounds - 1, 4)) - 1
        return rounds & (rounds - 1) == 0
    }

    enum AXHandleVerdict { case replaced(AXElementBox), missing, alive, unknown }

    /// 句柄调用失败后的复核。**不看错误码**:失效句柄回的是 `invalidUIElement` 还是
    /// `cannotComplete` 因 App 而异,按码分流迟早有一种分错。改问 AX 列表本身:按窗口号重新枚举,
    /// 拿到的不是手里这个元素 → 已被替换;窗口不在列表里 → 缺席(多半被目标 App 隐藏);
    /// 拿到的就是它 → 句柄没问题,是目标 App 没答上;枚举本身没答上 → 不知道,按"还活着"处理。
    func verifyAXHandleAfterRejectedCall() async -> AXHandleVerdict {
        guard let expectedWindowID = windowID else { return .unknown }
        let current = windowBox
        switch await AXExecutor.findWindow(pid: pid, windowID: expectedWindowID, label: "verifyHandle") {
        case .found(let live): return live.isSameElement(as: current) ? .alive : .replaced(live)
        case .absent: return .missing
        case .unavailable: return .unknown
        }
    }

    /// 展开的权威提交没落地,`expand()` 已回滚成收纳态。死句柄下用户每点一次都是同样的回滚,
    /// 所以先复核:句柄被替换 → 走统一失效入口,展开意图随 `invalidateActiveExpand` 存进
    /// `pendingAXRecovery`,重发现(通常第一次就中)后自动再展开一次——用户要的就是展开;
    /// 窗口缺席(被隐藏)→ 意图作废再进恢复,看不见的窗口没有"展开"可言。
    func expandDidNotLand(isCurrent: () -> Bool) async {
        let verdict = await verifyAXHandleAfterRejectedCall()
        guard isCurrent() else { return }
        switch verdict {
        case .replaced:
            AppLog.warning("⚠️ [Session] \(tag) 展开未落地:AX 句柄已被替换(未收到销毁通知),重发现后再展开")
            invalidateAXHandle()
        case .missing:
            invalidateActiveExpand()
            AppLog.warning("⚠️ [Session] \(tag) 展开未落地:窗口不在 AX 列表(可能被隐藏),等待窗口重现")
            invalidateAXHandle()
        case .alive, .unknown:
            break
        }
    }

    enum FailedReadRecovery: Equatable { case swappedHandle, windowServer(reachable: Bool), unresolved }

    /// 交还前的可达性回读失败。原先直接判"不可达":死句柄下窗口明明在屏上,退出也会弹
    /// "仍有窗口在屏外"的确认框,而那个框没人点就退不掉(2026-10-12 实测,微信隐藏后重开)。
    /// 句柄被替换 → 换上新句柄,由调用方重读;窗口缺席 → 改问 WindowServer。`ensureReachable`
    /// 坚持走 AX 读,是怕排在后面的陈旧写把窗口又搬回屏外——死句柄上的写全部失败,
    /// 这个顾虑在这里不存在,所以只在这一支退到 CG。句柄还活着 → 维持"不可达",保留救援记录。
    func recoverFromFailedReachabilityRead(windowID: CGWindowID, usable: [CGRect]) async -> FailedReadRecovery {
        switch await verifyAXHandleAfterRejectedCall() {
        case .replaced(let live):
            windowBox = live
            return .swappedHandle
        case .missing:
            // 缺席多半是被隐藏:只查屏上窗口的 `bounds(of:)` 此时答 nil,必须用含隐藏的那一版
            guard let frame = WindowSurfaces.boundsIncludingHidden(of: windowID) else { return .unresolved }
            return .windowServer(reachable: SnapGeometry.isReachable(frame, visibleFrames: usable))
        case .alive, .unknown:
            return .unresolved
        }
    }

    /// WindowServer 此刻记的位置在不在某块屏的可用区内——含被隐藏的窗口,所以回答的是
    /// "叫回来时它在不在屏内"。它证明不了排在后面的 AX 写已经排空,只能用来决定要不要
    /// 拦住用户,不能拿来删救援记录。
    func windowServerShowsReachable(visibleFrames: [CGRect]) -> Bool {
        guard let windowID, let frame = WindowSurfaces.boundsIncludingHidden(of: windowID) else { return false }
        return SnapGeometry.isReachable(frame, visibleFrames: visibleFrames)
    }

    /// 退出确认框说的是"这些窗口仍在屏幕外面"。`abandonAXRecovery` 为保住救援记录无条件答
    /// `.stranded`,其中被隐藏、叫回来就在屏内的窗口不该拦住用户(2026-10-12 实测:微信展开时
    /// 被关,紧接着退出就弹框)。记录照留,下次启动照样重放;`.superseded` 没交还完,照旧计数。
    func countsTowardQuitPrompt(_ outcome: DetachOutcome, visibleFrames: [CGRect]) -> Bool {
        switch outcome {
        case .recovered: return false
        case .superseded: return true
        case .stranded: return !windowServerShowsReachable(visibleFrames: visibleFrames)
        }
    }

    /// 收起的权威提交没落地。原先一律"保持展开 + 重挂看守":看守见鼠标不在窗内又收、又失败,
    /// 每 ~330ms 一轮(2026-10-12 实测:微信隐藏后重开,2 分钟约 90 次,positionFrame 失败率 99%)。
    /// 重挂看守修不好一个死句柄,所以先复核:失效就交给统一失效入口,`pendingAXRecovery`
    /// 会在重发现落地后续上这次收起;句柄还活着才重挂看守,并按连续失败次数推迟下一次自动收起。
    /// `isCurrent` 由 `collapse()` 传入——收起 token 是那个文件的私有状态。
    func collapseDidNotLand(
        edge: SnapEdge, expandedOrigin: CGPoint, isCurrent: () -> Bool
    ) async -> CollapseResult {
        placement = .expanded(edge)
        let verdict = await verifyAXHandleAfterRejectedCall()
        guard isCurrent() else { return .superseded }
        switch verdict {
        case .replaced:
            AppLog.warning("⚠️ [Session] \(tag) 收起未落地:AX 句柄已被替换(未收到销毁通知),转入重发现")
            invalidateAXHandle()
            return .failed
        case .missing:
            // 窗口不在 AX 列表里,多半是目标 App 把它藏了。这次收起是看守从"鼠标不在窗内"
            // 推出来的,而窗口此刻根本看不见——它不是用户意图。若照旧记成待恢复的收起,
            // 用户重开窗口、重发现落地时会被 `.recovery` 强制收走,越过固定与鼠标位置。
            // 所以先放弃这次收起再进恢复:窗口重现后走默认分支,重挂看守,由它照常判断。
            invalidateActiveCollapse()
            AppLog.warning("⚠️ [Session] \(tag) 收起未落地:窗口不在 AX 列表(可能被隐藏),放弃本次收起,等待窗口重现")
            invalidateAXHandle()
            return .failed
        case .alive, .unknown:
            break
        }
        collapseNotLandedStreak += 1
        let streak = collapseNotLandedStreak
        let delay = Self.collapseRetryDelay(afterFailures: streak)
        startExpandedWatch(
            edge: edge, expandedOrigin: expandedOrigin, size: snappedWindowSize, startDelay: delay
        )
        // 只在第 1、2、4、8… 次留一行,与重发现落空同一规矩
        if streak & (streak - 1) == 0 {
            AppLog.warning("⚠️ [Session] \(tag) 收起未落地(目标 App 无响应,连续 \(streak) 次),保持展开,\(delay) 后再自动收起")
        }
        return .failed
    }

    /// 看守发起的自动收起连续落空后的推迟:0.5s → 1s → 2s → 4s → 8s 封顶。
    /// 快捷键、点击是显式意图,直接调 `collapse()`,不经看守,也就不受它影响。
    static func collapseRetryDelay(afterFailures failures: Int) -> Duration {
        .milliseconds(500 << min(max(failures - 1, 0), 4))
    }

    /// 当前 AX 句柄不可再用的**唯一**入口。来源有两条:销毁通知,以及句柄调用失败后
    /// 按窗口号复核出"手里的元素已不是这个窗口的"(`verifyAXHandleAfterRejectedCall`)。
    /// 后一条是 2026-10-12 补上的:微信把窗口隐藏再重开,旧元素失效却**不发**销毁通知,
    /// Ledge 拿着死句柄每 ~330ms 收起一次、次次失败,重发现从未被触发。两条来源共用
    /// 这一份 generation 推进、意图保存与退避,不各写一套。
    func invalidateAXHandle() {
        teardownWindowObserver()
        hideMirrorIfLoaded()
        pinControl.hide()
        cancelPinnedRaise()
        let queuedRecovery = pendingAXRecovery
        let recovery = invalidateActiveExpand()
        let collapsePending = invalidateActiveCollapse()
        axRediscoveryEpoch &+= 1
        axRediscoveryTask?.cancel()
        axRediscoveryTask = nil
        // 这次通知已经使当前 AX 句柄失效。推进 generation 后,此前挂起的交还、动画或
        // 重发现任务全部失去资格;下面的 Task 只代表这一轮句柄重发现。
        cancelPinnedRaise()
        generation += 1
        let rediscoveryGeneration = generation
        let rediscoveryWindowID = windowID
        isAwaitingAXRecovery = true
        if collapsePending || queuedRecovery == .collapse {
            pendingAXRecovery = .collapse
        } else {
            var expandRecovery: ExpandRecoveryIntent?
            if case .expand(let intent)? = queuedRecovery {
                expandRecovery = intent
            }
            if recovery.isPending {
                expandRecovery = expandRecovery.map { $0.merged(with: recovery) } ?? recovery
            }
            pendingAXRecovery = expandRecovery.map(AXRecoveryTransition.expand)
        }
        // AX 通知可能重复到达,也可能正好发生在迁屏提交的 await 期间。保留最新
        // 活动目标和已有 pending 目标,否则 replacement 会按旧屏恢复后失去迁屏入口。
        pendingRehomeScreenFrame = activeRehomeScreenFrame ?? pendingRehomeScreenFrame
        // AX 元素被销毁不等于窗口消失:目标 App 可能只是重建了 AX 树(Electron 类常见),
        // CGWindow 仍在。先按 windowID 重发现新句柄,失败才真正释放(HARDENING §3)。
        guard let rediscoveryWindowID else {
            isAwaitingAXRecovery = false
            pendingAXRecovery = nil
            releaseAfterWindowGone(reason: "AX 句柄失效且窗口身份不可得", dropRescueRecord: ownerAlive)
            return
        }
        scheduleAXRediscovery(generation: rediscoveryGeneration, windowID: rediscoveryWindowID)
    }

    func handleWindowEvent(_ name: String) {
        if isSuspendedForSleep {
            if name == kAXUIElementDestroyedNotification {
                teardownWindowObserver()
                isAwaitingAXRecovery = true
                generation += 1
                axRediscoveryEpoch &+= 1
                axRediscoveryTask?.cancel()
                axRediscoveryTask = nil
            }
            return
        }
        guard name == kAXUIElementDestroyedNotification else {
            teardownWindowObserver()
            hideMirrorIfLoaded()
            pinControl.hide()
            cancelPinnedRaise()
            // 最小化:窗口**还在**,只是进了 Dock,而它的位置仍是屏外的收纳位
            let eventGeneration = generation
            let eventWindowID = windowID
            Task { @MainActor [weak self] in
                await self?.releaseAfterMinimize(
                    reason: name,
                    expectedGeneration: eventGeneration,
                    expectedWindowID: eventWindowID
                )
            }
            return
        }
        invalidateAXHandle()
    }

    /// 收纳中的窗口被最小化。窗口**还在**(在 Dock 里),但它此刻的坐标仍是屏外的收纳位——
    /// 用户从 Dock 点回来,看到的是一个只剩 1pt 在屏内的窗口,而 session 早已释放,
    /// 没有任何东西会去纠正它(2026-08-10 实测:恢复后仍停在 x=1727,审计因为 session 已不在
    /// 而不介入,救援记录要等 Ledge 下次启动才重放)。
    ///
    /// **修在最小化这一拍,不去接 `kAXWindowDeminiaturizedNotification`**:那条通知要求
    /// 一个活过 session 的观察者,而实测最小化态的窗口照常接受 AX 写位置——回读为新值、
    /// `AXMinimized` 保持 true(不会被弹出 Dock)、恢复时**直接出现在新位置**。
    /// 当拍改完既省掉那套观察者,用户也看不到"先出现在屏外再被拽回来"的跳变。
    func releaseAfterMinimize(
        reason: String, expectedGeneration: Int, expectedWindowID: CGWindowID?
    ) async {
        guard isCurrentTeardown(
            generation: expectedGeneration, windowID: expectedWindowID
        ) else { return }
        if isAwaitingAXRecovery {
            switch await waitForAXRecovery(
                generation: expectedGeneration,
                windowID: expectedWindowID,
                epoch: axRediscoveryEpoch
            ) {
            case .ready:
                break
            case .superseded:
                return
            case .timedOut:
                releaseAfterWindowGone(reason: "\(reason),AX 句柄重发现超时", dropRescueRecord: false)
                onStrandedAfterRelease?(self)
                return
            }
        }
        guard let screen = lockedScreenBox, let edge = placement.edge else {
            releaseAfterWindowGone(reason: reason, dropRescueRecord: false)
            return
        }
        invalidateActiveExpand()
        invalidateActiveCollapse()
        cancelAXRediscovery()
        cancelPinnedRaise()
        generation += 1
        let gen = generation
        let transactionWindowID = windowID
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        hideMirrorIfLoaded()
        let frame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        let target = SnapGeometry.expandedOrigin(
            edge: edge, windowFrame: frame, visibleFrame: screen.visible
        )
        _ = await commitPositionIfCurrent(
            target, generation: gen, windowID: transactionWindowID, patient: true
        )
        guard isCurrentTeardown(generation: gen, windowID: transactionWindowID) else {
            AppLog.info("🛟 [Session] \(tag) 最小化补救期间窗口已被重新接管,收尾交给新一轮")
            return
        }
        // 回读只能走 AX:`WindowSurfaces.bounds` 用的 `optionIncludingWindow` 对最小化窗口
        // 恒为 nil(实测),拿它判就永远是"没救回来"。AX 对最小化窗口照常回答。
        let rescued = await readFrame().map {
            SnapGeometry.isReachable($0, visibleFrames: ScreenGeometry.allVisibleFramesAX())
        } ?? false
        guard isCurrentTeardown(generation: gen, windowID: transactionWindowID) else {
            AppLog.info("🛟 [Session] \(tag) 最小化补救期间窗口已被重新接管,收尾交给新一轮")
            return
        }
        AppLog.info("🛟 [Session] \(tag) 收纳窗口被最小化,已拉回 \(Int(target.x)),\(Int(target.y))"
            + (rescued ? "(回读确认在屏内)" : "(回读未确认,保留救援记录)"))
        // 这两次 await 期间窗口可能已被取消最小化并重新吸附(resnap 复用同一个 session)。
        // 旧的这条继续走下去会 `releaseAfterWindowGone`——**删掉救援记录**并触发
        // onWindowGone,而新的一轮正管着这个窗口。删记录是唯一不可撤销的动作,
        // 别的都还能被下一轮修正,它不能(2026-08-16 advisor 指出)
        releaseAfterWindowGone(reason: reason, dropRescueRecord: rescued)
        // 最后一条没接上补救的交还路径(2026-08-16 Codex 第五轮:早期修复的幸存者)。
        // 场景很具体:窗口还活着但被最小化,目标 App 的 AX lane 恰好卡住 → 拉回没确认 →
        // 记录留着、session 释放,而这个进程里再没有任何东西会去试第二次。
        // 顺序照旧:先释放(上面那句)再补救,否则重放看见"仍被管理"就跳过。
        if !rescued { onStrandedAfterRelease?(self) }
    }

    /// `dropRescueRecord` = 允许删除救援记录。SPEC §8 只给了两种理由,调用方必须确证其一:
    /// **确证已救回**(回读 frame 可达)或**确证无可救**(进程活着而窗口列表里没有它)。
    /// 其余一切未确认状态一律保留——记录是屏外窗口的唯一线索。
    ///
    /// 原先的判据是 `PrivateAPI.setWindowAlpha` 的返回值,而跨进程 CGS 写恒返回成功(§3 实测)
    /// ——那个条件永远为真,等于无条件删除。最小化时这条路径尤其伤:窗口分明还在 Dock 里,
    /// 位置却是屏外的收纳位,记录一删就再也找不回来了。
    func releaseAfterWindowGone(reason: String, dropRescueRecord: Bool) {  // ← 审计扩展所需(Swift 无"跨文件同类型可见",只能放宽到 internal)
        cancelSleepRecovery()
        cancelAXRediscovery()
        hideMirrorIfLoaded()
        cancelPinnedRaise()
        relatedSurfaces.invalidate()
        AppLog.warning("⚠️ [Session] \(tag) 窗口事件 \(reason),释放 session"
            + (dropRescueRecord ? "" : ",保留救援记录(窗口可能仍存在)"))
        invalidateActiveExpand()
        invalidateActiveCollapse()
        generation += 1
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        // 另外两条释放路径(detachInPlace / restoreAndRelease)都拆观察者,只有这条漏了:
        // 不拆的话 AXObserver、runloop source 与注册表 token 都留着指向一个已释放的 session,
        // 之后到达的窗口事件仍会路由进来跑重建逻辑(2026-08-15 Codex 审查发现)。
        teardownWindowObserver()
        indicator.hide()
        if let windowID {
            PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
            applyRelatedAlpha(1.0)
            if dropRescueRecord {
                rescueStore.remove(windowID: windowID, pid: pid)
            }
        }
        placement = .floating
        onWindowGone?(self)
    }

    /// 只允许当前交还/重发现事务继续执行。windowID 一并校验是为了防止同一 session
    /// 在句柄或身份刷新后,旧任务仍对上一扇窗口做 rescue 写入。
    private func isCurrentTeardown(generation gen: Int, windowID expectedID: CGWindowID?) -> Bool {
        generation == gen && windowID == expectedID && !Task.isCancelled
    }

    /// commitPosition 本身没有生命周期参数,因此交还路径必须在调用前后各校验一次。
    /// AX 写入一旦已经进入目标进程无法撤回;后置校验保证旧事务不会继续修改 session 或
    /// 删除新事务的记录,前置校验则阻止已知过期的 rescue/restore 写入开始。
    @discardableResult
    private func commitPositionIfCurrent(
        _ point: CGPoint, generation gen: Int, windowID expectedID: CGWindowID?, patient: Bool
    ) async -> Bool {
        guard isCurrentTeardown(generation: gen, windowID: expectedID) else { return false }
        let landed = await commitPosition(
            point,
            patient: patient,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.isCurrentTeardown(generation: gen, windowID: expectedID)
            }
        )
        guard isCurrentTeardown(generation: gen, windowID: expectedID) else { return false }
        return landed
    }

}
