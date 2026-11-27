import XCTest

final class RescueStoreTests: XCTestCase {
    private var tempDir: URL!
    private var store: RescueStore!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RescueStoreTests-\(UUID().uuidString)", isDirectory: true)
        store = RescueStore(directory: tempDir)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func assertSuccess(
        _ result: Result<Void, RescueStore.MutationError>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if case .failure(let error) = result {
            XCTFail("预期写入成功，实际失败: \(error)", file: file, line: line)
        }
    }

    private func makeRecord(windowID: CGWindowID = 42, pid: pid_t = 100, age: TimeInterval = 0) -> RescueRecord {
        RescueRecord(
            bundleID: "com.example.app",
            windowID: windowID,
            pid: pid,
            visibleFrame: CGRect(x: 10, y: 20, width: 300, height: 400),
            safeRestoreOrigin: CGPoint(x: 50, y: 60),
            displayFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            updatedAt: Date().timeIntervalSince1970 - age
        )
    }

    func testUpsertAndLoadRoundtrip() {
        let record = makeRecord()
        assertSuccess(store.upsert(record))
        XCTAssertEqual(store.load(), [record])
    }

    func testUpsertReplacesSameIdentity() {
        store.upsert(makeRecord())
        let updated = makeRecord()
        store.upsert(updated)
        XCTAssertEqual(store.load().count, 1)
    }

    func testRemoveByIdentity() {
        store.upsert(makeRecord(windowID: 1, pid: 100))
        store.upsert(makeRecord(windowID: 2, pid: 100))
        assertSuccess(store.remove(windowID: 1, pid: 100))
        XCTAssertEqual(store.load().map(\.windowID), [2])
    }


    func testMigrateAndRemoveAllReturnSuccess() {
        let old = makeRecord(windowID: 1, pid: 100)
        let migrated = makeRecord(windowID: 2, pid: 100)
        assertSuccess(store.upsert(old))
        assertSuccess(store.migrate(oldWindowID: 1, oldPID: 100, to: migrated))
        XCTAssertEqual(store.load(), [migrated])
        assertSuccess(store.removeAll())
        XCTAssertEqual(store.load(), [])
    }


    func testDurabilityBarrierIsExplicitlyInjectable() {
        var barrierCalls = 0
        let durableStore = RescueStore(
            directory: tempDir,
            durability: .barrierRequired,
            durabilityBarrier: { _ in barrierCalls += 1 }
        )

        assertSuccess(durableStore.upsert(makeRecord()))
        XCTAssertEqual(barrierCalls, 1)
        XCTAssertEqual(durableStore.load().count, 1)
    }

    func testBarrierFailureIsReportedWithoutChangingTypedWriteFailures() {
        let barrierError = NSError(domain: "RescueStoreTests", code: 9)
        let durableStore = RescueStore(
            directory: tempDir,
            durability: .barrierRequired,
            durabilityBarrier: { _ in throw barrierError }
        )

        guard case .failure(.durabilityFailed) = durableStore.upsert(makeRecord()) else {
            return XCTFail("耐久屏障失败必须与普通写入失败区分")
        }
    }

    func testFirstWriteFailureReturnsFailureAndLeavesNoRecord() {
        let error = NSError(domain: "RescueStoreTests", code: 1)
        let failingStore = RescueStore(directory: tempDir, writeData: { _, _ in throw error })

        guard case .failure(.writeFailed) = failingStore.upsert(makeRecord()) else {
            return XCTFail("首次写入和重试都失败时必须返回 typed failure")
        }
        XCTAssertEqual(failingStore.load(), [])
    }

    func testFirstWriteFailureRetriesAndPersistsOnSecondAttempt() {
        let error = NSError(domain: "RescueStoreTests", code: 4)
        var attempts = 0
        let retryingStore = RescueStore(directory: tempDir, writeData: { data, url in
            attempts += 1
            if attempts == 1 { throw error }
            try data.write(to: url, options: .atomic)
        })

        assertSuccess(retryingStore.upsert(makeRecord()))
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(retryingStore.load().count, 1)
    }

    func testExistingFileUpdateFailurePreservesOriginalRecord() {
        let original = makeRecord(windowID: 1)
        assertSuccess(store.upsert(original))
        let error = NSError(domain: "RescueStoreTests", code: 2)
        let failingStore = RescueStore(directory: tempDir, writeData: { _, _ in throw error })

        guard case .failure(.writeFailed) = failingStore.upsert(makeRecord(windowID: 2)) else {
            return XCTFail("更新失败时必须返回 typed failure")
        }
        XCTAssertEqual(store.load(), [original])
    }

