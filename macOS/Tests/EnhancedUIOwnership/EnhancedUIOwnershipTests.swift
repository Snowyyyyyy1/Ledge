import ApplicationServices
import XCTest

@MainActor
private final class Signal {
    private var signalled = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        signalled = true
        waiter?.resume()
        waiter = nil
    }

    func wait() async {
        guard !signalled else { return }
        await withCheckedContinuation { waiter = $0 }
    }
}

@MainActor
private final class Pause {
    let entered = Signal()
    private let resumed = Signal()

    func suspend() async {
        entered.signal()
        await resumed.wait()
    }

    func resume() { resumed.signal() }
}

@MainActor
private final class FakeEUI {
    var value = true
    var writes: [Bool] = []
    var nextReadPause: Pause?
    var nextWritePause: (value: Bool, pause: Pause)?
    var readCode = AXError.success
    var writeCode = AXError.success
    var acceptsWrites = true

    func read(_ pid: pid_t) async -> EnhancedUIReading {
        let observed = value
        let pause = nextReadPause
        nextReadPause = nil
        await pause?.suspend()
        return EnhancedUIReading(
            code: readCode, value: readCode == .success ? observed : nil, milliseconds: 0
        )
    }

    func write(_ pid: pid_t, _ value: Bool) async -> AXError {
        writes.append(value)
        if acceptsWrites { self.value = value }
        if let nextWritePause, nextWritePause.value == value {
            self.nextWritePause = nil
            await nextWritePause.pause.suspend()
        }
        return writeCode
    }
}

final class EnhancedUIOwnershipTests: XCTestCase {
    @MainActor
    private func withOwner(
        enabled: Bool = true,
        _ body: @MainActor (EnhancedUIOwnership, FakeEUI, UserDefaults) async -> Void
    ) async {
        await withOwner(isEnabled: { enabled }, body)
    }

    @MainActor
    private func withOwner(
        isEnabled: @escaping @MainActor () -> Bool,
        _ body: @MainActor (EnhancedUIOwnership, FakeEUI, UserDefaults) async -> Void
    ) async {
        let suite = "LedgeEUIOwnershipTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fake = FakeEUI()
        let owner = EnhancedUIOwnership(
            isEnabled: isEnabled,
            read: { await fake.read($0) },
            write: { await fake.write($0, $1) },
            defaults: defaults
        )
        await body(owner, fake, defaults)
        await owner.releaseAll()
    }

