import Foundation

// 单实例所有权(PLAN §6)。
//
// 为什么不能按 bundle id 检测进程:两个实例同时启动时,双方都会在对方注册前完成检测,
// 于是**双双通过**——然后同时接管同一批窗口,alpha 与几何互相覆盖,窗口大概率丢。
// 唯一可靠的依据是**原子的跨进程锁**:`flock(LOCK_EX|LOCK_NB)` 由内核裁决,不存在竞态窗口。
//
// 进程被 SIGKILL 或崩溃时内核自动释放,不会留下需要手工清理的陈旧锁——
// 这正是 flock 相对于"写 PID 文件"的价值。

enum InstanceLockAcquireResult: Equatable {
    case acquired
    case alreadyHeld
    case unavailable
}

final class InstanceLock {
    private var fileDescriptor: Int32 = -1
    private let directory: URL
    private let url: URL

    init(directory: URL? = nil, name: String = "instance.lock") {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ledge", isDirectory: true)
        self.directory = base
        self.url = base.appendingPathComponent(name)
        _ = prepareDirectory()
    }

    /// 锁目录可能在启动后才恢复可用(权限修复、挂载恢复、清理工具结束)。
    /// 因此不可把初始化失败缓存成永久状态;每次重试都重新验证目录。
    private func prepareDirectory() -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return true
        } catch {
            AppLog.warning("⚠️ [Lock] 无法准备锁目录 \(directory.path): \(error.localizedDescription)")
            return false
        }
    }

    /// 抢锁并明确报告结果:
    /// - `acquired`:本次调用获得了跨进程所有权,调用方可以接管窗口。
    /// - `alreadyHeld`:本对象已经持有锁,或另一个进程持有锁;调用方不得据此接管。
    /// - `unavailable`:锁路径/文件系统异常,调用方必须 fail-closed,不得接管。
    ///
    /// `flock` 锁在 inode 上,不在路径上。锁文件被清理工具删掉再重建时,打开与
    /// 校验期间可能锁到孤儿 inode;只接受路径仍指向同一 inode 的情况。
    @discardableResult
    func acquire() -> InstanceLockAcquireResult {
        if fileDescriptor >= 0 { return .alreadyHeld }
        guard prepareDirectory() else { return .unavailable }

        for _ in 0..<3 {
            let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            guard fd >= 0 else {
                AppLog.warning("⚠️ [Lock] 打不开锁文件 \(url.path) (errno=\(errno)),按不可用处理")
                return .unavailable
            }

            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let lockError = errno
                close(fd)
                if lockError == EWOULDBLOCK || lockError == EAGAIN {
                    return .alreadyHeld
                }
                AppLog.warning("⚠️ [Lock] 无法锁定文件 \(url.path) (errno=\(lockError)),按不可用处理")
                return .unavailable
            }

            var fdStat = stat()
            var pathStat = stat()
            guard fstat(fd, &fdStat) == 0, stat(url.path, &pathStat) == 0 else {
                let statError = errno
                close(fd)
                AppLog.warning("⚠️ [Lock] 无法校验锁文件 inode \(url.path) (errno=\(statError)),按不可用处理")
                return .unavailable
            }

            if fdStat.st_ino == pathStat.st_ino, fdStat.st_dev == pathStat.st_dev {
                fileDescriptor = fd
                return .acquired
            }

            // 打开与上锁之间路径被换了 inode:这把锁锁了个孤儿,重试。
            close(fd)
        }

        AppLog.warning("⚠️ [Lock] 锁文件 inode 反复变动(有东西在删它?),按不可用处理")
        return .unavailable
    }

    /// 正常退出时显式释放;进程被杀时内核自动释放
    func release() {
        guard fileDescriptor >= 0 else { return }
        flock(fileDescriptor, LOCK_UN)
        close(fileDescriptor)
        fileDescriptor = -1
    }

    var isHeld: Bool { fileDescriptor >= 0 }

    deinit { release() }
}
