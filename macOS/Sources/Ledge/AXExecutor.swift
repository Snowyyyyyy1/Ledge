import AppKit
import ApplicationServices

/// AXUIElement 是线程安全的 CF 类型但未标注 Sendable;经此盒子跨隔离域传递。
struct AXElementBox: @unchecked Sendable {
    let element: AXUIElement

    /// 同一个活窗口两次取到的元素 `CFEqual` 为真(2026-10-12 在 Ghostty/AyuGram/VS Code 上实测);
    /// 目标 App 重建 AX 树后,同一 windowID 枚举出的是另一个元素。句柄复核靠的就是这一点。
    func isSameElement(as other: AXElementBox) -> Bool { CFEqual(element, other.element) }
}

/// Owns a registration even when the PID lane returns after its caller timed out.
/// Cancellation never waits for registration IPC; a late resource disposes itself.
final class AXObserverRegistration<Resource: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var resource: Resource?
    private let dispose: @Sendable (Resource) -> Void

    init(dispose: @escaping @Sendable (Resource) -> Void) {
        self.dispose = dispose
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    var registeredResource: Resource? {
        lock.lock(); defer { lock.unlock() }
        return resource
    }

    /// Called once on the PID lane. Never hold the lock across AX IPC.
    func register(_ create: () -> Resource?) -> Bool {
        guard isActive, let created = create() else { return false }
        lock.lock()
        let accepted = active
        if accepted { resource = created }
        lock.unlock()
        if !accepted { dispose(created) }
        return accepted
    }

    func cancel() {
        lock.lock()
        active = false
        let abandoned = resource
        resource = nil
        lock.unlock()
        if let abandoned { dispose(abandoned) }
    }

    deinit { cancel() }
}

/// The original element must travel with the observer: rediscovery replaces the
/// session's element before a queued cleanup may get to run.
struct AXWindowObserverResource: @unchecked Sendable {
    let observer: AXObserver
    let window: AXElementBox
    let notifications: [String]
    let failures: [String]

    func dispose() {
        // Removing a local source is not AX IPC. Stop delivery immediately,
        // then remove remote subscriptions independently of a blocked PID lane.
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        DispatchQueue.global(qos: .utility).async { [self] in
            for name in notifications {
                AXObserverRemoveNotification(observer, window.element, name as CFString)
            }
        }
    }
}

/// 一次 `perform` 的耗时拆分,由调用方按需传入并在 await 返回后读取。
///
/// **存在的理由是一次三周的误读。** 动画日志里的「AX 写平均」量的是整趟异步往返
/// (入队 → lane → AX → 回到调用方的 actor),`[Metrics]` 里的 p50 只量 lane 内的 AX 执行。
/// 两个数相差一个量级——2026-09-07 对账:`positionFrame` 的 p50 一直是 0.3–0.8ms,
/// 同期动画日志报 26–60ms——而因为都叫「平均/p50」,没人把它们摆在一起看,
/// 于是「目标 App 答得慢」这个结论一直没被证伪。
///
/// 要判断该修哪一层,三段必须分开:排队、AX 执行、回到调用方。前两段在这里量,
/// 第三段由调用方用总时长减出来。
final class AXCallTiming: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: Double = 0
    private var execution: Double = 0

    /// 入队到 lane 开跑
    var queueMS: Double { lock.lock(); defer { lock.unlock() }; return queue }
    /// lane 上真正执行 AX 的耗时
    var executionMS: Double { lock.lock(); defer { lock.unlock() }; return execution }

    fileprivate func record(queueMS: Double, executionMS: Double) {
        lock.lock(); defer { lock.unlock() }
        queue = queueMS
        execution = executionMS
    }
}

/// 全部 AX 调用的统一入口(PLAN §3):
/// - 按 PID 串行 lane:单个 App 卡住不阻塞其他 App(避免全局串行的队头阻塞)
/// - 权限短路 + 每元素 messaging timeout(SPEC §9)
/// - cannotComplete 风暴检测(1.2s 内 18 次)→ 广播权限失效;成功即复位
/// - 主线程永不做同步 AX IPC(SPEC §12 指标)
final class AXExecutor: @unchecked Sendable {
    static let shared = AXExecutor()

