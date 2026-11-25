import ApplicationServices
import Foundation

// Only the standalone runner compiles these effects. The extracted production
// control flow uses in-memory application identities and never reaches OS AX.
@MainActor
final class Pause {
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var resumeWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation { continuation in
            resumeWaiter = continuation
            entered = true
            entryWaiter?.resume()
            entryWaiter = nil
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func resume() {
        resumeWaiter?.resume()
        resumeWaiter = nil
    }
}

@MainActor
final class NSRunningApplication {
    static var applications: [pid_t: NSRunningApplication] = [:]
    static var activations: [pid_t] = []
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    var isTerminated = false

    init(pid: pid_t, bundleID: String = "test.app") {
        processIdentifier = pid
        bundleIdentifier = bundleID
    }

    convenience init?(processIdentifier: pid_t) {
        guard let app = Self.applications[processIdentifier] else { return nil }
        self.init(pid: processIdentifier, bundleID: app.bundleIdentifier!)
        isTerminated = app.isTerminated
    }

    static func runningApplications(withBundleIdentifier id: String) -> [NSRunningApplication] {
        applications.values.filter { $0.bundleIdentifier == id && !$0.isTerminated }
    }

    func activate(options: [String]) {
        Self.activations.append(processIdentifier)
        NSWorkspace.shared.frontmostApplication = self
    }
}

@MainActor
final class NSWorkspace {
    static let shared = NSWorkspace()
    var frontmostApplication: NSRunningApplication?
}

@MainActor
final class FakeGeometry {
    func invalidatePendingWrites() {}
}

struct AXElementBox {
    // Int deliberately cannot be passed to the real AX setter; the overload
    // below records the effect instead, including the gap between setters.
    let element: Int
}

@MainActor
final class AXExecutor {
    static let shared = AXExecutor()
    static let commitTimeout: Float = 0.25
    var pause: Pause?
    var writes: [String] = []
    var writeResult = AXError.success
    var afterMain: (() -> Void)?
    var lastGate: FocusWriteGate?

    func perform<T>(pid: pid_t, label: String, _ operation: () -> T?) async -> T? {
        await pause?.suspend()
        return operation()
    }

    static func configureTimeout(_ element: Int, seconds: Float) {}
    func noteResult(_ result: AXError, pid: pid_t, context: String) {}
}

@MainActor
func AXUIElementSetAttributeValue(_ element: Int, _ attribute: CFString, _ value: CFBoolean?) -> AXError {
    let executor = AXExecutor.shared
    executor.writes.append(attribute as String)
    if attribute as String == kAXMainAttribute { executor.afterMain?() }
    return executor.writeResult
}

@MainActor
enum AppFocusProbe {
    static var resolve: (CGWindowID, pid_t) async -> AXElementBox? = { id, _ in
        AXElementBox(element: Int(id))
    }

    static func resolveStandardWindow(id: CGWindowID, pid: pid_t) async -> AXElementBox? {
        await resolve(id, pid)
    }

    // Semantic readback is not under test here; queued writes and invalidation
    // run through the real focus method. Keep the received gate for cleanup tests.
    static func verifyFocusedWindow(pid: pid_t, expectedWindowID: CGWindowID, gate: FocusWriteGate?) async -> Bool {
        AXExecutor.shared.lastGate = gate
        return gate?.isActive ?? true
    }
}

@MainActor
final class SessionCoordinator {
    var isSystemSleeping = false
    var lifecycleEpoch: UInt64 = 0
    var lifecycleFocusGate = FocusWriteGate()
    var sessions: [Int: WindowSession] = [:]
    let intentCenter = IntentCenter()
    func revealNext(candidates: [WindowSession]) async { fatalError("unexpected reveal") }
    var activationEpoch: UInt64 = 0
    var selfInducedActivationMark: (pid: pid_t, at: TimeInterval)?
    var scan: (pid_t) async -> (Int, FocusOwnership.Verdict)? = { _ in nil }

    func scanOwnership(pid: pid_t) async -> (Int, FocusOwnership.Verdict)? { await scan(pid) }
    static func monotonicNow() -> TimeInterval { 0 }
}

enum AppLog {
    static func info(_ message: String) {}
    static func warning(_ message: String) {}
}

func sessionLifecycleTrace(_ message: String) {}

@MainActor final class IntentCenter {
    enum Trigger: String { case dock }
    func awaitIntent(for bundleID: String) async -> Trigger? { nil }
}
