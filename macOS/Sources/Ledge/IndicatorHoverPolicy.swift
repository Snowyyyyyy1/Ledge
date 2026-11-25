import Foundation

/// Decides whether a completed indicator hover may start a real-window reveal.
/// The asynchronous task performs the action; this policy keeps its guards testable.
struct IndicatorHoverPolicy {
    enum Decision: Equatable {
        case expand
        case ignore
    }

    static func decision(
        placement: Placement,
        generationMatches: Bool,
        mirrorIsPersistent: Bool,
        mirrorIsPersistentPending: Bool,
        mouseDown: Bool,
        clickCollapseLockActive: Bool = false
    ) -> Decision {
        guard case .snapped = placement,
              generationMatches,
              !mirrorIsPersistent,
              !mirrorIsPersistentPending,
              !clickCollapseLockActive,
              !mouseDown else {
            return .ignore
        }
        return .expand
    }
}
