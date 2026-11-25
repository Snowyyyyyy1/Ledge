import ApplicationServices
import CoreGraphics

// 本项目唯一的私有符号文件(PLAN §3)。dlsym 动态解析 + 能力探测:
// 符号缺失时 isAlphaControlAvailable = false。**它不再是任何路径的门禁**——隐藏靠几何,
// alpha 只是去掉留在屏内那 1pt 的余味(SPEC §3);「关于」页据此展示实测能力。
// 私有 API 的存在意味着不可上架 Mac App Store;站外分发需自担系统升级失效风险。
enum PrivateAPI {
    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSSetWindowAlphaFn = @convention(c) (Int32, Int32, Float) -> Int32
    private typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    /// WindowServer 侧直接移动窗口:滑动动画的**呈现层备选**(SPEC §5)。
    /// 生产路径走 AX position + 16ms 跨进程写锁,已够平滑;本符号目前只服务 Spike4。
    /// SkyLight 现代命名是 `SLS*`,`CGS*` 作为旧名兜底。
    private typealias MoveWindowFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGPoint>) -> CGError

    /// 回读 alpha:验证写入是否**真的生效**,而不是只看返回码(SPEC §3 要求"未完整生效即回滚",
    /// 而 CGSSetWindowAlpha 对别的进程的窗口会返回成功却什么也不做)
    private typealias CGSGetWindowAlphaFn = @convention(c) (Int32, Int32, UnsafeMutablePointer<Float>) -> Int32

    private static let cgsMainConnectionID: CGSMainConnectionIDFn? = resolve("CGSMainConnectionID")
    private static let cgsSetWindowAlpha: CGSSetWindowAlphaFn? = resolve("CGSSetWindowAlpha")
    private static let cgsGetWindowAlpha: CGSGetWindowAlphaFn? = resolveFirst(["CGSGetWindowAlpha", "SLSGetWindowAlpha"])
    private static let axGetWindow: AXGetWindowFn? = resolve("_AXUIElementGetWindow")
    private static let moveWindowFn: MoveWindowFn? = resolveFirst(["SLSMoveWindow", "CGSMoveWindow"])

    private static func resolve<T>(_ symbol: String) -> T? {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), symbol) else {
            AppLog.warning("⚠️ [PrivateAPI] 符号缺失: \(symbol),相关能力禁用")
            return nil
        }
        return unsafeBitCast(sym, to: T.self)
    }

    /// 按优先级尝试多个符号名(SkyLight 改名后新旧并存)
    private static func resolveFirst<T>(_ symbols: [String]) -> T? {
        for symbol in symbols {
            if let sym = dlsym(dlopen(nil, RTLD_LAZY), symbol) {
                AppLog.info("✅ [PrivateAPI] 符号已解析: \(symbol)")
                return unsafeBitCast(sym, to: T.self)
            }
        }
        AppLog.warning("⚠️ [PrivateAPI] 符号缺失: \(symbols.joined(separator: " / ")),相关能力禁用")
        return nil
    }

    /// 符号是否解析得到。**注意这不等于"能用"**——实测 macOS 27 上,
    /// 对别的进程的窗口调用 CGS/SLS 写操作会返回成功却什么也不做(见 isAlphaEffective)。
    /// 收纳不依赖它:隐藏的真正手段是把窗口移出物理屏(SPEC §3)。
    static var isAlphaControlAvailable: Bool {
        cgsMainConnectionID != nil && cgsSetWindowAlpha != nil
    }

    /// 设置窗口渲染层 alpha。返回是否成功;失败时调用方不得把窗口当作已安全隐藏(SPEC §3)。
    ///
    /// 指标里这一行的**失败率几乎恒为 0,而那说明不了任何事**:跨进程写 alpha 返回成功
    /// 却什么也不做(见 `setWindowAlphaVerified`)。要看它到底有没有用,看「关于」页的
    /// 「窗口隐身」——那一项报的是回读实测。这里记的是"发出去了几次、花了多久"。
    @discardableResult
    static func setWindowAlpha(windowID: CGWindowID, alpha: Float) -> Bool {
        guard let connFn = cgsMainConnectionID, let setFn = cgsSetWindowAlpha else { return false }
        let began = DispatchTime.now().uptimeNanoseconds
        let result = setFn(connFn(), Int32(windowID), alpha)
        let elapsed = DispatchTime.now().uptimeNanoseconds - began
        CallMetrics.shared.noteOperation("cgsAlpha", milliseconds: Double(elapsed) / 1_000_000)
        CallMetrics.shared.noteResult("cgsAlpha", ok: result == 0)
        if result != 0 {
            AppLog.warning("⚠️ [PrivateAPI] CGSSetWindowAlpha 失败: window=\(windowID) alpha=\(alpha) err=\(result)")
        }
        return result == 0
    }

    /// 回读窗口 alpha。返回 nil = 读不到(符号缺失或调用失败)。
    /// 存在的意义是**返回码不可信**:对别的进程的窗口,设置调用会返回成功却什么也没做。
    static func windowAlpha(windowID: CGWindowID) -> Float? {
        guard let connFn = cgsMainConnectionID, let getFn = cgsGetWindowAlpha else { return nil }
        var value: Float = -1
        guard getFn(connFn(), Int32(windowID), &value) == 0, value >= 0 else { return nil }
        return value
    }

    /// alpha 通道是否真的能改动别的进程的窗口。**不单独探测**——
    /// 那要去改一个无辜窗口的 alpha,用户可能看到闪烁;而我们本来就在写 alpha,
    /// 顺手回读一次即可。`nil` = 还没写过、结论未知。
    /// 写入发生在 AX lane(非主线程),故加锁。
    private static let alphaStateLock = NSLock()
    private nonisolated(unsafe) static var _isAlphaEffective: Bool?

    static var isAlphaEffective: Bool? {
        alphaStateLock.lock(); defer { alphaStateLock.unlock() }
        return _isAlphaEffective
    }

    /// 写 alpha 并回读确认。返回"是否确认生效"。
    ///
    /// 单看返回码是不够的:实测 macOS 27 上,对**别的进程**的窗口调用
    /// `CGSSetWindowAlpha` 会返回成功、回读不变、像素也不变——完全是空操作。
    /// 收纳因此不能把 alpha 当作隐藏的依据(几何位移才是),但要知道它有没有生效。
    @discardableResult
    static func setWindowAlphaVerified(windowID: CGWindowID, alpha: Float) -> Bool {
        guard setWindowAlpha(windowID: windowID, alpha: alpha) else { return false }
        guard let observed = windowAlpha(windowID: windowID) else { return false }
        let effective = abs(observed - alpha) < 0.01
        alphaStateLock.lock()
        let changed = _isAlphaEffective != effective
        _isAlphaEffective = effective
        alphaStateLock.unlock()
        if changed {
            AppLog.info("🔬 [PrivateAPI] alpha 跨进程写入\(effective ? "确认生效" : "无效(返回成功但回读未变)")"
                + ":window=\(windowID) 写 \(alpha) 回读 \(observed)")
        }
        return effective
    }

    /// WindowServer 侧移动能力是否可用(决定滑动动画能否启用;缺失则降级为瞬移)
    static var isSurfaceMoveAvailable: Bool {
        cgsMainConnectionID != nil && moveWindowFn != nil
    }

    /// 直接让 WindowServer 移动窗口表面(不经过目标 App,因此不会被 setFrameOrigin 合并)。
    /// 坐标语义与 CGWindow bounds 一致:全局、左上原点、逻辑点(非 backing pixel)。
    /// 这只改 WindowServer 侧几何,目标 App 的 NSWindow.frame 不会同步,
    /// 所以动画结束必须用 AX 提交一次权威位置(SPEC §5)。
    @discardableResult
    static func moveWindowSurface(windowID: CGWindowID, to origin: CGPoint) -> Bool {
        guard let connFn = cgsMainConnectionID, let moveFn = moveWindowFn else { return false }
        var point = origin
        let result = moveFn(connFn(), UInt32(windowID), &point)
        if result != .success {
            AppLog.warning("⚠️ [PrivateAPI] MoveWindow 失败: window=\(windowID) err=\(result.rawValue)")
        }
        return result == .success
    }

    /// AX 元素 → CGWindowID(救援记录与 alpha 控制的身份桥)
    static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axGetWindow else { return nil }
        var windowID: CGWindowID = 0
        guard fn(element, &windowID) == .success, windowID != 0 else { return nil }
        return windowID
    }
}
