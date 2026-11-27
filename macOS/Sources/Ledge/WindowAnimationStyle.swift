import Foundation
#if canImport(AppKit)
import AppKit
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif
import SwiftUI

/// Direction of a window edge transition, used for asymmetric easing and timing.
enum WindowAnimationDirection: Equatable, Sendable {
    case expand
    case collapse
}

/// Shared accessibility & motion timing policy for all Ledge panels and drivers.
///
/// Honors macOS Reduce Motion and Reduce Transparency so vestibular triggers and
/// low-contrast translucent surfaces degrade cleanly everywhere at once.
enum MotionPolicy {
    private final class OverrideStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var reduceMotionValue: Bool?
        private var reduceTransparencyValue: Bool?

        var reduceMotion: Bool? {
            get { lock.withLock { reduceMotionValue } }
            set { lock.withLock { reduceMotionValue = newValue } }
        }

        var reduceTransparency: Bool? {
            get { lock.withLock { reduceTransparencyValue } }
            set { lock.withLock { reduceTransparencyValue = newValue } }
        }
    }

    private static let overrides = OverrideStorage()

    /// Test hooks for deterministic unit verification without mutating system preferences.
    static var reduceMotionOverride: Bool? {
        get { overrides.reduceMotion }
        set { overrides.reduceMotion = newValue }
    }

    static var reduceTransparencyOverride: Bool? {
        get { overrides.reduceTransparency }
        set { overrides.reduceTransparency = newValue }
    }

    static var reduceMotion: Bool {
        if let override = reduceMotionOverride { return override }
        #if canImport(AppKit)
        return NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        return false
        #endif
    }

    static var reduceTransparency: Bool {
        if let override = reduceTransparencyOverride { return override }
        #if canImport(AppKit)
        return NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        #else
        return false
        #endif
    }

    /// Computes effective animation duration honoring Reduce Motion and directional asymmetry.
    static func effectiveDuration(
        _ baseDuration: TimeInterval,
        direction: WindowAnimationDirection = .expand,
        style: WindowAnimationStyle = .classic,
        reduceMotion: Bool = MotionPolicy.reduceMotion
    ) -> TimeInterval {
        guard !reduceMotion, baseDuration > 0 else { return 0 }
        return baseDuration * style.durationMultiplier(for: direction)
    }

    #if canImport(QuartzCore)
    /// Strong UI ease-out (`cubic-bezier(0.23, 1, 0.32, 1)`) for responsive chrome motion.
    static var uiEaseOut: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)
    }

    /// Animates `transform` on a layer-backed NSView's own layer. The view is the
    /// layer's delegate and suppresses implicit actions outside NSAnimationContext,
    /// so a CATransaction duration alone makes the change jump (probe, 2026-11-27:
    /// `animationKeys()` stays empty). Starts from the presentation value so an
    /// interrupted motion does not snap.
    static func animateTransform(of layer: CALayer?, to target: CATransform3D, duration: TimeInterval) {
        guard let layer else { return }
        let from = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard duration > 0, !CATransform3DEqualToTransform(from, target) else {
            layer.removeAnimation(forKey: "transform")
            return
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: from)
        animation.toValue = NSValue(caTransform3D: target)
        animation.duration = duration
        animation.timingFunction = uiEaseOut
        layer.add(animation, forKey: "transform")
    }
    #endif

    /// Matching SwiftUI ease-out (`cubic-bezier(0.23, 1, 0.32, 1)`) so AppKit and SwiftUI chrome share one feel.
    static func swiftUIEaseOut(duration: Double) -> Animation {
        .timingCurve(0.23, 1.0, 0.32, 1.0, duration: duration)
    }
}

/// The curve used by Ledge when it owns the per-frame AX position writes.
///
/// The raw value is persisted, so unknown values must always fall back to
/// `classic` at the configuration boundary.
enum WindowAnimationStyle: String, CaseIterable, Codable, Identifiable, Equatable {
    case classic
    case linear
    case easeIn
    case easeOut
    case systemDefault
    case smoothSpring
    case snappy
    case notchDrop

    var id: String { rawValue }

    /// Collapse runs 20% faster than expand: the user already chose to dismiss,
    /// so exits should stay crisp and never feel sluggish.
    func durationMultiplier(for direction: WindowAnimationDirection) -> Double {
        switch direction {
        case .expand: return 1.0
        case .collapse: return 0.8
        }
    }

