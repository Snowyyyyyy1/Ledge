import AppKit
import ApplicationServices

// 崩溃救援重放(SPEC §8)。
//
// 隐藏位是 collapsedOrigin —— 窗口只有 1pt 在屏内。只拉 alpha 等于把窗口留在屏外
// 让用户拿那 1pt 去捞,与丢失无异。所以恢复 = 移回屏内 + 拉回 alpha,两者缺一不可。
//
// 与 coordinator 分开的理由:这一层只跟"记录"和"某个 windowID 的窗口"打交道,
// 完全不需要知道 session 是什么。它唯一要问 coordinator 的是"这个窗口是不是还有人在管"
// —— 那是权限恢复重放才会遇到的情形,经 isManaged 闭包问一句就够。

@MainActor
final class RescueReplayer {
    private let store: RescueStore
    /// 该 windowID 是否仍有活着的 session 在管
    private let isManaged: (CGWindowID) -> Bool

    init(store: RescueStore, isManaged: @escaping (CGWindowID) -> Bool) {
        self.store = store
        self.isManaged = isManaged
    }

    /// 重放串行化。启动重放、权限恢复重放、App 重启补拍可能同时在飞,await 点交错时
    /// 同 App 两条同尺寸记录会认领同一候选,其中一条的记录被误删而真身从未被碰
    /// (2026-08-15 审查)。所有扫描轮排进同一条链先后执行;补拍的睡眠留在链外,
    /// 不拖住别的轮次。
    private var chain: Task<Void, Never>?
    /// Invalidates work that is still waiting on an AX/WindowServer await.
    /// Task cancellation alone cannot cancel a task already being awaited by
    /// the serialization chain, so the generation check is deliberately kept
    /// alongside the task handles.
    private var replayGeneration: UInt64 = 0
    private var launchReplayTasks: [UUID: Task<Void, Never>] = [:]

    func cancel() {
        replayGeneration &+= 1
        chain?.cancel()
        chain = nil
        launchReplayTasks.values.forEach { $0.cancel() }
        launchReplayTasks.removeAll()
    }

    @discardableResult
    private func serialized<T>(_ body: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = chain
        let task = Task { @MainActor in
            _ = await previous?.value
            return await body()
        }
        chain = Task { @MainActor in _ = await task.value }
        return task
    }

    /// 与 session 日志同一套归因标签(SPEC §12)。救援跨进程重启:一个窗口的
    /// "被收纳 → 崩溃 → 重放恢复" 三段发生在不同进程的日志里,标签一致才 grep 得到一条链。
    /// 按几何收编时窗口的身份已经换了一副,那一行另打新 windowID。
    private func tag(_ record: RescueRecord) -> String {
        WindowSession.logTag(bundleID: record.bundleID, windowID: record.windowID)
    }

    private enum Outcome {
        case restored     // 已确认回到屏内且可见
        case discarded    // 确证无可救(窗口已不存在 / 身份被复用),记录可以安全丢弃
        case retained     // 窗口可能还在但没救回来,记录必须留着下次重试
        case managed      // 已有活着的 session 在管,救援不得插手
    }

    private func isCurrent(_ epoch: UInt64) -> Bool {
        !Task.isCancelled && replayGeneration == epoch
    }

    /// 重放时机:启动、权限恢复(SPEC §8)。
    /// 隐藏位是 collapsedOrigin —— 窗口只有 1pt 在屏内,只拉 alpha 等于把窗口留在屏外,
    /// 所以位置恢复和 alpha 一样是必须项。
    func replay() {
        guard let initialRecords = loadRecordsForReplay(context: "启动检查"), !initialRecords.isEmpty else { return }
        let epoch = replayGeneration
        serialized { [weak self] in
            guard let self, self.isCurrent(epoch) else { return }
            // 链内重读:排队期间前面的轮次可能已处理掉一部分
            guard self.isCurrent(epoch),
                  let records = self.loadRecordsForReplay(context: "启动重放"), !records.isEmpty else { return }
            AppLog.info("🔍 [Coordinator] 救援重放: \(records.count) 条记录")
            var restored = 0, discarded = 0, retained = 0, managed = 0
            for record in records {
                guard self.isCurrent(epoch) else { return }
                switch await self.replay(record, epoch: epoch) {
                case .restored: restored += 1
                case .discarded: discarded += 1
                case .retained: retained += 1
                case .managed: managed += 1
                }
            }
            AppLog.info("✅ [Coordinator] 救援重放完成: 恢复 \(restored) / 丢弃 \(discarded)"
                + " / 保留待重试 \(retained) / 跳过在管 \(managed)")
        }
    }

