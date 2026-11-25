import Foundation

/// The implementation used for the visible expand/collapse motion.
///
/// `classicAX` is the existing accessibility-driven path. The overlay path is
/// opt-in because it needs Screen Recording permission and has a higher setup
/// cost, but it keeps the real window's AX lifecycle unchanged.
enum WindowAnimationBackend: String, CaseIterable, Codable, Identifiable, Equatable {
    case classicAX
    case screenCaptureOverlay

    static let `default`: Self = .classicAX

    var id: String { rawValue }
}
