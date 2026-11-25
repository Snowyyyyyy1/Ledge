#if DEBUG
import AppKit
import ApplicationServices

/// 诊断探针(仅 DEBUG,仅显式请求时运行):量「把目标 App 的 `AXEnhancedUserInterface`
/// 关掉」到底改变了什么。
///
/// 它要回答的是一个**决策阻塞问题**,不是好奇心:`SPEC.md` 记录 Ledge 选择只读该属性,
/// 理由是 Rectangle 那类窗口管理器「一次用户操作翻一次,我们每次悬停都滑动」。
/// 如果改成**按窗口收编翻一次**(整个受管生命周期保持关闭),这条理由就不成立了——
/// 但前提是关掉它真的能把 26–60ms 的慢写变成个位数、并且写多少落多少。
/// 那不是能靠读代码回答的,只能测。
///
/// 跑法(不会取实例锁、不接管窗口、不建菜单栏项,测完立刻退出):
///
///     LEDGE_EUI_PROBE=one.ayugram.AyuGramDesktop \
///       ./build/Build/Products/Debug/Ledge.app/Contents/MacOS/Ledge
///
/// 安全边界:位移只有 ±80pt 且原位复原;EUI 原值在 `defer` 里恢复,任何提前退出都会执行。
///
/// 另一个模式是 `LEDGE_EUI_TRACE=<bundleID>[:秒数[:间隔ms]]`:**只读**跟踪属性读数,
/// 不翻任何东西、不动任何窗口,用于看"刚启动的 App 报哪一态"(见 `traceAttribute`)。
enum EUIProbe {
    private static let samples = 10
    /// 位移取接近真实收纳距离的量级。80pt 太短:目标 App 的补间只跑几帧就结束,
    /// 量不出"它到底在不在补间"。真实一次收纳是几百 px(SPEC 反复测的是 870px)。
    private static let travel: CGFloat = 400
    /// 轨迹采样间隔与窗口。**两点采样是量不出补间的**——写返回那一刻窗口还没动,
    /// 不是因为目标 App 在补间,而是 CGWindowList 本来就滞后一帧(2026-09-07 实测:
    /// EUI 开关两侧的"立即偏移"都是满位移,该指标无分辨力)。
    /// 能分辨的是轨迹形状:瞬移只有一两个不同位置,补间会铺开二十来个。
    private static let traceInterval: useconds_t = 8_000
    private static let traceWindow: TimeInterval = 0.4

    private struct Sample {
        let writeMS: Double
        /// 首次进入目标容差用了多久;整段窗口都没到就是 nil
        let timeToTargetMS: Double?
        /// 轨迹上出现过多少个不同位置。**这是真正的判据**:
        /// 1~2 = 写多少落多少(瞬移);十几二十 = 目标 App 自己在补间
        let distinctPositions: Int
        /// 轨迹上最大的一次单步位移
        let maxStepPX: CGFloat
        /// 采样窗口结束时距目标多远
        let finalOffset: CGFloat
    }

