import AppKit
import ApplicationServices

// 指示条与镜像面板的交互入口(SPEC §5/§2/§13)。
//
// 悬停 = 自动展开,点击 = 展开/收起,图钉 = 固定展开(pinMode),⌥ 点击 = 镜像固定(Mirror Pin)。
// 三种意图共用一个入口元素,分支集中在这里才看得清。

@MainActor
extension WindowSession {

    /// 固定的窗口不改成永久全局置顶,而是在外部 App 激活时短暂重复 AXRaise。
    /// 这样窗口保持可见但不持续抢焦点,同时给 WindowServer 多几次完成层级更新的机会。
    func startPinnedRaise() {
        guard !isSuspendedForSleep, isPinned, isExpanded else { return }
        cancelPinnedRaise()
        let epoch = pinnedRaiseEpoch
        let gen = generation
        let gate = FocusWriteGate()
        pinnedRaiseGate = gate
        pinnedRaiseTask = Task { @MainActor [weak self] in
            var raised = false
            for attempt in 0..<6 {
                guard let self,
                      self.isPinned,
                      self.isExpanded,
                      self.generation == gen,
                      self.pinnedRaiseEpoch == epoch,
                      !Task.isCancelled else { return }

                let window = self.windowBox
                let result = await AXExecutor.shared.perform(
                    pid: self.pid, label: "raisePinnedWindow"
                ) {
                    guard gate.isActive else { return false }
                    AXExecutor.configureTimeout(window.element, seconds: AXExecutor.frameTimeout)
                    guard gate.isActive else { return false }
                    let error = AXUIElementPerformAction(
                        window.element, kAXRaiseAction as CFString
                    )
                    AXExecutor.shared.noteResult(
                        error, pid: self.pid, context: "raisePinnedWindow"
                    )
                    return error == .success
                }
                raised = raised || (result ?? false)

                guard attempt < 5 else { break }
                do {
                    try await Task.sleep(for: .milliseconds(60))
                } catch {
                    return
                }
            }

            guard let self,
                  self.pinnedRaiseEpoch == epoch,
                  self.generation == gen,
                  self.isPinned,
                  self.isExpanded else { return }
            self.pinnedRaiseTask = nil
            if !raised {
                AppLog.warning("[Session] \(self.tag) 固定窗口无法置前")
            }
        }
    }

    /// 显式收起入口统一使用这一条。
    ///
    /// 图钉只负责切换“固定展开”状态;指示条、菜单、Dock 和快捷键触发的显式收起
    /// 都必须真正收起窗口。若当前已固定,先解除固定再执行显式 collapse。
    func collapseOrReleasePinned(source: String) async {
        guard isExpanded else { return }
        let wasPinned = isPinned
        if wasPinned {
            togglePinned(source: source)
        }
        let result = await collapse(reason: .explicit)
        // 如果窗口身份或终点提交失败,窗口仍然是展开的;把用户刚才的
        // 固定意图恢复回来,避免一次失败操作悄悄改变持久交互状态。
        if wasPinned, result == .failed, isExpanded, !collapseInFlight {
            applyPinnedState(true)
            AppLog.warning("[Session] \(tag) 显式收起失败,恢复固定状态")
        }
    }

