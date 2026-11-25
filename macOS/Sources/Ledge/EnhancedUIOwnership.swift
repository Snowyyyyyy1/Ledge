import AppKit
import ApplicationServices

/// 动画所有权的唯一杠杆:受管期间把目标 App 的 `AXEnhancedUserInterface` 置为假。
///
/// **为什么需要它。** 该属性为真时 AppKit 会给每一次 `setFrame:` 自动加动画(SPEC §5),
/// 于是 Ledge 只能二选一:要么让目标 App 拥有动画(单次提交终点,曲线、时长、节拍全部
/// 交出去),要么自己逐帧写而与对方的补间叠加排队——后者正是「走到一半卡一下」。
/// 现在的分流选了前者,代价是**对微信 / AyuGram / Electron 这类 App,Ledge 的动画参数
/// 一个都不生效**;用户报的卡就发生在这些 App 上,而我们没有任何可调的东西。
///
/// 置假之后 AX 位置写「写多少落多少」(实测 Safari:落地 2 步,真·瞬移),
/// 于是所有 App 走同一条 Ledge 逐帧路径,曲线与时长重新变得有意义。
///
/// **为什么此前不做。** `SPEC.md:553` 记录了这个决定:Rectangle / Phoenix 在写入前后
/// 临时翻转它,而「它们一次用户操作翻一次,我们每次悬停都滑动」——Chromium 在翻转时会
/// 拆掉并重建整棵无障碍树。那条理由针对的是**频率**,而这里按「窗口被收编」翻一次:
/// 整个受管生命周期保持关闭,交还时恢复。代价从每次悬停降到每次吸附一次。
///
/// **风险与边界。** 这是往别人 App 的无障碍状态里写东西,不再是「零副作用」:
/// - 关闭期间屏幕阅读器读不到 Chromium / Electron 的无障碍树。因此默认关闭,由设置开启。
/// - 属性是 **per-application** 而非 per-window,所以按 PID 引用计数,最后一个持有者才恢复。
/// - 判据只认回读。实测(2026-09-07)这个 setter 会返回 `-25208 kAXErrorNotImplemented`
///   而状态确实翻了;信返回码会把成功当成失败。这与 `verifyLanded` 那条律是同一件事的两面。
/// - 崩溃时残留由 `restoreLeftoversAtLaunch()` 收拾。记录只需要活过一次崩溃,
///   且该属性是进程级的——App 自己重启就已经回到默认,所以不需要跨 App 重启的持久化。
@MainActor
final class EnhancedUIOwnership {
    static let shared = EnhancedUIOwnership()

    /// 崩溃残留记录。存 bundleID 而不是 PID:PID 不跨进程存活,而恢复要按身份找回那个 App
    private static let pendingKey = "LedgeEnhancedUIRestorePending"

    /// Track actual sessions, not an anonymous count: failed snaps never acquire,
    /// and repeated teardown must not release another window's hold.
    private var holders: [pid_t: Set<UUID>] = [:]
    /// Serialize whole read/write/readback transactions, not just individual AX
    /// calls. A release must run after an in-flight acquisition or reassertion.
    private var operations: [pid_t: (id: UInt64, task: Task<Void, Never>)] = [:]
    private var nextOperationID: UInt64 = 0
    /// 已经确认被我们置为假的 PID。**只有回读确认过的才进来**
    private var owned: [pid_t: String] = [:]

    private let enabled: @MainActor () -> Bool
    private let readValue: @MainActor (pid_t) async -> EnhancedUIReading
    private let writeValue: @MainActor (pid_t, Bool) async -> AXError
    private let defaults: UserDefaults

    // Inject only the external effects; tests exercise the same ownership logic.
    init(
        isEnabled: @escaping @MainActor () -> Bool = { AppConfig.shared.ownsEnhancedUserInterface },
        read: @escaping @MainActor (pid_t) async -> EnhancedUIReading = { await reading(pid: $0) },
        write: @escaping @MainActor (pid_t, Bool) async -> AXError = { await staticWrite(pid: $0, value: $1) },
        defaults: UserDefaults = .standard
    ) {
        self.enabled = isEnabled
        self.readValue = read
        self.writeValue = write
        self.defaults = defaults
    }

