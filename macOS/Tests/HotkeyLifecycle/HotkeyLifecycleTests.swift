import AppKit
import XCTest

@MainActor
final class HotkeyPause {
    private(set) var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var resumeWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation { continuation in
            entered = true
            resumeWaiter = continuation
            enteredWaiter?.resume()
            enteredWaiter = nil
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func resume() {
        resumeWaiter?.resume()
        resumeWaiter = nil
    }
}

@MainActor
final class NSRunningApplication {
    static var applications: [pid_t: NSRunningApplication] = [:]
    let processIdentifier: pid_t
    let bundleIdentifier: String?

    init(pid: pid_t, bundleID: String = "com.example.app") {
        processIdentifier = pid
        bundleIdentifier = bundleID
    }
}

@MainActor
final class NSWorkspace {
    static let shared = NSWorkspace()
    var frontmostApplication: NSRunningApplication?
}

@MainActor
final class Bundle {
    static let main = Bundle()
    var bundleIdentifier: String? = "com.example.ledge"
}

func CACurrentMediaTime() -> TimeInterval { 0 }

typealias CGWindowID = Int

struct AXElementBox {
    let element: Int
}

struct WindowProbe {
    let frame: CGRect
}

struct WindowScan {
    let window: (CGWindowID) -> WindowProbe?
}

@MainActor
final class StowToggleWindow {
    static func shouldUndoLastStow(stowedAt: TimeInterval, now: TimeInterval) -> Bool {
        false
    }
}

@MainActor
final class RescueStore {}
@MainActor
final class RescueReplayer {}

@MainActor
final class AppFocusProbe {
    static var pause: HotkeyPause?
    static var resolveCalls = 0

    static func resolveStandardWindow(id: CGWindowID, pid: pid_t) async -> AXElementBox? {
        resolveCalls += 1
        await pause?.suspend()
        return AXElementBox(element: Int(id))
    }
}

@MainActor
enum ScreenGeometry {
    static func boxAX(containing frame: CGRect) -> CGRect? { frame }
    static func stowEdge(windowFrame: CGRect, screen: CGRect) -> SnapEdge? { .left }
}

enum SnapEdge: String { case left, right }

enum FocusOwnership {
    enum Verdict { case usable(CGWindowID), stale(CGWindowID), unusable(CGWindowID?) }
}

@MainActor
final class FakeScan {
    let window: (CGWindowID) -> WindowProbe?
    init(window: @escaping (CGWindowID) -> WindowProbe?) { self.window = window }
}

@MainActor
final class WindowSession {
    enum Placement { case snapped, expanded(SnapEdge), floating; var edge: SnapEdge? { if case .expanded(let e) = self { return e }; if case .snapped = self { return .left }; return nil } }
    enum DetachOutcome { case recovered, stranded, superseded }
    let id = UUID()
    let pid: pid_t = 200
    let bundleID = "com.example.app"
    let tag = "test.window"
    var placement: Placement = .snapped
    var isExpanded: Bool { if case .expanded = placement { return true }; return false }
    var detachPause: HotkeyPause?
    var collapsePause: HotkeyPause?
    var expandPause: HotkeyPause?
    var detachCalls = 0
    var collapseCalls = 0
    var expandCalls = 0
    var generation = 0
    var snapCalls = 0
    var onDetach: (() -> Void)?
    var onCollapse: (() -> Void)?
    var onExpand: (() -> Void)?

    init(pid: pid_t = 200, bundleID: String = "com.example.app", window: AXElementBox = AXElementBox(element: 42), rescueStore: RescueStore = RescueStore()) {}

    func detachInPlace() async -> DetachOutcome {
        detachCalls += 1
        onDetach?()
        await detachPause?.suspend()
        placement = .floating
        return .recovered
    }

    func collapseOrReleasePinned(source: String) async {
        collapseCalls += 1
        onCollapse?()
        await collapsePause?.suspend()
        placement = .snapped
    }

    func collapse() async {
        collapseCalls += 1
        onCollapse?()
        await collapsePause?.suspend()
        placement = .snapped
    }

    func expand(afterReveal: Bool = false) async {
        expandCalls += 1
        onExpand?()
        await expandPause?.suspend()
        placement = .expanded(.left)
    }

    func snap(to edge: SnapEdge, windowFrame: CGRect, screen: CGRect) async -> SnapOutcome {
        snapCalls += 1
        placement = .snapped
        return .snapped
    }

