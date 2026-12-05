import Foundation
import ApplicationServices
import CoreGraphics

@MainActor final class Pause {
    private var waiter: CheckedContinuation<Void, Never>?
    private var entrant: CheckedContinuation<Void, Never>?
    private var entered = false
    func suspend() async {
        await withCheckedContinuation { waiter = $0; entered = true; entrant?.resume(); entrant = nil }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entrant = $0 }
    }
    func resume() { waiter?.resume(); waiter = nil }
}
enum AppLog { static func info(_ text: String) {}; static func warning(_ text: String) {} }
struct AXElementBox: Equatable, Sendable {
    let id: Int
    var element: Int { id }
    func isSameElement(as other: AXElementBox) -> Bool { id == other.id }
}
@MainActor final class NSRunningApplication {
    static var hidden = false
    let isHidden: Bool
    init?(processIdentifier: pid_t) { isHidden = Self.hidden }
    func activate(options: [String]) { fatalError("passive wake must not activate") }
}
@MainActor enum AppFocusProbe {
    static func focus(_ box: AXElementBox, pid: pid_t, expectedWindowID: CGWindowID, gate: FocusWriteGate) async -> Bool {
        fatalError("passive wake must not focus")
    }
}
@MainActor enum ScreenGeometry {
    static var screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    static func allFramesAX() -> [CGRect] { screens }
    static func visibleFrameAX(for frame: CGRect) -> CGRect { frame }
}
@MainActor enum WindowSurfaces {
    enum Presence { case present, absent, unavailable }
    static var census = Presence.present
    static var frame: CGRect? = CGRect(x: -499, y: 100, width: 500, height: 400)
    static func presence(windowID: CGWindowID, pid: pid_t) -> Presence { census }
    /// 生产版在后台抓一次全系统窗口表(约 4ms);这里只数抓了几次
    static var sweepSnapshotCaptures = 0
    static func withSweepSnapshot(_ body: @MainActor () async -> Void) async {
        sweepSnapshotCaptures += 1
        await body()
    }
    static func bounds(of windowID: CGWindowID) -> CGRect? { frame }
    /// 隐藏窗口:屏上查询答 nil,全表查询仍有几何(生产代码 `boundsIncludingHidden` 的实测行为)
    static var hiddenFrame: CGRect? = CGRect(x: 10, y: 100, width: 500, height: 400)
    static func boundsIncludingHidden(of windowID: CGWindowID) -> CGRect? { hiddenFrame }
}
@MainActor final class WindowGeometryDriver {
    var invalidations = 0
    func invalidatePendingWrites() { invalidations += 1 }
    static func screen(forAXFrame frame: CGRect) -> Int { 1 }
}
@MainActor enum PrivateAPI {
    static var alphas: [Float] = []
    @discardableResult static func setWindowAlpha(windowID: CGWindowID, alpha: Float) -> Bool {
        alphas.append(alpha); return true
    }
}
@MainActor final class AXExecutor {
    enum Result { case found(AXElementBox), absent, unavailable }
    static let shared = AXExecutor()
    var discoveries = 0
    var result = Result.unavailable
    static let frameTimeout: Float = 0.2
    var writePause: Pause?
    var raises = 0
    func perform<T>(pid: pid_t, label: String, _ action: () -> T?) async -> T? {
        await writePause?.suspend()
        return action()
    }
    static func configureTimeout(_ element: Int, seconds: Float) {}
    func noteResult(_ result: AXError, pid: pid_t, context: String) {}
    func evaluateTrust(source: String) {}
    static func findWindow(pid: pid_t, windowID: CGWindowID, label: String) async -> Result {
        shared.discoveries += 1
        return shared.result
    }
}
@MainActor func AXUIElementPerformAction(_ element: Int, _ action: CFString) -> AXError {
    AXExecutor.shared.raises += 1
    return .success
}
@MainActor final class EnhancedUIOwnership {
    static let shared = EnhancedUIOwnership()
    func release(pid: pid_t, sessionID: UUID) {}
}
@MainActor final class Panel {
    var hides = 0
    var isPersistent = false
    func hide() { hides += 1 }
    func hideIfTransient() { hide() }
    func cancelAll() {}
    func invalidate() {}
    func setPinned(_ value: Bool) {}
}
@MainActor final class RescueStore {
    var removed: [CGWindowID] = []
    func remove(windowID: CGWindowID, pid: pid_t) { removed.append(windowID) }
}
@MainActor final class WindowSession {
    let id = UUID()
    let pid: pid_t = 100
    var windowID: CGWindowID? = 42
    var windowBox = AXElementBox(id: 42)
    let tag = "test.window#42"
    var ownerAlive = true
    var placement = Placement.snapped(.left)
    var isExpanded: Bool { if case .expanded = placement { return true }; return false }
    var lockedScreenFrame: CGRect? = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var lockedScreenBox: ScreenBox? { lockedScreenFrame.map { ScreenBox(full: $0, visible: $0) } }
    var lockedScreen: Int?
    var snappedY: CGFloat = 100
    var snappedWindowSize = CGSize(width: 500, height: 400)
    // PRODUCTION_RESCUE_TOUCH_FIELDS
    var isPinned = false
    var isSuspendedForSleep = false
    var activeManagementEdge: SnapEdge?
    var isAwaitingAXRecovery = false
    var pendingAXRecovery: AXRecoveryTransition?
    var axRediscoveryTask: Task<Void, Never>?
    var axRediscoveryEpoch: UInt64 = 0
    var axRediscoveryFailedRounds = 0
    var axRediscoveryAuditSkips = 0
    var collapseNotLandedStreak = 0
    static let axRediscoveryAttempts = 5
    static let axRediscoveryDelay: Duration = .milliseconds(1)
    static let windowGoneSettle: Duration = .milliseconds(1)
    var pendingRehomeScreenFrame: CGRect?
    var activeRehomeScreenFrame: CGRect?
    var activeRehomeEpoch: UInt64 = 0
    var expandedWatchSnapshot: ExpandedWatchPolicy.Snapshot?
    var auditTally = SnapGeometry.AuditTally.clean
    var lastCorrectionLanded = true
    var invisibleReported = false
    var needsCompatPolling = false
    var cleanAuditStreak = 0
    var hoverIntentToken: UInt64 = 0
    var hoverTask: Task<Void, Never>?
    var expandedWatchTask: Task<Void, Never>?
    var pinnedRaiseTask: Task<Void, Never>?
    var pinnedRaiseEpoch: UInt64 = 0
    var pinnedRaiseGate: FocusWriteGate?
    var focusHandoffGate: FocusWriteGate?
    let geometry = WindowGeometryDriver()
    let indicator = Panel(), mirror = Panel(), pinControl = Panel(), proxyAnimation = Panel()
    struct ActiveExpand {
        let token: UInt64
        var intent: ExpandRecoveryIntent
        /// 与生产 `expand()` 开事务时一致:意图总是 pending
        static func pending(token: UInt64) -> Self {
            .init(token: token, intent: .init(isPending: true, afterReveal: false, activate: true, pinOnSuccess: false))
        }
    }
    var activeExpand: ActiveExpand?
    var activeCollapseToken: UInt64?
    var readiness = WakeReadiness.ready
    var readPause: Pause?
    var commitPause: Pause?
    var commits: [CGPoint] = []
    var commitSucceeds = true
    let rescueStore = RescueStore()
    let relatedSurfaces = Panel()
    var onWillSelfActivate: ((pid_t) -> Void)?
    var onWindowGone: ((WindowSession) -> Void)?
    var releaseRequests: [Bool] { rescueStore.removed.map { _ in true } }
    var observerSetups = 0
    var observerTeardowns = 0
    var watchStarts = 0
    var raiseStarts: Int { AXExecutor.shared.raises }
    var watchAfterReveal = false
    var showCount = 0
    var records = 0
    enum RescueWriteResult { case committed, failed }
    var rescueWriteResult = RescueWriteResult.committed
    enum DetachOutcome { case recovered, stranded, superseded }
    enum CollapseReason { case lifecycle, recovery }
    enum CollapseResult: Equatable { case completed, notStarted, deferred, failed, superseded }
    var recoveryCollapses = 0
    var allowsRecoveryCollapse = false
    func probeWakeReadiness(windowID expectedID: CGWindowID) async -> WakeReadiness {
        await readPause?.suspend()
        return readiness
    }
    func commitPosition(_ point: CGPoint, patient: Bool = false, isCurrent: (() -> Bool)? = nil) async -> Bool {
        let pause = commitPause
        commitPause = nil
        await pause?.suspend()
        guard isCurrent?() != false else { return false }
        commits.append(point)
        return commitSucceeds
    }
    func applyRelatedAlpha(_ alpha: Float) {}
    func setupWindowObserver() { observerSetups += 1 }
    func teardownWindowObserver() { observerTeardowns += 1 }
    func showIndicator(edge: SnapEdge) { showCount += 1 }
    var watchDelays: [Duration] = []
    func startExpandedWatch(edge: SnapEdge, expandedOrigin: CGPoint, size: CGSize,
                            afterReveal: Bool = false, untimedReveal: Bool = false,
                            snapshot: ExpandedWatchPolicy.Snapshot? = nil,
                            startDelay: Duration = .zero) {
        watchStarts += 1; watchAfterReveal = afterReveal; watchDelays.append(startDelay)
    }
    func beginFocusHandoff() -> FocusWriteGate { let gate = FocusWriteGate(); focusHandoffGate = gate; return gate }
    func endFocusHandoff(_ gate: FocusWriteGate) { gate.invalidate() }
    var recoveryExpands = 0
    var allowsRecoveryExpand = false
    func expand(activate: Bool, afterReveal: Bool, pinOnSuccess: Bool, untimedReveal: Bool = false) async {
        precondition(allowsRecoveryExpand, "passive recovery must not expand/activate")
        recoveryExpands += 1
    }
    func collapse(reason: CollapseReason) async {
        precondition(allowsRecoveryCollapse && reason == .recovery, "unexpected active collapse")
        recoveryCollapses += 1
    }
    func handOffKeyboardAfterStow() { fatalError("passive recovery must not hand off focus") }
    @discardableResult
    func commitWindowID(_ id: CGWindowID, frame: CGRect, screen: ScreenBox, edge: SnapEdge) -> RescueWriteResult {
        precondition(id == windowID); records += 1
        return rescueWriteResult
    }
    func detachInPlace() async -> DetachOutcome { fatalError("sleep readiness must never surrender") }
    // PRODUCTION_SESSION_MEMBERS
}
@MainActor final class DragController { func cancel() {} }
@MainActor final class SessionCoordinator: NSObject {
    var started = true, isShuttingDown = false, isSystemSleeping = false
    var lifecycleEpoch: UInt64 = 0, activationEpoch: UInt64 = 0
    var lifecycleFocusGate = FocusWriteGate()
    var sessions: [UUID: WindowSession] = [:]
    var windowIndex: [CGWindowID: UUID] = [:]
    var temporarySessionIDs: Set<UUID> = []
    var wakeAuditGeneration: UInt64 = 0, spaceRefreshGeneration: UInt64 = 0, screenTopologyGeneration: UInt64 = 0
    var auditTask: Task<Void, Never>?
    var wakeAuditTask: Task<Void, Never>?, spaceRefreshTask: Task<Void, Never>?, screenRehomeTask: Task<Void, Never>?
    // PRODUCTION_AUDIT_STATE
    let dragController = DragController()
    var settling = SettlingWindow(duration: 20, now: 0)
    static func monotonicNow() -> TimeInterval { 0 }
    var groupRefreshes = 0
    func startAudit() {}
    func refreshEdgeGroups() { groupRefreshes += 1 }
    func retryStranded(count: Int, context: String) { fatalError("unexpected surrender") }
    // PRODUCTION_COORDINATOR_MEMBERS
}
