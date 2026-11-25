import Foundation
import CoreGraphics
import QuartzCore

enum AppLog { static func info(_ text: String) {}; static func warning(_ text: String) {} }
enum SnapGeometry { static let landedTolerance: CGFloat = 4 }
final class QueryFixture: @unchecked Sendable {
    static let shared = QueryFixture()
    private let lock = NSLock()
    private var mocking = false
    private var frame: CGRect?
    private var blocking = false
    private var entered = false
    private var mainIPC = false
    private let release = DispatchSemaphore(value: 0)
    func configure(frame: CGRect?, blocking: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        mocking = true; self.frame = frame; self.blocking = blocking
        entered = false; mainIPC = false
    }
    var hasEntered: Bool { lock.lock(); defer { lock.unlock() }; return entered }
    var ranOnMain: Bool { lock.lock(); defer { lock.unlock() }; return mainIPC }
    func unblock() { release.signal() }
    func nativeMode() { lock.lock(); mocking = false; lock.unlock() }
    func query(_ options: CGWindowListOption, _ window: CGWindowID) -> CFArray? {
        lock.lock()
        let mock = mocking, value = frame, block = blocking
        if mock { entered = true; mainIPC = mainIPC || Thread.isMainThread }
        lock.unlock()
        guard mock else { return CoreGraphics.CGWindowListCopyWindowInfo(options, window) }
        if block { precondition(release.wait(timeout: .now() + 3) == .success, "fixture release missing") }
        guard let value else { return nil }
        return [[kCGWindowBounds as String: ["X": value.minX, "Y": value.minY,
                  "Width": value.width, "Height": value.height]]] as CFArray
    }
}
func CGWindowListCopyWindowInfo(_ options: CGWindowListOption, _ window: CGWindowID) -> CFArray? {
    QueryFixture.shared.query(options, window)
}
enum WindowSurfaces {
    // PRODUCTION_BOUNDS
}
@MainActor final class WindowGeometryDriver {
    private enum SettleExit { case done, aborted }
    // PRODUCTION_GATE
    private static let enhancedUIFloor: TimeInterval = 0.30
    private static let traceEnabled = false
    private var commitEpoch: UInt64 = 1
    var windowID: CGWindowID? = 1
    let tag = "headless"
    private let gate = WriteGate()
    var current = true
    private func logSettleTrace(_ samples: [(CFTimeInterval, CGFloat)]) {}
    func invalidateEpoch() { commitEpoch += 1 }
    func invalidateGate() { gate.invalidate() }
    func settle() async -> String {
        let result = await awaitTargetAppSettle(at: CGPoint(x: 10, y: 10), epoch: commitEpoch,
                                               gate: gate, isCurrent: { self.current })
        switch result { case .done: return "done"; case .aborted: return "aborted" }
    }
    // PRODUCTION_SETTLE
}
@main struct Harness {
    @MainActor static func until(_ predicate: () -> Bool) async {
        for _ in 0..<2000 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        preconditionFailure("settle fixture timed out")
    }
    @MainActor static func testLateSample(_ mutation: (WindowGeometryDriver) -> Void, cancel: Bool = false) async {
        let fixture = QueryFixture.shared, driver = WindowGeometryDriver()
        fixture.configure(frame: CGRect(x: 10, y: 10, width: 500, height: 400), blocking: true)
        let task = Task { await driver.settle() }
        await until { fixture.hasEntered }
        precondition(!fixture.ranOnMain, "WindowServer query ran on the main thread")
        mutation(driver)
        if cancel { task.cancel() }
        fixture.unblock()
        let result = await task.value
        precondition(result == "aborted", "late sample retained authority after invalidation")
    }
    @MainActor static func main() async {
        let fixture = QueryFixture.shared
        await testLateSample { $0.invalidateEpoch() }
        await testLateSample { $0.windowID = 2 }
        await testLateSample { $0.invalidateGate() }
        await testLateSample { $0.current = false }
        await testLateSample({ _ in }, cancel: true)
        fixture.configure(frame: nil)
        var result = await WindowGeometryDriver().settle()
        precondition(result == "done", "unavailable sample did not defer to authoritative read")
        fixture.configure(frame: CGRect(x: 10, y: 10, width: 500, height: 400))
        result = await WindowGeometryDriver().settle()
        precondition(result == "done" && !fixture.ranOnMain, "landed sample failed")
        fixture.nativeMode()
        // Read-only, same-window native comparison. Do not launch, move, focus, or
        // activate an application. Geometry and window identity are never output.
        let list = CoreGraphics.CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        let window = list?.first { ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowNumber as String] as? CGWindowID
        var synchronous: [Double] = [], asynchronous: [Double] = []
        if let window {
            for _ in 0..<30 {
                var began = CACurrentMediaTime()
                _ = WindowSurfaces.bounds(of: window)
                synchronous.append((CACurrentMediaTime() - began) * 1000)
                began = CACurrentMediaTime()
                _ = await WindowSurfaces.boundsAsync(of: window)
                asynchronous.append((CACurrentMediaTime() - began) * 1000)
            }
        }
        let payload: [String: Any] = [
            "schema": "ledge.settle_sampling.benchmark.v1",
            "environment": ProcessInfo.processInfo.operatingSystemVersionString,
            "race_scenarios_passed": 7,
            "scenario": "30 alternating production bounds / boundsAsync reads of the same on-screen window",
            "native_window_available": window != nil,
            "synchronous_ms": synchronous, "asynchronous_total_ms": asynchronous,
            "synchronous_median_ms": synchronous.isEmpty ? 0 : synchronous.sorted()[15],
            "asynchronous_total_median_ms": asynchronous.isEmpty ? 0 : asynchronous.sorted()[15]
        ]
        let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])
        print(String(data: data, encoding: .utf8)!)
    }
}