    func testDirectoryRecreationFailureReturnsFailure() throws {
        let error = NSError(domain: "RescueStoreTests", code: 3)
        let failingStore = RescueStore(
            directory: tempDir,
            writeData: { _, _ in throw error },
            createDirectory: { _ in throw error }
        )
        try FileManager.default.removeItem(at: tempDir)

        guard case .failure(.directoryRecreationFailed) = failingStore.upsert(makeRecord()) else {
            return XCTFail("目录重建失败时必须返回 typed failure")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("rescue.v1.json").path))
    }


    func testProductionCrashSummaryOmitsRawIPSAndLogTail() throws {
        let entry = CrashReportStore.PendingEntry(
            fingerprint: "abc123",
            kind: "crash",
            bugType: "309",
            appVersion: "1.2.3",
            osVersion: "macOS test",
            firstTimestamp: "2026-09-12T00:00:00Z",
            lastTimestamp: "2026-09-12T00:00:00Z",
            occurrences: 3
        )
        let data = try XCTUnwrap(CrashReportStore.summaryPayload(entry: entry, uploaderVersion: "1.2.3"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(body["fingerprint"] as? String, "abc123")
        XCTAssertEqual(body["occurrences"] as? Int, 3)
        XCTAssertEqual(body["schema_version"] as? Int, 1)
        XCTAssertNil(body["ips"])
        XCTAssertNil(body["log_tail"])
        XCTAssertFalse(String(data: data, encoding: .utf8)?.contains("PRIVATE_RAW_IPS") == true)
    }

    func testStaleRecordsDroppedOnLoad() {
        store.upsert(makeRecord(windowID: 1, age: RescueStore.recordTTL + 60))
        store.upsert(makeRecord(windowID: 2, age: 0))
        XCTAssertEqual(store.load().map(\.windowID), [2])
    }

    func testCorruptFileIsQuarantinedAndLoadReturnsEmpty() throws {
        let original = Data("not json".utf8)
        try original.write(to: tempDir.appendingPathComponent("rescue.v1.json"))

        guard case .corrupt(let reason, let backupURL) = store.loadResult() else {
            return XCTFail("损坏存档必须返回显式状态")
        }
        XCTAssertTrue(reason.contains("解码失败"))
        XCTAssertNotNil(backupURL)
        XCTAssertEqual(store.load(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("rescue.v1.json").path))

        let backups = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("rescue.v1.corrupt-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), original)
    }

    func testUnsupportedVersionIsQuarantinedAndLoadReturnsEmpty() throws {
        let json = #"{"version": 99, "records": []}"#
        let original = Data(json.utf8)
        try original.write(to: tempDir.appendingPathComponent("rescue.v1.json"))

        guard case .unsupportedVersion(let version, let backupURL) = store.loadResult() else {
            return XCTFail("不兼容版本必须返回显式状态")
        }
        XCTAssertEqual(version, 99)
        XCTAssertNotNil(backupURL)
        XCTAssertEqual(store.load(), [])
        let backups = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("rescue.v1.corrupt-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), original)
    }

    func testMutationAfterQuarantineStartsFromCleanStore() throws {
        try Data("not json".utf8).write(to: tempDir.appendingPathComponent("rescue.v1.json"))

        let record = makeRecord()
        assertSuccess(store.upsert(record))

        XCTAssertEqual(store.load(), [record])
        let backups = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("rescue.v1.corrupt-") }
        XCTAssertEqual(backups.count, 1)
    }

    func testUnreadableFileReturnsIOErrorWithoutQuarantineAndFailsClosed() throws {
        try XCTSkipIf(geteuid() == 0, "root 忽略 000 文件权限，无法模拟不可读 I/O 错误")

        let original = makeRecord(windowID: 77, pid: 200)
        assertSuccess(store.upsert(original))

        let fileURL = tempDir.appendingPathComponent("rescue.v1.json")
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o000)],
            ofItemAtPath: fileURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: fileURL.path
            )
        }

        guard case .ioError = store.loadResult() else {
            return XCTFail("不可读文件必须返回 .ioError，不能当作损坏隔离")
        }
        guard case .failure(.readFailed) = store.upsert(makeRecord(windowID: 88, pid: 200)) else {
            return XCTFail("不可读文件写入必须 fail-closed 返回 .readFailed")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let backups = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("rescue.v1.corrupt-") }
        XCTAssertEqual(backups.count, 0, "瞬态 I/O 错误不得隔离原始存档")

        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: fileURL.path
        )
        XCTAssertEqual(store.load(), [original])
    }

    func testHasMatchingRecordValidatesDiskStateFieldsAndMaxAge() throws {
        let now = Date().timeIntervalSince1970
        let record = RescueRecord(
            bundleID: "com.example.app",
            windowID: 55,
            pid: 300,
            visibleFrame: CGRect(x: 10, y: 20, width: 400, height: 500),
            safeRestoreOrigin: CGPoint(x: 40, y: 60),
            displayFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            updatedAt: now
        )
        XCTAssertFalse(store.hasMatchingRecord(record, maxAge: 86400, now: now))

        assertSuccess(store.upsert(record))
        XCTAssertTrue(store.hasMatchingRecord(record, maxAge: 86400, now: now + 60))
        XCTAssertFalse(store.hasMatchingRecord(record, maxAge: 86400, now: now + 86400))

        let shifted = RescueRecord(
            bundleID: record.bundleID,
            windowID: record.windowID,
            pid: record.pid,
            visibleFrame: record.visibleFrame,
            safeRestoreOrigin: CGPoint(x: 99, y: 60),
            displayFrame: record.displayFrame,
            updatedAt: now
        )
        XCTAssertFalse(store.hasMatchingRecord(shifted, maxAge: 86400, now: now + 1))

        // 磁盘文件被删除或损坏时即使曾命中缓存也必须返回 false
        let fileURL = tempDir.appendingPathComponent("rescue.v1.json")
        try FileManager.default.removeItem(at: fileURL)
        XCTAssertFalse(store.hasMatchingRecord(record, maxAge: 86400, now: now + 2))
    }
}
