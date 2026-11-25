@preconcurrency import ScreenCaptureKit

/// ScreenCaptureKit emits both image frames and status-only heartbeats. An
/// `idle` sample means the display did not change; it is not a stream failure.
enum ScreenCaptureFramePolicy {
    enum Kind: Equatable {
        case displayable
        case heartbeat
    }

    static func kind(status: NSNumber?) -> Kind? {
        guard let status else { return nil }
        switch status.intValue {
        case SCFrameStatus.started.rawValue, SCFrameStatus.complete.rawValue:
            return .displayable
        case SCFrameStatus.idle.rawValue:
            return .heartbeat
        default:
            return nil
        }
    }

    static func accepts(status: NSNumber?) -> Bool {
        kind(status: status) != nil
    }
}