    @MainActor
    func testUnacquiredSessionCannotReleaseAnotherSessionsHold() async {
        await withOwner { owner, fake, _ in
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: UUID())
            await owner.release(pid: 42, sessionID: UUID())?.value

            XCTAssertTrue(owner.holdsAnimation(pid: 42))
            XCTAssertFalse(fake.value)
            XCTAssertEqual(fake.writes, [false])
        }
    }

    @MainActor
    func testDuplicateAcquireRequiresOnlyOneRelease() async {
        await withOwner { owner, fake, _ in
            let session = UUID()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            await owner.release(pid: 42, sessionID: session)?.value
            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertTrue(fake.value)
            XCTAssertEqual(fake.writes, [false, true])
        }
    }

    @MainActor
    func testDuplicateReleaseDoesNotConsumeOtherSessionsHold() async {
        await withOwner { owner, fake, _ in
            let first = UUID(), second = UUID()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: first)
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: second)
            await owner.release(pid: 42, sessionID: first)?.value
            await owner.release(pid: 42, sessionID: first)?.value
            XCTAssertTrue(owner.holdsAnimation(pid: 42))
            XCTAssertEqual(fake.writes, [false])
            await owner.release(pid: 42, sessionID: second)?.value
            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertEqual(fake.writes, [false, true])
        }
    }

    @MainActor
    func testReleaseDuringInitialReadDoesNotDisableEUI() async {
        await withOwner { owner, fake, _ in
            let session = UUID(), pause = Pause()
            fake.nextReadPause = pause
            let acquire = Task {
                await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            }
            await pause.entered.wait()
            let cleanup = owner.release(pid: 42, sessionID: session)
            pause.resume()
            await acquire.value
            await cleanup?.value

            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertTrue(fake.value)
            XCTAssertEqual(fake.writes, [])
        }
    }

    @MainActor
    func testReleaseDuringDisableWriteRestoresAfterTheWriteFinishes() async {
        await withOwner { owner, fake, defaults in
            let session = UUID(), pause = Pause()
            fake.nextWritePause = (false, pause)
            let acquire = Task {
                await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            }
            await pause.entered.wait()
            let cleanup = owner.release(pid: 42, sessionID: session)
            pause.resume()
            await acquire.value
            await cleanup?.value

            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertTrue(fake.value)
            XCTAssertEqual(fake.writes, [false, true])
            XCTAssertNil(defaults.stringArray(forKey: "LedgeEnhancedUIRestorePending"))
        }
    }

    @MainActor
    func testAcquireDuringRestoreDoesNotLoseTheNewOwner() async {
        await withOwner { owner, fake, _ in
            let first = UUID(), second = UUID(), pause = Pause()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: first)
            fake.nextWritePause = (true, pause)
            let cleanup = owner.release(pid: 42, sessionID: first)
            await pause.entered.wait()
            let started = Signal()
            let acquire = Task {
                started.signal()
                await owner.acquire(pid: 42, bundleID: "test.app", sessionID: second)
            }
            await started.wait()
            pause.resume()
            await cleanup?.value
            await acquire.value

            XCTAssertTrue(owner.holdsAnimation(pid: 42))
            XCTAssertFalse(fake.value)
            XCTAssertEqual(fake.writes, [false, true, false])
        }
    }

    @MainActor
    func testShutdownDrainsAnInFlightAcquisition() async {
        await withOwner { owner, fake, _ in
            let pause = Pause()
            fake.nextWritePause = (false, pause)
            let acquire = Task {
                await owner.acquire(pid: 42, bundleID: "test.app", sessionID: UUID())
            }
            await pause.entered.wait()
            let started = Signal()
            let shutdown = Task {
                started.signal()
                await owner.releaseAll()
            }
            await started.wait()
            pause.resume()
            await acquire.value
            await shutdown.value

            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertTrue(fake.value)
            XCTAssertEqual(fake.writes, [false, true])
        }
    }

    @MainActor
    func testReleaseDuringReassertWriteRestoresAfterTheWriteFinishes() async {
        await withOwner { owner, fake, _ in
            let session = UUID(), pause = Pause()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            fake.value = true // The target app has re-enabled its EUI.
            fake.nextWritePause = (false, pause)
            let reassert = Task {
                await owner.reassertIfLost(pid: 42, bundleID: "test.app")
            }
            await pause.entered.wait()
            let cleanup = owner.release(pid: 42, sessionID: session)
            pause.resume()
            _ = await reassert.value
            await cleanup?.value

            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertTrue(fake.value)
            XCTAssertEqual(fake.writes, [false, false, true])
        }
    }

    @MainActor
    func testReconcileTracksSettingChanges() async {
        var enabled = false
        await withOwner(isEnabled: { enabled }) { owner, fake, _ in
            let session = UUID()
            await owner.reconcile(pid: 42, bundleID: "test.app", sessionID: session)
            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertEqual(fake.writes, [])

            enabled = true
            await owner.reconcile(pid: 42, bundleID: "test.app", sessionID: session)
            XCTAssertTrue(owner.holdsAnimation(pid: 42))
            XCTAssertFalse(fake.value)
            XCTAssertEqual(fake.writes, [false])

            enabled = false
            await owner.reconcile(pid: 42, bundleID: "test.app", sessionID: session)
            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertTrue(fake.value)
            XCTAssertEqual(fake.writes, [false, true])
        }
    }

    @MainActor
    func testDisabledOwnershipDoesNotWrite() async {
        await withOwner(enabled: false) { owner, fake, _ in
            let session = UUID()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            await owner.release(pid: 42, sessionID: session)?.value
            XCTAssertEqual(fake.writes, [])
            XCTAssertFalse(owner.holdsAnimation(pid: 42))
        }
    }

    @MainActor
    func testAlreadyFalseEUIIsNotRestoredToTrue() async {
        await withOwner { owner, fake, _ in
            fake.value = false
            let session = UUID()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            await owner.release(pid: 42, sessionID: session)?.value
            XCTAssertEqual(fake.writes, [])
            XCTAssertFalse(fake.value)
        }
    }

    @MainActor
    func testSuccessfulReadbackWinsOverSetterError() async {
        await withOwner { owner, fake, _ in
            fake.writeCode = .notImplemented
            let session = UUID()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            XCTAssertTrue(owner.holdsAnimation(pid: 42))
            await owner.release(pid: 42, sessionID: session)?.value
            XCTAssertEqual(fake.writes, [false, true])
            XCTAssertTrue(fake.value)
        }
    }

    @MainActor
    func testFailedReadDoesNotWriteOrClaimOwnership() async {
        await withOwner { owner, fake, _ in
            fake.readCode = .cannotComplete
            let session = UUID()
            await owner.acquire(pid: 42, bundleID: "test.app", sessionID: session)
            await owner.release(pid: 42, sessionID: session)?.value
            XCTAssertFalse(owner.holdsAnimation(pid: 42))
            XCTAssertEqual(fake.writes, [])
        }
    }
}
