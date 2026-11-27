import Darwin
import Foundation
import CoreGraphics

// 崩溃救援记录(SPEC §8):先记录后隐藏;versioned Codable + 原子写。
// 身份匹配策略(PID/windowID 重用、App 重启、显示器拓扑变化)在重放器中实施,存储层只负责保真。

struct RescueRecord: Codable, Equatable {
    let bundleID: String
    let windowID: CGWindowID
    let pid: pid_t
    let visibleFrame: CGRect          // 隐藏前的可见 frame(AX 左上原点坐标系)
    let safeRestoreOrigin: CGPoint    // 兜底恢复位置(保证在屏内)
    let displayFrame: CGRect          // 当时所在显示器 frame(拓扑变化检测用)
    let updatedAt: TimeInterval       // Unix 时间;重放时按 TTL 丢弃陈旧记录
}

struct RescuePayload: Codable {
    let version: Int
    let records: [RescueRecord]
}

final class RescueStore: @unchecked Sendable {
    static let currentVersion = 1
    /// 超过 TTL 的记录视为陈旧,重放时丢弃(App 早已重启或窗口早已不存在)
    static let recordTTL: TimeInterval = 7 * 24 * 3600

    private struct FileFingerprint: Equatable {
        let inode: UInt64
        let size: Int64
        let mode: mode_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var cachedSnapshot: (fingerprint: FileFingerprint, records: [RescueRecord])?
    private let writeData: (Data, URL) throws -> Void
    private let createDirectory: (URL) throws -> Void
    private let durability: DurabilityPolicy
    private let durabilityBarrier: ((URL) throws -> Void)?

    enum LoadResult {
        case missing
        case records([RescueRecord])
        case corrupt(reason: String, backupURL: URL?)
        case unsupportedVersion(Int, backupURL: URL?)
        case ioError(reason: String)
    }

    private enum PayloadReadResult {
        case missing
        case valid(RescuePayload)
        case invalid(reason: String)
        case unsupportedVersion(Int)
        case ioError(reason: String)
    }

    enum DurabilityPolicy: Equatable {
        /// Atomic replacement protects against torn writes, but does not claim
        /// that the replacement has reached stable storage.
        case atomicOnly
        /// The caller supplies the barrier so a future background writer can
        /// choose the appropriate fsync/fcntl strategy without hiding a
        /// blocking syscall in this synchronous API.
        case barrierRequired
    }

    enum MutationError: Error, Equatable {
        case readFailed(String)
        case invalidStoreQuarantineFailed(String)
        case encodingFailed(String)
        case directoryRecreationFailed(String)
        case writeFailed(firstAttempt: String, retryAttempt: String)
        case durabilityFailed(firstAttempt: String, retryAttempt: String)
    }

    init(
        directory: URL? = nil,
        writeData: ((Data, URL) throws -> Void)? = nil,
        createDirectory: ((URL) throws -> Void)? = nil,
        durability: DurabilityPolicy = .atomicOnly,
        durabilityBarrier: ((URL) throws -> Void)? = nil
    ) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ledge", isDirectory: true)
        fileURL = base.appendingPathComponent("rescue.v1.json")
        self.writeData = writeData ?? { data, url in try data.write(to: url, options: .atomic) }
        self.createDirectory = createDirectory ?? { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        self.durability = durability
        self.durabilityBarrier = durabilityBarrier
        try? self.createDirectory(base)
    }

    func load() -> [RescueRecord] {
        switch loadResult() {
        case .records(let records):
            return records
        case .missing, .corrupt, .unsupportedVersion, .ioError:
            return []
        }
    }

    /// 读取状态不能把损坏存档伪装成“没有记录”。保留显式结果，重放器可以记录诊断，
    /// 调用方也能区分首次运行、成功读取、瞬态 I/O 失败和需要人工处理的存档。
    func loadResult() -> LoadResult {
        lock.lock(); defer { lock.unlock() }

        switch readPayload() {
        case .missing:
            return .missing
        case .valid(let payload):
            let cutoff = Date().timeIntervalSince1970 - Self.recordTTL
            return .records(payload.records.filter { $0.updatedAt >= cutoff })
        case .invalid(let reason):
            cachedSnapshot = nil
            let backupURL = quarantineInvalidFile(reason: reason)
            return .corrupt(reason: reason, backupURL: backupURL)
        case .unsupportedVersion(let version):
            cachedSnapshot = nil
            let reason = "版本不匹配: \(version), 当前版本 \(Self.currentVersion)"
            let backupURL = quarantineInvalidFile(reason: reason)
            return .unsupportedVersion(version, backupURL: backupURL)
        case .ioError(let reason):
            cachedSnapshot = nil
            AppLog.warning("[Rescue] 读取存档遇到 I/O 错误(保留原文件不隔离): \(reason)")
            return .ioError(reason: reason)
        }
    }

