import Foundation

enum WindowAnimationPath: Equatable {
    case targetAppCommit
    case ledgeFrameLoop

    /// 日志里"谁在动这个窗口"的说法。判定链的证据行与只读探针共用这一处措辞,
    /// 免得同一件事在两个地方各写一种
    var ownerLabel: String {
        switch self {
        case .targetAppCommit: return "目标 App 补间"
        case .ledgeFrameLoop: return "Ledge 逐帧"
        }
    }
}

struct WindowAnimationPlan: Equatable {
    let path: WindowAnimationPath
    let enhancedUI: Bool?
    let usesProxy: Bool
    let slideAnimationEnabled: Bool
}

enum WindowAnimationPathPolicy {
    /// Fixed ownership: while slide animation is enabled, Ledge is the
    /// only component that authors the trajectory. `AXEnhancedUserInterface`
    /// remains diagnostic evidence only; it must never switch the animation
    /// implementation between gestures or halfway through one gesture.
    static func path(
        observed _: WindowAnimationPath? = nil,
        enhancedUI _: Bool?,
        slideAnimationEnabled: Bool
    ) -> WindowAnimationPath {
        slideAnimationEnabled ? .ledgeFrameLoop : .targetAppCommit
    }

    static func resolve(
        backend: WindowAnimationBackend,
        slideAnimationEnabled: Bool,
        enhancedUI: Bool?,
        observed: WindowAnimationPath? = nil
    ) -> WindowAnimationPlan {
        WindowAnimationPlan(
            path: path(
                observed: observed,
                enhancedUI: enhancedUI,
                slideAnimationEnabled: slideAnimationEnabled
            ),
            enhancedUI: enhancedUI,
            usesProxy: WindowProxyEligibilityPolicy.shouldUseProxy(
                backend: backend,
                slideAnimationEnabled: slideAnimationEnabled
            ),
            slideAnimationEnabled: slideAnimationEnabled
        )
    }
}
