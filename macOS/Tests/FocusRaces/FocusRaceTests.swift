import ApplicationServices
import XCTest

final class FocusRaceTests: XCTestCase {
    @MainActor
    private func reset() -> WindowSession {
        let session = WindowSession()
        NSRunningApplication.applications = [
            200: NSRunningApplication(pid: 200),
            300: NSRunningApplication(pid: 300),
            400: NSRunningApplication(pid: 400, bundleID: "com.apple.dock"),
        ]
        NSRunningApplication.activations = []
        NSWorkspace.shared.frontmostApplication = NSRunningApplication.applications[200]
        AXExecutor.shared.pause = nil
        AXExecutor.shared.writes = []
        AXExecutor.shared.writeResult = .success
        AXExecutor.shared.afterMain = nil
        AXExecutor.shared.lastGate = nil
        AppFocusProbe.resolve = { id, _ in AXElementBox(element: Int(id)) }
        return session
    }

    @MainActor
    private func checkFailedProbe(
        resolving: Bool,
        invalidate: (WindowSession, SessionCoordinator) -> Void
    ) async {
        let session = reset()
        let coordinator = SessionCoordinator()
        let pause = Pause()
        coordinator.scan = { _ in
            if resolving { return (0, .stale(usable: 42)) }
            await pause.suspend()
            return nil
        }
        if resolving {
            AppFocusProbe.resolve = { _, _ in
                await pause.suspend()
                return nil
            }
        }
        let snapshot = FrontYieldPolicy.HandoffSnapshot(
            stowedPID: session.pid, history: [], activationEpoch: coordinator.activationEpoch
        )
        let task = Task { await coordinator.handOffKeyboard(from: session, snapshot: snapshot) }
        await pause.waitUntilEntered()
        invalidate(session, coordinator)
        pause.resume()
        await task.value
        XCTAssertEqual(NSRunningApplication.activations, [])
        XCTAssertEqual(AXExecutor.shared.writes, [])
    }

    @MainActor
    func testFailedScanCannotActivateDockAfterExternalActivation() async {
        await checkFailedProbe(resolving: false) { _, coordinator in
            coordinator.activationEpoch += 1
            NSWorkspace.shared.frontmostApplication = NSRunningApplication.applications[300]
        }
    }

    @MainActor
    func testFailedResolutionCannotActivateDockAfterExternalActivation() async {
        await checkFailedProbe(resolving: true) { _, coordinator in
            coordinator.activationEpoch += 1
            NSWorkspace.shared.frontmostApplication = NSRunningApplication.applications[300]
        }
    }

    @MainActor
    func testFailedScanCannotActivateDockAfterSessionGenerationChanges() async {
        await checkFailedProbe(resolving: false) { session, _ in session.generation += 1 }
    }

    @MainActor
    func testFailedResolutionCannotActivateDockAfterSessionGenerationChanges() async {
        await checkFailedProbe(resolving: true) { session, _ in session.generation += 1 }
    }

    @MainActor
    func testFailedScanChecksFrontmostEvenBeforeActivationNotification() async {
        await checkFailedProbe(resolving: false) { _, _ in
            NSWorkspace.shared.frontmostApplication = NSRunningApplication.applications[300]
        }
    }

    @MainActor
    func testFailedResolutionChecksEpochEvenIfOriginalAppIsFrontmostAgain() async {
        await checkFailedProbe(resolving: true) { _, coordinator in coordinator.activationEpoch += 1 }
    }

    @MainActor
    func testUnchangedFailedScanStillFallsBackToDock() async {
        let session = reset()
        let coordinator = SessionCoordinator()
        let snapshot = FrontYieldPolicy.HandoffSnapshot(stowedPID: 200, history: [], activationEpoch: 0)
        await coordinator.handOffKeyboard(from: session, snapshot: snapshot)
        XCTAssertEqual(NSRunningApplication.activations, [400])
    }

    @MainActor
    func testUnchangedFailedResolutionStillFallsBackToDock() async {
        let session = reset()
        let coordinator = SessionCoordinator()
        coordinator.scan = { _ in (0, .stale(usable: 42)) }
        AppFocusProbe.resolve = { _, _ in nil }
        let snapshot = FrontYieldPolicy.HandoffSnapshot(stowedPID: 200, history: [], activationEpoch: 0)
        await coordinator.handOffKeyboard(from: session, snapshot: snapshot)
        XCTAssertEqual(NSRunningApplication.activations, [400])
    }