    @discardableResult
    func upsert(_ record: RescueRecord) -> Result<Void, MutationError> {
        mutate { records in
            records.removeAll { $0.windowID == record.windowID && $0.pid == record.pid }
            records.append(record)
        }
    }

    @discardableResult
    func remove(windowID: CGWindowID, pid: pid_t) -> Result<Void, MutationError> {
        mutate { records in
            records.removeAll { $0.windowID == windowID && $0.pid == pid }
        }
    }

    /// 单锁内原子迁移:删除旧身份记录并写入新记录(windowID 变化时救援保护不断档)
    @discardableResult
    func migrate(oldWindowID: CGWindowID, oldPID: pid_t, to record: RescueRecord) -> Result<Void, MutationError> {
        mutate { records in
            records.removeAll { $0.windowID == oldWindowID && $0.pid == oldPID }
            records.removeAll { $0.windowID == record.windowID && $0.pid == record.pid }
            records.append(record)
        }
    }

    @discardableResult
    func removeAll() -> Result<Void, MutationError> {
        mutate { $0.removeAll() }
    }

    /// 校验磁盘存档完整未变且已包含语义等价且未超龄的记录（借助 stat 指纹缓存，稳态零读盘）。
    /// 存档缺失、损坏、版本不兼容或遇到 I/O 错误时一律返回 false（fail-closed），迫使调用方重新落盘。
    func hasMatchingRecord(
        _ record: RescueRecord,
        maxAge: TimeInterval,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard case .valid(let payload) = readPayload() else { return false }
        return payload.records.contains { existing in
            existing.bundleID == record.bundleID &&
            existing.windowID == record.windowID &&
            existing.pid == record.pid &&
            existing.visibleFrame == record.visibleFrame &&
            existing.safeRestoreOrigin == record.safeRestoreOrigin &&
            existing.displayFrame == record.displayFrame &&
            now >= existing.updatedAt &&
            now - existing.updatedAt < maxAge
        }
    }

    private func mutate(_ change: (inout [RescueRecord]) -> Void) -> Result<Void, MutationError> {
        lock.lock(); defer { lock.unlock() }
        var records: [RescueRecord] = []

        switch readPayload() {
        case .missing:
            break
        case .valid(let payload):
            records = payload.records
        case .ioError(let reason):
            cachedSnapshot = nil
            AppLog.warning("[Rescue] 读取存档遇到 I/O 错误; 跳过本次写入以保留原始救援线索: \(reason)")
            return .failure(.readFailed(reason))
        case .invalid(let reason):
            cachedSnapshot = nil
            guard quarantineInvalidFile(reason: reason) != nil else {
                let error = MutationError.invalidStoreQuarantineFailed("无效存档隔离失败")
                AppLog.warning("[Rescue] 无法隔离无效存档; 跳过本次写入以保留原始救援线索")
                return .failure(error)
            }
        case .unsupportedVersion(let version):
            cachedSnapshot = nil
            let reason = "版本不匹配: \(version), 当前版本 \(Self.currentVersion)"
            guard quarantineInvalidFile(reason: reason) != nil else {
                let error = MutationError.invalidStoreQuarantineFailed("不兼容存档隔离失败")
                AppLog.warning("[Rescue] 无法隔离不兼容存档; 跳过本次写入以保留原始救援线索")
                return .failure(error)
            }
        }
        change(&records)
        // 只清 4×TTL 之外的:load() 看不见过期记录、remove 因此永远不会来,不清就永久滞留;
        // 但按 1×TTL 清会让"收纳后长期未动"的活记录被任何一次别的写操作顺手删掉
        // (updatedAt 只在 snap/expand/collapse/rehome 刷新)。4× 是泄漏有界与线索保守的折衷,
        // 根治(收纳态定期刷新 updatedAt)在审计层,不在存储层。
        let cutoff = Date().timeIntervalSince1970 - Self.recordTTL * 4
        records.removeAll { $0.updatedAt < cutoff }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(RescuePayload(version: Self.currentVersion, records: records))
            do {
                try persist(data)
                updateCacheAfterPersist(records)
                return .success(())
            } catch let firstError {
                cachedSnapshot = nil
                do {
                    try createDirectory(fileURL.deletingLastPathComponent())
                } catch {
                    let result = Result<Void, MutationError>.failure(
                        .directoryRecreationFailed(error.localizedDescription))
                    AppLog.warning("[Rescue] 救援目录重建失败; 写入未提交: \(error.localizedDescription)")
                    return result
                }
                do {
                    try persist(data)
                    updateCacheAfterPersist(records)
                    return .success(())
                } catch let retryError {
                    cachedSnapshot = nil
                    let result: Result<Void, MutationError>
                    switch firstError {
                    case let error as DurabilityFailure:
                        result = .failure(.durabilityFailed(
                            firstAttempt: error.localizedDescription,
                            retryAttempt: retryError.localizedDescription))
                    default:
                        result = .failure(.writeFailed(
                            firstAttempt: firstError.localizedDescription,
                            retryAttempt: retryError.localizedDescription))
                    }
                    AppLog.warning("[Rescue] 救援记录重试写入失败——此刻起的隐藏没有崩溃保护: \(retryError.localizedDescription)")
                    return result
                }
            }
        } catch {
            let result = Result<Void, MutationError>.failure(.encodingFailed(error.localizedDescription))
            AppLog.warning("[Rescue] 救援记录编码失败——此刻起的隐藏没有崩溃保护: \(error.localizedDescription)")
            return result
        }
    }