    var isEnabled: Bool { enabled() }

    // MARK: - 取得与交还

    /// 收编一个窗口时调用。幂等:同一 PID 的第二个窗口只增加引用计数。
    func acquire(pid: pid_t, bundleID: String, sessionID: UUID) async {
        guard isEnabled else { return }
        holders[pid, default: []].insert(sessionID)
        await enqueue(pid: pid) { [self] in
            await acquireIfNeeded(pid: pid, bundleID: bundleID)
        }.value
    }

    private func acquireIfNeeded(pid: pid_t, bundleID: String) async {
        guard isEnabled, hasHolders(pid), owned[pid] == nil else { return }
        guard let current = await readValue(pid).judgement else {
            AppLog.info("[EUI] \(bundleID) 读不到 AXEnhancedUserInterface,不接管动画所有权")
            return
        }
        // The last session can leave while the initial read is suspended.
        guard isEnabled, hasHolders(pid) else { return }
        guard current else {
            // 本来就是假:Ledge 已经拥有动画,没有什么要接管的
            return
        }
        let began = CACurrentMediaTime()
        let error = await writeValue(pid, false)
        // **判据来自回读,不是返回码**(见类型注释)
        guard await readValue(pid).judgement == false else {
            AppLog.warning("⚠️ [EUI] \(bundleID) 拒绝关闭 AXEnhancedUserInterface(AX 返回 \(Int(error.rawValue))),动画仍归它自己")
            return
        }
        owned[pid] = bundleID
        recordPending(bundleID)
        AppLog.info("[EUI] \(bundleID) 已接管动画所有权(关闭 AXEnhancedUserInterface,耗时 \(Int((CACurrentMediaTime() - began) * 1000))ms)")
    }

    /// Ledge 此刻是否持有这台 App 的动画所有权(登记在册 + 开关打开)。
    ///
    /// 拿它跟"观测"互斥:**我们持有的时候,目标 App 根本不会补间**,谁观测到什么都不作数
    /// ——把在另一套所有权下测出来的结论套到这一段动画上,2026-09-10 20:24 现场就是
    /// "动画直接消失了"(判定写成目标 App 补间、而 App 已被我们关掉补间,只剩一次瞬移)。
    func holdsAnimation(pid: pid_t) -> Bool {
        isEnabled && hasHolders(pid) && owned[pid] != nil
    }

    /// 所有权要**维持**,不是登记一次就完了。
    ///
    /// 实测(2026-09-10 20:21:50 → 20:21:52):对 Codex 的收编当场回读是成功的,而一秒钟后
    /// 同一个 PID 再读又是 true —— App 自己把它翻了回来。此后账本仍以为在管,而每次判定
    /// 按属性走"目标 App 补间"路径,接管名存实亡(用户原话:"前几次很顺,后面又开始卡了")。
    ///
    /// 所以动画前重申:本该持有而现在读到 true,就再写一次并回读。代价是每次手势一次 AX
    /// 往返(+ Chromium 因此重建无障碍树,这正是当初"只翻一次"的理由);但"只翻一次"在
    /// 会自己翻回去的 App 上等于没翻,而这一步的收益是整段动画归 Ledge(曲线、时长、节拍
    /// 全部生效)。拿不回就如实交回属性判决,不硬撑。
    @discardableResult
    func reassertIfLost(pid: pid_t, bundleID: String) async -> Bool {
        guard isEnabled, hasHolders(pid), owned[pid] != nil else { return true }
        var held = true
        await enqueue(pid: pid) { [self] in
            guard isEnabled, hasHolders(pid), owned[pid] != nil else { return }
            guard await readValue(pid).judgement == true else { return }
            guard isEnabled, hasHolders(pid) else { return }
            _ = await writeValue(pid, false)
            held = await readValue(pid).judgement == false
            AppLog.info(
                "[EUI] \(bundleID) 自查发现动画所有权被 App 翻回,"
                    + (held ? "已重新接管" : "重新接管失败,本次动画仍归它自己")
            )
        }.value
        return held
    }

