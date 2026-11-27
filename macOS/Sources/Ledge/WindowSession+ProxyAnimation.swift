import AppKit

/// Proxy handoff orchestration stays separate from the session state machine.
/// WindowSession still owns placement and generation; this extension only
/// coordinates the visual lease with the authoritative geometry commit.
@MainActor
extension WindowSession {
    /// Runs one opt-in proxy handoff. The real window's geometry remains the
    /// authority: if it lands, the session commits the transition even when
    /// the visual panel has to be abandoned; if it does not, the caller keeps
    /// the real window visible and follows the existing rollback path.
    @discardableResult
    func animateWithProxy(
        windowID: CGWindowID,
        from: CGPoint,
        to: CGPoint,
        size: CGSize,
        screen: ScreenBox,
        generation gen: Int,
        revealing: Bool,
        animationPlan: WindowAnimationPlan,
        isCurrent: @escaping () -> Bool
    ) async -> Bool {
        let isValid: () -> Bool = { [weak self] in
            guard let self else { return false }
            return isCurrent() && self.windowID == windowID
        }
        guard isValid() else { return false }
        guard let screenAXFrame = lockedScreenFrame,
              let appKitScreenFrame = lockedScreen?.frame,
              let display = lockedScreen else {
            restoreRealVisibilityIfRevealing(windowID: windowID, revealing: revealing)
            return await animatePosition(
                from: from,
                to: to,
                generation: gen,
                plan: animationPlan
            )
        }

        let sourceFrame = CGRect(origin: from, size: size)
        let targetFrame = CGRect(origin: to, size: size)
        let prepared = await proxyAnimation.prepare(
            windowID: windowID,
            sourceFrame: sourceFrame,
            targetFrame: targetFrame,
            screenAXFrame: screenAXFrame,
            appKitScreenFrame: appKitScreenFrame,
            screen: display
        )
        guard isValid() else {
            if case .ready(let lease) = prepared { proxyAnimation.cancel(lease) }
            return false
        }

        let lease: WindowProxyAnimationLease
        switch prepared {
        case .ready(let value):
            lease = value
        case .unavailable:
            AppLog.info("[Proxy] 屏幕录制权限不可用,回退经典 AX")
            restoreRealVisibilityIfRevealing(windowID: windowID, revealing: revealing)
            return await animatePosition(
                from: from,
                to: to,
                generation: gen,
                plan: animationPlan
            )
        case .failed:
            AppLog.warning("[Proxy] 代理未能准备首帧,回退经典 AX")
            restoreRealVisibilityIfRevealing(windowID: windowID, revealing: revealing)
            return await animatePosition(
                from: from,
                to: to,
                generation: gen,
                plan: animationPlan
            )
        case .superseded:
            return false
        }

        let direction: WindowAnimationDirection = revealing ? .expand : .collapse
        let style = AppConfig.shared.windowAnimationStyle
        let duration = MotionPolicy.effectiveDuration(
            WindowGeometryDriver.animationDuration(
                forDistance: hypot(Double(to.x - from.x), Double(to.y - from.y))
            ),
            direction: direction,
            style: style
        )
        let visualResult: WindowProxyAnimationResult
        let landed: Bool
        var realSurfaceHandoff: RelatedSurfaceHandoff?

        // The proxy is safe only when the real window can be suppressed for the
        // entire endpoint handoff. A stationary cover does not hide an EUI
        // window that interpolates through the gap between source and target.
        // Verify this before changing related-surface state or exposing the
        // proxy as a production path.
        let canHideRealWindow = PrivateAPI.setWindowAlphaVerified(windowID: windowID, alpha: 0.01)
        guard canHideRealWindow else {
            AppLog.info("[Proxy] 真窗隐藏未获验证,回退经典 AX;不冒险做露窗交接")
            proxyAnimation.cancel(lease)
            restoreRealVisibilityIfCurrent(windowID: windowID, isCurrent: isValid)
            return await animatePosition(
                from: from,
                to: to,
                generation: gen,
                plan: animationPlan
            )
        }

        if revealing {
            // The real window is still off-screen. With verified suppression,
            // AX/WindowServer latency remains behind the moving proxy.
            let visualTask = Task { @MainActor in
                await proxyAnimation.animate(
                    lease,
                    style: style,
                    direction: direction,
                    duration: duration,
                    screen: display,
                    screenAXFrame: screenAXFrame,
                    appKitScreenFrame: appKitScreenFrame,
                    isCurrent: isValid
                )
            }
            let geometryTask = Task { @MainActor in
                proxyAnimation.traceHandoff("geometry_begin", lease: lease)
                let result = await geometry.commitHandoff(to, isCurrent: isValid, plan: animationPlan)
                proxyAnimation.traceHandoff(result ? "geometry_landed" : "geometry_failed", lease: lease)
                return result
            }
            visualResult = await visualTask.value
            if visualResult != .finished {
                // A stalled capture/presentation must remove the frozen cover
                // before waiting on a potentially slow geometry commit.
                proxyAnimation.cancel(lease)
            }
            landed = await geometryTask.value
            guard isValid() else {
                proxyAnimation.cancel(lease)
                return false
            }
        } else {
            // The proxy covers the real window while one endpoint write sends
            // it off-screen. Related surfaces are hidden only after the
            // primary window's suppression was verified above.
            guard isValid() else {
                proxyAnimation.cancel(lease)
                return false
            }
            let handoff = relatedSurfaces.beginHandoff(
                primary: windowID,
                frameHint: CGRect(origin: from, size: size)
            )
            realSurfaceHandoff = handoff
            relatedSurfaces.applyHandoffAlpha(0.01, handoff: handoff)
            applyRelatedAlpha(0.01)

            proxyAnimation.traceHandoff("geometry_begin", lease: lease)
            landed = await geometry.commitHandoff(to, isCurrent: isValid, plan: animationPlan)
            proxyAnimation.traceHandoff(landed ? "geometry_landed" : "geometry_failed", lease: lease)
            guard isValid() else {
                restoreRealSurfaceHandoff(realSurfaceHandoff)
                proxyAnimation.cancel(lease)
                return false
            }
            guard landed else {
                restoreRealSurfaceHandoff(realSurfaceHandoff)
                proxyAnimation.cancel(lease)
                return false
            }
            visualResult = await proxyAnimation.animate(
                lease,
                style: style,
                direction: direction,
                duration: duration,
                screen: display,
                screenAXFrame: screenAXFrame,
                appKitScreenFrame: appKitScreenFrame,
                isCurrent: isValid
            )
        }

        guard isValid() else {
            restoreRealSurfaceHandoff(realSurfaceHandoff)
            proxyAnimation.cancel(lease)
            return false
        }
        guard self.windowID == windowID else {
            restoreRealSurfaceHandoff(realSurfaceHandoff)
            proxyAnimation.cancel(lease)
            AppLog.warning("[Proxy] 交接期间窗口身份已变化,放弃旧代理结果")
            return false
        }
        guard landed else {
            if realSurfaceHandoff != nil || revealing {
                restoreRealSurfaceHandoff(realSurfaceHandoff)
                restoreRealVisibilityIfCurrent(windowID: windowID, isCurrent: isValid)
            }
            proxyAnimation.cancel(lease)
            return false
        }
        if visualResult != .finished {
            AppLog.warning("[Proxy] 代理动画未完整结束,保留已落地的真实窗口结果")
            proxyAnimation.cancel(lease)
        }

        if revealing {
            PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
            applyRelatedAlpha(1.0)
        } else {
            PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 0.01)
            applyRelatedAlpha(0.01)
        }
        if visualResult == .finished {
            await proxyAnimation.finish(lease, fadeOut: revealing)
        }
        if let realSurfaceHandoff {
            relatedSurfaces.completeHandoff(realSurfaceHandoff)
        }
        return true
    }

    private func restoreRealSurfaceHandoff(_ handoff: RelatedSurfaceHandoff?) {
        guard let handoff else { return }
        relatedSurfaces.restoreHandoff(handoff)
    }

    private func restoreRealVisibilityIfRevealing(windowID: CGWindowID, revealing: Bool) {
        guard revealing else { return }
        restoreRealVisibilityIfCurrent(windowID: windowID)
    }

    private func restoreRealVisibilityIfCurrent(
        windowID: CGWindowID,
        isCurrent: (() -> Bool)? = nil
    ) {
        guard self.windowID == windowID, isCurrent?() ?? true else { return }
        PrivateAPI.setWindowAlpha(windowID: windowID, alpha: 1.0)
        applyRelatedAlpha(1.0)
    }
}
