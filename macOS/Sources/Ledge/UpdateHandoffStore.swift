import Foundation
import CoreGraphics

/// The state that must survive the short process boundary created by an
/// application update. This is deliberately separate from RescueStore:
/// rescue is for an unexpected exit, while this file is a transaction owned by
/// the update installer and is consumed only after the replacement launches.
enum UpdateHandoffPlacement: String, Codable {
    case snapped
    case expanded
}

struct UpdateHandoffRecord: Codable, Equatable {
    let bundleID: String
    let windowID: CGWindowID
    let pid: pid_t
    let edge: SnapEdge
    let placement: UpdateHandoffPlacement
    let isPinned: Bool
    let screenFrame: CGRect
    let windowSize: CGSize
    let snappedY: CGFloat
    let visibleFrame: CGRect
    let updatedAt: TimeInterval
    let isTemporary: Bool

    private enum CodingKeys: String, CodingKey {
        case bundleID, windowID, pid, edge, placement, isPinned, screenFrame, windowSize, snappedY, visibleFrame, updatedAt, isTemporary
    }

    init(
        bundleID: String, windowID: CGWindowID, pid: pid_t, edge: SnapEdge,
        placement: UpdateHandoffPlacement, isPinned: Bool, screenFrame: CGRect,
        windowSize: CGSize, snappedY: CGFloat, visibleFrame: CGRect,
        updatedAt: TimeInterval, isTemporary: Bool = false
    ) {
        self.bundleID = bundleID
        self.windowID = windowID
        self.pid = pid
        self.edge = edge
        self.placement = placement
        self.isPinned = isPinned
        self.screenFrame = screenFrame
        self.windowSize = windowSize
        self.snappedY = snappedY
        self.visibleFrame = visibleFrame
        self.updatedAt = updatedAt
        self.isTemporary = isTemporary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        windowID = try c.decode(CGWindowID.self, forKey: .windowID)
        pid = try c.decode(pid_t.self, forKey: .pid)
        edge = try c.decode(SnapEdge.self, forKey: .edge)
        placement = try c.decode(UpdateHandoffPlacement.self, forKey: .placement)
        isPinned = try c.decode(Bool.self, forKey: .isPinned)
        screenFrame = try c.decode(CGRect.self, forKey: .screenFrame)
        windowSize = try c.decode(CGSize.self, forKey: .windowSize)
        snappedY = try c.decode(CGFloat.self, forKey: .snappedY)
        visibleFrame = try c.decode(CGRect.self, forKey: .visibleFrame)
        updatedAt = try c.decode(TimeInterval.self, forKey: .updatedAt)
        isTemporary = try c.decodeIfPresent(Bool.self, forKey: .isTemporary) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bundleID, forKey: .bundleID)
        try c.encode(windowID, forKey: .windowID)
        try c.encode(pid, forKey: .pid)
        try c.encode(edge, forKey: .edge)
        try c.encode(placement, forKey: .placement)
        try c.encode(isPinned, forKey: .isPinned)
        try c.encode(screenFrame, forKey: .screenFrame)
        try c.encode(windowSize, forKey: .windowSize)
        try c.encode(snappedY, forKey: .snappedY)
        try c.encode(visibleFrame, forKey: .visibleFrame)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(isTemporary, forKey: .isTemporary)
    }
}

struct UpdateHandoffPayload: Codable {
    let version: Int
    let records: [UpdateHandoffRecord]
}

/// Versioned, bounded, atomically replaced update handoff.
///
/// The store intentionally has no window-control behavior. It only guarantees
/// that a successfully captured update boundary can be read by the next
/// process, and that malformed/stale data cannot silently become a new layout.
final class UpdateHandoffStore: @unchecked Sendable {
    static let currentVersion = 1
    /// An update handoff is valid only for the immediate replacement launch.
    /// Keeping the TTL short prevents an old interrupted update from restoring a
    /// layout days later after the user has changed it manually.
    static let recordTTL: TimeInterval = 24 * 60 * 60
    static let maxRecordCount = 32
    static let maxFileBytes = 1 << 20

    private let fileURL: URL
    private let lock = NSLock()
    private let writeData: (Data, URL) throws -> Void
    private let createDirectory: (URL) throws -> Void
    private let now: () -> TimeInterval

    enum LoadResult {
        case missing
        case records([UpdateHandoffRecord])
        case corrupt(reason: String, backupURL: URL?)
        case unsupportedVersion(Int, backupURL: URL?)
        case ioError(String)
    }

    private enum PayloadReadResult {
        case missing
        case valid(UpdateHandoffPayload)
        case invalid(String)
        case unsupportedVersion(Int)
        case ioError(String)
    }

    enum MutationError: Error, Equatable {
        case invalidRecord(String)
        case invalidStoreQuarantineFailed(String)
        case encodingFailed(String)
        case directoryCreationFailed(String)
        case writeFailed(firstAttempt: String, retryAttempt: String)
        case deleteFailed(String)
        case ioError(String)
    }