    /// 根据当前设置同步一个仍受管 session 的动画所有权。
    ///
    /// 这条入口只负责把设置变化接到现有的 per-PID 引用计数与串行 AX lane,
    /// 不新建第二套所有权账本。关闭开关时仍通过 `release` 走同一条恢复路径。
    func reconcile(pid: pid_t, bundleID: String, sessionID: UUID) async {
        if isEnabled {
            await acquire(pid: pid, bundleID: bundleID, sessionID: sessionID)
        } else if let task = release(pid: pid, sessionID: sessionID) {
            await task.value
        }
    }

    /// 释放一个窗口时调用。最后一个持有者离开才恢复。
    ///
    /// 同步入口 + 内部起 Task:调用点是 `removeSession` 这类同步收尾函数,
    /// 而恢复要走一次 AX 写。恢复是**尽力而为**——失败也不阻塞回收,残留由启动时兜。
    @discardableResult
    func release(pid: pid_t, sessionID: UUID) -> Task<Void, Never>? {
        guard holders[pid]?.remove(sessionID) != nil else { return nil }
        guard !hasHolders(pid) else { return nil }
        holders.removeValue(forKey: pid)
        // Even when owned is still empty, an earlier write may be in flight.
        return enqueue(pid: pid) { [self] in await restore(pid: pid) }
    }

    /// 退出清理:把所有仍被持有的都还回去,**并且等它写完**。
    ///
    /// `release(pid:)` 起的是游离 Task,而退出路径上进程随即就没了——那个 Task 不会
    /// 跑完,目标 App 的无障碍树就一直停在关闭状态。`shutdown()` 绕过 `removeSession`
    /// 直接 `sessions.removeAll()`,所以这个入口必须单独存在,不能指望回收路径覆盖它。
    func releaseAll() async {
        holders.removeAll()
        let pids = Set(owned.keys).union(operations.keys)
        let cleanup = pids.map { pid in
            enqueue(pid: pid) { [self] in await restore(pid: pid) }
        }
        for task in cleanup { await task.value }
    }

    private func hasHolders(_ pid: pid_t) -> Bool {
        !(holders[pid]?.isEmpty ?? true)
    }

    private func enqueue(
        pid: pid_t, operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let previous = operations[pid]?.task
        nextOperationID &+= 1
        let id = nextOperationID
        let task = Task { @MainActor [self] in
            await previous?.value
            await operation()
            // A newer operation may have been queued while this one awaited AX.
            if operations[pid]?.id == id { operations.removeValue(forKey: pid) }
        }
        operations[pid] = (id, task)
        return task
    }

    /// 真正的恢复动作。判据同样只认回读。
    private func restore(pid: pid_t) async {
        guard !hasHolders(pid), let bundleID = owned[pid] else { return }
        let error = await writeValue(pid, true)
        let verified = await readValue(pid).judgement
        owned.removeValue(forKey: pid)
        if verified == true {
            AppLog.info("[EUI] \(bundleID) 已交还动画所有权(恢复 AXEnhancedUserInterface)")
            clearPending(bundleID)
        } else {
            // 记录**留着**:进程还在,而它的无障碍树仍是关闭状态。下次启动会再试一次
            AppLog.warning("⚠️ [EUI] \(bundleID) 恢复 AXEnhancedUserInterface 失败(AX 返回 \(Int(error.rawValue)),回读 \(verified.map(String.init) ?? "nil")),记录留待启动时重试")
        }
    }

    // MARK: - 崩溃残留

