import Foundation

/// Bounds how long a proxy animation may keep presenting a stale capture.
///
/// A ScreenCaptureKit stream can stop producing frames without immediately
/// calling its delegate. The proxy must fail closed in that case instead of
/// moving a frozen image until the handoff completes.
enum WindowProxyFrameHealth {
    static let defaultStallTimeout: TimeInterval = 0.24

    static func isStalled(
        lastFrameAt: TimeInterval?,
        now: TimeInterval,
        timeout: TimeInterval = defaultStallTimeout
    ) -> Bool {
        guard let lastFrameAt, timeout > 0 else { return false }
        return now - lastFrameAt >= timeout
    }
}

/// Diagnostic content selection only. Motion and capture-health policy stay
/// identical in both arms, so a frozen-image comparison changes one variable.
enum WindowProxyContentMode: String {
    case live
    case frozen

    init(environment: [String: String], diagnosticsEnabled: Bool) {
        self = diagnosticsEnabled && environment["LEDGE_PROXY_CONTENT_MODE"] == "frozen"
            ? .frozen : .live
    }

    func shouldUpdate(hasDisplayableFrame: Bool) -> Bool {
        self == .live || !hasDisplayableFrame
    }
}
