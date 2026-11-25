import AppKit
import ApplicationServices

// 显示器拓扑与 Space 生命周期(P3a)。
//
// 最危险的情形:收纳窗口所在的屏被拔掉——窗口正躺在一块不存在的屏幕外面,
// 既看不见也拉不回来。底线与崩溃救援一致:必须回到真实存在的屏幕上。

@MainActor
extension WindowSession {

    /// 重新落屏:原屏可能已被拔掉,收纳窗口正躺在一块**不存在的屏幕**外面——
    /// 这时窗口既看不见也拉不回来,和丢失无异。底线与崩溃救援一致:必须回到真实存在的屏幕上。
    /// 分辨率变化(屏还在但 frame 变了)走同一条路径,只是重算而不换屏。
    func rehome(to screenFrame: CGRect, passiveWake: Bool = false) async -> Bool {
        guard let edge = placement.edge else { return false }
        if isAwaitingAXRecovery || (isSuspendedForSleep && !passiveWake) {
            activeRehomeEpoch &+= 1
            activeRehomeScreenFrame = screenFrame
            pendingRehomeScreenFrame = screenFrame
            return false
        }
        let queuedRecovery = pendingAXRecovery
        let queuedExpand: ExpandRecoveryIntent?
        switch queuedRecovery {
        case .expand(let intent): queuedExpand = intent
        case .collapse, nil: queuedExpand = nil
        }
        let activeCollapse = invalidateActiveCollapse()
        let activeExpand = invalidateActiveExpand()
        let resumePendingCollapse = activeCollapse || queuedRecovery == .collapse
        var expandRecovery: ExpandRecoveryIntent?
        if !resumePendingCollapse {
            for intent in [activeExpand.isPending ? activeExpand : nil, queuedExpand]
                .compactMap({ $0 }) {
                if let current = expandRecovery {
                    expandRecovery = current.merged(with: intent)
                } else {
                    expandRecovery = intent
                }
            }
        }
        let recovery: AXRecoveryTransition?
        if resumePendingCollapse {
            recovery = .collapse
        } else if let expandRecovery {
            recovery = .expand(expandRecovery)
        } else {
            recovery = nil
        }
        // 事务被下一次拓扑通知取代时,新一轮需要看到同一个意图。只在最终
        // 提交成功后清除,避免 latest-wins 把尚未执行的展开/收起吞掉。
        if let recovery { pendingAXRecovery = recovery }
        let resumePendingExpand = expandRecovery != nil
        let watchRecovery = expandedWatchSnapshot
        activeRehomeEpoch &+= 1
        let rehomeEpoch = activeRehomeEpoch
        activeRehomeScreenFrame = screenFrame
        pendingRehomeScreenFrame = nil
        defer {
            if activeRehomeEpoch == rehomeEpoch,
               activeRehomeScreenFrame == screenFrame,
               !isAwaitingAXRecovery,
               pendingRehomeScreenFrame == nil {
                activeRehomeScreenFrame = nil
            }
        }
        // 抢下轮次:旧屏上可能正有一次展开/收起动画在跑,它的每帧写与终点提交用的都是
        // **旧屏坐标**;落在我们这次 commit 之后,窗口就被按回那块可能已经拔掉的屏上,
        // 而 placement 仍是 .expanded、看守任务也已随轮次退出,没人再把它收回来
        // (2026-08-15 Codex 审查发现)。抢轮次让那次动画在写之前就自行退出。
        generation += 1
        let gen = generation
        hoverTask?.cancel()
        expandedWatchTask?.cancel()
        expandedWatchSnapshot = nil
        // 常驻镜像由用户摆放,迁屏时保留它;瞬态预览和 pending 请求仍绑定旧锚点,必须取消。
        if !mirror.isPersistent { mirror.hide() }
        // 换了屏 = 期望位重算,之前累计的对抗次数是针对旧基准的,不该带过来。
        // **两个字段一起清**:只清计数而留着"上一推落地了吗",等于把旧基准的判断带进新基准
        auditTally = .clean
        lastCorrectionLanded = true
        let unchanged = lockedScreenFrame == screenFrame
        lockedScreenFrame = screenFrame
        lockedScreen = WindowGeometryDriver.screen(forAXFrame: screenFrame)
        // 新屏的可用区要现取:换屏往往伴随 Dock 跟着主屏一起搬家
        let screen = ScreenBox(full: screenFrame, visible: ScreenGeometry.visibleFrameAX(for: screenFrame))
        snappedY = SnapGeometry.clampY(
            snappedY, height: snappedWindowSize.height, visibleFrame: screen.visible
        )

        let frame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        let wasExpanded = isExpanded
        // Normal rehome stages pending transitions at the collapsed origin.
        // Passive wake completes the same intent directly, without replaying
        // activation or first showing a hidden/minimized window.
        let targetExpanded = passiveWake
            ? resumePendingExpand || (wasExpanded && !resumePendingCollapse)
            : wasExpanded && !resumePendingExpand && !resumePendingCollapse
        let target = targetExpanded
            ? SnapGeometry.expandedOrigin(edge: edge, windowFrame: frame, visibleFrame: screen.visible)
            : SnapGeometry.collapsedOrigin(edge: edge, windowFrame: frame, screen: screen)
        // 落地与否要传上去。丢掉它的话:显示器拔出时 AX lane 超时 → 窗口还在旧屏外,
        // 而 session、救援记录、指示条全部指向新屏,审计随后可能判成"存在但不可见"
        // 而跳过修正——用户得到一个没有任何入口的屏外窗口(2026-08-16 Codex 第六轮)
        let landed = await commitPosition(
            target,
            patient: true,
            isCurrent: { [weak self] in self?.generation == gen }
        )
        guard generation == gen else { return false }

        // 救援记录里的 displayFrame / safeRestoreOrigin 还指着旧拓扑,不更新的话
        // 下次崩溃恢复会把窗口送到一块不存在的屏幕上
        if let windowID {
            commitWindowID(windowID, frame: frame, screen: screen, edge: edge)
        }
        if passiveWake {
            guard landed else {
                pendingRehomeScreenFrame = screenFrame
                lastCorrectionLanded = false
                return false
            }
            placement = targetExpanded ? .expanded(edge) : .snapped(edge)
            let alpha: Float = targetExpanded ? 1.0 : 0.01
            if let windowID { PrivateAPI.setWindowAlpha(windowID: windowID, alpha: alpha) }
            applyRelatedAlpha(alpha)
            if resumePendingCollapse { applyPinnedState(false) }
            if expandRecovery?.pinOnSuccess == true { applyPinnedState(true) }
            if pendingAXRecovery == recovery { pendingAXRecovery = nil }
            auditTally = .clean
            lastCorrectionLanded = true
            return true
        }
        guard landed else {
            if resumePendingCollapse {
                placement = .expanded(edge)
                applyPinnedState(false)
                startExpandedWatch(
                    edge: edge,
                    expandedOrigin: SnapGeometry.expandedOrigin(
                        edge: edge, windowFrame: frame, visibleFrame: screen.visible
                    ),
                    size: snappedWindowSize,
                    snapshot: watchRecovery
                )
                AppLog.warning("⚠️ [Session] \(tag) 迁屏期间收起未落地,保持展开等待重试")
                return false
            }
            // 展开态没有落到新屏时不能继续保留 `.expanded`:兼容审计只覆盖 snapped,
            // 保留该状态会让固定窗口失去重试与入口。降级为可审计的收纳态,下一轮按新屏
            // 基准重发收纳位;固定意图也必须在一次失败事务后清掉。
            placement = .snapped(edge)
            applyPinnedState(false)
            showIndicator(edge: edge)
            lastCorrectionLanded = false
            enterCompatPolling(reason: "迁屏提交未落地")
            AppLog.warning("⚠️ [Session] \(tag) 迁屏未落地(目标 App 无响应),已回到收纳态等待重试")
            return false
        }
        // 迁屏提交成功只证明新屏的基准位落地,不代表后续的展开/收起已经完成。
        // 意图继续留在队列里,这样 follow-up await 期间发生下一次拓扑/AX 事件时,
        // 新一轮仍能接管它;下面只在对应动作属于这一轮时消费。
        let committedRecovery = pendingAXRecovery ?? recovery
        let shouldResumeCollapse = committedRecovery == .collapse
        let shouldResumeExpand: ExpandRecoveryIntent? = {
            guard case .expand(let intent)? = committedRecovery else { return nil }
            return intent
        }()
        if wasExpanded {
            if let shouldResumeExpand {
                placement = .snapped(edge)
                applyPinnedState(false)
                showIndicator(edge: edge)
                AppLog.info("🖥️ [Session] \(tag) 迁屏后恢复未完成的展开意图")
                await expand(
                    activate: shouldResumeExpand.activate,
                    afterReveal: shouldResumeExpand.afterReveal,
                    pinOnSuccess: shouldResumeExpand.pinOnSuccess,
                    untimedReveal: shouldResumeExpand.untimedReveal
                )
                if generation == gen + 1, pendingAXRecovery == committedRecovery {
                    pendingAXRecovery = nil
                }
                return true
            }
            if shouldResumeCollapse {
                guard generation == gen else { return false }
                if let windowID {
                    _ = PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 0.01)
                }
                applyRelatedAlpha(0.01)
                placement = .snapped(edge)
                applyPinnedState(false)
                showIndicator(edge: edge)
                handOffKeyboardAfterStow()
                if pendingAXRecovery == committedRecovery {
                    pendingAXRecovery = nil
                }
                AppLog.info("📕 [Session] \(tag) 迁屏后完成未完成的收起")
                return true
            }
            // 抢轮次会让原来那个看守任务连同被取代的动画一起退出,不重挂的话
            // 展开的窗口就再没人负责收起——鼠标移开也不动了。展开态不保留收纳图标。
            indicator.hide()
            startExpandedWatch(
                edge: edge,
                expandedOrigin: target,
                size: snappedWindowSize,
                snapshot: watchRecovery
            )
        } else if let shouldResumeExpand {
            guard generation == gen else { return false }
            placement = .snapped(edge)
            applyPinnedState(false)
            showIndicator(edge: edge)
            AppLog.info("🖥️ [Session] \(tag) 迁屏后恢复未完成的展开意图")
            await expand(
                activate: shouldResumeExpand.activate,
                afterReveal: shouldResumeExpand.afterReveal,
                pinOnSuccess: shouldResumeExpand.pinOnSuccess,
                untimedReveal: shouldResumeExpand.untimedReveal
            )
            if generation == gen + 1, pendingAXRecovery == committedRecovery {
                pendingAXRecovery = nil
            }
        } else {
            if committedRecovery != nil, pendingAXRecovery == committedRecovery {
                // 已经处于收纳态时,collapse 意图的效果已经存在,不应一直占队列。
                pendingAXRecovery = nil
            }
            showIndicator(edge: edge)
        }
        // 迁屏没落地就交给审计接手,而它接手时必须知道**这一推没送到**:
        // 否则下一轮看见的漂移会被记成"App 在抢",几轮之后误判成外部意图或直接放弃管理。
        // 轮次闸不能省:这次 commit 期间可能又来一次迁屏或重吸附,那一轮已经把账清干净了,
        // 旧基准的结论盖上去就是污染(2026-08-16 Codex 第九轮)
        if generation == gen { lastCorrectionLanded = landed }
        AppLog.info("🖥️ [Session] \(tag) \(unchanged ? "按新分辨率重算" : "迁到新屏")\(screenFrame),收纳位=\(Int(target.x))")
        return landed
    }

    /// Space 切换 / 睡眠唤醒:展开态的窗口用户已经看不到了,收起来回到干净状态。
    /// 收纳态不动——它本来就该保持隐藏,几何漂移交给审计层修。
    func collapseIfExpanded() async {
        guard isExpanded else { return }
        await collapse(reason: .lifecycle)
    }

    /// 指示条是收纳窗口的**代理**,它的去留必须跟随被代理的那个窗口。
    ///
    /// 指示条面板带 `.canJoinAllSpaces`(否则窗口所在 Space 之外它根本不出现,
    /// 而它需要在自己那个 Space 里稳定存在),代价是不加裁决的话它会在**每个** Space
    /// 上都浮着——包括全屏 App 上面。用户在另一个 Space 点它,展开的是一个属于别处的窗口,
    /// macOS 会把他整个拽去切 Space。传空集合即"一律先收起"(Space 切换途中用)。
    func refreshIndicatorVisibility(onScreenWindows: Set<CGWindowID>) {
        guard case .snapped(let edge) = placement else {
            indicator.hide()
            return
        }
        guard let windowID, onScreenWindows.contains(windowID) else {
            indicator.hide()
            mirror.hideIfTransient()
            return
        }
        showIndicator(edge: edge)
    }

}