    /// 启动时收拾上一次没能交还的。
    ///
    /// 该属性是**进程级**的:记录里的 App 若已经重启过,它的 EUI 早已回到默认,
    /// 无事可做。所以只对仍在运行的进程恢复,然后无条件清空记录——
    /// 留着一条永远匹配不上的记录只会让下次启动继续白跑一遍。
    static func restoreLeftoversAtLaunch() {
        let pending = UserDefaults.standard.stringArray(forKey: pendingKey) ?? []
        guard !pending.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: pendingKey)
        let running = NSWorkspace.shared.runningApplications
        for bundleID in pending {
            guard let app = running.first(where: { $0.bundleIdentifier == bundleID }) else { continue }
            let pid = app.processIdentifier
            Task {
                _ = await staticWrite(pid: pid, value: true)
                let verified = await reading(pid: pid).judgement
                AppLog.info("[EUI] 启动时恢复残留: \(bundleID) 回读 \(verified.map(String.init) ?? "nil")")
            }
        }
    }

    private func recordPending(_ bundleID: String) {
        var list = defaults.stringArray(forKey: Self.pendingKey) ?? []
        guard !list.contains(bundleID) else { return }
        list.append(bundleID)
        defaults.set(list, forKey: Self.pendingKey)
    }

    private func clearPending(_ bundleID: String) {
        let list = defaults.stringArray(forKey: Self.pendingKey) ?? []
        let remaining = list.filter { $0 != bundleID }
        if remaining.isEmpty {
            defaults.removeObject(forKey: Self.pendingKey)
        } else {
            defaults.set(remaining, forKey: Self.pendingKey)
        }
    }

    // MARK: - AX 原语(经 AXExecutor 的 PID lane,与其它 AX 操作保持串行)

    /// 读一次目标 App 的 `AXEnhancedUserInterface`,**连原始返回码一起交出来**
    /// (判定在 `EnhancedUIReading.judgement`)。全项目只有这一处读它:动画路径选择
    /// 与所有权回读校验共用,免得两边的折叠规则各自漂移。
    static func reading(pid: pid_t) async -> EnhancedUIReading {
        let began = CACurrentMediaTime()
        let read = await AXExecutor.shared.perform(pid: pid, label: "enhancedUI") { () -> EnhancedUIReading in
            let element = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(element)
            var raw: CFTypeRef?
            let started = CACurrentMediaTime()
            let result = AXUIElementCopyAttributeValue(element, "AXEnhancedUserInterface" as CFString, &raw)
            let spent = (CACurrentMediaTime() - started) * 1000
            AXExecutor.shared.noteResult(result, pid: pid, context: "enhancedUI")
            // `value` 只报 App 实际给的东西:属性不存在或读失败时如实留空 ——
            // "把它折成 false"是判定(`judgement`)的事,不该混进证据
            let value: Bool?
            switch result {
            case .success: value = raw as? Bool
            default: value = nil
            }
            return EnhancedUIReading(code: result, value: value, milliseconds: spent)
        }
        guard let read else {
            // 权限短路 / lane 超时:没读到任何东西,但这段等待是从判定开销里扣掉的
            return EnhancedUIReading(
                code: nil, value: nil, milliseconds: (CACurrentMediaTime() - began) * 1000
            )
        }
        return read
    }

    private static func staticWrite(pid: pid_t, value: Bool) async -> AXError {
        // 不 `noteResult`:这个 setter 会在成功翻转的同时返回 -25208,记进失败率会污染
        // 整列指标(与 `isAnswered` 把 attributeUnsupported 当正常回答同一个道理)
        await AXExecutor.shared.perform(pid: pid, label: "enhancedUIWrite") { () -> AXError in
            let element = AXUIElementCreateApplication(pid)
            AXExecutor.configureTimeout(element, seconds: AXExecutor.commitTimeout)
            return AXUIElementSetAttributeValue(
                element, "AXEnhancedUserInterface" as CFString, value as CFBoolean
            )
        } ?? .cannotComplete
    }
}
