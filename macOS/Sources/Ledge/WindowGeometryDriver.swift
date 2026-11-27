import AppKit
import ApplicationServices

// 几何驱动层:把"怎么把一次几何改动送进目标 App"从状态机里分出来。
//
// 这一层集中承载几何提交机制——跨进程写锁、慢写节流、latest-wins 提交、回读纠偏。
// SPEC §5 里那些用血换来的时序约束都收在这里,状态机只需要说"移到这儿"。
//
// 生命周期不归它管:动画该不该继续由 session 的 generation 决定,经 `isCurrent` 闭包问。
// driver 持有 generation 会让两处状态需要同步,那正是 fork 散落布尔状态的老路。

@MainActor
final class WindowGeometryDriver {
    /// 等待补间的收场:`aborted` 表示轮次/闸门已经不属于这次提交,由调用方定性。
    private enum SettleExit { case done, aborted }

    enum CommitResult: Equatable {
        case landed
        case rejected
        case timedOut
        case superseded
        case cancelled

        var landed: Bool { self == .landed }
    }

    private let pid: pid_t
    private let bundleID: String

    /// AX 元素句柄:目标 App 重建 AX 树时由 session 换掉(HARDENING §3)
    var windowBox: AXElementBox
    /// 吸附时锁定的屏幕:动画节拍要用该屏幕的实际刷新率
    var screen: NSScreen?
    /// 日志归因标签,由 session 在 windowID 变化时推过来(SPEC §12)
    var tag: String
    /// 与 `tag` 同一条推送路径。只用于**零 AX IPC** 的落地观测:
    /// 目标 App 自己补间时,拿 CGWindowList 看它动完没有,不去敲正在补间的那个进程。
    /// 换窗口就把观测结论一并作废——结论属于那个窗口,不属于这个 driver。
    var windowID: CGWindowID?

    private let frameClock = DisplayFrameClock()
    /// 权威提交的轮次:只有最新一次提交负责回读纠偏
    private var commitEpoch: UInt64 = 0

    /// A write may already be queued on the target App's AX lane when the
    /// session starts a newer action. The lock-backed gate lets the lane
    /// reject that stale write immediately before entering AX. Generation and
    /// epoch checks remain authoritative after an AX call has started because
    /// that call cannot be recalled.
    private final class WriteGate: @unchecked Sendable {
        private let lock = NSLock()
        private var active = true

        var isActive: Bool {
            lock.lock()
            defer { lock.unlock() }
            return active
        }

        func invalidate() {
            lock.lock()
            active = false
            lock.unlock()
        }
    }

    private var activeWriteGate: WriteGate?

    /// AX write cap. The display link may run at 120Hz, but
    /// third-party AX position writes are deliberately limited to about 60Hz.
    /// Diagnostic runs may override this with LEDGE_WRITE_INTERVAL_MS.
    private static let minWriteInterval: TimeInterval = {
        if let raw = ProcessInfo.processInfo.environment["LEDGE_WRITE_INTERVAL_MS"],
           let ms = Double(raw), ms > 0 {
            AppLog.info("🔬 [Geometry] 写间隔被覆写为 \(ms)ms")
            return ms / 1000
        }
        return 0.016
    }()
    /// EUI 为真时 AppKit 给每一跳补间,由此产生一条**时长地板**:命令得再短也快不过约 300ms。
    ///
    /// 曾经把它建模成"固定尾巴、命令时减掉 240ms",那是**错的**——那个模型只在默认值附近
    /// 成立,因为两条分支当时都贴着地板。2026-08-08 加测长时长后拆穿(微信 870px):
    ///
    /// | base | EUI=1 落地 | EUI=0 落地 |
    /// |---|---|---|
    /// | 220 | 300ms(地板) | 277ms |
    /// | 400 | **349ms**(被减法压短了) | **534ms** |
    ///
    /// 正确的关系是 **落地 ≈ 命令值**,EUI=1 另有约 300ms 地板。于是不再做任何减法:
    /// 两条分支命令同一个时长,长动画自然对齐,短动画在 EUI=1 上被地板托住——
    /// 那是 AppKit 的固有开销,不是参数没调好。
    private static let enhancedUIFloor: TimeInterval = 0.30