    /// Directional progress for live edge transitions.
    ///
    /// For `.classic`, expand uses a strong ease-out (`cubic-bezier(0.22, 1, 0.36, 1)`)
    /// for instant frame-1 visual response, while collapse uses Apple's drawer curve
    /// (`cubic-bezier(0.32, 0.72, 0, 1)`) for a crisp tuck without a sluggish ease-in start.
    /// Explicit user-chosen curves retain their exact shape in both directions.
    func progress(at input: Double, direction: WindowAnimationDirection) -> Double {
        let p = min(max(input, 0), 1)
        guard p > 0, p < 1 else { return p }
        guard self == .classic else { return progress(at: p) }
        switch direction {
        case .expand:
            return cubicBezierProgress(at: p, c1x: 0.22, c1y: 1.0, c2x: 0.36, c2y: 1.0)
        case .collapse:
            return cubicBezierProgress(at: p, c1x: 0.32, c1y: 0.72, c2x: 0.0, c2y: 1.0)
        }
    }

    /// Returns a bounded interpolation progress for an input in 0...1.
    ///
    /// `classic` is the balanced smoothstep curve. The other non-spring curves
    /// are simple and predictable; `notchDrop` has a small damped rebound, but
    /// its overshoot is capped so a remote AX window cannot receive an
    /// unbounded position.
    func progress(at input: Double) -> Double {
        let p = min(max(input, 0), 1)
        guard p > 0, p < 1 else { return p }

        switch self {
        case .classic:
            return p * p * (3 - 2 * p)
        case .linear:
            return p
        case .easeIn:
            return p * p
        case .easeOut:
            let remaining = 1 - p
            return 1 - remaining * remaining
        case .systemDefault:
            // Apple's default CAMediaTimingFunction is the standard
            // cubic-bezier(0.25, 0.1, 0.25, 1) curve.
            return cubicBezierProgress(
                at: p, c1x: 0.25, c1y: 0.1, c2x: 0.25, c2y: 1
            )
        case .smoothSpring:
            // Critically damped step response: spring-like acceleration with
            // no overshoot, normalized so the endpoint remains exact.
            let frequency = 6.0
            let value = 1 - (1 + frequency * p) * exp(-frequency * p)
            let endpoint = 1 - (1 + frequency) * exp(-frequency)
            return min(max(value / endpoint, 0), 1)
        case .snappy:
            // A lightly damped spring. The result is normalized and bounded
            // because this value is later multiplied by a remote AX distance.
            return dampedSpringProgress(at: p, dampingRatio: 0.78, frequency: 7)
        case .notchDrop:
            // Keep the main motion at smoothstep's bounded slope. A small bump
            // is added only near the end, so a 220ms remote animation does not
            // spend its first frame crossing a large fraction of the distance.
            let base = p * p * (3 - 2 * p)
            let tailStart = 0.72
            let tail = min(max((p - tailStart) / (1 - tailStart), 0), 1)
            let rebound = 0.018 * sin(Double.pi * tail)
            return min(max(base + rebound, 0), 1.02)
        }
    }

    private func cubicBezierProgress(
        at x: Double, c1x: Double, c1y: Double, c2x: Double, c2y: Double
    ) -> Double {
        // The control-point x values are monotonic, so binary search gives
        // the Bezier parameter for the requested normalized time.
        var lower = 0.0
        var upper = 1.0
        for _ in 0..<18 {
            let t = (lower + upper) / 2
            if cubic(t, 0, c1x, c2x, 1) < x {
                lower = t
            } else {
                upper = t
            }
        }
        let t = (lower + upper) / 2
        return cubic(t, 0, c1y, c2y, 1)
    }

    private func cubic(_ t: Double, _ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double) -> Double {
        let inverse = 1 - t
        return inverse * inverse * inverse * p0
            + 3 * inverse * inverse * t * p1
            + 3 * inverse * t * t * p2
            + t * t * t * p3
    }

    private func dampedSpringProgress(at p: Double, dampingRatio: Double, frequency: Double) -> Double {
        let underdamped = sqrt(1 - dampingRatio * dampingRatio)
        let dampedFrequency = frequency * underdamped
        let envelope = exp(-dampingRatio * frequency * p)
        let raw = 1 - envelope * (
            cos(dampedFrequency * p)
                + dampingRatio / underdamped * sin(dampedFrequency * p)
        )
        let endpoint = 1 - exp(-dampingRatio * frequency) * (
            cos(dampedFrequency)
                + dampingRatio / underdamped * sin(dampedFrequency)
        )
        return min(max(raw / endpoint, 0), 1.02)
    }
}
