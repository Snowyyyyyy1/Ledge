import Foundation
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
@MainActor final class WindowSession {
    enum AuditVerdict { case windowGone, surrendered(recovered: Bool), skipped, ok, corrected }
    let id = UUID()
    let pid: pid_t
    let tag = "headless"
    var delay: Duration = .zero
    var onAudit: (() -> Void)?
    var onBegin: (() -> Void)?
    var pause: Pause?
    var outcome = AuditVerdict.ok
    var isSuspendedForSleep = false
    var needsCompatPolling = true
    var isAwaitingAXRecovery = false
    init(_ pid: pid_t, delay: Duration = .zero) { self.pid = pid; self.delay = delay }
    func resumeAfterDeviceWake(systemSettled: Bool) async { await run() }
    func retryAXRediscoveryIfNeeded(throttled: Bool) {}
    func touchRescueRecordIfDue(now: TimeInterval) {}
    func auditSnappedGeometry(systemSettled: Bool) async -> AuditVerdict { await run(); return outcome }
    func run() async { onBegin?(); await pause?.suspend(); try? await Task.sleep(for: delay); onAudit?() }
}
@MainActor struct SessionMap {
    var values: [WindowSession] = []
    var isEmpty: Bool { values.isEmpty }
    subscript(_ id: UUID) -> WindowSession? { values.first { $0.id == id } }
}
@MainActor struct Settling { func isSettling(at: TimeInterval) -> Bool { false } }
@MainActor final class AXExecutor {
    static let shared = AXExecutor()
    func evaluateTrust(source: String) {}
}
/// 生产版在后台抓一次全表快照;这里测的是 PID 批次调度,直接透传
@MainActor enum WindowSurfaces {
    static func withSweepSnapshot(_ body: @MainActor () async -> Void) async { await body() }
}
@MainActor final class SessionCoordinator {
    var started = true, isSystemSleeping = false, isShuttingDown = false
    var lifecycleEpoch: UInt64 = 0
    var auditGeneration = 0
    var auditInFlight = false
    var sessions = SessionMap()
    var settling = Settling()
    var refreshes = 0
    var removed: [UUID] = []
    static func monotonicNow() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    func removeSession(_ session: WindowSession) { removed.append(session.id); sessions.values.removeAll { $0.id == session.id } }
    func refreshEdgeGroups() { refreshes += 1 }
    func retryStranded(count: Int, context: String) {}
    // PRODUCTION_AUDIT
}
@main struct Harness {
    @MainActor static func until(_ predicate: () -> Bool) async {
        for _ in 0..<2000 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        preconditionFailure("recovery fixture timed out")
    }
    @MainActor static func testPIDOrderAndWakeIsolation() async {
        let c = SessionCoordinator()
        let slow = WindowSession(1), same = WindowSession(1), healthy = WindowSession(2)
        slow.isSuspendedForSleep = true; healthy.isSuspendedForSleep = true
        let pause = Pause(); slow.pause = pause
        var sameBegan = false, healthyFinished = false
        same.onBegin = { sameBegan = true }; healthy.onAudit = { healthyFinished = true }
        c.sessions.values = [slow, same, healthy]
        let task = Task { await c.runAudit(fullSweep: true) }
        await pause.waitUntilEntered()
        await until { healthyFinished }
        precondition(!sameBegan, "same PID transactions overlapped")
        pause.resume(); await task.value
        precondition(sameBegan, "same PID follow-up was lost")
    }
    @MainActor static func testConcurrencyLimitAndEpochCancellation(cancelTask: Bool = false) async {
        let c = SessionCoordinator()
        var started = 0
        let pauses = (0..<8).map { _ in Pause() }
        let sessions = (0..<8).map { index in
            let s = WindowSession(pid_t(index + 10))
            s.pause = pauses[index]; s.onBegin = { started += 1 }; return s
        }
        c.sessions.values = sessions
        let task = Task { await c.runAudit(fullSweep: true) }
        await until { started == 4 }
        for _ in 0..<20 { await Task.yield() }
        precondition(started == 4, "more than four PIDs in flight")
        if cancelTask { task.cancel() } else { c.lifecycleEpoch += 1 }
        pauses.forEach { $0.resume() }
        await task.value
        precondition(started == 4, "stale epoch started pending PID batch")
        precondition(!c.auditInFlight, "canceled audit retained flight lock")
    }
    @MainActor static func testPendingBatchesCompleteWithinBound() async {
        let c = SessionCoordinator()
        var active = 0, maximum = 0, completed = 0
        c.sessions.values = (0..<9).map { index in
            let s = WindowSession(pid_t(index + 30), delay: .milliseconds(2))
            s.onBegin = { active += 1; maximum = max(maximum, active) }
            s.onAudit = { active -= 1; completed += 1 }; return s
        }
        await c.runAudit(fullSweep: true)
        precondition(maximum <= 4 && completed == 9 && active == 0, "bounded scheduler lost work")
    }
    @MainActor static func testRemovedSessionRejectsLateOutcome() async {
        let c = SessionCoordinator(), s = WindowSession(99)
        let pause = Pause(); s.pause = pause; s.outcome = .windowGone
        c.sessions.values = [s]
        let task = Task { await c.runAudit(fullSweep: true) }
        await pause.waitUntilEntered()
        c.sessions.values = []
        pause.resume(); await task.value
        precondition(c.removed.isEmpty && c.refreshes == 0, "late outcome published for removed session")
    }
    @MainActor static func main() async {
        var healthy: [Double] = []
        var total: [Double] = []
        for _ in 0..<5 {
            let c = SessionCoordinator()
            let slow = WindowSession(100, delay: .milliseconds(200))
            let fast = WindowSession(200, delay: .milliseconds(1))
            c.sessions.values = [slow, fast]
            let began = ProcessInfo.processInfo.systemUptime
            fast.onAudit = { healthy.append((ProcessInfo.processInfo.systemUptime - began) * 1000) }
            await c.runAudit(fullSweep: true)
            total.append((ProcessInfo.processInfo.systemUptime - began) * 1000)
        }
        await testPIDOrderAndWakeIsolation()
        await testConcurrencyLimitAndEpochCancellation()
        await testConcurrencyLimitAndEpochCancellation(cancelTask: true)
        await testPendingBatchesCompleteWithinBound()
        await testRemovedSessionRejectsLateOutcome()
        let payload: [String: Any] = [
            "schema": "ledge.recovery.benchmark.v1",
            "environment": ProcessInfo.processInfo.operatingSystemVersionString,
            "scenario": "production runAudit; ordered slow PID 200ms then healthy PID 1ms; 5 runs",
            "healthy_completion_ms": healthy, "sweep_completion_ms": total,
            "race_scenarios_passed": 5,
            "healthy_median_ms": healthy.sorted()[2], "sweep_median_ms": total.sorted()[2]
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
        print(String(data: data, encoding: .utf8)!)
    }
}
