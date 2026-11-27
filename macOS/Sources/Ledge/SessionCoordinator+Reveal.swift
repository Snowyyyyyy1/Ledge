import AppKit

// 显式唤回(SPEC §6)与键盘交还/焦点归属(SPEC §5)。
// 二者共用同一个焦点归属判定(scanOwnership),所以住在一起。
// 状态(intentCenter/activationHistory)在核心文件;通知注册也在核心,与拆除相邻。

extension SessionCoordinator {
    @objc func appActivated(_ note: Notification) {  // ← 跨文件扩展所需
        guard !isSystemSleeping else { return }
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        // 必须记在下面那个 guard 之前:历史要覆盖**所有** App,不只是有收纳窗口的那些
        FrontYieldPolicy.record(pid, into: &activationHistory)
        // 固定态:外部 App 激活后只做短时 AXRaise,不重新激活目标 App,
        // 因而维持可见层级而不抢回键盘焦点。
        for session in sessions.values where session.isPinned && session.isExpanded && session.pid != pid {
            session.startPinnedRaise()
        }
        // 键盘交还自己引发的激活不代表用户意图,跳过意图分流/焦点扫描——那一轮扫描
        // 对大型 App p95≈450ms,正压在紧随其后的显式唤回路径上(2026-08-13 实测)。
        // 一次性消费是主闸;历史照记(上面),只有意图链被跳过。
        //
        // 已知边界(2026-08-13 评审记录,刻意不处理):这里提前返回意味着**无归属**的
        // 意图样本(通知/cmd-tab)不被消费,会活满 0.55s 寿命,期间理论上可能被另一个
        // 收纳 App 的激活拿走。这是把一个本就存在的窗口略微放大而非新引入;触发条件
        // 苛刻,且"顺手消费"恰是被 a1972c5 否掉的时序判据。指标里真看到再处理。
        if FrontYieldPolicy.isSelfInduced(mark: selfInducedActivationMark, activated: pid, now: Self.monotonicNow()) {
            selfInducedActivationMark = nil
            return
        }
        // This is a real external activation, even when the activated App has no
        // managed window. Any delayed focus return must yield to this newer intent.
        activationEpoch &+= 1
        // 被 App 自己藏起来的窗口多半随这次激活重新出现(Dock、⌘Tab、菜单栏)。下面的焦点扫描
        // 见它在屏上持有焦点就会提前返回,等句柄的会话只能等退避中的审计——2026-10-13 实测
        // 微信经 Dock 叫回后 16s 才重新接管。这里不看意图,当场重发现一轮。
        for session in sessions.values where session.pid == pid && session.isAwaitingAXRecovery {
            session.retryAXRediscoveryIfNeeded()
        }
        guard sessions.values.contains(where: { $0.pid == pid && !$0.isSuspendedForSleep }) else { return }
        let bundleID = app.bundleIdentifier ?? "?"
        let epoch = lifecycleEpoch
        Task { @MainActor [weak self] in
            guard let self, !self.isSystemSleeping, self.lifecycleEpoch == epoch else { return }
            await self.handleActivation(pid: pid, bundleID: bundleID)
        }
    }

