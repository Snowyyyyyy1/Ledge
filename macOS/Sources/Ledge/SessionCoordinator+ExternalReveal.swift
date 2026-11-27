import AppKit

// 外部唤回(SPEC §6.1,契约在 ExternalReveal.swift 头注)。
// 注册在 start()、拆除在 shutdown(),与其它通知相邻;这里只放收到之后的事。

extension SessionCoordinator {
    @objc func externalRevealRequested(_ note: Notification) {  // ← 跨文件扩展所需
        guard let request = ExternalReveal.parse(note.userInfo) else {
            AppLog.info("🛰️ [External] 收到唤回请求但字段不全,忽略")
            return
        }
        revealFromExternal(request)
    }

    func revealFromExternal(_ request: ExternalReveal.Request) {
        guard started, !isShuttingDown, !isSystemSleeping else { return }
        let epoch = lifecycleEpoch
        let owned = orderedStowSessions().filter {
            $0.bundleID == request.bundleID && (request.pid == nil || $0.pid == request.pid)
        }
        guard !owned.isEmpty else {
            AppLog.info("🛰️ [External] \(request.bundleID) 没有收在边上的窗口,无需唤回")
            return
        }
        Task { @MainActor [weak self] in
            // 标题只在有线索时读:每个窗口一次 AX 读,走它自己 App 的 lane,不抢别的 App
            var titles: [(id: UUID, title: String?)] = []
            if request.titleHint != nil {
                for session in owned {
                    titles.append((session.id, await Self.windowTitle(session)))
                }
            }
            guard let self, self.started, !self.isShuttingDown, !self.isSystemSleeping,
                  self.lifecycleEpoch == epoch else { return }
            let liveOwned = owned.filter { self.sessions[$0.id] === $0 }
            guard !liveOwned.isEmpty else { return }
            let liveIDs = Set(liveOwned.map(\.id))
            let liveTitles = titles.filter { liveIDs.contains($0.id) }
            let target: WindowSession?
            if let id = ExternalReveal.match(hint: request.titleHint, titles: liveTitles) {
                target = liveOwned.first { $0.id == id }
            } else {
                // 对不上就按轮转,但已经展开着的那个不算:请求要的是"把它拿出来",不是开关
                let waiting = liveOwned.filter { !$0.isExpanded }
                let next = StowRotation.next(
                    after: self.rotationCursor, ordered: liveOwned.map(\.id), eligible: Set(waiting.map(\.id))
                )
                target = next.flatMap { id in liveOwned.first { $0.id == id } }
            }
            guard let target, self.sessions[target.id] === target else {
                AppLog.info("🛰️ [External] \(request.bundleID) 的窗口已经展开着")
                return
            }
            guard !target.isExpanded else {
                AppLog.info("🛰️ [External] \(target.tag) 已经展开着")
                return
            }
            AppLog.info("🛰️ [External] 唤回 \(target.tag)")
            // 不限时:点击发生在别的 App 里,鼠标离这里很远,手多半直接去打字(SPEC §6.1)
            await target.expand(afterReveal: true, untimedReveal: true)
        }
    }

    /// 窗口标题,读不到为 nil。`windowBox` 是几何驱动持有的当前句柄。
    private static func windowTitle(_ session: WindowSession) async -> String? {
        let box = session.windowBox
        let pid = session.pid
        return await AXExecutor.shared.perform(pid: pid, label: "externalRevealTitle") { () -> String? in
            AXExecutor.configureTimeout(box.element, seconds: AXExecutor.discoveryTimeout)
            var ref: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(box.element, kAXTitleAttribute as CFString, &ref)
            AXExecutor.shared.noteResult(result, pid: pid, context: "externalRevealTitle")
            return result == .success ? ref as? String : nil
        }
    }
}