    func indicatorHoverBegan() {
        guard !isSuspendedForSleep else { return }
        // After clicking the expanded edge entry to collapse,
        // keep hover disabled until the pointer physically leaves the panel.
        // `indicatorPointerExited()` is the only unlock point.
        guard !indicatorClickCollapseLock else { return }
        guard case .snapped = placement else { return }
        // 同步镜像角标点(用户可能通过画中画悬浮关闭按钮或 Option-click 取消了常驻镜像)
        indicator.isMirrorPersistent = isMirrorPersistent
        // 镜像固定已经是用户主动留下的独立面板。再次经过指示条时只更新
        // tracking,不能把用户拖好的面板重新吸回指示条或重启捕获流。
        guard !isMirrorPersistentOrPending else { return }
        hoverIntentToken &+= 1
        let hoverToken = hoverIntentToken
        let gen = generation
        hoverTask?.cancel()
        hoverTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.hoverDelay)
            guard let self, !Task.isCancelled else { return }
            guard IndicatorHoverPolicy.decision(
                placement: self.placement,
                generationMatches: self.generation == gen,
                mirrorIsPersistent: self.isMirrorPersistent,
                mirrorIsPersistentPending: self.isMirrorPersistentPending,
                mouseDown: Self.isPrimaryMouseDown,
                clickCollapseLockActive: self.indicatorClickCollapseLock
            ) == .expand else { return }
            guard self.hoverIntentToken == hoverToken else { return }
            // 到这里 hover 意图已经提交。摘掉当前任务的引用,让离开指示条只能
            // 取消下一次等待中的 hover,不能取消已经开始的真实窗口展开。
            hoverTask = nil
            // Hover is the normal tracking path. The explicit reveal grace period
            // is only for Dock, hotkey, and other reveal intents.
            await self.expand(afterReveal: false)
        }
    }

    func indicatorHoverEnded() {
        hoverIntentToken &+= 1
        hoverTask?.cancel()
        hoverTask = nil
        hideTransientMirrorIfLoaded()
        indicator.isMirrorPersistent = isMirrorPersistent
    }

    func indicatorPointerExited() {
        // click-collapse lock 持续到真正离开整个 indicator panel。
        // 展开态离开中间标签区不代表用户已经离开这条边缘入口。
        indicatorClickCollapseLock = false
        indicatorHoverEnded()
    }

    /// ⌥ 点击指示条 = 镜像固定(PLAN P6 Mirror Pin):
    /// 真窗口始终收着,但它的画面常驻屏上。适合"我要一直看着它"——日志、聊天、监控。
    func indicatorOptionClicked() {
        guard !isSuspendedForSleep else { return }
        hoverTask?.cancel()
        if mirror.isPersistent || mirror.isPersistentPending {
            mirror.hide()
            AppLog.info("[Mirror] \(tag) 取消镜像固定")
            return
        }
        guard MirrorPreviewPanel.isScreenCaptureAuthorized else {
            AppLog.warning("[Mirror] 需要屏幕录制权限才能固定镜像(设置 → 交互 → 镜像固定)")
            (NSApp.delegate as? AppDelegate)?.openInteractionSettings()
            return
        }
        guard case .snapped(let edge) = placement else { return }
        pinMirrorPreview(edge: edge)
    }

    /// 指示条右键菜单:把两个手势的名字说出来,并让显式收起在固定状态下仍然真正收起。
    ///
    /// 勾选表示当前状态,而不是"点了会变成什么"——macOS 菜单里勾选一律是前者。
    /// 镜像固定缺权限时**禁用并写明原因**:此前那条路只打一行 print,而发布版里
    /// print 进黑洞,用户点了完全没有反应,连"为什么"都无处可知(2026-08-16 产品复审)。
    func indicatorMenu() -> NSMenu? {
        guard placement.edge != nil else { return nil }
        let menu = NSMenu()

        let revealTitle: String
        if isExpanded && isPinned {
            // 固定态给出完整动作名,避免用户把“取消固定”误解成仍保持展开。
            revealTitle = String(localized: "收起并取消固定")
        } else {
            revealTitle = String(localized: isExpanded ? "收起" : "叫回窗口")
        }
        let reveal = NSMenuItem(
            title: revealTitle, action: #selector(menuToggleExpand), keyEquivalent: ""
        )
        reveal.target = self
        menu.addItem(reveal)

        let pinExpanded = NSMenuItem(
            title: String(localized: "固定展开"), action: #selector(menuTogglePin), keyEquivalent: ""
        )
        pinExpanded.target = self
        pinExpanded.state = isPinned ? .on : .off
        // 只有展开着才谈得上"固定展开";收着的时候这一项没有意义
        pinExpanded.isEnabled = isExpanded && !collapseInFlight
        menu.addItem(pinExpanded)

        let mirrorPin = NSMenuItem(
            title: String(localized: "固定画面(窗口保持收起)"),
            action: #selector(menuToggleMirrorPin), keyEquivalent: ""
        )
        mirrorPin.target = self
        mirrorPin.state = isMirrorPersistent ? .on : .off
        if !MirrorPreviewPanel.isScreenCaptureAuthorized {
            mirrorPin.isEnabled = false
            mirrorPin.toolTip = String(localized: "需要屏幕录制权限,在「设置 → 系统 → 权限」里授予。")
        }
        menu.addItem(mirrorPin)

        menu.addItem(.separator())
        let release = NSMenuItem(
            title: String(localized: "放回并停止接管"), action: #selector(menuRestore), keyEquivalent: ""
        )
        release.target = self
        menu.addItem(release)
        return menu
    }

    @objc private func menuToggleExpand() {
        Task { @MainActor in
            if isExpanded { await collapseOrReleasePinned(source: "menu") }
            else { await expand(afterReveal: true) }
        }
    }

    @objc private func menuTogglePin() {
        guard isExpanded, !collapseInFlight else { return }
        togglePinned(source: "menu")
    }

    @objc private func menuToggleMirrorPin() {
        indicatorOptionClicked()
    }

    @objc private func menuRestore() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.restoreAndRelease()
            // 放回途中窗口又被吸上了:那个 session 归新的一轮,这里既不释放也不补救
            guard outcome != .superseded else { return }
            // **顺序是承重的:先释放,再补救。** 救援重放会跳过"仍被管理"的窗口,
            // 反过来写的话补救一次都不会生效——审计路径当初就是这么写的,
            // 那条补救因此从未真正跑过(2026-08-16 Codex 第四轮抓到)
            self.onNeedsRelease?(self)  // gen-ok: restoreAndRelease validates its transaction before returning
            if outcome == .stranded { self.onStrandedAfterRelease?(self) }
        }
    }

    func indicatorClicked() {
        hoverIntentToken &+= 1
        hoverTask?.cancel()
        if isExpanded {
            // 指示条始终是展开/收起入口。固定态下的显式收起会同时解除固定;
            // 只有鼠标离开或失焦等自动路径会尊重固定状态并保持窗口展开。
            indicatorClickCollapseLock = true
            Task { @MainActor [weak self] in
                await self?.collapseOrReleasePinned(source: "indicator")
            }
            return
        }
        // 点击仍是显式展开入口,与 SPEC §2/§5 一致;普通 hover 仍走上面的延迟路径。
        // 点击收起锁只约束 hover,不应把用户唯一的显式唤回入口一并锁死。
        Task { @MainActor [weak self] in
            await self?.expand(afterReveal: true)
        }
    }

}