    /// 整个 Ledge-owned 动画的有界兜底时长倍数。
    ///
    /// 逐帧写入不能通过延后真实起点来“补偿”慢 AX 往返；那会把慢写和自适应
    /// 冷却叠加成更长的动画。超时即收尾，循环退出后仍会尝试 `commit(target)`，
    /// 再由调用方根据实际落地结果定性。
    private static let hardTimeoutMultiplier: Double = 1.5

    private static var slideDuration: TimeInterval { AppConfig.shared.slideDuration }

    /// Fixed duration. Slow AX writes naturally drop intermediate
    /// frames; stretching the timeline by distance makes the stall visible for
    /// longer without creating more AX capacity.
    static func animationDuration(
        forDistance _: Double, framesArePinnedByWriteLock _: Bool = true
    ) -> TimeInterval {
        Self.slideDuration
    }

    /// 逐帧轨迹诊断(SPEC §5 的探针纪律:只在诊断期开,且**不得污染被测对象**)。
    /// 因此只在内存里记时间戳与目标位置——零 IPC——动画结束后一次性打印。
    /// 每帧回读 WindowServer 是一次同步往返,压在 16ms 预算里探针自己就会成为卡顿源。
    private static let traceEnabled = ProcessInfo.processInfo.environment["LEDGE_TRACE_ANIM"] == "1"

    /// 仅 Debug 诊断用:在每次 AX 写之后人为阻塞,复现慢写后的节流窗口。
    /// 默认 0,正式构建和普通 Debug 运行都不改变真实时序。
    private static let simulatedWriteDelay: TimeInterval = {
        guard let raw = ProcessInfo.processInfo.environment["LEDGE_SIMULATE_AX_WRITE_MS"],
              let ms = Double(raw), ms > 0 else { return 0 }
        let boundedMS = min(ms, 500)
        AppLog.info("🔬 [Geometry] 诊断:模拟 AX 写延迟 \(boundedMS)ms")
        return boundedMS / 1000
    }()

    init(pid: pid_t, bundleID: String, windowBox: AXElementBox) {
        self.pid = pid
        self.bundleID = bundleID
        self.windowBox = windowBox
        self.tag = WindowSession.logTag(bundleID: bundleID, windowID: nil)
    }

    /// Invalidates every pending position/size write owned by the previous
    /// session generation. WindowSession calls this from its generation
    /// observer so callers cannot forget the preflight barrier.
    func invalidatePendingWrites() {
        commitEpoch &+= 1
        activeWriteGate?.invalidate()
        activeWriteGate = nil
    }

    private func beginWriteGate() -> WriteGate {
        activeWriteGate?.invalidate()
        let gate = WriteGate()
        activeWriteGate = gate
        return gate
    }

    private func endWriteGate(_ gate: WriteGate) {
        if activeWriteGate === gate {
            activeWriteGate = nil
        }
        gate.invalidate()
    }

    // MARK: - 读