    init(
        directory: URL? = nil,
        writeData: ((Data, URL) throws -> Void)? = nil,
        createDirectory: ((URL) throws -> Void)? = nil,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ledge", isDirectory: true)
        fileURL = base.appendingPathComponent("update-handoff.v1.json")
        self.writeData = writeData ?? { data, url in try data.write(to: url, options: .atomic) }
        self.createDirectory = createDirectory ?? { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        self.now = now
        try? self.createDirectory(base)
    }

    func load() -> [UpdateHandoffRecord] {
        switch loadResult() {
        case .records(let records): return records
        case .missing, .corrupt, .unsupportedVersion, .ioError: return []
        }
    }

    func loadResult() -> LoadResult {
        lock.lock(); defer { lock.unlock() }

        switch readPayload() {
        case .missing:
            return .missing
        case .valid(let payload):
            let current = now()
            let cutoff = current - Self.recordTTL
            return .records(payload.records.filter {
                $0.updatedAt <= current && $0.updatedAt >= cutoff
            })
        case .invalid(let reason):
            return .corrupt(reason: reason, backupURL: quarantineInvalidFile())
        case .unsupportedVersion(let version):
            return .unsupportedVersion(version, backupURL: quarantineInvalidFile())
        case .ioError(let reason):
            return .ioError(reason)
        }
    }

    @discardableResult
    func save(_ records: [UpdateHandoffRecord]) -> Result<Void, MutationError> {
        lock.lock(); defer { lock.unlock() }
        return saveLocked(records)
    }

    @discardableResult
    func remove(_ record: UpdateHandoffRecord) -> Result<Void, MutationError> {
        lock.lock(); defer { lock.unlock() }

        var records: [UpdateHandoffRecord] = []
        switch readPayload() {
        case .missing:
            return .success(())
        case .valid(let payload):
            records = payload.records
        case .invalid(let reason):
            guard quarantineInvalidFile() != nil else {
                return .failure(.invalidStoreQuarantineFailed(reason))
            }
        case .unsupportedVersion(let version):
            guard quarantineInvalidFile() != nil else {
                return .failure(.invalidStoreQuarantineFailed("unsupported version \(version)"))
            }
        case .ioError(let reason):
            return .failure(.ioError(reason))
        }

        // Consume exactly one successful replay. Do not remove every record
        // with the same identity: duplicates are invalid as a layout model but
        // retaining the remainder is safer than losing diagnostic evidence.
        if let index = records.firstIndex(of: record) {
            records.remove(at: index)
        }
        return saveLocked(records)
    }

    @discardableResult
    func clear() -> Result<Void, MutationError> {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .success(()) }
        do {
            try FileManager.default.removeItem(at: fileURL)
            return .success(())
        } catch {
            return .failure(.deleteFailed(error.localizedDescription))
        }
    }

    private func saveLocked(_ records: [UpdateHandoffRecord]) -> Result<Void, MutationError> {
        guard records.count <= Self.maxRecordCount else {
            return .failure(.invalidRecord("too many records: \(records.count)"))
        }
        for record in records {
            guard Self.isValid(record) else {
                return .failure(.invalidRecord("invalid record for \(record.bundleID)#\(record.windowID)"))
            }
        }

        // Replacing a malformed previous file is allowed only after it has
        // been quarantined. This keeps a failed update diagnosable.
        switch readPayload() {
        case .invalid(let reason):
            guard quarantineInvalidFile() != nil else {
                return .failure(.invalidStoreQuarantineFailed(reason))
            }
        case .unsupportedVersion(let version):
            guard quarantineInvalidFile() != nil else {
                return .failure(.invalidStoreQuarantineFailed("unsupported version \(version)"))
            }
        case .ioError(let reason):
            return .failure(.ioError(reason))
        case .missing, .valid:
            break
        }

        guard !records.isEmpty else {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return .success(()) }
            do {
                try FileManager.default.removeItem(at: fileURL)
                return .success(())
            } catch {
                return .failure(.deleteFailed(error.localizedDescription))
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(UpdateHandoffPayload(version: Self.currentVersion, records: records))
        } catch {
            return .failure(.encodingFailed(error.localizedDescription))
        }

        do {
            try persist(data)
            return .success(())
        } catch let firstError {
            do {
                try createDirectory(fileURL.deletingLastPathComponent())
            } catch {
                return .failure(.directoryCreationFailed(error.localizedDescription))
            }
            do {
                try writeData(data, fileURL)
                return .success(())
            } catch {
                return .failure(.writeFailed(
                    firstAttempt: firstError.localizedDescription,
                    retryAttempt: error.localizedDescription
                ))
            }
        }
    }

    private func persist(_ data: Data) throws {
        try createDirectory(fileURL.deletingLastPathComponent())
        try writeData(data, fileURL)
    }

    private func readPayload() -> PayloadReadResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            return .ioError(error.localizedDescription)
        }
        guard data.count <= Self.maxFileBytes else { return .invalid("file exceeds size limit") }

        let payload: UpdateHandoffPayload
        do {
            payload = try JSONDecoder().decode(UpdateHandoffPayload.self, from: data)
        } catch {
            return .invalid(error.localizedDescription)
        }
        guard payload.version == Self.currentVersion else {
            return .unsupportedVersion(payload.version)
        }
        guard payload.records.count <= Self.maxRecordCount,
              payload.records.allSatisfy(Self.isValid) else {
            return .invalid("record validation failed")
        }
        return .valid(payload)
    }

    private func quarantineInvalidFile() -> URL? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let backup = fileURL.deletingPathExtension()
            .appendingPathExtension("corrupt-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
            return backup
        } catch {
            return nil
        }
    }

    private static func isValid(_ record: UpdateHandoffRecord) -> Bool {
        guard !record.bundleID.isEmpty,
              record.windowID != 0,
              record.pid > 0,
              record.updatedAt.isFinite,
              record.snappedY.isFinite,
              isValid(record.screenFrame),
              isValid(record.windowSize),
              isValid(record.visibleFrame),
              record.windowSize.width > 0,
              record.windowSize.height > 0,
              record.screenFrame.width > 0,
              record.screenFrame.height > 0 else {
            return false
        }
        return true
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.width.isFinite && rect.height.isFinite
    }

    private static func isValid(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite
    }
}
