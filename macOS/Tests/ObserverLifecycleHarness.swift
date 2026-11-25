// Headless doubles for the actual production observer extension and resource owner.
// The runner compiles those source slices unchanged beside this harness.
import Foundation
import CoreFoundation

typealias AXUIElement = TestWindow
typealias AXObserver = TestObserver
let sessionWindowEventCallback = 0

enum AXError: Int { case success = 0, failure = 1 }
final class TestWindow: @unchecked Sendable {
    let id: Int
    init(_ id: Int) { self.id = id }
}
final class TestObserver: @unchecked Sendable {
    let id: Int
    init(_ id: Int) { self.id = id }
}
final class LaneJob: @unchecked Sendable {
    let operation: @Sendable () -> Bool?
    private let lock = NSLock()
    private var reply: (@Sendable (Bool?) -> Void)?
    private var operationCompleted = false
    init(_ operation: @escaping @Sendable () -> Bool?, reply: @escaping @Sendable (Bool?) -> Void) {
        self.operation = operation
        self.reply = reply
    }
    func finish(_ value: Bool?) {
        lock.lock()
        let callback = reply
        reply = nil
        lock.unlock()
        callback?(value)
    }
    var hasCompletedOperation: Bool {
        lock.lock(); defer { lock.unlock() }
        return operationCompleted
    }
    func run(discardResult: Bool = false) {
        DispatchQueue.global().async {
            let result = self.operation()
            self.lock.lock()
            self.operationCompleted = true
            self.lock.unlock()
            self.finish(discardResult ? nil : result)
        }
    }
}
final class Fixture: @unchecked Sendable {
    static let shared = Fixture()
    private let lock = NSLock()
    private var jobs: [LaneJob] = []
    private var nextID = 0
    private var attached: Set<Int> = []
    private var added: [(Int, Int, String)] = []
    private var removed: [(Int, Int, String)] = []
    private var blockedWindow: Int?
    private var addEntered = false
    private var blockRemoveWindow: Int?
    private var removeEntered = false
    private var mainIPC = false
    private let addRelease = DispatchSemaphore(value: 0)
    private let removeRelease = DispatchSemaphore(value: 0)
    func recordJob(_ job: LaneJob) { lock.lock(); jobs.append(job); lock.unlock() }
    var jobCount: Int { lock.lock(); defer { lock.unlock() }; return jobs.count }
    func job(_ index: Int) -> LaneJob { lock.lock(); defer { lock.unlock() }; return jobs[index] }
    func makeObserver() -> TestObserver {
        lock.lock(); defer { lock.unlock() }
        mainIPC = mainIPC || Thread.isMainThread
        nextID += 1
        return TestObserver(nextID)
    }
    var observerCount: Int { lock.lock(); defer { lock.unlock() }; return nextID }
    func blockAdd(_ window: Int) { lock.lock(); blockedWindow = window; addEntered = false; lock.unlock() }
    var enteredAdd: Bool { lock.lock(); defer { lock.unlock() }; return addEntered }
    func releaseAdd() { addRelease.signal() }
    func blockRemove(_ window: Int) { lock.lock(); blockRemoveWindow = window; removeEntered = false; lock.unlock() }
    var enteredRemove: Bool { lock.lock(); defer { lock.unlock() }; return removeEntered }
    func releaseRemove() { removeRelease.signal() }
    func add(_ observer: TestObserver, _ window: TestWindow, _ name: String) -> AXError {
        lock.lock()
        mainIPC = mainIPC || Thread.isMainThread
        let blocked = blockedWindow == window.id
        if blocked { blockedWindow = nil; addEntered = true }
        lock.unlock()
        if blocked { addRelease.wait() }
        if name == "unsupported" { return .failure }
        lock.lock(); added.append((observer.id, window.id, name)); lock.unlock()
        return .success
    }
    func remove(_ observer: TestObserver, _ window: TestWindow, _ name: String) {
        lock.lock()
        mainIPC = mainIPC || Thread.isMainThread
        let blocked = blockRemoveWindow == window.id
        if blocked { blockRemoveWindow = nil; removeEntered = true }
        lock.unlock()
        if blocked { removeRelease.wait() }
        lock.lock(); removed.append((observer.id, window.id, name)); lock.unlock()
    }
    func attach(_ observer: TestObserver) { lock.lock(); attached.insert(observer.id); lock.unlock() }
    func detach(_ observer: TestObserver) { lock.lock(); attached.remove(observer.id); lock.unlock() }
    var sourceCount: Int { lock.lock(); defer { lock.unlock() }; return attached.count }
    var ipcOnMain: Bool { lock.lock(); defer { lock.unlock() }; return mainIPC }
    func removeCount(_ window: Int) -> Int { lock.lock(); defer { lock.unlock() }; return removed.filter { $0.1 == window }.count }
}
final class AXExecutor: @unchecked Sendable {
    static let shared = AXExecutor()
    func perform(pid: Int32, label: String, _ operation: @escaping @Sendable () -> Bool?) async -> Bool? {
        await withCheckedContinuation { continuation in
            Fixture.shared.recordJob(LaneJob(operation) { continuation.resume(returning: $0) })
        }
    }
    func noteResult(_ result: AXError, pid: Int32, context: String) {}
}
func AXObserverCreate(_ pid: Int32, _ callback: Int, _ out: inout AXObserver?) -> AXError {
    out = Fixture.shared.makeObserver()
    return .success
}
func AXObserverAddNotification(_ observer: AXObserver, _ window: AXUIElement, _ name: CFString, _ token: UnsafeMutableRawPointer?) -> AXError {
    Fixture.shared.add(observer, window, name as String)
}
func AXObserverRemoveNotification(_ observer: AXObserver, _ window: AXUIElement, _ name: CFString) {
    Fixture.shared.remove(observer, window, name as String)
}
func AXObserverGetRunLoopSource(_ observer: AXObserver) -> AXObserver { observer }
func CFRunLoopGetMain() -> Int { 1 }
enum TestRunLoopMode { case defaultMode }
func CFRunLoopAddSource(_ loop: Int, _ observer: AXObserver, _ mode: TestRunLoopMode) { Fixture.shared.attach(observer) }
func CFRunLoopRemoveSource(_ loop: Int, _ observer: AXObserver, _ mode: TestRunLoopMode) { Fixture.shared.detach(observer) }