    func indicatorMenu() -> NSMenu? { nil }
    var indicatorOrdinal: Int? { nil }
    var lockedScreenBox: CGRect? { nil }
}

enum SnapOutcome { case snapped, superseded, failed }

enum StowRotation {
    static func next(after: UUID?, ordered: [UUID], eligible: Set<UUID>) -> UUID? {
        guard let first = ordered.first else { return nil }
        guard let after, let index = ordered.firstIndex(of: after) else { return first }
        return ordered[(index + 1) % ordered.count]
    }
}

@MainActor
final class SessionCoordinator {
    var started = true
    var isShuttingDown = false
    var isSystemSleeping = false
    var lifecycleEpoch: UInt64 = 0
    var sessions: [UUID: WindowSession] = [:]
    var windowIndex: [CGWindowID: UUID] = [:]
    var lastHotkeyStow: (id: UUID, at: TimeInterval)?
    var temporarySessionIDs: Set<UUID> = []
    var rotationCursor: UUID?
    var allowedBundleIDs: Set<String> = []
    var scanOwnershipEffect: HotkeyPause?
    var scanResult: (WindowScan, FocusOwnership.Verdict)?
    var groupRefreshes = 0
    var removed: [UUID] = []
    var wired: [UUID] = []
    var strandedRetries = 0
    let rescueStore = RescueStore()
    let rescueReplayer = RescueReplayer()

    func scanOwnership(pid: pid_t) async -> (WindowScan, FocusOwnership.Verdict)? {
        await scanOwnershipEffect?.suspend()
        return scanResult
    }

    func wireSession(_ session: WindowSession) { wired.append(session.id) }
    func removeSession(_ session: WindowSession) {
        sessions.removeValue(forKey: session.id)
        removed.append(session.id)
    }
    func refreshEdgeGroups() { groupRefreshes += 1 }
    func retryStranded(count: Int, context: String) { strandedRetries += count }
    func orderedStowSessions() -> [WindowSession] {
        sessions.values.filter { $0.placement.edge != nil }
    }
}

enum AppDisplay {
    static func name(for bundleID: String) -> String { bundleID }
}

func hotkeyLifecycleTrace(_ message: @autoclosure () -> String) {}

enum AppLog {
    static func info(_ message: String) {}
    static func warning(_ message: String) {}
}

@MainActor
final class HotkeyLifecycleTests: XCTestCase {
    private func reset() -> SessionCoordinator {
        let coordinator = SessionCoordinator()
        NSWorkspace.shared.frontmostApplication = NSRunningApplication(pid: 200)
        AppFocusProbe.pause = nil
        AppFocusProbe.resolveCalls = 0
        return coordinator
    }

    private func beginSleep(_ coordinator: SessionCoordinator) {
        coordinator.isSystemSleeping = true
        coordinator.lifecycleEpoch &+= 1
    }

    private func endSleep(_ coordinator: SessionCoordinator) {
        coordinator.isSystemSleeping = false
    }

    func testHealthyStowCreatesOneSession() async {
        let coordinator = reset()
        let session = WindowSession()
        coordinator.scanResult = (
            WindowScan(window: { _ in WindowProbe(frame: CGRect(x: 10, y: 10, width: 100, height: 100)) }),
            .usable(42)
        )
        let task = Task { coordinator.stowFrontmostWindow() }
        await task.value
        // Let the production Task spawned by the method run to completion.
        await Task.yield(); await Task.yield()
        XCTAssertEqual(coordinator.sessions.count, 1)
        XCTAssertEqual(coordinator.wired.count, 1)
        _ = session
    }

    func testStowScanRaceDoesNotCreateOrReleaseAfterSleepWakeSamePID() async {
        let coordinator = reset()
        let existing = WindowSession()
        existing.placement = .snapped
        coordinator.sessions[existing.id] = existing
        coordinator.windowIndex[42] = existing.id
        let pause = HotkeyPause()
        coordinator.scanOwnershipEffect = pause
        coordinator.scanResult = (
            WindowScan(window: { _ in WindowProbe(frame: CGRect(x: 10, y: 10, width: 100, height: 100)) }),
            .usable(42)
        )
        coordinator.stowFrontmostWindow()
        await pause.waitUntilEntered()
        beginSleep(coordinator)
        endSleep(coordinator)
        pause.resume()
        await Task.yield(); await Task.yield()
        XCTAssertEqual(coordinator.sessions.count, 1)
        XCTAssertEqual(existing.detachCalls, 0)
        XCTAssertTrue(coordinator.removed.isEmpty)
    }

