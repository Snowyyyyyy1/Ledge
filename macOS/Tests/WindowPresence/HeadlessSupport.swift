import AppKit
import ApplicationServices

// This file is compiled only by the standalone runner. Shadow the CG transport,
// not WindowSurfaces: tests execute its real parsing and the real audit method.
// No WindowServer, AX, UI, or user recovery-file effects are allowed here.
final class WindowServerStub: @unchecked Sendable {
    static let shared = WindowServerStub()
    private let lock = NSLock()
    private var all: NSArray?
    private var including: NSArray?
    private var reads = 0

    func set(all: NSArray?, including: NSArray? = nil) {
        lock.lock(); defer { lock.unlock() }
        self.all = all
        self.including = including
        reads = 0
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    func read(_ options: CGWindowListOption) -> CFArray? {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        if options == .optionAll { return all as CFArray? }
        if options == .optionIncludingWindow { return including as CFArray? }
        if options == .optionOnScreenOnly { return all as CFArray? }
        fatalError("Unexpected CG query in headless presence tests")
    }
}

func CGWindowListCopyWindowInfo(_ options: CGWindowListOption, _ windowID: CGWindowID) -> CFArray? {
    WindowServerStub.shared.read(options)
}

enum AppLog {
    static func info(_ message: String) {}
    static func warning(_ message: String) {}
}

final class AXExecutor: Sendable {
    static let shared = AXExecutor()
    static let discoveryTimeout: Float = 0.6
    var isTrustedCached: Bool { fatalError("Unexpected AX access") }
    static func configureTimeout(_ element: AXUIElement, seconds: Float) {
        fatalError("Unexpected AX access")
    }
    func noteResult(_ result: AXError, pid: pid_t, context: String) {
        fatalError("Unexpected AX access")
    }
}

enum PrivateAPI {
    static func windowID(for element: AXUIElement) -> CGWindowID? {
        fatalError("Unexpected AX access")
    }
}

@MainActor
enum ScreenGeometry {
    static func allFramesAX() -> [CGRect] { fatalError("Unexpected screen access") }
}

@MainActor
final class WindowSession {
    enum DetachOutcome { case recovered, stranded, superseded }
    final class Indicator {
        var hideCount = 0
        func hide() { hideCount += 1 }
    }
    let indicator = Indicator()
    let pid: pid_t = 100
    var windowID: CGWindowID? = 42
    let tag = "test-window"
    var ownerAlive = true
    var isSuspendedForSleep = false
    var isAwaitingAXRecovery = false
    var placement = Placement.snapped(.left)
    var lockedScreenBox: ScreenBox? = ScreenBox(
        full: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visible: CGRect(x: 0, y: 25, width: 1440, height: 875)
    )
    var snappedY: CGFloat = 100
    var snappedWindowSize = CGSize(width: 500, height: 400)
    var lastRescueTouch: TimeInterval = 0
    var nextRescueTouchAttempt: TimeInterval = 0
    static let rescueHeartbeat: TimeInterval = 86400
    static let rescueHeartbeatRetry: TimeInterval = 30
    var auditTally = SnapGeometry.AuditTally.clean
    var lastCorrectionLanded = true
    var invisibleReported = false
    var needsCompatPolling = false
    var cleanAuditStreak = 0
    var generation = 0

    // Spies record the decision made by the production audit, not a copied policy.
    var releaseRequests: [Bool] = []
    var showCount = 0
    func releaseAfterWindowGone(reason: String, dropRescueRecord: Bool) {
        releaseRequests.append(dropRescueRecord)
    }
    func showIndicator(edge: SnapEdge) { showCount += 1 }
    enum RescueWriteResult { case committed, failed }
    func commitWindowID(_ id: CGWindowID, frame: CGRect, screen: ScreenBox, edge: SnapEdge) -> RescueWriteResult {
        fatalError("Unexpected persistence access")
    }
    func detachInPlace() async -> DetachOutcome { fatalError("Unexpected detach") }
    func commitPosition(_ point: CGPoint, patient: Bool, isCurrent: () -> Bool) async -> Bool {
        fatalError("Unexpected geometry write")
    }
}
