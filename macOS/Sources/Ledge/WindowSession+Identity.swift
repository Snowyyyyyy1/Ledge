import AppKit
import ApplicationServices

// 窗口身份与事件观察者(HARDENING §3/§4)。
//
// windowID 是跨 AX 元素重建仍稳定的身份;救援记录的每次提交都在这里发生——
// "先记录后隐藏"(SPEC §3)要求身份与记录始终同步,分开就会漏。
// 观察者注册失败即转兼容轮询,那是 PLAN §3.1.3 写明的进入条件之一。

@MainActor
extension WindowSession {

    /// 重读 frame + 重解析 windowID;ID 变化原子迁移救援记录并通知 coordinator 更新索引。
    /// 解析失败时保留旧 ID(瞬态失败不摧毁身份)。
    func refreshWindowIdentity(edge: SnapEdge) async {
        guard !isAwaitingAXRecovery else { return }
        // 两次 await 之间这个 session 可能已经被交还并释放。少了这道闸,`commitWindowID`
        // 会把救援记录 upsert 回去——用户明明已经把窗口拖走自己摆好了,下次启动 RescueReplayer
        // 却按那条复活的记录再搬它一次(2026-08-15 Codex 审查发现;它给的后果方向反了,
        // 重放是恢复不是隐藏,但记录复活这件事成立)。
        let gen = generation
        if let fresh = await readFrame() {
            guard generation == gen else { return }
            snappedWindowSize = fresh.size
        }
        let box = windowBox
        let freshID = await AXExecutor.shared.perform(pid: pid, label: "refreshWindowID") {
            PrivateAPI.windowID(for: box.element)
        }
        guard generation == gen else { return }
        guard let freshID, let screen = lockedScreenBox else { return }
        let frame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        _ = commitWindowID(freshID, frame: frame, screen: screen, edge: edge)
    }

    /// 统一的 windowID 提交:迁移/更新救援记录(每次隐藏前均按最新 frame upsert)+ 索引回调。
    /// 落点用可用区(救回来要够得着),而 displayFrame 存物理 frame——
    /// 它是下次恢复时的选屏依据,得跟屏幕拓扑对得上。
    @discardableResult
    func commitWindowID(_ newID: CGWindowID, frame: CGRect, screen: ScreenBox, edge: SnapEdge) -> RescueWriteResult {
        let record = RescueRecord(
            bundleID: bundleID,
            windowID: newID,
            pid: pid,
            visibleFrame: frame,
            safeRestoreOrigin: SnapGeometry.expandedOrigin(
                edge: edge, windowFrame: frame, visibleFrame: screen.visible
            ),
            displayFrame: screen.full,
            updatedAt: Date().timeIntervalSince1970
        )

        let writeResult: RescueWriteResult
        if let old = windowID, old != newID {
            writeResult = rescueWriteAdapter?(
                .migrate(oldWindowID: old, oldPID: pid, record: record)
            ) ?? .failed
            guard writeResult == .committed else {
                AppLog.warning("⚠️ [Session] \(tag): windowID 迁移记录未落盘,保留旧身份")
                return .failed
            }

            // 只有记录确认落盘后才推进身份、审计基线和 coordinator 索引。
            auditTally = .clean
            lastCorrectionLanded = true
            AppLog.info("🔁 [Session] \(Self.logTag(bundleID: bundleID, windowID: old)) → \(Self.logTag(bundleID: bundleID, windowID: newID)),救援记录已迁移")
            let oldID = windowID
            windowID = newID
            onWindowIDChanged?(self, oldID, newID)
        } else {
            writeResult = rescueWriteAdapter?(.upsert(record)) ?? .failed
            guard writeResult == .committed else {
                AppLog.warning("⚠️ [Session] \(tag): 救援记录未落盘,保留当前身份")
                return .failed
            }

            // 只有记录确认落盘后才发布初始/刷新身份。
            let wasNil = windowID == nil
            windowID = newID
            if wasNil {
                onWindowIDChanged?(self, nil, newID)
            }
        }
        return writeResult
    }

    // MARK: - 观察者(注册表 token 路由,HARDENING §4)

    func setupWindowObserver() {
        guard observerRegistration == nil else { return }
        // Observer lifetime is independent of geometry generations: expand and
        // collapse advance those generations while this observer stays valid.
        let token = SessionObserverRegistry.register(self)
        observerToken = token
        let registration = AXObserverRegistration<AXWindowObserverResource> { $0.dispose() }
        observerRegistration = registration
        let window = windowBox
        let targetPID = pid
        let notifications = Self.observedNotifications
        Task { @MainActor [weak self] in
            let registered = await AXExecutor.shared.perform(pid: targetPID, label: "registerWindowObserver") {
                registration.register {
                    guard registration.isActive else { return nil }
                    var observer: AXObserver?
                    let result = AXObserverCreate(targetPID, sessionWindowEventCallback, &observer)
                    AXExecutor.shared.noteResult(result, pid: targetPID, context: "registerWindowObserver")
                    guard result == .success, let observer else { return nil }
                    let refcon = UnsafeMutableRawPointer(bitPattern: UInt(token))
                    var installed: [String] = []
                    var failures: [String] = []
                    for name in notifications {
                        guard registration.isActive else { break }
                        let result = AXObserverAddNotification(observer, window.element, name as CFString, refcon)
                        AXExecutor.shared.noteResult(result, pid: targetPID, context: "registerWindowObserver")
                        if result == .success {
                            installed.append(name)
                        } else {
                            failures.append("\(name) 注册失败(\(result.rawValue))")
                        }
                    }
                    return AXWindowObserverResource(
                        observer: observer, window: window, notifications: installed, failures: failures
                    )
                }
            }
            guard let self, self.observerRegistration === registration else {
                registration.cancel()
                return
            }
            guard registered == true, let resource = registration.registeredResource else {
                self.teardownWindowObserver()
                self.enterCompatPolling(reason: "AX observer 注册失败或等待超时")
                return
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(resource.observer), .defaultMode)
            for failure in resource.failures { self.enterCompatPolling(reason: failure) }
        }
    }

    func teardownWindowObserver() {
        // Routing becomes invalid before remote cleanup, including already
        // queued callbacks. No cleanup can register the old token again.
        if let token = observerToken {
            SessionObserverRegistry.unregister(token)
        }
        observerToken = nil
        observerRegistration?.cancel()
        observerRegistration = nil
    }

}