    static let permissionLost = Notification.Name("LedgeAXPermissionLost")
    static let permissionRestored = Notification.Name("LedgeAXPermissionRestored")

    private struct PIDHealth {
        var cannotCompleteCount = 0
        var latestCannotComplete = Date.distantPast
    }

    /// lane **排队**的兜底上限。
    ///
    /// 每次 AX 调用自己有 messaging timeout(0.08 / 0.25 / 0.6s 三档),但**排队没有上限**:
    /// 目标 App 卡死时前面的操作压在 lane 上不走,后面的 `withCheckedContinuation` 就永远
    /// 等不到 resume。最要命的落点是退出——`applicationShouldTerminate` 返回 `.terminateLater`
    /// 之后在等 `shutdown()`,而 `shutdown()` 卡在这里,用户连那个"仍然退出"的确认框都见不到,
    /// 只剩强制退出(2026-08-16 Codex 复审指出)。
    ///
    /// 取 5s 而不是更紧的值:它要防的是**无限期**,不是延迟。一段 22 帧的滑动全排在 lane 上
    /// 最坏也就 22 × 0.08s ≈ 1.8s,5s 之上再没有任何正当工作,踩到它一定是真出事了。
    private static let laneDeadline: DispatchTimeInterval = .seconds(5)
    /// 兜底计时器专用队列:不能借用目标 lane——它正是卡住的那一条
    private let deadlineQueue = DispatchQueue(label: "ledge.ax.deadline", qos: .userInitiated)

    /// 可取消的兜底计时器：op 正常完成时立即撤掉内核 timer，避免 5s 后空唤醒和 continuation 滞留。
    private final class DeadlineTimer: @unchecked Sendable {
        private let lock = NSLock()
        private var source: DispatchSourceTimer?

        init(
            queue: DispatchQueue,
            deadline: DispatchTimeInterval,
            onFire: @escaping @Sendable () -> Void
        ) {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            source = timer
            timer.schedule(deadline: .now() + deadline, repeating: .never, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                self?.cancel()
                onFire()
            }
            timer.resume()
        }

        func cancel() {
            lock.lock()
            let timer = source
            source = nil
            lock.unlock()
            timer?.cancel()
        }

        deinit { cancel() }
    }