    /// App 激活了,而它有窗口在我们手上。这里要分开两件事:
    /// **键盘安全**(焦点是不是还停在屏外的收纳窗口上)与**显式唤回**(用户是不是要它回来)。
    ///
    /// 二者由同一个焦点归属判定分流。焦点落在真正在屏上的窗口 = 用户要的是那一个,
    /// 不该再凭空弹出别的(SPEC §6);焦点停在屏外则它根本不代表任何意图——
    /// 有唤回意图就唤回,没有就至少把键盘挪到看得见的地方。
    private func handleActivation(pid: pid_t, bundleID: String) async {
        guard !isSystemSleeping else { return }
        let epoch = lifecycleEpoch
        let gate = lifecycleFocusGate
        guard let (_, verdict) = await scanOwnership(pid: pid) else { return }
        guard !isSystemSleeping, lifecycleEpoch == epoch,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            AppLog.info("🎯 [Intent] App 已离开前台,放弃唤回")
            return
        }
        let candidates = sessions.values.filter { $0.pid == pid && $0.placement.edge != nil && !$0.isExpanded }
        if case .usable(let id) = verdict {
            if !candidates.isEmpty {
                AppLog.info("🎯 [Intent] \(WindowSession.logTag(bundleID: bundleID, windowID: id)) 正在屏上并持有焦点,放弃唤回")
            }
            return
        }
        if !candidates.isEmpty, let trigger = await intentCenter.awaitIntent(for: bundleID) {
            guard !isSystemSleeping, lifecycleEpoch == epoch else { return }
            AppLog.info("🎯 [Intent] \(bundleID) 经「\(trigger.rawValue)」激活,轮转唤回")
            await revealNext(candidates: candidates)
            return
        }
        // 不是唤回。那也不能让键盘留在屏外的收纳窗口里——用户此刻打的字会凭空消失。
        // 用之前才解析 AX 并校验 subrole(B 段二):CG 集合没有 subrole,校验在这一步补上
        guard case .stale(let usableID) = verdict,
              let element = await AppFocusProbe.resolveStandardWindow(id: usableID, pid: pid) else { return }
        // 解析跨越 AX await;用户可能已切到别的 App,此时不能把焦点写回旧目标。
        guard !isSystemSleeping, lifecycleEpoch == epoch,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            AppLog.info("🎯 [Intent] \(bundleID) 解析焦点窗口期间已离开前台,放弃交接")
            return
        }
        // 写没写成要看结果再说。这条日志是"键盘现在安全了"的唯一凭据,
        // 说错了就等于把一次真实的键盘丢失记成正常(2026-08-16 Codex 复审)
        let handed = await AppFocusProbe.focus(element, pid: pid, expectedWindowID: usableID, gate: gate)
        let tag = WindowSession.logTag(bundleID: bundleID, windowID: usableID)
        if handed {
            AppLog.info("⌨️ [Focus] \(bundleID) 焦点原本停在屏外的收纳窗口,已交给 \(tag)")
        } else {
            AppLog.warning("⚠️ [Focus] \(bundleID) 焦点仍停在屏外的收纳窗口——交给 \(tag) 失败,键盘输入可能看不见")
        }
    }

    /// 唤回哪一个:按稳定次序从轮转游标之后取第一个候选。
    ///
    /// 原先是"`AXFocusedWindow` 指哪个就展哪个",而 `expand` 展开后又把 kAXMain/kAXFocused
    /// 写了回去——焦点被钉死在同一个窗口上,同 App 的第二个收纳窗口于是永远唤不回
    /// (2026-08-09 实测 3/3)。选择权交给游标,这个自我固化的环就断了。
    private func revealNext(candidates: [WindowSession]) async {
        let eligible = Set(candidates.map(\.id))
        guard let next = StowRotation.next(
            after: rotationCursor, ordered: orderedStowSessions().map(\.id), eligible: eligible
        ), let session = sessions[next] else { return }
        await session.expand(afterReveal: true)
    }

    /// App 已在前台时点它的 Dock 图标:前台没有变化,`didActivateApplication` 不会到达,
    /// `appActivated` 整条链路根本不会被调用,唤回于是彻底失效且**零日志**。
    ///
    /// 这个状态很容易走到:拖拽吸附时 App 全程在前台,吸附完成后它仍在前台;
    /// 旧版悬停唤回也记不下可归还的对象,收起时同样不归还前台。用户此刻点 Dock 图标
    /// 就会撞上这个洞(2026-08-07 实测 100% 复现,对照组仅前台 App 不同即恢复正常)。
    ///
    /// 非前台的点击不走这里——那条路有激活通知,已验证可用,不动它。
    func revealFromDockWithoutActivation(_ bundleID: String) {  // ← 跨文件扩展所需
        guard !isSystemSleeping else { return }
        let epoch = lifecycleEpoch
        let owned = sessions.values.filter { $0.bundleID == bundleID && $0.placement.edge != nil }
        guard !owned.isEmpty else { return }
        // 这一下点击在此处兑现,不再留给任何人。归属判定已经挡住了别的 App(§6),
        // 但同一个 App 若在 0.55s 内被再次激活,仍会拿它二次唤回——刚收起的窗口会自己弹回来
        _ = intentCenter.consumeIntent(for: bundleID)

        // 窗口正展开着 → 点它的图标是"收起",不是"唤回"。
        //
        // 此前这件事**只是碰巧成立**:点击落在窗外,展开态的移出检测顺手把它收了。
        // 而那条检测只算几何包含、不算遮挡(§5)——窗口够高时,自动隐藏的 Dock 弹出来
        // 正压在窗口矩形之内,那一下点击于是被判成"还在窗内",窗口就收不起来。
        // 开关语义必须自己表达,不能寄生在另一条规则的副作用上。
        if let expanded = owned.first(where: \.isExpanded) {
            AppLog.info("🎯 [Intent] \(expanded.tag) 已展开,经「Dock 图标」收起")
            Task { @MainActor in await expanded.collapseOrReleasePinned(source: "dock") }
            return
        }
        let candidates = owned.filter { !$0.isExpanded }
        guard let pid = candidates.first?.pid else { return }
        AppLog.info("🎯 [Intent] \(bundleID) 已在前台,经「Dock 图标」直接唤回")
        Task { @MainActor [weak self] in
            guard let self, let (_, verdict) = await self.scanOwnership(pid: pid) else { return }
            guard !self.isSystemSleeping, self.lifecycleEpoch == epoch,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                AppLog.info("🎯 [Intent] \(bundleID) 扫描期间已离开前台,放弃唤回")
                return
            }
            if case .usable(let id) = verdict {
                AppLog.info("🎯 [Intent] \(WindowSession.logTag(bundleID: bundleID, windowID: id)) 正在屏上并持有焦点,放弃唤回")
                return
            }
            await self.revealNext(candidates: candidates)
        }
    }

    /// 收纳把窗口挪到了屏外,可 macOS 不会因此撤销它的 key 身份——键盘还留在那个看不见的
    /// 窗口里(SPEC §5)。沿候选序列找第一个**此刻真接得住键盘**的 App。
    ///
    /// 光挑 App 不够:被挑中的那个自己的 key window 同样可能正躺在屏外(2026-08-09 实测——
    /// 收纳 Notes 后前台交还给 TextEdit,而 TextEdit 的 key window 是 x=3327 的收纳窗口,
    /// 键入的字全进了那里)。所以每个候选都要过一遍焦点归属,必要时把焦点写到可见窗口上。
    func handOffKeyboard(
        from session: WindowSession, snapshot: FrontYieldPolicy.HandoffSnapshot
    ) async {  // ← 跨文件扩展所需
        let handoffGeneration = session.generation
        guard case .snapped = session.placement, snapshot.stowedPID == session.pid else { return }
        guard FrontYieldPolicy.canCommitHandoff(
            snapshot,
            currentFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            currentActivationEpoch: activationEpoch
        ) else {
            AppLog.info("🎯 [Session] \(session.tag) 收纳后的焦点交还已取消,用户意图已变化")
            return
        }
        let candidates = FrontYieldPolicy.candidates(
            stowedPID: snapshot.stowedPID,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            history: snapshot.history,
            ownPID: ProcessInfo.processInfo.processIdentifier
        )
        guard !candidates.isEmpty else { return }   // 前台已经不是收纳 App,用户自己走开了
        var activatedCandidatePID: pid_t?
        for pid in candidates {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { continue }
            let ownership = await scanOwnership(pid: pid)
            // Even a failed probe crosses an await: validate before continuing
            // to another candidate or the Dock fallback.
            guard session.generation == handoffGeneration, case .snapped = session.placement else { return }
            guard FrontYieldPolicy.canCommitHandoff(
                snapshot,
                currentFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                currentActivationEpoch: activationEpoch
            ) else { return }
            guard let (_, verdict) = ownership else { continue }
            switch verdict {
            case .unusable:
                continue   // 这个 App 一个可见窗口都没有,交给它等于把键盘丢进屏外
            case .usable:
                guard pid != session.pid else { return }   // 收纳 App 的焦点已经在可见窗口上
                selfInducedActivationMark = (pid, Self.monotonicNow())
                app.activate(options: [])
                AppLog.info("🎯 [Session] \(session.tag) 已收纳,前台交还给 \(app.bundleIdentifier ?? "?")")
                return
            case .stale(let usableID):
                // 解析不到或非标准窗口(sheet 混进 CG 集合的情形在这里被挡)= 这个候选
                // 接不住键盘,退回下一个——不是放弃交还
                let resolved = await AppFocusProbe.resolveStandardWindow(id: usableID, pid: pid)
                guard session.generation == handoffGeneration, case .snapped = session.placement else { return }
                guard FrontYieldPolicy.canCommitHandoff(
                    snapshot,
                    currentFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    currentActivationEpoch: activationEpoch
                ) else { return }
                guard let element = resolved else { continue }
                let focusGate = session.beginFocusHandoff()
                defer { session.endFocusHandoff(focusGate) }
                guard session.generation == handoffGeneration, case .snapped = session.placement else { return }
                guard FrontYieldPolicy.canCommitHandoff(
                    snapshot,
                    currentFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    currentActivationEpoch: activationEpoch
                ) else { return }
                if pid != session.pid {
                    selfInducedActivationMark = (pid, Self.monotonicNow())
                    activatedCandidatePID = pid
                    app.activate(options: [])
                }
                let handed = await AppFocusProbe.focus(element, pid: pid, expectedWindowID: usableID, gate: focusGate)
                guard session.generation == handoffGeneration, case .snapped = session.placement else { return }
                guard FrontYieldPolicy.canCommitHandoff(
                    snapshot,
                    currentFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                    currentActivationEpoch: activationEpoch,
                    allowedFrontmostPID: pid
                ) else { return }
                let target = WindowSession.logTag(bundleID: app.bundleIdentifier ?? "?", windowID: usableID)
                if handed {
                    AppLog.info("🎯 [Session] \(session.tag) 已收纳,键盘交给 \(target)")
                    return
                }
                // 没交成就别停在这儿:候选还有下一个,交不出去总比交进黑洞强
                AppLog.warning("⚠️ [Session] \(session.tag) 已收纳,但键盘交给 \(target) 失败,继续找下一个候选")
                continue
            }
        }
        // 候选全都接不住。此刻前台**仍是**刚被收纳的那个 App,而它的 key window 正躺在屏外——
        // 正是 §5 整节要消灭的现象,不能就这么算了。最容易撞上的不是什么异常场景,而是核心用法:
        // A、B 各只有一个窗口,先收 A 再收 B,收 B 时两者的窗口都已在屏外(实测可复现)。
        //
        // 交给 Dock:它一定在跑,且没有标准窗口可供展开——既释放得掉前台,又不会像 Finder
        // 那样可能把一个正被我们管着的窗口拉出来。
        guard session.generation == handoffGeneration, case .snapped = session.placement else { return }
        // Our own candidate activation is still part of this transaction. If
        // its focus write failed, Dock remains a valid last resort.
        guard FrontYieldPolicy.canCommitHandoff(
            snapshot,
            currentFrontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            currentActivationEpoch: activationEpoch,
            allowedFrontmostPID: activatedCandidatePID
        ) else { return }
        if let dock = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.dock"
        ).first {
            dock.activate(options: [])
            AppLog.info("🎯 [Session] \(session.tag) 已收纳,无 App 接得住键盘,前台交给 Dock")
        } else {
            AppLog.info("🎯 [Session] \(session.tag) 已收纳,没有接得住键盘的 App,且 Dock 不可用")
        }
    }

    /// 一次 AX 扫描 + 一次纯逻辑裁决(`FocusOwnership`)。
    /// 受管窗口的可用性取 session 状态而非几何:展开/收起动画途中窗口正在半路上,
    /// 几何会在那几百毫秒里说反话,而交还前台恰好就发生在那段时间里。
    func scanOwnership(pid: pid_t) async -> (AppFocusProbe.Scan, FocusOwnership.Verdict)? {  // ← 跨文件扩展所需
        guard !isSystemSleeping else { return nil }
        let epoch = lifecycleEpoch
        guard let scan = await AppFocusProbe.scan(pid: pid),
              !isSystemSleeping, lifecycleEpoch == epoch else { return nil }
        var stowed: Set<CGWindowID> = []
        var expanded: Set<CGWindowID> = []
        for session in sessions.values {
            guard session.placement.edge != nil, let id = session.windowID else { continue }
            if session.isExpanded { expanded.insert(id) } else { stowed.insert(id) }
        }
        // An unavailable WindowServer census is not an empty displayed set. Do not
        // make a focus-ownership decision while the visibility evidence is unknown.
        // Reuse the on-screen window IDs captured in AppFocusProbe.scan(pid:) to avoid
        // a second full-system CGWindowListCopyWindowInfo call on every activation/handoff.
        guard let displayed = scan.onScreenWindowIDs else {
            AppLog.warning("⚠️ [Coordinator] WindowServer 屏上窗口查询不可用,跳过焦点归属裁决")
            return nil
        }
        let verdict = FocusOwnership.resolve(
            reported: scan.reported,
            windows: scan.windows.map {
                FocusOwnership.Window(
                    id: $0.id, frame: $0.frame,
                    isStowed: stowed.contains($0.id),
                    isExpanded: expanded.contains($0.id),
                    isDisplayed: displayed.contains($0.id)
                )
            },
            visibleScreens: ScreenGeometry.allVisibleFramesAX()
        )
        return (scan, verdict)
    }
}
