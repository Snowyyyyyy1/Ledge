import ApplicationServices

/// 一次目标 App `AXEnhancedUserInterface` 判定的原始证据。
///
/// **为什么要有类型,而不是继续返回 `Bool?`。** 判定只有三态(true / false / 未知),
/// 而"为什么是那一态"一直不可见:`.attributeUnsupported`、`.noValue` 与"App 明确回答
/// false"在判定里都折成 `false` —— 前者说明这个 App 根本没有这个属性,后者说明它此刻
/// 把动画留给了自己,处置方向可能相反。2026-09-10 19:30:59 的一次展开只落了 3 帧
/// (逐帧路径 ⟸ 判定 false),当时读到的原始码与耗时无从查起,排查只能停在"走了逐帧"。
///
/// 判定本身仍与引入本类型之前逐字一致:`judgement` 就是原来那个 `Bool?`。
struct EnhancedUIReading: Sendable {
    /// AX 原样返回码。`nil` = 这次读取没有结果(超时 / 权限短路 / 车道失效),
    /// 它与"读到了、但属性不支持"是两回事,不能混。
    let code: AXError?
    /// `.success` 时的值;返回的不是布尔(nil)时同样进不了判定
    let value: Bool?
    /// 这次 AX 调用本身花掉的墙钟时间;读取没有结果时是等到超时的那段时间
    let milliseconds: Double

    /// true = 目标 App 自己补间,false = 它没有增强动画,nil = 不知道。
    /// 只有 `false` 会把动画所有权交给 Ledge 的逐帧路径。
    var judgement: Bool? {
        guard let code else { return nil }
        switch code {
        case .success: return value
        case .attributeUnsupported, .noValue: return false
        default: return nil
        }
    }

    /// 日志里的一行证据。**只报事实,不给结论** —— 结论是 `judgement`,由调用方说。
    var evidence: String {
        let spent = String(format: "%.1fms", milliseconds)
        guard let code else { return "无结果(超时/权限/车道失效) 耗时=\(spent)" }
        let shown: String
        if let value {
            shown = String(value)
        } else if code == .success {
            shown = "非布尔"
        } else {
            shown = "无值"
        }
        return "raw=\(code.rawValue)(\(Self.name(of: code))) 值=\(shown) 耗时=\(spent)"
    }

    private static func name(of code: AXError) -> String {
        switch code {
        case .success: return "success"
        case .failure: return "failure"
        case .illegalArgument: return "illegalArgument"
        case .invalidUIElement: return "invalidUIElement"
        case .cannotComplete: return "cannotComplete"
        case .attributeUnsupported: return "attributeUnsupported"
        case .actionUnsupported: return "actionUnsupported"
        case .notificationUnsupported: return "notificationUnsupported"
        case .notImplemented: return "notImplemented"
        case .apiDisabled: return "apiDisabled"
        case .noValue: return "noValue"
        default: return "其他"
        }
    }
}
