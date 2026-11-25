import CoreGraphics
import XCTest

@MainActor
final class WindowPresenceTests: XCTestCase {
    private func row(pid: Any = NSNumber(value: 100), id: Any = NSNumber(value: 42)) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: id]
    }

    private func presence(_ rows: NSArray?) -> WindowSurfaces.Presence {
        WindowServerStub.shared.set(all: rows)
        let result = WindowSurfaces.presence(windowID: 42, pid: 100)
        let expectedReads = rows?.count == 0 ? 2 : 1
        XCTAssertEqual(WindowServerStub.shared.readCount, expectedReads, "Must use the intercepted CG transport")
        return result
    }

    func testUnavailableCensusIsNotAbsence() {
        XCTAssertEqual(presence(nil), .unavailable)
        XCTAssertEqual(presence(["invalid row"] as NSArray), .unavailable)
    }

    func testRepeatedEmptyCensusIsUnavailable() {
        XCTAssertEqual(presence([]), .unavailable)
    }

    func testOnScreenEmptyCensusIsConfirmedBeforeReturningEmpty() {
        WindowServerStub.shared.set(all: [])
        guard case .available(let ids) = WindowSurfaces.onScreenWindowIDsResult() else {
            return XCTFail("A repeated empty census is a valid empty result")
        }
        XCTAssertTrue(ids.isEmpty)
        XCTAssertEqual(WindowServerStub.shared.readCount, 2)
    }

    func testPresenceNeedsOnlyIdentityNotGeometryLayerOrOnScreenFlag() {
        XCTAssertEqual(presence([row()]), .present)
        var nonNormal = row()
        nonNormal[kCGWindowLayer as String] = 7
        nonNormal[kCGWindowBounds as String] = "unavailable"
        nonNormal[kCGWindowIsOnscreen as String] = false
        XCTAssertEqual(presence([nonNormal]), .present)
    }

    func testIdentityMustMatchBothPIDAndWindowID() {
        XCTAssertEqual(presence([row(pid: NSNumber(value: 101)), row(id: NSNumber(value: 43))]), .absent)
    }

    func testIncompletePotentialTargetCannotEstablishAbsence() {
        XCTAssertEqual(presence([[kCGWindowOwnerPID as String: 100]]), .unavailable)
        XCTAssertEqual(presence([[kCGWindowNumber as String: 42]]), .unavailable)
        XCTAssertEqual(presence([row(pid: "invalid")]), .unavailable)
        XCTAssertEqual(presence([row(id: "invalid")]), .unavailable)
        XCTAssertEqual(presence([[:]]), .unavailable)
    }

    func testKnownOtherIdentityCanExcludeMalformedUnrelatedRow() {
        XCTAssertEqual(presence([[kCGWindowOwnerPID as String: 101]]), .absent)
        XCTAssertEqual(presence([[kCGWindowNumber as String: 43]]), .absent)
    }

    func testPositiveIdentityWinsOverIncompleteRowsInEitherOrder() {
        XCTAssertEqual(presence([[:], row()]), .present)
        XCTAssertEqual(presence([row(), [:]]), .present)
    }

    func testUnavailableAuditRetainsSessionAndRequestsExistingCompatPolling() async {
        WindowServerStub.shared.set(all: nil)
        let session = WindowSession()
        let verdict = await session.auditSnappedGeometry(systemSettled: true)
        guard case .skipped = verdict else { return XCTFail("Must defer unavailable census") }
        XCTAssertTrue(session.releaseRequests.isEmpty)
        XCTAssertTrue(session.needsCompatPolling)
        XCTAssertFalse(session.invisibleReported, "Unknown is not confirmed invisible")
        XCTAssertEqual(WindowServerStub.shared.readCount, 2)
    }

    func testMalformedAuditCensusRetainsSession() async {
        WindowServerStub.shared.set(all: [[kCGWindowOwnerPID as String: 100]])
        let session = WindowSession()
        _ = await session.auditSnappedGeometry(systemSettled: true)
        XCTAssertTrue(session.releaseRequests.isEmpty)
        XCTAssertTrue(session.needsCompatPolling)
    }

    func testPresentButInvisibleAuditHidesIndicatorWithoutReleasing() async {
        WindowServerStub.shared.set(all: [row()])
        let session = WindowSession()
        _ = await session.auditSnappedGeometry(systemSettled: true)
        XCTAssertTrue(session.releaseRequests.isEmpty)
        XCTAssertTrue(session.invisibleReported)
        XCTAssertEqual(session.indicator.hideCount, 1)
    }

    func testSettlingAbsenceThenPresentDoesNotRelease() async {
        WindowServerStub.shared.set(all: [])
        let session = WindowSession()
        let verdict = await session.auditSnappedGeometry(systemSettled: false)
        guard case .skipped = verdict else { return XCTFail("Settling must defer disappearance") }
        XCTAssertTrue(session.releaseRequests.isEmpty)
        WindowServerStub.shared.set(all: [row()])
        _ = await session.auditSnappedGeometry(systemSettled: true)
        XCTAssertTrue(session.releaseRequests.isEmpty)
    }

    func testSettledAbsenceDeletesOnlyForLiveOwner() async {
        for alive in [true, false] {
            WindowServerStub.shared.set(all: [[
                kCGWindowOwnerPID as String: NSNumber(value: 101),
                kCGWindowNumber as String: NSNumber(value: 43)
            ]])
            let session = WindowSession()
            session.ownerAlive = alive
            let verdict = await session.auditSnappedGeometry(systemSettled: true)
            guard case .windowGone = verdict else { return XCTFail("Confirmed absence must release") }
            XCTAssertEqual(session.releaseRequests, [alive])
        }
    }

    func testUnavailableThenHealthyGeometryResumesAuditAndExitsCompatPolling() async {
        let session = WindowSession()
        WindowServerStub.shared.set(all: nil)
        _ = await session.auditSnappedGeometry(systemSettled: true)
        var visible = row()
        visible[kCGWindowBounds as String] = ["X": CGFloat(-499), "Y": CGFloat(100), "Width": CGFloat(500), "Height": CGFloat(400)]
        WindowServerStub.shared.set(all: [row()], including: [visible])
        for _ in 0..<WindowSession.compatExitStreak {
            let verdict = await session.auditSnappedGeometry(systemSettled: true)
            guard case .ok = verdict else { return XCTFail("Healthy geometry must resume audit") }
        }
        XCTAssertFalse(session.needsCompatPolling)
        XCTAssertTrue(session.releaseRequests.isEmpty)
    }

    func testAXRecoverySuspensionStillSkipsAllCGReads() async {
        WindowServerStub.shared.set(all: [])
        let session = WindowSession()
        session.isAwaitingAXRecovery = true
        _ = await session.auditSnappedGeometry(systemSettled: true)
        XCTAssertEqual(WindowServerStub.shared.readCount, 0)
        XCTAssertTrue(session.releaseRequests.isEmpty)
    }
}