    /// 授权检查**带提示**。
    ///
    /// 每次重新编译都要重授一次:TCC 对本地开发签名的应用按二进制认人,换了 cdhash 就
    /// 当作另一个应用(仓库对 LedgePreview 记过同一个坑)。静默失败时人只会看到
    /// "没有权限"四个字,不知道该点哪儿 —— `kAXTrustedCheckOptionPrompt` 会把系统那个
    /// "打开系统设置"的对话框弹出来,这是唯一能自己走完的路径。
    ///
    /// 条目已经在列表里却仍被拒,是上一次编译留下的残留;那种情况系统不会再弹框,
    /// 只能先 tccutil reset。日志把这条路也写出来,不让人卡在"看起来已经授权了"。
    private static func ensureTrusted() -> Bool {
        if AXIsProcessTrusted() { return true }
        // 字面值而不是 `kAXTrustedCheckOptionPrompt`:该全局量在 Swift 6 下非并发安全。
        // 与 `AppDelegate.beginAccessibilityWait` 同一写法。
        let prompted = AXIsProcessTrustedWithOptions(
            ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        )
        if prompted { return true }
        AppLog.warning("[EUIProbe] 没有辅助功能权限。刚才应该弹出了系统对话框 —— 在 系统设置 → 隐私与安全性 → 辅助功能 里把这份 Debug 构建打开。")
        AppLog.warning("[EUIProbe] 列表里已经有一条却仍被拒 = 上次编译的残留,先跑: tccutil reset Accessibility com.snowyy.ledge.debug")
        AppLog.warning("[EUIProbe] 路径: \(Bundle.main.bundlePath)")
        return false
    }

    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        if let spec = env["LEDGE_EUI_TRACE"], !spec.isEmpty {
            traceAttribute(spec)
            AppLog.flush()
            exit(0)
        }
        guard let request = env["LEDGE_EUI_PROBE"], !request.isEmpty else { return }
        // `list` 是只读模式:只枚举,不写任何东西。先用它挑一个**不在 Ledge 白名单里**的
        // 目标 —— 正在运行的 Ledge 会把受管窗口的位移当成漂移去纠正,那会污染测量,
        // 也可能让它判定"外部意图"而交还管理权。
        if request == "list" {
            list()
        } else {
            run(bundleID: request)
        }
        AppLog.flush()
        exit(0)
    }

    private static func list() {
        guard ensureTrusted() else { return }
        // 读**正式版**的白名单,不是这份 Debug 构建的:Debug 用独立 bundle id,
        // 它的 UserDefaults 是空的,拿它标注等于什么都没标(project.yml 里那条注释)。
        let managed = Set(
            UserDefaults(suiteName: "com.snowyy.ledge")?
                .stringArray(forKey: "LedgeAllowedBundleIDs") ?? []
        )
        AppLog.info("[EUIProbe] 正在运行的 GUI App(EUI=true 且不在受管列表里的适合做实验目标):")
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular {
            guard let bundleID = app.bundleIdentifier else { continue }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.5)
            let eui = describe(readEUI(element))
            let mark = managed.contains(bundleID) ? " [Ledge 受管]" : ""
            AppLog.info("[EUIProbe]   EUI=\(eui.padding(toLength: 12, withPad: " ", startingAt: 0)) \(bundleID)\(mark)")
        }
    }

    /// `LEDGE_EUI_TRACE=<bundleID>[:秒数[:间隔ms]]` —— **只读**跟踪一个 App 的属性读数,
    /// 默认 30s / 250ms。
    ///
    /// 它要回答的是判定链里唯一看不见的一环:**"非增强"是这个 App 明确回答的,还是
    /// 这个属性此刻根本读不到**。两者在判定里都折成 `false`(动画所有权落到 Ledge 的
    /// 逐帧路径),但处置方向相反,而原始返回码以前不记录。2026-09-10 19:30:57 与
    /// 19:30:59,刚重启的 Codex 连续两次被判成非增强(展开只落 3 帧),17 秒后同一个
    /// 窗口又判成增强 —— 当时读到了什么无从查起,只能靠猜。
    ///
    /// 超时预算与生产一致(`AXExecutor.frameTimeout`,80ms):超预算在判定里就是
    /// "没读到"(保守走单次提交),所以这一列就是判定链当时会看到的东西。
    /// 目标没出现时只等待、不读,因此可以先起跟踪再启动那个 App,从它的第一秒看起。
    /// **不写任何东西**:不翻属性、不动窗口、不取实例锁,正式版 Ledge 可以同时运行。
    private static func traceAttribute(_ spec: String) {
        let parts = spec.split(separator: ":", omittingEmptySubsequences: false)
        let bundleID = String(parts[0])
        let window = parts.count > 1 ? (Double(parts[1]) ?? 30) : 30
        let intervalMS = parts.count > 2 ? (Int(parts[2]) ?? 250) : 250
        guard !bundleID.isEmpty, window > 0, intervalMS > 0 else {
            AppLog.warning("[EUIProbe] 用法:LEDGE_EUI_TRACE=<bundleID>[:秒数[:间隔ms]]")
            return
        }
        guard ensureTrusted() else { return }
        AppLog.info("[EUIProbe] ==== 跟踪 \(bundleID) \(Int(window))s / \(intervalMS)ms ====")
        let began = Date()
        var pid: pid_t?
        var index = 0
        while Date().timeIntervalSince(began) < window {
            // 目标进程换了(退出 / 重启 / PID 复用)→ 重新按 bundle id 找。探针的用途
            // 正是"盯着一次重启的前后",所以不因退出而结束——2026-09-10 第一次跑就
            // 因为目标比它先退出,错过了重启后的全部读数。
            if let current = pid,
               NSRunningApplication(processIdentifier: current)?.bundleIdentifier != bundleID {
                AppLog.info("[EUIProbe] \(bundleID) t=+\(elapsedMS(since: began)) 目标进程消失,等它回来")
                pid = nil
            }
            if pid == nil {
                pid = NSWorkspace.shared.runningApplications
                    .first { $0.bundleIdentifier == bundleID && !$0.isTerminated }?
                    .processIdentifier
                if let pid {
                    AppLog.info("[EUIProbe] \(bundleID) t=+\(elapsedMS(since: began)) 目标出现 pid=\(pid)")
                }
            }
            if let pid {
                let element = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(element, AXExecutor.frameTimeout)
                var raw: CFTypeRef?
                let started = CFAbsoluteTimeGetCurrent()
                let code = AXUIElementCopyAttributeValue(
                    element, "AXEnhancedUserInterface" as CFString, &raw
                )
                let spent = (CFAbsoluteTimeGetCurrent() - started) * 1000
                let reading = EnhancedUIReading(code: code, value: raw as? Bool, milliseconds: spent)
                // 路径列按"动画已开启"折算:探针读的是**判定的输入**,不是当前设置
                let path = WindowAnimationPathPolicy.path(
                    enhancedUI: reading.judgement, slideAnimationEnabled: true
                )
                index += 1
                AppLog.info(
                    "[EUIProbe] \(bundleID) pid=\(pid) t=+\(elapsedMS(since: began)) #\(index) "
                        + "\(reading.evidence) → \(path.ownerLabel)"
                )
            }
            usleep(useconds_t(intervalMS * 1000))
            // 泵一下 runloop:NSWorkspace 的进程表靠通知更新,而这个入口在 NSApplication
            // 之前,不泵就永远看不到"跟踪开始之后才启动"的那个 App(2026-09-10 实测:
            // 目标已启动几分钟的能立刻找到,跟踪期间启动的一个都看不到)。
            RunLoop.current.run(until: Date())
        }
        AppLog.info("[EUIProbe] ==== 结束 ====")
    }

    private static func elapsedMS(since began: Date) -> String {
        String(format: "%.0fms", Date().timeIntervalSince(began) * 1000)
    }

    private static func run(bundleID: String) {
        AppLog.info("[EUIProbe] ==== 开始 target=\(bundleID) ====")
        guard ensureTrusted() else { return }
        guard let app = NSWorkspace.shared.runningApplications
            .first(where: { $0.bundleIdentifier == bundleID }) else {
            AppLog.warning("[EUIProbe] 没有找到正在运行的 \(bundleID)")
            return
        }
        warnIfManagedByRunningLedge(bundleID)
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1.0)

        guard let window = focusedWindow(of: appElement) else {
            AppLog.warning("[EUIProbe] \(bundleID) 没有可用的 AX 窗口")
            return
        }
        AXUIElementSetMessagingTimeout(window, 1.0)
        guard let windowID = PrivateAPI.windowID(for: window) else {
            AppLog.warning("[EUIProbe] 解析不出 windowID,无法零 IPC 观测")
            return
        }
        guard let origin = readPosition(window) else {
            AppLog.warning("[EUIProbe] 读不到窗口位置")
            return
        }

        let originalEUI = readEUI(appElement)
        AppLog.info("[EUIProbe] pid=\(pid) windowID=\(windowID) 起始位置 x=\(Int(origin.x)) y=\(Int(origin.y)) EUI=\(describe(originalEUI))")

        // 无论从哪条路径退出,都把 EUI 和窗口位置还原
        defer {
            if let originalEUI {
                let err = writeEUI(appElement, originalEUI)
                AppLog.info("[EUIProbe] 恢复 EUI=\(originalEUI) AX 返回 \(Int(err.rawValue)) 回读=\(describe(readEUI(appElement)))")
            }
            _ = writePosition(window, origin)
            AppLog.info("[EUIProbe] ==== 结束,窗口已复位 ====")
        }

        // 位移方向选有地方去的那一侧,别把窗口推出屏幕
        let far = farPosition(from: origin, windowID: windowID)
        AppLog.info("[EUIProbe] 位移 \(Int(origin.x)) ↔ \(Int(far))(\(Int(abs(far - origin.x)))px)")

        let before = measure(window: window, windowID: windowID, far: far, origin: origin, label: "关之前")
        report(before, label: "EUI=\(describe(originalEUI))(现状)")

        let flipBegan = CFAbsoluteTimeGetCurrent()
        let flipError = writeEUI(appElement, false)
        let flipMS = (CFAbsoluteTimeGetCurrent() - flipBegan) * 1000
        let afterFlip = readEUI(appElement)
        AppLog.info(String(
            format: "[EUIProbe] 写 EUI=false: AX 返回 %d 耗时%.1fms 回读=%@",
            Int(flipError.rawValue), flipMS, describe(afterFlip)
        ))
        // **判据来自回读,不是返回码。** 实测(2026-09-07,Ghostty/Delta)该属性的 setter
        // 会返回 -25208 kAXErrorNotImplemented,而状态确实翻了。这和 `verifyLanded` 注释里
        // 那条律是同一件事的两面:setter 的返回值既不能证明成功,也不能证明失败,只有回读算数。
        guard afterFlip == false else {
            AppLog.warning("[EUIProbe] 回读显示 EUI 没有变成 false(现在是 \(describe(afterFlip)))。结论:这条路对它不可用")
            return
        }

        let after = measure(window: window, windowID: windowID, far: far, origin: origin, label: "关之后")
        report(after, label: "EUI=false")

        let stuck = readEUI(appElement)
        AppLog.info("[EUIProbe] 一轮写入之后再回读 EUI=\(describe(stuck))\(stuck == false ? "(没有被改回)" : "(被 App 自己改回了)")")
        summarize(before: before, after: after)
    }

    /// 目标位置:优先往左推,左边没地方就往右。位移量按屏幕可用宽度夹一下,
    /// 免得把窗口整个推出屏外 —— 那会触发一堆与本实验无关的系统行为。
    private static func farPosition(from origin: CGPoint, windowID: CGWindowID) -> CGFloat {
        let width = WindowSurfaces.bounds(of: windowID)?.width ?? 600
        let display = CGDisplayBounds(CGMainDisplayID())
        let leftRoom = origin.x - display.minX
        let rightRoom = display.maxX - (origin.x + width)
        if leftRoom >= travel { return origin.x - travel }
        if rightRoom >= travel { return origin.x + travel }
        // 两侧都不够:取宽的一侧,至少留 60px 才有测量价值
        let room = max(leftRoom, rightRoom)
        guard room >= 60 else { return origin.x }
        return leftRoom >= rightRoom ? origin.x - room : origin.x + room
    }

    private static func warnIfManagedByRunningLedge(_ bundleID: String) {
        let managed = Set(
            UserDefaults(suiteName: "com.snowyy.ledge")?
                .stringArray(forKey: "LedgeAllowedBundleIDs") ?? []
        )
        guard managed.contains(bundleID) else { return }
        let ledgeRunning = NSWorkspace.shared.runningApplications
            .contains { $0.bundleIdentifier == "com.snowyy.ledge" }
        guard ledgeRunning else { return }
        AppLog.warning("[EUIProbe] \(bundleID) 在正式版 Ledge 的受管列表里,而 Ledge 正在运行 —— 它的审计会把探针的位移当成漂移去纠正,测量会被污染。请先退出 Ledge 再跑。")
    }

    // MARK: - 采样

    private static func measure(
        window: AXUIElement, windowID: CGWindowID, far: CGFloat, origin: CGPoint, label: String
    ) -> [Sample] {
        var out: [Sample] = []
        for i in 0..<samples {
            let wanted = CGPoint(x: i % 2 == 0 ? far : origin.x, y: origin.y)
            let began = CFAbsoluteTimeGetCurrent()
            let ok = writePosition(window, wanted)
            let writeMS = (CFAbsoluteTimeGetCurrent() - began) * 1000
            guard ok else {
                AppLog.warning("[EUIProbe] \(label) 第 \(i + 1) 次位置写失败")
                continue
            }
            out.append(trace(windowID: windowID, target: wanted, writeMS: writeMS, since: began))
        }
        return out
    }

    /// 写完之后跟着采一段轨迹。判据是**形状**,不是终点:
    /// 谁在做动画,看的是这 400ms 里窗口经过了几个不同的位置。
    private static func trace(
        windowID: CGWindowID, target: CGPoint, writeMS: Double, since: CFAbsoluteTime
    ) -> Sample {
        var positions: [CGFloat] = []
        var timeToTarget: Double?
        while CFAbsoluteTimeGetCurrent() - since < traceWindow {
            guard let x = WindowSurfaces.bounds(of: windowID)?.origin.x else { break }
            if positions.last.map({ abs($0 - x) > 0.5 }) ?? true { positions.append(x) }
            if timeToTarget == nil, abs(x - target.x) <= SnapGeometry.landedTolerance {
                timeToTarget = (CFAbsoluteTimeGetCurrent() - since) * 1000
            }
            usleep(traceInterval)
        }
        var maxStep: CGFloat = 0
        for i in 1..<max(positions.count, 1) where i < positions.count {
            maxStep = max(maxStep, abs(positions[i] - positions[i - 1]))
        }
        return Sample(
            writeMS: writeMS,
            timeToTargetMS: timeToTarget,
            distinctPositions: positions.count,
            maxStepPX: maxStep,
            finalOffset: abs((positions.last ?? target.x) - target.x)
        )
    }

    // MARK: - 报告

    private static func report(_ samples: [Sample], label: String) {
        guard !samples.isEmpty else {
            AppLog.warning("[EUIProbe] \(label): 没有有效样本")
            return
        }
        let arrived = samples.compactMap(\.timeToTargetMS).sorted()
        AppLog.info(String(
            format: "[EUIProbe] %@ n=%d | 写耗时 中位%.1fms 最大%.1fms | 轨迹位置数 中位%.0f 最大%.0f | 最大单步 中位%.0fpx | 到目标 %@ | 400ms 后仍差 中位%.0fpx",
            label, samples.count,
            median(samples.map(\.writeMS).sorted()), samples.map(\.writeMS).max() ?? 0,
            median(samples.map { Double($0.distinctPositions) }.sorted()),
            Double(samples.map(\.distinctPositions).max() ?? 0),
            median(samples.map(\.maxStepPX).sorted()),
            arrived.count == samples.count
                ? String(format: "中位%.0fms", median(arrived))
                : "\(arrived.count)/\(samples.count) 次到得了",
            median(samples.map(\.finalOffset).sorted())
        ))
    }

    private static func summarize(before: [Sample], after: [Sample]) {
        guard !before.isEmpty, !after.isEmpty else { return }
        let w0 = median(before.map(\.writeMS).sorted())
        let w1 = median(after.map(\.writeMS).sorted())
        let p0 = median(before.map { Double($0.distinctPositions) }.sorted())
        let p1 = median(after.map { Double($0.distinctPositions) }.sorted())
        // 方案成立的判据是**动画所有权转移**:关掉之后目标 App 不再补间(轨迹塌成一两个
        // 位置),写入也没有变慢到吃掉一帧预算。写入快慢是次要的——真正要买的是
        // "Ledge 说窗口在哪它就在哪",那才让 Ledge 有资格自己画曲线。
        let ownershipMoved = p1 <= 2 && p0 >= 5
        AppLog.info(String(
            format: "[EUIProbe] 结论: 写耗时 %.1fms → %.1fms;轨迹位置数 %.0f → %.0f。%@",
            w0, w1, p0, p1,
            ownershipMoved
                ? (w1 <= 8
                    ? "关掉 EUI 后目标 App 不再补间,写入仍在一帧预算内 —— 方案成立"
                    : "补间确实没了,但写入慢到吃掉一帧预算,需要再看逐帧路径是否还划算")
                : (p0 < 5
                    ? "这个 App 本来就没有明显补间(轨迹只有 \(Int(p0)) 个位置),它证明不了假说 —— 换一个写入慢的目标"
                    : "关掉之后目标 App 仍在补间,方案对它不成立")
        ))
    }

    private static func median(_ sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        return sorted[sorted.count / 2]
    }

    private static func median(_ sorted: [CGFloat]) -> Double {
        median(sorted.map(Double.init))
    }

    // MARK: - AX 原语(探针自己直调,不进 AXExecutor 的 lane —— 量的就是裸写耗时)

    private static func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &ref) == .success,
           let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
            return (ref as! AXUIElement)
        }
        var list: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &list) == .success,
              let windows = list as? [AXUIElement] else { return nil }
        return windows.first
    }

    private static func readEUI(_ appElement: AXUIElement) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement, "AXEnhancedUserInterface" as CFString, &raw
        ) == .success else { return nil }
        return raw as? Bool
    }

    /// 返回 AX 错误码本身,不折成 Bool —— 调用方必须靠回读定性(见翻转处的注释)
    private static func writeEUI(_ appElement: AXUIElement, _ value: Bool) -> AXError {
        AXUIElementSetAttributeValue(
            appElement, "AXEnhancedUserInterface" as CFString, value as CFBoolean
        )
    }

    private static func readPosition(_ window: AXUIElement) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(unsafeBitCast(ref, to: AXValue.self), .cgPoint, &point) else { return nil }
        return point
    }

    private static func writePosition(_ window: AXUIElement, _ point: CGPoint) -> Bool {
        var p = point
        guard let value = AXValueCreate(.cgPoint, &p) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    private static func describe(_ value: Bool?) -> String {
        value.map(String.init) ?? "未知/不支持"
    }
}
#endif