    @MainActor
    func testFailedFocusAfterOurCandidateActivationStillFallsBackToDock() async {
        let session = reset()
        let coordinator = SessionCoordinator()
        coordinator.scan = { pid in
            (0, pid == 200 ? .unusable(reported: nil) : .stale(usable: 42))
        }
        AXExecutor.shared.writeResult = .failure
        let snapshot = FrontYieldPolicy.HandoffSnapshot(stowedPID: 200, history: [300], activationEpoch: 0)
        await coordinator.handOffKeyboard(from: session, snapshot: snapshot)
        XCTAssertEqual(NSRunningApplication.activations, [300, 400])
    }

    @MainActor
    func testHealthyCandidateStillReceivesHandoff() async {
        let session = reset()
        let coordinator = SessionCoordinator()
        coordinator.scan = { pid in
            (0, pid == 200 ? .unusable(reported: nil) : .usable(42))
        }
        let snapshot = FrontYieldPolicy.HandoffSnapshot(stowedPID: 200, history: [300], activationEpoch: 0)
        await coordinator.handOffKeyboard(from: session, snapshot: snapshot)
        XCTAssertEqual(NSRunningApplication.activations, [300])
    }

    @MainActor
    func testQueuedExpandFocusIsCancelledByNewSessionGeneration() async {
        let session = reset()
        let pause = Pause()
        AXExecutor.shared.pause = pause
        let task = Task { await session.finishExpandFocus() }
        await pause.waitUntilEntered()
        session.generation += 1
        session.activeExpand = nil
        pause.resume()
        await task.value
        XCTAssertEqual(AXExecutor.shared.writes, [])
    }

    @MainActor
    func testGenerationChangeBetweenSettersSkipsFocusedSetter() async {
        let session = reset()
        AXExecutor.shared.afterMain = { session.generation += 1 }
        await session.finishExpandFocus()
        XCTAssertEqual(AXExecutor.shared.writes, [kAXMainAttribute])
        AXExecutor.shared.afterMain = nil
    }

    @MainActor
    func testCurrentExpandFocusWritesBothSettersAndClosesGate() async {
        let session = reset()
        await session.finishExpandFocus()
        XCTAssertEqual(AXExecutor.shared.writes, [kAXMainAttribute, kAXFocusedAttribute])
        XCTAssertNotNil(AXExecutor.shared.lastGate)
        XCTAssertEqual(AXExecutor.shared.lastGate?.isActive, false)
    }

    @MainActor
    func testExpandFocusStillSkipsAnotherFrontmostApplication() async {
        let session = reset()
        NSWorkspace.shared.frontmostApplication = NSRunningApplication.applications[300]
        await session.finishExpandFocus()
        XCTAssertEqual(AXExecutor.shared.writes, [])
    }
    @MainActor
    func testActivationResolutionDoesNotCrossDeviceSleepEpoch() async {
        let session = reset(), c = SessionCoordinator(), pause = Pause()
        c.sessions[1] = session
        c.scan = { _ in (0, .stale(usable: 42)) }
        AppFocusProbe.resolve = { _, _ in await pause.suspend(); return AXElementBox(element: 42) }
        let task = Task { await c.runActivationForTest() }
        await pause.waitUntilEntered()
        c.lifecycleEpoch += 1
        c.lifecycleFocusGate.invalidate()
        pause.resume(); await task.value
        XCTAssertTrue(AXExecutor.shared.writes.isEmpty)
        XCTAssertTrue(NSRunningApplication.activations.isEmpty)
    }

    @MainActor
    func testActivationQueuedFocusDoesNotCrossDeviceSleepGate() async {
        let session = reset(), c = SessionCoordinator(), pause = Pause()
        c.sessions[1] = session
        c.scan = { _ in (0, .stale(usable: 42)) }
        AXExecutor.shared.pause = pause
        let task = Task { await c.runActivationForTest() }
        await pause.waitUntilEntered()
        c.lifecycleEpoch += 1
        c.lifecycleFocusGate.invalidate()
        pause.resume(); await task.value
        XCTAssertTrue(AXExecutor.shared.writes.isEmpty)
    }

    @MainActor
    func testActivationFocusWithoutSleepStillWrites() async {
        let session = reset(), c = SessionCoordinator()
        c.sessions[1] = session
        c.scan = { _ in (0, .stale(usable: 42)) }
        await c.runActivationForTest()
        XCTAssertEqual(AXExecutor.shared.writes.count, 2)
    }

}