@MainActor enum SessionObserverRegistry {
    private static var entries: [UInt64: WindowSession] = [:]
    private static var next: UInt64 = 0
    static func register(_ session: WindowSession) -> UInt64 { next += 1; entries[next] = session; return next }
    static func unregister(_ token: UInt64) { entries.removeValue(forKey: token) }
    static func lookup(_ token: UInt64) -> WindowSession? { entries[token] }
    static var count: Int { entries.count }
}
@MainActor final class WindowSession {
    let pid: Int32 = 777
    var generation = 0
    var windowBox: AXElementBox
    var observerRegistration: AXObserverRegistration<AXWindowObserverResource>?
    var observerToken: UInt64?
    static let observedNotifications = ["moved", "destroyed", "unsupported"]
    var compat: [String] = []
    init(_ window: Int) { windowBox = AXElementBox(element: TestWindow(window)) }
    func enterCompatPolling(reason: String) { compat.append(reason) }
}

@main struct Harness {
    @MainActor static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
    }
    @MainActor static func until(_ message: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<2000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        preconditionFailure("Timed out: \(message)")
    }
    @MainActor static func main() async {
        let f = Fixture.shared
        // Queued teardown invalidates routing synchronously; no AX create is allowed later.
        let queued = WindowSession(1)
        queued.setupWindowObserver()
        let queuedToken = queued.observerToken!
        queued.setupWindowObserver()
        await until("first job") { f.jobCount == 1 }
        queued.teardownWindowObserver()
        require(SessionObserverRegistry.lookup(queuedToken) == nil, "queued token remains live")
        f.job(0).run()
        await until("queued operation completion") { f.job(0).hasCompletedOperation }
        require(f.observerCount == 0, "canceled queued registration created an observer")

        // Cancellation during AX IPC must not wait; re-setup has an independent owner.
        let repeated = WindowSession(2)
        f.blockAdd(2)
        repeated.setupWindowObserver()
        await until("second job") { f.jobCount == 2 }
        f.job(1).run()
        await until("blocked add") { f.enteredAdd }
        let oldToken = repeated.observerToken!
        repeated.teardownWindowObserver()
        require(SessionObserverRegistry.lookup(oldToken) == nil, "in-flight token remains live")
        repeated.windowBox = AXElementBox(element: TestWindow(3))
        repeated.setupWindowObserver()
        repeated.generation += 1 // geometry generations cannot invalidate an observer
        await until("third job") { f.jobCount == 3 }
        f.job(2).run()
        await until("new observer attached") { f.sourceCount == 1 && !repeated.compat.isEmpty }
        let newToken = repeated.observerToken!
        f.releaseAdd()
        await until("late resource disposed") { f.removeCount(2) == 1 }
        require(repeated.observerToken == newToken, "late registration replaced new token")
        require(f.sourceCount == 1, "late observer attached to runloop")
        repeated.teardownWindowObserver()
        repeated.teardownWindowObserver()
        await until("new observer cleanup") { f.removeCount(3) == 2 }
        require(f.sourceCount == 0, "local source remained after teardown")

        // Deadline replies nil while add is still inside IPC; the result is swallowed.
        let timeout = WindowSession(4)
        f.blockAdd(4)
        timeout.setupWindowObserver()
        await until("timeout job") { f.jobCount == 4 }
        f.job(3).run()
        await until("timeout IPC") { f.enteredAdd }
        f.job(3).finish(nil)
        await until("deadline teardown") { timeout.observerToken == nil }
        require(timeout.compat.count == 1, "deadline did not enter polling")
        f.releaseAdd()
        await until("deadline late cleanup") { f.removeCount(4) == 1 }
        require(f.sourceCount == 0, "deadline result leaked a runloop source")

        // PID lane invalidation can discard even an already completed registration.
        let released = WindowSession(5)
        released.setupWindowObserver()
        await until("released lane job") { f.jobCount == 5 }
        f.job(4).run(discardResult: true)
        await until("lane result rejected") { released.observerToken == nil }
        await until("lane resource disposed") { f.removeCount(5) == 2 }

        // Remote removal can stall independently: routing/source are already gone,
        // and re-setup is free to use a new element while cleanup waits.
        let cleanup = WindowSession(6)
        cleanup.setupWindowObserver()
        await until("cleanup job") { f.jobCount == 6 }
        f.job(5).run()
        await until("cleanup source attached") { f.sourceCount == 1 }
        f.blockRemove(6)
        let cleanupToken = cleanup.observerToken!
        cleanup.teardownWindowObserver()
        require(f.sourceCount == 0, "teardown waited to remove source")
        require(SessionObserverRegistry.lookup(cleanupToken) == nil, "cleanup token remains live")
        await until("remote cleanup blocked") { f.enteredRemove }
        cleanup.windowBox = AXElementBox(element: TestWindow(7))
        cleanup.setupWindowObserver()
        await until("replacement cleanup job") { f.jobCount == 7 }
        f.job(6).run()
        await until("replacement attached while cleanup blocked") { f.sourceCount == 1 }
        f.releaseRemove()
        await until("old element cleaned") { f.removeCount(6) == 2 }
        cleanup.teardownWindowObserver()
        await until("final cleanup") { f.removeCount(7) == 2 }
        require(f.sourceCount == 0, "final source leak")
        require(SessionObserverRegistry.count == 0, "registry retains released sessions")
        require(!f.ipcOnMain, "AX IPC executed on main thread")
        print("PASS: 5 production observer lifecycle race scenarios; no AX IPC on main thread")
    }
}