    func testStowResolutionRaceDoesNotCreateAfterSleepWakeSamePID() async {
        let coordinator = reset()
        let pause = HotkeyPause()
        coordinator.scanResult = (
            WindowScan(window: { _ in WindowProbe(frame: CGRect(x: 10, y: 10, width: 100, height: 100)) }),
            .stale(42)
        )
        AppFocusProbe.pause = pause
        coordinator.stowFrontmostWindow()
        await pause.waitUntilEntered()
        beginSleep(coordinator)
        endSleep(coordinator)
        pause.resume()
        await Task.yield(); await Task.yield()
        XCTAssertTrue(coordinator.sessions.isEmpty)
        XCTAssertEqual(coordinator.wired.count, 0)
        XCTAssertEqual(AppFocusProbe.resolveCalls, 1)
    }

    func testStowExistingDetachCompletionAfterSleepDoesNotRemoveSession() async {
        let coordinator = reset()
        let existing = WindowSession()
        existing.placement = .snapped
        coordinator.sessions[existing.id] = existing
        coordinator.windowIndex[42] = existing.id
        let pause = HotkeyPause()
        coordinator.scanResult = (
            WindowScan(window: { _ in WindowProbe(frame: CGRect(x: 10, y: 10, width: 100, height: 100)) }),
            .usable(42)
        )
        existing.detachPause = pause
        coordinator.stowFrontmostWindow()
        await Task.yield(); await Task.yield()
        await pause.waitUntilEntered()
        beginSleep(coordinator)
        endSleep(coordinator)
        pause.resume()
        await Task.yield(); await Task.yield()
        XCTAssertEqual(existing.detachCalls, 1)
        XCTAssertNotNil(coordinator.sessions[existing.id])
        XCTAssertTrue(coordinator.removed.isEmpty)
    }

    func testHealthyHotkeyCollapsesThenExpandsNext() async {
        let coordinator = reset()
        let first = WindowSession(), second = WindowSession()
        first.placement = .expanded(.left)
        second.placement = .snapped
        coordinator.sessions[first.id] = first
        coordinator.sessions[second.id] = second
        coordinator.rotationCursor = first.id
        coordinator.handleHotkey()
        await Task.yield(); await Task.yield(); await Task.yield()
        XCTAssertEqual(first.collapseCalls, 1)
        XCTAssertEqual(second.expandCalls, 1)
    }

    func testHotkeySleepDuringCollapseDoesNotExpandNext() async {
        let coordinator = reset()
        let first = WindowSession(), second = WindowSession()
        first.placement = .expanded(.left)
        second.placement = .snapped
        let pause = HotkeyPause()
        first.collapsePause = pause
        coordinator.sessions[first.id] = first
        coordinator.sessions[second.id] = second
        coordinator.handleHotkey()
        await pause.waitUntilEntered()
        beginSleep(coordinator)
        endSleep(coordinator)
        pause.resume()
        await Task.yield(); await Task.yield()
        XCTAssertEqual(first.collapseCalls, 1)
        XCTAssertEqual(second.expandCalls, 0)
    }

    func testHealthyMenuToggleExecutesCurrentSession() async {
        let coordinator = reset()
        let session = WindowSession()
        session.placement = .snapped
        coordinator.sessions[session.id] = session
        coordinator.toggleFromMenu(sessionID: session.id)
        await Task.yield(); await Task.yield()
        XCTAssertEqual(session.expandCalls, 1)
    }

    func testMenuTaskQueuedBeforeSleepDoesNotExecuteAfterWake() async {
        let coordinator = reset()
        let session = WindowSession()
        session.placement = .snapped
        coordinator.sessions[session.id] = session
        coordinator.toggleFromMenu(sessionID: session.id)
        beginSleep(coordinator)
        endSleep(coordinator)
        await Task.yield(); await Task.yield()
        XCTAssertEqual(session.expandCalls, 0)
        XCTAssertEqual(session.collapseCalls, 0)
    }

    func testFreshMenuActionAfterWakeStillExecutes() async {
        let coordinator = reset()
        let session = WindowSession()
        session.placement = .snapped
        coordinator.sessions[session.id] = session
        beginSleep(coordinator)
        endSleep(coordinator)
        coordinator.toggleFromMenu(sessionID: session.id)
        await Task.yield(); await Task.yield()
        XCTAssertEqual(session.expandCalls, 1)
    }
}
