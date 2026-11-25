import XCTest

final class UpdateHandoffStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateHandoffStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeRecord(
        windowID: CGWindowID = 42,
        updatedAt: TimeInterval = 1_000,
        placement: UpdateHandoffPlacement = .snapped,
        isTemporary: Bool = false
    ) -> UpdateHandoffRecord {
        UpdateHandoffRecord(
            bundleID: "com.example.app",
            windowID: windowID,
            pid: 100,
            edge: .left,
            placement: placement,
            isPinned: placement == .expanded,
            screenFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            windowSize: CGSize(width: 800, height: 600),
            snappedY: 120,
            visibleFrame: CGRect(x: 40, y: 120, width: 800, height: 600),
            updatedAt: updatedAt,
            isTemporary: isTemporary
        )
    }

    private func assertSuccess(
        _ result: Result<Void, UpdateHandoffStore.MutationError>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if case .failure(let error) = result {
            XCTFail("预期写入成功，实际失败: \(error)", file: file, line: line)
        }
    }

    func testRoundtripPreservesPlacementAndTemporaryFlag() {
        let store = UpdateHandoffStore(directory: tempDir, now: { 1_000 })
        let record = makeRecord(placement: .expanded, isTemporary: true)

        assertSuccess(store.save([record]))

        guard case .records(let records) = store.loadResult() else {
            return XCTFail("应读取到有效接力记录")
        }
        XCTAssertEqual(records, [record])
    }

    func testLoadFiltersExpiredRecordsWithoutTouchingFreshRecords() {
        let store = UpdateHandoffStore(directory: tempDir, now: { 1_000 })
        let stale = makeRecord(windowID: 1, updatedAt: 1_000 - UpdateHandoffStore.recordTTL - 1)
        let fresh = makeRecord(windowID: 2, updatedAt: 1_000 - UpdateHandoffStore.recordTTL + 1)
        let future = makeRecord(windowID: 3, updatedAt: 1_001)

        assertSuccess(store.save([stale, fresh, future]))

        XCTAssertEqual(store.load().map(\.windowID), [fresh.windowID])
    }

    func testRemoveConsumesOnlyMatchingIdentity() {
        let store = UpdateHandoffStore(directory: tempDir, now: { 1_000 })
        let first = makeRecord(windowID: 1)
        let second = makeRecord(windowID: 2)
        assertSuccess(store.save([first, second]))

        assertSuccess(store.remove(first))

        XCTAssertEqual(store.load(), [second])
    }

    func testCorruptPayloadIsQuarantined() throws {
        let store = UpdateHandoffStore(directory: tempDir, now: { 1_000 })
        let file = tempDir.appendingPathComponent("update-handoff.v1.json")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: file)

        guard case .corrupt(_, let backupURL) = store.loadResult() else {
            return XCTFail("损坏文件必须返回 corrupt")
        }
        XCTAssertNotNil(backupURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL!.path))
    }

    func testWriteRetriesAfterFirstFailure() {
        var attempts = 0
        let error = NSError(domain: "UpdateHandoffStoreTests", code: 1)
        let store = UpdateHandoffStore(
            directory: tempDir,
            writeData: { data, url in
                attempts += 1
                if attempts == 1 { throw error }
                try data.write(to: url)
            },
            now: { 1_000 }
        )

        assertSuccess(store.save([makeRecord()]))
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(store.load().count, 1)
    }
}