    func readFrame() async -> CGRect? {
        let box = windowBox
        let currentPID = pid
        return await AXExecutor.shared.perform(pid: pid, label: "readFrame") {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            AXExecutor.configureTimeout(box.element)
            let result = AXUIElementCopyAttributeValue(box.element, kAXPositionAttribute as CFString, &posRef)
            AXExecutor.shared.noteResult(result, pid: currentPID, context: "readFrame")
            guard result == .success,
                  AXUIElementCopyAttributeValue(box.element, kAXSizeAttribute as CFString, &sizeRef) == .success,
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
    }

    // MARK: - 写

    func writeSize(_ size: CGSize) async {
        let box = windowBox
        let currentPID = pid
        let gate = beginWriteGate()
        defer { endWriteGate(gate) }
        _ = await AXExecutor.shared.perform(pid: pid, label: "setSize") {
            guard gate.isActive else { return false }
            var s = size
            guard let value = AXValueCreate(.cgSize, &s) else { return false }
            AXExecutor.configureTimeout(box.element)
            guard gate.isActive else { return false }
            let result = AXUIElementSetAttributeValue(box.element, kAXSizeAttribute as CFString, value)
            AXExecutor.shared.noteResult(result, pid: currentPID, context: "setSize")
            return gate.isActive && result == .success
        }
    }

    /// 重发的时间预算。**回读把提交从 1 次 AX IPC 变成最多 4 次**,而提交挂在展开/收起的
    /// 手势尾部——键盘交还就排在它后面。正常路径上四次合计几十毫秒,可一旦目标 App 的
    /// lane 排上队,单次就能吃满 5 秒的 lane deadline,四次叠起来是二十秒的手势僵死。
    ///
    /// 所以重发是**有预算的补救**,不是必做动作:头一轮写+读已经超时的话,再来一轮
    /// 只会把僵死时间翻倍,而窗口不会因此更听话。放弃重发照实返回 false,漂移交给审计——
    /// 那条路本来就是为"提交没成"存在的,而且不占用户的手(2026-08-16 Codex 第八轮)。
    ///
    /// **这个预算只属于手势路径。** 救援路径(交还前拉回、退出时恢复、最小化补救、迁屏)
    /// 背后没有人在等,而它们恰恰是重发最该发生的地方——`ensureReachable` 那次是 Ledge
    /// 退出前的最后一次机会,之后再没有任何东西能把窗口弄回来。给它们套上为手感设的时限,
    /// 等于用一个无关的约束缩短了补救(2026-08-16 advisor 指出)。所以按调用点传,不做全局默认。
    static let gestureResendBudget: CFTimeInterval = 1.5
    /// 无人等待的路径:重发到底
    static let patientResendBudget: CFTimeInterval = .infinity

    /// 权威位置提交(latest-wins,GPT 评审 1 号坑):
    /// generation 拦不住**已经进入目标进程**的 AX 调用——展开动画发出最终位置后用户立刻折叠,
    /// 那个晚到的写仍会把窗口拉回展开位。所以提交后回读校验,且只有最新一次提交负责纠偏。
    /// 返回值区分了写入被接受和终点已落地。调用方只允许把 `.landed` 写成完成——
    /// AX setter 的成功返回值本身绝不代表窗口已经抵达终点。
    @discardableResult

    func commit(
        _ point: CGPoint,
        resendBudget: CFTimeInterval,
        settlesWithTargetApp: Bool = false,
        isCurrent: (() -> Bool)? = nil
    ) async -> CommitResult {
        commitEpoch &+= 1
        let epoch = commitEpoch
        let gate = beginWriteGate()
        defer { endWriteGate(gate) }
        let startedAt = CACurrentMediaTime()
        guard gate.isActive, isCurrent?() ?? true else { return .cancelled }
        guard await write(point, commit: true, gate: gate) else {
            return gate.isActive ? .rejected : .cancelled
        }
        // 被更新的提交接管:真相归那一次,这次说"没落地"——它确实没有把窗口留在自己的目标上
        guard commitEpoch == epoch else { return .superseded }
        guard gate.isActive, isCurrent?() ?? true else { return .cancelled }
        if settlesWithTargetApp {
            guard await awaitTargetAppSettle(
                at: point, epoch: epoch, gate: gate, isCurrent: isCurrent
            ) == .done else {
                return commitEpoch == epoch ? .cancelled : .superseded
            }
            guard commitEpoch == epoch else { return .superseded }
            guard gate.isActive, isCurrent?() ?? true else { return .cancelled }
        }
        return await verifyLanded(
            point, epoch: epoch, startedAt: startedAt, budget: resendBudget,
            writeGate: gate, isCurrent: isCurrent
        )
    }

    /// 等目标 App 自己的补间结束。
    ///
    /// 这里曾经是一个定值:`enhancedUIFloor + 0.04 = 340ms`,提交完睡够就回读一次判生死。
    /// 那个数在两个方向上都错:App 快时白等(展开末尾的焦点交接、看守起步一并被推迟),
    /// App 慢时误判——微信在 340ms 处往往还没停,回读拿到中间位置,`expand()` 据此
    /// 判定"未落地"回滚成收纳态,而窗口分明已经在屏上;30 秒后审计再把它推回屏外,
    /// 最后判成"外部意图"交还管理权。用户看到的是窗口自己飞走(2026-09-06 现场日志)。
    ///
    /// **观测用 CGWindowList,零 AX IPC**:正在补间的是目标 App 自己,这时候拿 AX 回读
    /// 去敲它,等于把探针压进被测对象的关键路径(SPEC §5 的探针纪律)。
    /// WindowServer 侧的几何是同一份真相,而且不进对方进程。
    ///
    /// 三个出口都交给随后的权威 AX 回读定性,这里只负责**什么时候去问**:
    /// 到位、停住了(不再动但没到)、等到上限。
    private func awaitTargetAppSettle(
        at point: CGPoint,
        epoch: UInt64,
        gate: WriteGate,
        isCurrent: (() -> Bool)?
    ) async -> SettleExit {
        guard let windowID else {
            // 身份未知就没有观测手段。退回定值等待而不是假装观测过——
            // 这条路只在首次吸附身份解析失败时走得到。
            do {
                try await Task.sleep(for: .milliseconds(Int(Self.enhancedUIFloor * 1000) + 40))
            } catch {
                return .aborted
            }
            return .done
        }
        let began = CACurrentMediaTime()
        var previous: CGPoint?
        var unchanged = 0
        /// 诊断:目标 App 补间的轨迹(拍间隔, 位置 x)。只在 LEDGE_TRACE_ANIM=1 时记。
        /// 用户报"收回的时候有点卡",而这条路径的动画**整个归目标 App**——Ledge 只提交一次终点。
        /// 要判断卡在哪,先得有它的形状:位置铺开多少、间隔稳不稳、有没有停一拍再跳。
        /// 与逐帧路径的 `📐 [Trace]` 同一形状,判据也一样:间隔看节拍,位移看步长。
        var samples: [(CFTimeInterval, CGFloat)] = []
        defer { logSettleTrace(samples) }
        while true {
            do { try await Task.sleep(for: WindowSettlePolicy.pollInterval) } catch { return .aborted }
            guard commitEpoch == epoch, gate.isActive, isCurrent?() ?? true else { return .aborted }
            // nil = 窗口最小化或 App 被 ⌘H(见 WindowSurfaces.bounds 注释)。
            // 观测不到就别猜,立刻交给权威回读。
            let frame = await WindowSurfaces.boundsAsync(of: windowID)
            // A new transaction, element identity or cancellation may have arrived
            // while WindowServer was answering. The old sample has no authority.
            guard commitEpoch == epoch, gate.isActive, isCurrent?() ?? true,
                  self.windowID == windowID, !Task.isCancelled else { return .aborted }
            guard let origin = frame?.origin else { return .done }
            if Self.traceEnabled { samples.append((CACurrentMediaTime() - began, origin.x)) }
            if let previous, WindowSettlePolicy.isSamePosition(origin, previous) {
                unchanged += 1
            } else {
                unchanged = 0
            }
            previous = origin
            let verdict = WindowSettlePolicy.verdict(
                elapsed: CACurrentMediaTime() - began,
                offsetFromTarget: max(abs(origin.x - point.x), abs(origin.y - point.y)),
                unchangedSamples: unchanged
            )
            switch verdict {
            case .keepWaiting:
                continue
            case .landed:
                return .done
            case .stalled:
                AppLog.info("[Geometry] \(tag) 目标 App 补间已停住(\(Int((CACurrentMediaTime() - began) * 1000))ms),提前回读")
                return .done
            case .timedOut:
                AppLog.warning("⚠️ [Geometry] \(tag) 目标 App 补间等到上限 \(Int(WindowSettlePolicy.ceiling * 1000))ms 仍在动,按现状回读")
                return .done
            }
        }
    }

    /// 目标 App 补间轨迹的诊断输出。判据与逐帧路径那份同源:
    /// **间隔**看它的节拍稳不稳,**位移**看它是铺开走完还是停一拍再跳完。
    private func logSettleTrace(_ samples: [(CFTimeInterval, CGFloat)]) {
        guard !samples.isEmpty else { return }
        let gaps = (1..<max(samples.count, 1)).map { (samples[$0].0 - samples[$0 - 1].0) * 1000 }
        var steps: [CGFloat] = []
        for i in 1..<samples.count { steps.append(abs(samples[i].1 - samples[i - 1].1)) }
        let distinct = Set(samples.map { Int($0.1.rounded()) }).count
        AppLog.info(String(
            format: "📐 [Trace] %@ 补间轨迹 %d 拍/%dms | 不同位置 %d | 最大单步 %.0fpx | 间隔[min%.1f max%.1f]",
            tag, samples.count, Int(samples.last!.0 * 1000), distinct,
            steps.max() ?? 0, gaps.min() ?? 0, gaps.max() ?? 0
        ))
        var lines: [String] = []
        for i in 1..<samples.count {
            let gap = (samples[i].0 - samples[i - 1].0) * 1000
            lines.append(String(format: "%2d 间隔%5.1fms x=%7.1f 步%7.1fpx",
                                i, gap, Double(samples[i].1), Double(steps[i - 1])))
        }
        AppLog.info("📐 " + lines.joined(separator: "\n📐 "))
    }

    /// Commits one handoff endpoint without running Ledge's per-frame path.
    ///
    /// A proxy panel owns the visible motion. The real window is covered while
    /// this single AX write lands, so sending intermediate positions here would
    /// reintroduce the queueing and mid-flight stalls that the proxy is meant to
    /// isolate. EUI applications still get their native settling interval, but
    /// never receive a second Ledge-authored animation curve.
    @discardableResult
    func commitHandoff(
        _ point: CGPoint,
        isCurrent: @escaping () -> Bool,
        plan: WindowAnimationPlan? = nil
    ) async -> Bool {
        let resolvedPlan: WindowAnimationPlan
        if let plan {
            resolvedPlan = plan
        } else {
            resolvedPlan = await resolveAnimationPlan(
                backend: AppConfig.shared.windowAnimationBackend,
                slideAnimationEnabled: AppConfig.shared.isSlideAnimationEnabled
            )
        }
        guard isCurrent() else { return false }
        let settlesWithTargetApp = resolvedPlan.enhancedUI != false
        return (await commit(
            point,
            resendBudget: Self.gestureResendBudget,
            settlesWithTargetApp: settlesWithTargetApp,
            isCurrent: isCurrent
        )).landed
    }

    /// 回读确认窗口**真的到了**目标位置。
    ///
    /// 三处曾经把"AX 接受了写入"当成"终点落地":读不到帧时返回写入的结果、重发之后
    /// 不再回读、被接管时也返回写入结果。而 AX setter 对慢或卡死的 App **会返回成功**
    /// 而窗口纹丝不动——调用方据此把状态推进成已完成,甚至把窗口设成隐形
    /// (2026-08-16 Codex 第六轮:这正好违反同日写进 SPEC §3 的"回报真相而非意图")。
    ///
    /// **读不到 = false。** "不知道"不是"成功";让不确定沿着乐观方向传播,正是这条律要治的病。
    private func verifyLanded(
        _ point: CGPoint,
        epoch: UInt64,
        startedAt: CFTimeInterval,
        budget: CFTimeInterval,
        resend: Bool = true,
        writeGate gate: WriteGate,
        isCurrent: (() -> Bool)? = nil
    ) async -> CommitResult {
        guard commitEpoch == epoch else { return .superseded }
        guard gate.isActive, isCurrent?() ?? true else { return .cancelled }
        guard let actual = await readFrame() else { return .rejected }
        guard commitEpoch == epoch else { return .superseded }
        guard gate.isActive, isCurrent?() ?? true else { return .cancelled }
        let tol = SnapGeometry.landedTolerance
        if abs(actual.origin.x - point.x) <= tol, abs(actual.origin.y - point.y) <= tol {
            return .landed
        }
        if resend, CACurrentMediaTime() - startedAt > budget {
            AppLog.warning("⚠️ [Geometry] \(tag) 权威位置未达成且已超时 \(Int((CACurrentMediaTime() - startedAt) * 1000))ms,不再重发(交给审计)")
            return .timedOut
        }
        guard resend, gate.isActive, isCurrent?() ?? true else {
            if !gate.isActive || !(isCurrent?() ?? true) { return .cancelled }
            AppLog.warning("⚠️ [Geometry] \(tag) 权威位置重发后仍未达成 期望x=\(Int(point.x)) 实际x=\(Int(actual.origin.x))")
            return .rejected
        }
        AppLog.info("🔁 [Geometry] \(tag) 权威位置未达成 期望x=\(Int(point.x)) 实际x=\(Int(actual.origin.x)),重发")
        guard gate.isActive, isCurrent?() ?? true,
              await write(point, commit: true, gate: gate) else {
            return (isCurrent?() ?? true) ? .rejected : .cancelled
        }
        guard commitEpoch == epoch, gate.isActive, isCurrent?() ?? true else {
            return commitEpoch == epoch ? .cancelled : .superseded
        }
        // 重发之后**再回读一次**:不回读的话返回的仍是"写入被接受",与修之前一样是意图
        return await verifyLanded(
            point, epoch: epoch, startedAt: startedAt, budget: budget,
            resend: false, writeGate: gate, isCurrent: isCurrent
        )
    }

    /// 返回这次写**是否真的执行并成功**。nil(lane 超时被放弃)与 false 都算没成。
    @discardableResult
    private func write(
        _ point: CGPoint, commit: Bool, gate: WriteGate, timing: AXCallTiming? = nil
    ) async -> Bool {
        let box = windowBox
        let currentPID = pid
        let timeout = commit ? AXExecutor.commitTimeout : AXExecutor.frameTimeout
        // 帧写与权威提交分开计:两者的超时预算差了三倍,期望也完全不同——
        // 帧写慢一点就该丢掉那一帧,提交慢是正常的慢响应。混成一行的 p95 谁也代表不了
        let label = commit ? "positionCommit" : "positionFrame"
        // **一律可放弃,但如实回报有没有落地。** 上一版给权威提交传了 abandonable: false,
        // 想的是"终点必达";可迟到的写同样有害——lane 空出来时会话可能早已收起或交还,
        // 那一笔会把窗口重新推出去。真正要治的不是"写没落地",是**状态谎报成功**,
        // 所以改成把执行与否传上去,由调用方决定状态怎么写(2026-08-16 第五轮自查)。
        return await AXExecutor.shared.perform(pid: pid, label: label, timing: timing) {
            guard gate.isActive else { return false }
            var p = point
            guard let value = AXValueCreate(.cgPoint, &p) else { return false }
            AXExecutor.configureTimeout(box.element, seconds: timeout)
            guard gate.isActive else { return false }
            let result = AXUIElementSetAttributeValue(box.element, kAXPositionAttribute as CFString, value)
            AXExecutor.shared.noteResult(result, pid: currentPID, context: label)
            return gate.isActive && result == .success
        } ?? false
    }

    // MARK: - 滑动动画(SPEC §5)

    /// Fixed animation owner. Every target uses display-synced
    /// elapsed-time interpolation with a 60Hz AX write cap. Slow AX writes drop
    /// intermediate frames and catch up on the next tick instead of extending
    /// the animation or switching to a second owner.
    ///
    /// Resolve one stable animation plan. Unlike the previous implementation,
    /// this does not probe or mutate the target app's accessibility animation
    /// state, so a slow EUI read cannot add an 80ms pause before interaction.
    func resolveAnimationPlan(
        backend: WindowAnimationBackend,
        slideAnimationEnabled: Bool
    ) async -> WindowAnimationPlan {
        // Fixed ownership: the animation hot path does not read or
        // write AXEnhancedUserInterface. A transient 80ms AX timeout must not
        // delay a gesture or choose another trajectory.
        let plan = WindowAnimationPathPolicy.resolve(
            backend: backend,
            slideAnimationEnabled: slideAnimationEnabled,
            enhancedUI: nil
        )
        AppLog.info("[Geometry] \(tag) 固定动画路径 → \(plan.path.ownerLabel)")
        return plan
    }

    /// 固定节拍源。所有目标窗口都跟随同一块屏幕的 vblank，属性变化不再切换时钟。
    private func tick() async -> CFTimeInterval? {
        await frameClock.nextFrame()
    }

    /// 节拍与动画所有者固定由 Ledge 决定；EUI 只保留为诊断证据。
    /// 返回**终点是否真的落地**。滑动过程可以丢帧,但终点不能悄悄没到——
    /// 状态说到了而窗口没到,是这一层最坏的输出。
    @discardableResult
    func animate(
        from origin: CGPoint, to target: CGPoint,
        isCurrent: @escaping () -> Bool,
        plan: WindowAnimationPlan? = nil,
        direction: WindowAnimationDirection? = nil
    ) async -> Bool {
        guard abs(target.x - origin.x) > 1 || abs(target.y - origin.y) > 1 else {
            return (await commit(
                target, resendBudget: Self.gestureResendBudget, isCurrent: isCurrent
            )).landed
        }
        let resolvedPlan: WindowAnimationPlan
        if let plan {
            resolvedPlan = plan
        } else {
            resolvedPlan = await resolveAnimationPlan(
                backend: AppConfig.shared.windowAnimationBackend,
                slideAnimationEnabled: AppConfig.shared.isSlideAnimationEnabled
            )
        }
        guard isCurrent() else { return false }
        let distance = Double(max(abs(target.x - origin.x), abs(target.y - origin.y)))
        let animationStyle = AppConfig.shared.windowAnimationStyle
        let effectiveDirection = direction ?? Self.inferredDirection(target: target, screen: screen)
        let baseDuration = Self.animationDuration(
            forDistance: distance,
            framesArePinnedByWriteLock: true
        )
        let duration = MotionPolicy.effectiveDuration(
            baseDuration,
            direction: effectiveDirection,
            style: animationStyle
        )
        let slideAnimationEnabled = resolvedPlan.slideAnimationEnabled
        // 0ms or Reduce Motion means a direct authoritative endpoint commit. The retired EUI
        // branch must not reintroduce a native-settling delay here.
        guard slideAnimationEnabled, duration > 0, let screen else {
            return (await commit(
                target,
                resendBudget: Self.gestureResendBudget,
                settlesWithTargetApp: false,
                isCurrent: isCurrent
            )).landed
        }
        // Fixed display clock. Start the elapsed-time trajectory
        // before waiting for the first vblank so the first write always advances.
        let animationStartedAt = CACurrentMediaTime()
        let clockEpoch = frameClock.start(on: screen)
        defer { frameClock.stop(epoch: clockEpoch) }
        let writeGate = beginWriteGate()
        defer { endWriteGate(writeGate) }

        let writeLock = Self.minWriteInterval
        var hardTimedOut = false
        var lastWriteAt: CFTimeInterval = -.infinity
        var frames = 0
        /// 整趟往返:入队 → lane → AX → 回到 MainActor。**这不是"目标 App 答得多慢"**,
        /// 之前那个 `AX 写平均` 的名字让所有人(包括几轮排查)都这么读了(2026-09-07 对账)。
        var roundTripTotal: TimeInterval = 0
        var queueTotal: TimeInterval = 0
        var axTotal: TimeInterval = 0
        /// (vblank 目标呈现时刻, 本帧要写的 x, 该次写耗时)
        var trace: [(CFTimeInterval, CGFloat, TimeInterval)] = []
        var skipped = 0
        while isCurrent(), writeGate.isActive {
            guard let now = await tick() else { break }
            guard writeGate.isActive, isCurrent() else { break }
            let elapsed = max(now - animationStartedAt, 0)
            // 硬上限：整个动画以真实起点计时，避免慢 App 让设置里的时长无限延长。
            if elapsed >= duration * Self.hardTimeoutMultiplier {
                hardTimedOut = true
                break
            }
            if elapsed >= duration { break }
            guard elapsed > 0 else {
                skipped += 1
                continue
            }
            // 120Hz display links still cap cross-process AX writes at about 60Hz.
            guard now - lastWriteAt >= writeLock else {
                skipped += 1
                continue
            }
            // A slow AX round trip drops intermediate frames; elapsed-time
            // interpolation catches up on the next available display tick.
            let eased = animationStyle.progress(
                at: min(elapsed / duration, 1),
                direction: effectiveDirection
            )
            lastWriteAt = now
            let wanted = CGPoint(
                x: origin.x + (target.x - origin.x) * eased,
                y: origin.y + (target.y - origin.y) * eased
            )
            let timing = AXCallTiming()
            let frameStart = DispatchTime.now().uptimeNanoseconds
            _ = await write(wanted, commit: false, gate: writeGate, timing: timing)
            if Self.simulatedWriteDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(Self.simulatedWriteDelay * 1_000_000_000))
            }
            guard writeGate.isActive else { break }
            let spent = Self.secondsSince(frameStart)
            frames += 1
            roundTripTotal += spent
            queueTotal += timing.queueMS / 1000
            axTotal += timing.executionMS / 1000
            if Self.traceEnabled { trace.append((now, wanted.x, spent)) }
        }
        let n = Double(max(frames, 1))
        let roundTrip = roundTripTotal / n * 1000
        let queueAvg = queueTotal / n * 1000
        let axAvg = axTotal / n * 1000
        // 回到 MainActor 那一段没人能直接量,只能减出来:总往返 − 排队 − AX 执行。
        // 它是纯调度延迟——MainActor 越忙这个数越大,而悬停路径上主线程正忙着
        // tracking area、指示条/图钉重绘和 100ms 一拍的 expandedWatch。
        let resumeAvg = max(roundTrip - queueAvg - axAvg, 0)
        let elapsed = (CACurrentMediaTime() - animationStartedAt) * 1000
        AppLog.info(String(
            format: "🎞️ [Geometry] %@ 滑动 %d 帧,往返平均 %.1fms(排队 %.1f + AX %.1f + 回主线程 %.1f),实际 %.0fms/命令 %.0fms%@",
            tag, frames, roundTrip, queueAvg, axAvg, resumeAvg,
            elapsed, duration * 1000,
            hardTimedOut ? " ⏱️ 触顶收尾" : ""
        ))
        if Self.traceEnabled, trace.count > 1 {
            // 判据在"间隔"与"位移"两列:间隔抖动 = 节拍被推乱;位移不均 = 有效进度采样变稀
            var lines: [String] = []
            for i in 1..<trace.count {
                let gap = (trace[i].0 - trace[i - 1].0) * 1000
                let dx = trace[i].1 - trace[i - 1].1
                lines.append(String(format: "%2d 间隔%5.1fms 位移%7.1fpx 写%5.2fms",
                                    i, gap, dx, trace[i].2 * 1000))
            }
            let gaps = (1..<trace.count).map { (trace[$0].0 - trace[$0 - 1].0) * 1000 }
            let spents = trace.map { $0.2 * 1000 }
            AppLog.info("📐 [Trace] \(tag) 跳过\(skipped)拍"
                + String(format: " 间隔[min%.1f max%.1f] 写[max%.2f]",
                         gaps.min() ?? 0, gaps.max() ?? 0, spents.max() ?? 0))
            AppLog.info("📐 " + lines.joined(separator: "\n📐 "))
        }
        guard isCurrent(), writeGate.isActive else { return false }
        // 返回终点提交有没有落地。原来这里是"终点必达"的断言,而 lane 卡死时它达不到——
        // 调用方却照旧把状态写成完成(2026-08-16 Codex 第四轮)。现在把真相交上去。
        //
        // Keep the owner fixed, but tolerate any target-side tail still visible
        // after the final endpoint write. WindowServer polling exits as soon as
        // the endpoint lands and avoids a premature AX read/rollback.
        return (await commit(
            target,
            resendBudget: Self.gestureResendBudget,
            settlesWithTargetApp: true,
            isCurrent: isCurrent
        )).landed
    }

    // MARK: - 工具

    static func secondsSince(_ uptimeNanoseconds: UInt64) -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds - uptimeNanoseconds) / 1_000_000_000
    }

    /// 用窗口与屏幕的确定性相交关系反查 NSScreen(AX 左上原点 → AppKit 左下原点)
    static func screen(forAXFrame axFrame: CGRect) -> NSScreen? {
        ScreenGeometry.screen(forAXFrame: axFrame)
    }

    /// 根据终点相对屏幕边界的位置推断展开/收起方向(横向 X 在 AppKit 与 AX 坐标系中一致)。
    private static func inferredDirection(
        target: CGPoint, screen: NSScreen?
    ) -> WindowAnimationDirection {
        guard let frame = screen?.frame else { return .expand }
        return (target.x < frame.minX - 1 || target.x >= frame.maxX - 4) ? .collapse : .expand
    }
}