    private func currentFingerprint() -> Result<FileFingerprint?, POSIXError> {
        var st = stat()
        if stat(fileURL.path, &st) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if code == .ENOENT || code == .ENOTDIR { return .success(nil) }
            return .failure(POSIXError(code))
        }
        return .success(FileFingerprint(
            inode: st.st_ino,
            size: st.st_size,
            mode: st.st_mode,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec
        ))
    }

    private func updateCacheAfterPersist(_ records: [RescueRecord]) {
        if case .success(let fingerprint?) = currentFingerprint() {
            cachedSnapshot = (fingerprint, records)
        } else {
            cachedSnapshot = nil
        }
    }

    private struct DurabilityFailure: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    private func persist(_ data: Data) throws {
        try writeData(data, fileURL)
        guard durability == .barrierRequired else { return }
        guard let durabilityBarrier else { throw DurabilityFailure(underlying: CocoaError(.featureUnsupported)) }
        do {
            try durabilityBarrier(fileURL)
        } catch {
            throw DurabilityFailure(underlying: error)
        }
    }

    private func readPayload() -> PayloadReadResult {
        let fingerprint: FileFingerprint
        switch currentFingerprint() {
        case .success(nil):
            cachedSnapshot = nil
            return .missing
        case .success(let current?):
            if let cached = cachedSnapshot, cached.fingerprint == current {
                return .valid(RescuePayload(version: Self.currentVersion, records: cached.records))
            }
            fingerprint = current
        case .failure(let error):
            cachedSnapshot = nil
            return .ioError(reason: "读取元信息失败: \(error.localizedDescription)")
        }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            cachedSnapshot = nil
            return .missing
        } catch {
            cachedSnapshot = nil
            return .ioError(reason: "读取失败: \(error.localizedDescription)")
        }

        let payload: RescuePayload
        do {
            payload = try JSONDecoder().decode(RescuePayload.self, from: data)
        } catch {
            cachedSnapshot = nil
            return .invalid(reason: "解码失败: \(error.localizedDescription)")
        }

        guard payload.version == Self.currentVersion else {
            cachedSnapshot = nil
            return .unsupportedVersion(payload.version)
        }
        cachedSnapshot = (fingerprint, payload.records)
        return .valid(payload)
    }

    /// 把无法理解的存档移到旁边，保留原始字节供人工恢复或后续迁移。
    /// 文件名带 UUID，避免同一秒内的多次隔离互相覆盖。
    @discardableResult
    private func quarantineInvalidFile(reason: String) -> URL? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }

        let backup = fileURL.deletingPathExtension()
            .appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
            AppLog.warning("[Rescue] 存档无效(\(reason)); 原文已隔离为 \(backup.lastPathComponent)")
            return backup
        } catch {
            AppLog.warning("[Rescue] 存档无效(\(reason)); 隔离失败: \(error.localizedDescription)")
            return nil
        }
    }
}
