import AppKit

private let hotkeyLifecycleTraceEnabled = ProcessInfo.processInfo.environment["LEDGE_TRACE_LIFECYCLE"] == "1"

private func hotkeyLifecycleTrace(_ message: @autoclosure () -> String) {
    guard hotkeyLifecycleTraceEnabled else { return }
    AppLog.info("[LifecycleTrace] " + message())
}

// 快捷键收纳与唤回(P4/P5)。
// 状态(hotkey/temporarySessionIDs/lastHotkeyStow/rotationCursor)在核心文件——
// 扩展不能有存储属性;注册(hotkey.onTrigger)也在核心的 start() 里,与拆除相邻。

extension SessionCoordinator {
    /// 收纳当前窗口(P5)。**不改受管列表**——这正是它存在的理由。
    ///
    /// 拖拽吸附要求先把 App 加进列表,那表达的是"我长期要管它";而"这个窗口现在碍事,
    /// 先收一下"是另一种意图,为它去改一份长期配置、用完还得记得改回来,代价不成比例。
    ///
    /// 再按一次 = 取消收纳。同一个键的两种方向,不必再记第二个组合。
    func stowFrontmostWindow() {  // ← 跨文件扩展所需
        guard started, !isShuttingDown, !isSystemSleeping else { return }
        let epoch = lifecycleEpoch
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier else { return }
        let pid = app.processIdentifier
        hotkeyLifecycleTrace(
            "stow.request app=\(bundleID) pid=\(pid) frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil") recent=\(lastHotkeyStow != nil)"
        )
        // 刚用这个键收起的那一个,短时间内再按一律指回它——收纳会把前台交还走,
        // 否则第二次按键打到的是**别的 App**,连按两下变成收起两个窗口(SPEC §4)
        if let recent = lastHotkeyStow,
           StowToggleWindow.shouldUndoLastStow(stowedAt: recent.at, now: CACurrentMediaTime()),
           let session = sessions[recent.id] {
            lastHotkeyStow = nil
            hotkeyLifecycleTrace(
                "stow.undo app=\(bundleID) pid=\(pid) session=\(session.tag)"
            )
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isShuttingDown,
                      !self.isSystemSleeping, self.lifecycleEpoch == epoch,
                      self.sessions[session.id] === session else { return }
                let outcome = await session.detachInPlace()
                hotkeyLifecycleTrace(
                    "stow.undo.result session=\(session.tag) outcome=\(String(describing: outcome))"
                )
                // 交还本身有 AX/WindowServer await。睡眠期间即使窗口原 App
                // 仍是前台,也不能让旧快捷键任务在唤醒后把 session 从协调器删掉。
                // suspendForDeviceSleep 会尽量让 session 返回 superseded;这里再守
                // 一道协调器世代闸,避免任何第三方效果实现漏掉取消时留下孤儿状态。
                guard self.started, !self.isShuttingDown,
                      !self.isSystemSleeping, self.lifecycleEpoch == epoch,
                      self.sessions[session.id] === session else { return }
                // session 归新接管的那一轮:不回收,但分段要按它的新边重算
                guard outcome != .superseded else { return self.refreshEdgeGroups() }
                self.removeSession(session)
                self.refreshEdgeGroups()
                self.retryStranded(count: outcome == .stranded ? 1 : 0, context: "快捷键回撤")
                AppLog.info("⌨️ [Hotkey] \(session.tag) 已取消收纳(回撤)")
            }
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.started, !self.isShuttingDown,
                  !self.isSystemSleeping, self.lifecycleEpoch == epoch else { return }
            guard let (scan, verdict) = await self.scanOwnership(pid: pid) else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 读不到窗口列表")
                return
            }
            // 全局快捷键触发到扫描完成之间,用户可能已经切走。不要把那一刻的
            // frontmost 快照当成当前意图,否则会把后台 App 的窗口重新收进去。
            guard self.started, !self.isShuttingDown, !self.isSystemSleeping,
                  self.lifecycleEpoch == epoch,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 已离开前台,放弃本次收纳")
                return
            }
            // 焦点可能停在一个已经收纳的屏外窗口上——macOS 不会因为窗口移出屏幕就换 key window。
            // 直接信它,按下去的结果是把刚收的那个**放回来**,而不是收起眼前这个
            // (2026-08-09 实测:w2 可见于 x=2672,焦点却在 x=-655 的 w1 上,按键打印"已取消收纳")。
            let acted: CGWindowID?
            switch verdict {
            case .usable(let id): acted = id
            case .stale(let id): acted = id
            case .unusable(let reported): acted = reported   // 能收的都收完了,这一下只能是"放回"
            }
            // 已经在管 → 这一下是"放回来"
            if let existing = acted.flatMap({ self.windowIndex[$0] }).flatMap({ self.sessions[$0] }) {
                self.lastHotkeyStow = nil
                hotkeyLifecycleTrace(
                    "stow.release_managed app=\(bundleID) pid=\(pid) session=\(existing.tag) placement=\(String(describing: existing.placement))"
                )
                let outcome = await existing.detachInPlace()
                hotkeyLifecycleTrace(
                    "stow.release_managed.result session=\(existing.tag) outcome=\(String(describing: outcome))"
                )
                // 旧的取消收纳请求不得跨过一次设备睡眠。session 自己负责
                // 中止进行中的交还;协调器仍须拒绝旧任务的晚到完成,否则它会
                // removeSession,让唤醒审计再也没有身份可以恢复。
                guard self.started, !self.isShuttingDown,
                      !self.isSystemSleeping, self.lifecycleEpoch == epoch,
                      self.sessions[existing.id] === existing else { return }
                guard outcome != .superseded else { return self.refreshEdgeGroups() }
                self.removeSession(existing)
                self.refreshEdgeGroups()
                self.retryStranded(count: outcome == .stranded ? 1 : 0, context: "快捷键取消收纳")
                AppLog.info("⌨️ [Hotkey] \(existing.tag) 已取消收纳")
                return
            }
            guard let actedID = acted, let probe = scan.window(actedID) else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 没有可收纳的标准窗口")
                return
            }
            // 建 session 要 AX 句柄;这一次解析同时完成 subrole 校验(B 段二)
            guard let element = await AppFocusProbe.resolveStandardWindow(id: actedID, pid: pid) else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 没有可收纳的标准窗口")
                return
            }
            guard self.started, !self.isShuttingDown, !self.isSystemSleeping,
                  self.lifecycleEpoch == epoch,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 在解析窗口期间已离开前台,放弃本次收纳")
                return
            }
            // 解析窗口期间若已有并发拖拽/快捷键接管同一 windowID，不得创建重复 session
            guard self.windowIndex[actedID] == nil else {
                AppLog.info("⌨️ [Hotkey] \(bundleID)#\(actedID) 已被接管,跳过重复收纳")
                return
            }
            guard let screen = ScreenGeometry.boxAX(containing: probe.frame) else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 的窗口不在任何屏幕上,放弃收纳")
                return
            }
            // 鼠标此刻多半不在窗上,窗口也未必靠边——`snapDecision` 的两个输入都不成立,
            // 改问"它更靠哪半边",并套用与拖拽同一条邻屏排除(ScreenGeometry.stowEdge)
            guard let edge = ScreenGeometry.stowEdge(windowFrame: probe.frame, screen: screen) else {
                AppLog.info("⌨️ [Hotkey] \(bundleID) 所在屏幕两边都贴着别的显示器,无处可收")
                return
            }
            let session = WindowSession(
                pid: pid, bundleID: bundleID, window: element, rescueStore: self.rescueStore
            )
            self.wireSession(session)
            self.sessions[session.id] = session
            self.windowIndex[actedID] = session.id
            switch await session.snap(to: edge, windowFrame: probe.frame, screen: screen) {
            case .snapped: break
            // 被后续动作取代:session 归那一轮,这里既不回收也不继续往下登记
            case .superseded: return
            case .failed:
                let recovery = await session.detachInPlace()
                guard recovery != .superseded else { return }
                self.removeSession(session)
                self.retryStranded(count: recovery == .stranded ? 1 : 0, context: "快捷键吸附失败")
                return
            }
            if !self.allowedBundleIDs.contains(bundleID) {
                self.temporarySessionIDs.insert(session.id)
            }
            self.lastHotkeyStow = (session.id, CACurrentMediaTime())
            hotkeyLifecycleTrace(
                "stow.snap.result session=\(session.tag) edge=\(edge.rawValue) gen=\(session.generation) placement=\(String(describing: session.placement))"
            )
            self.refreshEdgeGroups()
            AppLog.info("⌨️ [Hotkey] \(session.tag) 已收纳到 \(edge.rawValue)")
        }
    }

    /// 收纳窗口的稳定次序:先左后右、再按纵向位置。轮转与派发都依赖它,
    /// 顺序固定则连按的结果可预期(随机顺序会让人不敢连按)。
    func orderedStowSessions() -> [WindowSession] {  // ← 跨文件扩展所需
        sessions.values
            .filter { $0.placement.edge != nil }
            .sorted { lhs, rhs in
                let l = lhs.placement.edge == .left ? 0 : 1
                let r = rhs.placement.edge == .left ? 0 : 1
                if l != r { return l < r }
                return lhs.snappedTop < rhs.snappedTop
            }
    }

    /// 按下快捷键:在收纳窗口之间轮转。
    /// 语义按"用户连按"设计——第一下叫出一个,再按一下换下一个,转回到已展开的那个则收起。
    func handleHotkey() {  // ← 跨文件扩展所需
        guard started, !isShuttingDown, !isSystemSleeping else { return }
        let epoch = lifecycleEpoch
        let ordered = orderedStowSessions()
        guard !ordered.isEmpty else {
            AppLog.info("⌨️ [Hotkey] 当前没有收纳窗口")
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.started, !self.isShuttingDown,
                  !self.isSystemSleeping, self.lifecycleEpoch == epoch else { return }
            if let expanded = ordered.first(where: \.isExpanded) {
                await expanded.collapseOrReleasePinned(source: "hotkey")
                // 只有一个就是纯粹的开关;多个则轮到下一个
                guard self.started, !self.isShuttingDown, !self.isSystemSleeping,
                      self.lifecycleEpoch == epoch, ordered.count > 1 else { return }
            }
            let ids = ordered.map(\.id)
            guard let next = StowRotation.next(after: self.rotationCursor, ordered: ids, eligible: Set(ids)),
                  let session = self.sessions[next] else { return }
            await session.expand(afterReveal: true)
        }
    }

    // MARK: - 状态栏菜单出口(SPEC §2:窗口去哪了,必须有地方问)

    /// 状态栏菜单要显示的一条收纳窗口。
    ///
    /// 这个 App 会把用户的真窗口挪到屏外并拉到几乎全透明。**"我的窗口去哪了"这个问题
    /// 必须有一个地方能问**,而用户唯一会去看的地方就是状态栏菜单——在此之前那里
    /// 只有版本号和两个开关,对"你藏了什么"一个字都不说(2026-08-15 UX 复审)。
    struct StowedEntry {
        let id: UUID
        let bundleID: String
        let displayName: String
        let isExpanded: Bool
        let isPinned: Bool
        /// 同 App 同边多窗口时的序号,**与指示条上画的是同一个数**(`indicatorOrdinal`)。
        /// 没有它的话,两个微信窗口在菜单里长得一模一样,用户没法说"我要的是那一个"——
        /// 而"点了 Dock 却弹出另一个窗口"正是多窗口下最像 bug 的体验(2026-08-16 产品复审)。
        /// 复用同一个数而不是另编一套:菜单里的 2 号必须就是屏幕上那个 2 号。
        let ordinal: Int?
        /// 靠哪条边、在哪块屏。序号只在**同屏同边**多窗口时才有值(分组键就是那两样),
        /// 所以两块屏各一个 Safari、或同屏左右各一个,序号都是 nil,菜单里就是两行
        /// 一模一样的字(2026-08-16 Codex 复审指出)。有了这两样才描述得出"哪一个"。
        let edge: SnapEdge
        let screenName: String?
        /// 四个动作与指示条右键菜单**同一份实现**,挂成子菜单。
        /// 顺带把键盘与 VoiceOver 打通:此前那四个动作只有 `rightMouseDown` 一个入口,
        /// 不用鼠标的人完全够不着;NSMenu 的子菜单天然可键盘导航、可朗读。
        let actions: NSMenu?
    }

    func stowedEntries() -> [StowedEntry] {  // ← 跨文件扩展所需
        orderedStowSessions().map {
            StowedEntry(
                id: $0.id, bundleID: $0.bundleID,
                displayName: AppDisplay.name(for: $0.bundleID),
                isExpanded: $0.isExpanded,
                isPinned: $0.isPinned,
                ordinal: $0.indicatorOrdinal,
                edge: $0.placement.edge ?? .left,
                screenName: $0.lockedScreenBox.flatMap {
                    WindowGeometryDriver.screen(forAXFrame: $0.full)?.localizedName
                },
                actions: $0.indicatorMenu()
            )
        }
    }

    /// 菜单里点某一条:展开的收起、收起的唤回。与快捷键轮转同一套语义,
    /// 免得同一个动作在两个入口有两种结果。
    func toggleFromMenu(sessionID: UUID) {  // ← 跨文件扩展所需
        guard started, !isShuttingDown, !isSystemSleeping,
              let session = sessions[sessionID] else { return }
        let epoch = lifecycleEpoch
        Task { @MainActor [weak self] in
            guard let self, self.started, !self.isShuttingDown, !self.isSystemSleeping,
                  self.lifecycleEpoch == epoch, self.sessions[sessionID] === session else { return }
            if session.isExpanded {
                await session.collapseOrReleasePinned(source: "menu")
            } else {
                await session.expand(afterReveal: true)
            }
        }
    }

    /// 逃生出口:把所有受控窗口放回可见位置并解除接管。
    ///
    /// 退出时本来就会做这件事(`shutdown`),但那要求用户**先想到退出 Ledge**——
    /// 而人在"窗口不见了"的当口想到的是"把它还给我",不是"关掉这个工具"。
    /// 同一个能力给一个当场可用的入口。
    func restoreAllFromMenu() {  // ← 跨文件扩展所需
        let all = Array(sessions.values)
        guard !all.isEmpty else { return }
        AppLog.info("🆘 [Coordinator] 用户从菜单放回全部 \(all.count) 个窗口")
        Task { @MainActor [weak self] in
            var stranded = 0
            for session in all {
                let outcome = await session.restoreAndRelease()
                guard outcome != .superseded else { continue }
                if outcome == .stranded { stranded += 1 }
                self?.removeSession(session)
            }
            self?.refreshEdgeGroups()
            self?.retryStranded(count: stranded, context: "菜单放回全部")
        }
    }

    /// 交还失败之后的补救。**session 已经拆了,但窗口可能还在屏外**——
    /// 这正是这个 App 最不能出的那种结果,而在此之前这里什么都不做:
    /// 记录留着等下次启动,当前进程里再没有任何东西管它,指示条也没了
    /// (2026-08-16 Codex 复审指出:我加的返回值只在退出路径用了,其余调用方照旧丢弃)。
    ///
    /// 不发明新状态,直接接已有的救援机器:`RescueReplayer` 那条路本来就做
    /// 位置恢复 + 回读确认 + 失败保留记录,是全项目验证最充分的恢复路径。
    /// 它再失败,记录仍在,下次启动还有一次机会——但至少不是**这一秒就放弃**。
    func retryStranded(count: Int, context: String) {  // ← 跨文件扩展所需
        guard count > 0 else { return }
        AppLog.warning("⚠️ [Coordinator] \(context):\(count) 个窗口没能回到屏内,立即重放救援记录")
        rescueReplayer.replay()
    }

    @objc func hotkeySettingsChanged() {  // ← 跨文件扩展所需
        hotkey.reload()
    }
}