    /// 保证一次 continuation 只被 resume 一次(超时与正常返回会赛跑)
    private final class ResumeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if used { return false }
            used = true
            return true
        }
        /// 已经有人应答过了。lane 上的 block 据此**跳过操作本身**,而不只是跳过 resume
        var isClaimed: Bool {
            lock.lock(); defer { lock.unlock() }
            return used
        }
    }

    /// 一个 PID 的 lane 实例。releaseLane 只会让它失效，不会复用其队列。
    /// 已经开始执行的 AX 调用允许自然结束；尚未开始的排队 block 会在入口被丢弃。
    private final class AXLane: @unchecked Sendable {
        let queue: DispatchQueue
        let generation: UInt64
        private let lock = NSLock()
        private var active = true

        init(pid: pid_t, generation: UInt64) {
            self.generation = generation
            queue = DispatchQueue(
                label: "ledge.ax.pid-\(pid).g\(generation)",
                qos: .userInteractive
            )
        }

        func beginIfActive() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard active else { return false }
            return true
        }

        func invalidate() {
            lock.lock(); defer { lock.unlock() }
            active = false
        }
    }

    private let stateLock = NSLock()
    private let laneKey = DispatchSpecificKey<AXLane>()
    private var lanes: [pid_t: AXLane] = [:]
    private var nextLaneGeneration: UInt64 = 0
    private var trusted = AXIsProcessTrusted()
    /// 权限通知在主线程异步投递;快速的 lost → restored → lost 不能让旧通知
    /// 在新状态之后到达,否则 coordinator 会按过期状态重放/停用窗口。
    private var trustGeneration: UInt64 = 0
    /// 风暴计数按 PID 独立(单个 App 抽风不误伤其他 App 的健康状态)
    private var health: [pid_t: PIDHealth] = [:]

    /// 动画帧等高频调用:宁可放弃这一帧也不能卡住
    static let frameTimeout: Float = 0.08
    /// 权威提交(最终位置)专用:超时不等于失败,过短会把正常的慢响应误判为失败,
    /// 之后还要回读校验,所以给足时间(GPT 评审建议 200-300ms)
    static let commitTimeout: Float = 0.25
    /// 身份发现(按 windowID 查元素)专用:一次性操作,没有帧预算要守,必须有耐心。
    /// 实测教训——救援重放曾用 frameTimeout(80ms)读 `kAXWindowsAttribute`,
    /// 目标 App 启动阶段响应稍慢就超时,被判成"读取失败"而把窗口一直留在屏外。
    static let discoveryTimeout: Float = 0.6
    private static let stormWindow: TimeInterval = 1.2
    private static let stormThreshold = 18

    var isTrustedCached: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return trusted
    }

    /// 在目标 PID 的串行 lane 上执行 AX 操作(非主线程)。权限缓存失效时短路返回 nil。
    ///
    /// `label` 同时是指标分类(SPEC §12)。这里量的是**操作在 lane 上执行的耗时**,
    /// 不含排队时间——一个 App 卡住时,它的 lane 排队会长得很难看,而那正是 lane 分离
    /// 要隔离掉的东西,混进延迟里只会把"这个 App 答得慢"和"我们发得急"搅在一起。
    /// `abandonable`:超时之后这次操作**可不可以干脆不做**。
    ///
    /// 默认 true,对逐帧位置写是对的——那种写本来就是一次性的,丢一帧不影响结果,
    /// 而让它在调用方走远之后才落地反倒会把窗口按回旧位置。
    ///
    /// 但**权威提交与交还路径必须传 false**。它们是"终点必达"的那一类:动画的收尾提交
    /// 若被跳过,窗口留在收起位,而 `expand()` 已经把 placement 写成 `.expanded`、
    /// 日志也报了成功——状态说展开、窗口实际在屏外,而这种不一致连救援都不会被触发
    /// (2026-08-16 Codex 第四轮抓到;这正是我上一轮"被放弃就不执行"改过头的地方:
    /// 它治好了陈旧写,却顺手把必须落地的那些也一起丢了)。
    ///
    /// 传 false 不会让调用方重新挂起:超时照样立刻返回 nil,只是这次操作仍会在
    /// lane 轮到它时执行完。
    func perform<T: Sendable>(
        pid: pid_t,
        label: String,
        abandonable: Bool = true,
        timing: AXCallTiming? = nil,
        _ op: @escaping @Sendable () -> T?
    ) async -> T? {
        guard isTrustedCached else { return nil }   // 短路不是调用,不计
        let lane = lane(for: pid)
        let gate = ResumeGate()
        let enqueuedAt = DispatchTime.now().uptimeNanoseconds
        return await withCheckedContinuation { continuation in
            // 兜底:lane 排队没有上限,卡死的 App 会让下面的 block 永远排不上。
            // 超时按"这次调用没结果"处理(nil),与权限短路、AX 失败走同一条路——
            // 调用方本来就要应对 nil,不引入新的失败形状。
            let deadline = DeadlineTimer(queue: self.deadlineQueue, deadline: Self.laneDeadline) {
                guard gate.claim() else { return }
                AppLog.warning("[AX] pid=\(pid) 的 \(label) 排队超过 \(Self.laneDeadline) 未执行,按失败返回")
                continuation.resume(returning: nil)
            }
            let finish: @Sendable (T?) -> Void = { value in
                deadline.cancel()
                if gate.claim() { continuation.resume(returning: value) }
            }
            lane.queue.async {
                // releaseLane 之后，旧队列里尚未开始的 block 只能完成 continuation，
                // 不能再进入目标进程。current-lane 检查还会挡住 PID 快速复用后的旧队列。
                guard lane.beginIfActive(), self.isCurrentLane(lane, pid: pid) else {
                    finish(nil)
                    return
                }
                // **超时已经替它回答过 → 连做都不做。** 只跳过 resume 是不够的:
                // 那样这次 AX 写仍会落地,而调用方早已按"失败"继续往下走,窗口可能
                // 已经收起/交还/被救援搬回屏内,这一笔陈旧的写会把它按回旧位置。
                // 兜底本是为了防无限挂起,不该换来一类新的陈旧写(2026-08-16 Codex 复审指出)。
                //
                // 仍有一个更小的窗口:检查通过之后、op() 执行期间超时。那一段被
                // messaging timeout 封顶(最长 0.6s),而且与本次改动无关——
                // "已进入目标进程的调用拦不住"是这一层从来就有的性质,
                // 由权威提交的 latest-wins + 回读纠偏兜着。
                if abandonable, gate.isClaimed {
                    deadline.cancel()
                    return
                }
                let began = DispatchTime.now().uptimeNanoseconds
                let value = op()
                let elapsed = DispatchTime.now().uptimeNanoseconds - began
                let queued = began - enqueuedAt
                let executionMS = Double(elapsed) / 1_000_000
                let queueMS = Double(queued) / 1_000_000
                CallMetrics.shared.noteOperation(
                    label, milliseconds: executionMS, queuedFor: queueMS
                )
                timing?.record(queueMS: queueMS, executionMS: executionMS)
                // 超时已经先返回过就别再 resume——重复 resume 是直接崩溃
                finish(self.isCurrentLane(lane, pid: pid) ? value : nil)
            }
        }
    }

    /// 应用退出时释放 lane 与健康状态
    func releaseLane(for pid: pid_t) {
        let lane: AXLane?
        stateLock.lock()
        lane = lanes.removeValue(forKey: pid)
        health.removeValue(forKey: pid)
        stateLock.unlock()

        // 先从字典移除，再失效：任何新提交都会拿到新世代；旧队列即使此刻被唤醒，
        // 也会在 begin/current-lane 检查处结束，不会执行 AX。
        lane?.invalidate()
    }

    private func lane(for pid: pid_t) -> AXLane {
        stateLock.lock(); defer { stateLock.unlock() }
        if let existing = lanes[pid] { return existing }
        nextLaneGeneration &+= 1
        let lane = AXLane(pid: pid, generation: nextLaneGeneration)
        lane.queue.setSpecific(key: laneKey, value: lane)
        lanes[pid] = lane
        return lane
    }

    /// AX 调用结果登记(按 PID):驱动风暴检测与权限状态广播。所有经本执行器的调用都应上报。
    ///
    /// 顺带按 `context` 分类记失败率(SPEC §12)。分母取这里而不是 `perform` 的操作数:
    /// 一次操作可以发多个 AX 调用(`rescueRestore` 一写一读),拿操作数当分母能算出 200%。
    /// 分子分母同源,比率才是真的。**`context` 必须与 `perform` 的 `label` 逐字相同**,
    /// 否则同一条路径会裂成"只有延迟"和"只有失败"两行。
    func noteResult(_ result: AXError, pid: pid_t, context: String) {
        let answered = Self.isAnswered(result)
        CallMetrics.shared.noteResult(context, ok: answered, code: answered ? nil : result.rawValue)
        // 结果通常在 perform 的 PID lane 内登记。旧 lane 在释放后即使仍有一个已开始的
        // AX 调用返回，也不能清空新世代的健康计数或触发权限状态广播。
        guard isAuthoritativeLaneForCurrentThread(pid: pid) else { return }
        switch result {
        case .success:
            stateLock.lock()
            health[pid] = PIDHealth()
            stateLock.unlock()
        case .apiDisabled:
            updateTrust(false, source: context)
        case .cannotComplete:
            let stormReached: Bool
            stateLock.lock()
            var h = health[pid] ?? PIDHealth()
            let now = Date()
            if now.timeIntervalSince(h.latestCannotComplete) > Self.stormWindow { h.cannotCompleteCount = 0 }
            h.cannotCompleteCount += 1
            h.latestCannotComplete = now
            health[pid] = h
            stormReached = h.cannotCompleteCount >= Self.stormThreshold
            stateLock.unlock()
            if stormReached {
                updateTrust(AXIsProcessTrusted(), source: "\(context).storm.pid\(pid)")
            }
        default:
            break
        }
    }

    private func isCurrentLane(_ lane: AXLane, pid: pid_t) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard let current = lanes[pid] else { return false }
        return current === lane && current.generation == lane.generation
    }

    /// 没有 lane 上下文的调用(例如 WindowSurfaces 的同步后台探测)保持原有行为；
    /// 有 lane 上下文时必须仍属于当前世代。
    private func isAuthoritativeLaneForCurrentThread(pid: pid_t) -> Bool {
        guard let lane = DispatchQueue.getSpecific(key: laneKey) else { return true }
        return isCurrentLane(lane, pid: pid)
    }

    /// 目标 App **答上话了**吗——这是失败率的判据,不是"拿到了想要的值"。
    ///
    /// `attributeUnsupported` / `noValue` 是**正常的否定回答**,不是失败:
    /// `AXEnhancedUserInterface` 在 Safari 这类 App 上根本不存在(SPEC §5),按 `!= .success`
    /// 算的话这一行的失败率会飙到接近 100%,整列就没法看了。真正的失败是对方没答:
    /// 超时(`cannotComplete`)、权限没了(`apiDisabled`)、元素已经不在了(`invalidUIElement`)。
    private static func isAnswered(_ result: AXError) -> Bool {
        switch result {
        case .success, .attributeUnsupported, .noValue: return true
        default: return false
        }
    }

    /// 主动问一次授权状态。挂在 coordinator 的审计节拍上(2s,且仅在有受控窗口时),
    /// 不单开定时器:AX 通道全空闲时无人会撞到 apiDisabled,这是撤销的唯一检测点。
    func evaluateTrust(source: String) {
        updateTrust(AXIsProcessTrusted(), source: source)
    }

    static func configureTimeout(_ element: AXUIElement, seconds: Float = frameTimeout) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    /// 按 windowID 查元素的结果。`absent` 与 `unavailable` 必须分开:
    /// 前者是"窗口列表确实读到了,里面没有它"(可据此判定窗口已关闭),
    /// 后者是"没读成"(权限短路、目标 App 卡死超时)——此时对窗口存在与否一无所知,
    /// 救援若把它当作 absent 就会删掉记录,让一个卡住的 App 的窗口永久留在屏外(SPEC §8)。
    enum WindowLookup: Sendable {
        case found(AXElementBox)
        case absent
        case unavailable
    }

    /// 按 windowID 在目标 App 的窗口列表里查出 AX 元素。
    /// windowID 是跨 AX 元素重建仍然稳定的身份,这是两条路径共用的身份桥:
    /// AX 元素被销毁但 CGWindow 存活时的重发现(HARDENING §3),以及崩溃救援重放(SPEC §8)。
    static func findWindow(pid: pid_t, windowID: CGWindowID, label: String) async -> WindowLookup {
        let result = await shared.perform(pid: pid, label: label) { () -> WindowLookup in
            let appEl = AXUIElementCreateApplication(pid)
            configureTimeout(appEl, seconds: discoveryTimeout)
            var ref: CFTypeRef?
            let r = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &ref)
            shared.noteResult(r, pid: pid, context: label)
            guard r == .success, let windows = ref as? [AXUIElement] else { return .unavailable }
            for window in windows where PrivateAPI.windowID(for: window) == windowID {
                // 在**源头**配超时,不指望每个调用点自己记得。`AXUIElement.h` 写明:
                // 在 app 元素上设的超时只对那一个对象生效,**不传播到子元素**——
                // 这里返回的是全新的 window ref,不配就是无界等待。
                // observer 注册同样在后台 PID lane(`WindowSession+Identity`),
                // 但每个新句柄仍需独立配置 timeout,不能继承 app 元素的设置。
                configureTimeout(window)
                return .found(AXElementBox(element: window))
            }
            return .absent
        }
        return result ?? .unavailable   // perform 返回 nil = 权限短路
    }

    private func updateTrust(_ newValue: Bool, source: String) {
        let changed: Bool
        let generation: UInt64
        stateLock.lock()
        changed = trusted != newValue
        trusted = newValue
        if changed { trustGeneration &+= 1 }
        generation = trustGeneration
        if newValue { health.removeAll() }
        stateLock.unlock()
        guard changed else { return }
        let name = newValue ? Self.permissionRestored : Self.permissionLost
        DispatchQueue.main.async {
            self.stateLock.lock()
            let isCurrent = self.trustGeneration == generation && self.trusted == newValue
            self.stateLock.unlock()
            guard isCurrent else { return }
            NotificationCenter.default.post(name: name, object: nil, userInfo: ["source": source])
        }
    }
}