    /// App 重启后的补一拍(SPEC §8)。窗口恢复不在 launch 通知那一刻完成——
    /// App 要先起 UI、再恢复窗口,所以隔几拍重试;记录已经没了就提前收工。
    func replayAfterLaunch(bundleID: String) {
        guard let initialRecords = loadRecordsForReplay(context: "重启检查"),
              initialRecords.contains(where: { $0.bundleID == bundleID }) else { return }
        AppLog.info("🔍 [Rescue] \(bundleID) 重新启动,等它恢复窗口后尝试收编")
        let epoch = replayGeneration
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.launchReplayTasks.removeValue(forKey: taskID) }
            for delay in [Duration.seconds(2), .seconds(3), .seconds(5)] {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, self.isCurrent(epoch) else { return }
                let hadPending = await self.serialized { [weak self] () -> Bool in
                    guard let self, self.isCurrent(epoch) else { return false }
                    guard let records = self.loadRecordsForReplay(context: "重启重放") else { return false }
                    let pending = records.filter { $0.bundleID == bundleID }
                    guard !pending.isEmpty else { return false }
                    for record in pending {
                        guard self.isCurrent(epoch) else { return false }
                        _ = await self.replay(record, epoch: epoch)
                    }
                    return true
                }.value
                guard self.isCurrent(epoch), hadPending else {
                    return
                }   // 都收编完了,提前收工
            }
        }
        launchReplayTasks[taskID] = task
    }

    private func loadRecordsForReplay(context: String) -> [RescueRecord]? {
        switch store.loadResult() {
        case .missing:
            return []
        case .records(let records):
            return records
        case .corrupt(let reason, let backupURL):
            let backup = backupURL?.lastPathComponent ?? "未能隔离"
            AppLog.warning("[Rescue] \(context) 无法读取损坏存档: \(reason); 备份=\(backup)")
            return nil
        case .unsupportedVersion(let version, let backupURL):
            let backup = backupURL?.lastPathComponent ?? "未能隔离"
            AppLog.warning("[Rescue] \(context) 遇到不兼容存档版本=\(version); 备份=\(backup)")
            return nil
        case .ioError(let reason):
            AppLog.warning("[Rescue] \(context) 读取存档遇到 I/O 错误(保留原文件待重试): \(reason)")
            return nil
        }
    }

    /// 单条恢复:身份校验 → 移回屏内 → 拉回 alpha → 回读确认可达 → 才删记录。
    /// 记录是隐藏窗口的唯一线索,只有"确证无可救"或"确认已救回"才允许删除;
    /// 任何未确认的中间状态一律保留,宁可下次重试也不能乐观丢弃(旧实现先删后救,失败即永久丢窗口)。
    private func replay(_ record: RescueRecord, epoch: UInt64) async -> Outcome {
        guard isCurrent(epoch) else { return .retained }
        // 权限恢复时的重放会撞上仍在管的 session(它们的记录本来就该留在库里):
        // 那些窗口正处在合法的收纳态,救援把它们拽回屏内就是在破坏活状态。
        guard !isManaged(record.windowID) else { return .managed }

        // 一级校验:进程还活着,且还是同一个 App。PID 会被系统复用,只认 PID 会写到无关进程上。
        let owner = NSRunningApplication(processIdentifier: record.pid)
        guard owner?.bundleIdentifier == record.bundleID else {
            // 身份对不上**不等于**窗口没了(SPEC §8 的"窗口随 App 一同消失"已被实测推翻,
            // 见 RescueClaim)。退到几何收编:同 bundle 的活进程里找那个还停在收纳边、
            // 尺寸对得上、且用户够不着的窗口。
            return await reclaim(record, epoch: epoch)
        }

        // 二级校验:该 windowID 在这个进程里还能查到 AX 元素。查得到即确证是原窗口,
        // 同时拿到写位置所需的句柄(alpha 走 CGS 不需要句柄,位置恢复必须要)。
        switch await AXExecutor.findWindow(pid: record.pid, windowID: record.windowID, label: "rescueFindWindow") {
        case .found(let element):
            // AX 查找跨越了 await;期间窗口可能已被正常收编。重新确认后再补 alpha
            // 或删除记录,否则救援会和新 session 争夺同一个 windowID。
            guard isCurrent(epoch) else { return .retained }
            guard !isManaged(record.windowID) else { return .managed }
            // 恢复前先看现状(WindowServer 直读,零 AX):窗口可能已被用户或系统救回——
            // ⌘H 取消隐藏时 AppKit 会把出屏窗口夹回屏内(SPEC §11 实测)。已经够得着就
            // 不动位置:交还的 ensureReachable、收编的第 3 条都是这条纪律,直连路径不能例外。
            // alpha 与关联表面仍要补——夹回只救位置,隐形是我们欠的债。
            if let current = WindowSurfaces.bounds(of: record.windowID),
               SnapGeometry.isReachable(current, visibleFrames: ScreenGeometry.allVisibleFramesAX()) {
                guard isCurrent(epoch) else { return .retained }
                PrivateAPI.setWindowAlpha(windowID: record.windowID, alpha: 1.0)
                for id in WindowSurfaces.relatedWindowIDs(
                    primary: record.windowID, pid: record.pid, frameHint: record.visibleFrame
                ) where id != record.windowID {
                    PrivateAPI.setWindowAlpha(windowID: id, alpha: 1.0)
                }
                guard isCurrent(epoch) else { return .retained }
                store.remove(windowID: record.windowID, pid: record.pid)
                AppLog.info("🛟 [Rescue] \(tag(record)) 已在屏内(被用户或系统先一步救回),补拉 alpha 后销记录")
                return .restored
            }
            return await restore(record, element: element, epoch: epoch)
        case .absent:
            // AX 列表读**成功**不等于**完整**:别的 Space、⌘H 下的窗口未必进
            // kAXWindowsAttribute,而"看不见 ≠ 不存在"正是审计层建 presence(optionAll)
            // 的理由(SPEC §11)。WindowServer 还看得到就不许删唯一线索。
            guard isCurrent(epoch) else { return .retained }
            guard WindowSurfaces.presence(windowID: record.windowID, pid: record.pid) == .absent else {
                AppLog.info("🛟 [Rescue] \(tag(record)) 不在 AX 列表但 WindowServer 未确认消失,保留记录")
                return .retained
            }
            AppLog.info("🛟 [Rescue] \(tag(record)) 已不在 App 窗口列表中,丢弃记录")
            guard isCurrent(epoch) else { return .retained }
            store.remove(windowID: record.windowID, pid: record.pid)
            return .discarded
        case .unavailable:
            // 权限未就绪或目标 App 无响应:对窗口是否还在一无所知,绝不能删掉唯一线索
            AppLog.info("🛟 [Rescue] \(tag(record)) 窗口列表读取失败,保留记录待重试")
            return .retained
        }
    }

    /// 记录的 PID 已经不是那个 App 了(崩溃重启 / PID 被复用):按几何在同 bundle 的活进程里收编。
    ///
    /// 认不出来一律 `.retained`——这是整条修复的要害。原实现在这里 `discarded`,
    /// 于是"App 崩了"与"窗口没了"被划了等号,而实测证明窗口还在屏外原地。
    private func reclaim(_ record: RescueRecord, epoch: UInt64) async -> Outcome {
        guard isCurrent(epoch) else { return .retained }
        let live = NSRunningApplication.runningApplications(withBundleIdentifier: record.bundleID)
        guard !live.isEmpty else {
            AppLog.info("🛟 [Rescue] \(tag(record)) 尚未运行,保留记录待它起来后收编")
            return .retained
        }
        let visibleFrames = ScreenGeometry.allVisibleFramesAX()
        for app in live {
            guard isCurrent(epoch) else { return .retained }
            let pid = app.processIdentifier
            let candidates = WindowSurfaces.normalWindows(of: pid)
                .filter { !isManaged($0.windowID) }
            guard let hit = RescueClaim.claim(
                record: record, candidates: candidates, visibleFrames: visibleFrames
            ) else { continue }
            switch await AXExecutor.findWindow(
                pid: pid, windowID: hit.windowID, label: "rescueClaimFindWindow"
            ) {
            case .found(let element):
                guard isCurrent(epoch) else { return .retained }
                guard !isManaged(hit.windowID) else { continue }
                AppLog.info("🛟 [Rescue] \(tag(record)) 重启后窗口仍停在 \(Int(hit.frame.minX)),\(Int(hit.frame.minY))"
                    + ",按几何收编为 \(WindowSession.logTag(bundleID: record.bundleID, windowID: hit.windowID)) pid=\(pid)")
                return await restore(record, element: element, windowID: hit.windowID, pid: pid, epoch: epoch)
            case .absent, .unavailable:
                continue
            }
        }
        AppLog.info("🛟 [Rescue] \(tag(record)) 活进程里没有对得上的屏外窗口,保留记录待重试")
        return .retained
    }

    /// 身份已确证,执行恢复。写位置与回读放在同一个 lane op 里:
    /// AX 写返回 .success 只代表指令已投递(SPEC §5),必须靠目标 App 按序处理后的回读才算数。
    ///
    /// `windowID`/`pid` 单独传:几何收编时窗口的身份已经换了一副,记录里那副只用来删记录。
    private func restore(
        _ record: RescueRecord, element: AXElementBox,
        windowID: CGWindowID? = nil, pid overridePID: pid_t? = nil,
        epoch: UInt64
    ) async -> Outcome {
        guard isCurrent(epoch) else { return .retained }
        let liveWindowID = windowID ?? record.windowID
        let target = Self.rescueOrigin(for: record)
        let pid = overridePID ?? record.pid
        guard !isManaged(liveWindowID) else { return .managed }
        // 可放弃:迟到的恢复会把一个**已被重新吸附**的窗口拽回屏内,审计随后判成外部意图
        // 而放弃管理。救援的安全网是**记录**不是这一次写——记录留着,下次重放还有机会。
        let verified: CGRect? = await AXExecutor.shared.perform(pid: pid, label: "rescueRestore") { () -> CGRect? in
            var point = target
            guard let value = AXValueCreate(.cgPoint, &point) else { return nil }
            AXExecutor.configureTimeout(element.element, seconds: AXExecutor.commitTimeout)
            let write = AXUIElementSetAttributeValue(element.element, kAXPositionAttribute as CFString, value)
            // 写与读同用一个分类:它们是同一次操作的两半,拆开只会得到两行都不完整的指标
            AXExecutor.shared.noteResult(write, pid: pid, context: "rescueRestore")
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            let read = AXUIElementCopyAttributeValue(element.element, kAXPositionAttribute as CFString, &posRef)
            AXExecutor.shared.noteResult(read, pid: pid, context: "rescueRestore")
            let sizeRead = AXUIElementCopyAttributeValue(element.element, kAXSizeAttribute as CFString, &sizeRef)
            AXExecutor.shared.noteResult(sizeRead, pid: pid, context: "rescueRestore")
            guard read == .success,
                  sizeRead == .success,
                  let posRef, let sizeRef else { return nil }
            guard CFGetTypeID(posRef) == AXValueGetTypeID(),
                  CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
            var p = CGPoint.zero
            var s = CGSize.zero
            let posValue = unsafeBitCast(posRef, to: AXValue.self)
            let sizeValue = unsafeBitCast(sizeRef, to: AXValue.self)
            guard AXValueGetValue(posValue, .cgPoint, &p),
                  AXValueGetValue(sizeValue, .cgSize, &s) else { return nil }
            return CGRect(origin: p, size: s)
        }

        // AX 操作跨越了 await;恢复结束后再确认一次管理权,避免迟到的 rescue
        // 把刚被重新收编的窗口和关联表面一起改回可见。
        guard isCurrent(epoch) else { return .retained }
        guard !isManaged(liveWindowID) else { return .managed }
        // alpha 无条件拉回:位置没救成时,窗口宁可在屏外可见,也不能留成隐形。
        // 关联表面一并恢复,否则 Electron 类的阴影/边框层会留成隐形残留。
        guard isCurrent(epoch) else { return .retained }
        PrivateAPI.setWindowAlpha(windowID: liveWindowID, alpha: 1.0)
        for id in WindowSurfaces.relatedWindowIDs(
            primary: liveWindowID, pid: pid, frameHint: record.visibleFrame
        ) where id != liveWindowID {
            PrivateAPI.setWindowAlpha(windowID: id, alpha: 1.0)
        }

        // 判据是"用户抓得住",不是"坐标精确相等":目标 App 可能把位置夹到自己允许的范围,
        // 只要夹完还在屏内就算救回来了。alpha 的返回码不参与判定——它恒返回成功(SPEC §3),
        // 而符号缺失时又恒失败,拿它当条件会让记录永不删除、每次启动白搬一次(SPEC §8)。
        guard isCurrent(epoch) else { return .retained }
        guard let verified,
              SnapGeometry.isReachable(verified, visibleFrames: ScreenGeometry.allVisibleFramesAX()) else {
            AppLog.warning("⚠️ [Rescue] \(WindowSession.logTag(bundleID: record.bundleID, windowID: liveWindowID)) 恢复未确认"
                + "(frame=\(verified.map { "\(Int($0.minX)),\(Int($0.minY))" } ?? "读不到")),保留记录待重试")
            return .retained
        }
        guard isCurrent(epoch) else { return .retained }
        store.remove(windowID: record.windowID, pid: record.pid)
        AppLog.info("🛟 [Rescue] \(WindowSession.logTag(bundleID: record.bundleID, windowID: liveWindowID)) 已恢复到 \(Int(verified.minX)),\(Int(verified.minY))")
        return .restored
    }

    private static func rescueOrigin(for record: RescueRecord) -> CGPoint {
        SnapGeometry.rescueOrigin(
            safeOrigin: record.safeRestoreOrigin,
            size: record.visibleFrame.size,
            recordedDisplay: record.displayFrame,
            screens: ScreenGeometry.allBoxesAX()
        )
    }

}
