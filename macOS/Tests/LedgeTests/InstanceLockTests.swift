import XCTest

// 单实例所有权(PLAN §6)。
// flock 的语义是**跨进程**的,同进程内重复 flock 同一文件不会失败——
// 所以真正的互斥必须开子进程验证,同进程断言只能覆盖生命周期管理。
final class InstanceLockTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LedgeLockTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testAcquireSucceedsOnFreshLock() {
        let lock = InstanceLock(directory: directory)
        XCTAssertEqual(lock.acquire(), .acquired)
        XCTAssertTrue(lock.isHeld)
        lock.release()
        XCTAssertFalse(lock.isHeld)
    }

    func testAcquireIsIdempotentAndReportsAlreadyHeld() {
        let lock = InstanceLock(directory: directory)
        XCTAssertEqual(lock.acquire(), .acquired)
        XCTAssertEqual(lock.acquire(), .alreadyHeld)
        XCTAssertTrue(lock.isHeld)
        lock.release()
    }

    func testReleaseAllowsReacquire() {
        let lock = InstanceLock(directory: directory)
        XCTAssertEqual(lock.acquire(), .acquired)
        lock.release()
        XCTAssertEqual(lock.acquire(), .acquired, "释放后应能重新抢到")
        lock.release()
    }

    func testReleaseWithoutAcquireIsSafe() {
        let lock = InstanceLock(directory: directory)
        lock.release()
        XCTAssertFalse(lock.isHeld)
        XCTAssertEqual(lock.acquire(), .acquired)
        lock.release()
    }

    func testUnavailableDirectoryFailsClosed() {
        let notADirectory = directory.appendingPathComponent("not-a-directory")
        FileManager.default.createFile(atPath: notADirectory.path, contents: Data())
        let lock = InstanceLock(directory: notADirectory)
        XCTAssertEqual(lock.acquire(), .unavailable)
        XCTAssertFalse(lock.isHeld)
    }

    func testRepeatedUnavailableAcquireNeverClaimsOwnership() {
        let notADirectory = directory.appendingPathComponent("not-a-directory")
        FileManager.default.createFile(atPath: notADirectory.path, contents: Data())
        let lock = InstanceLock(directory: notADirectory)

        for _ in 0..<3 {
            XCTAssertEqual(lock.acquire(), .unavailable)
            XCTAssertFalse(lock.isHeld, "不可用结果不能让重试路径误认为已获得所有权")
        }
    }

    func testUnavailableDirectoryCanRecoverForLaterAcquire() throws {
        let notADirectory = directory.appendingPathComponent("recoverable")
        FileManager.default.createFile(atPath: notADirectory.path, contents: Data())
        let lock = InstanceLock(directory: notADirectory)
        XCTAssertEqual(lock.acquire(), .unavailable)
        XCTAssertFalse(lock.isHeld)

        try FileManager.default.removeItem(at: notADirectory)
        try FileManager.default.createDirectory(at: notADirectory, withIntermediateDirectories: false)
        XCTAssertEqual(lock.acquire(), .acquired, "目录恢复后重试应能重新建立锁")
        lock.release()
    }

    /// 真正的互斥判据:另一个**进程**持锁时本进程必须抢不到。
    /// 用 /bin/sh + flock 不可移植(macOS 无 flock(1)),所以借 Swift 起子进程跑同一逻辑不现实;
    /// 这里直接用 shell 的 open+flock 语义替代——用 perl 的 flock 内建,macOS 自带。
    func testSecondProcessCannotAcquire() throws {
        let lockPath = directory.appendingPathComponent("instance.lock").path
        let script = """
        open(my $fh, '>', '\(lockPath)') or exit 2;
        flock($fh, 2 | 4) or exit 3;   # LOCK_EX | LOCK_NB
        print "locked\\n";
        $| = 1;
        sleep 30;
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        defer { process.terminate() }

        let handle = pipe.fileHandleForReading
        let deadline = Date().addingTimeInterval(5)
        var acquiredByChild = false
        while Date() < deadline {
            let data = handle.availableData
            if String(data: data, encoding: .utf8)?.contains("locked") == true {
                acquiredByChild = true
                break
            }
        }
        try XCTSkipUnless(acquiredByChild, "子进程未能持锁,跳过(环境限制)")

        let lock = InstanceLock(directory: directory)
        XCTAssertEqual(lock.acquire(), .alreadyHeld, "另一进程持锁时必须报告 alreadyHeld")
        XCTAssertFalse(lock.isHeld)
    }
}
