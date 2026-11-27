import Foundation
import os

// 统一日志门面(SPEC §12)。
// 文件日志使用稳定的「时间级别组件消息」形状;业务调用点可以继续用自然语言,
// 但输出层会移除历史遗留的 emoji 装饰并保证多行消息逐行带前缀。
enum AppLog {
    private static let logger = Logger(subsystem: "com.snowyy.ledge", category: "app")
    static let mirror = LogFileMirror()

    static func info(_ message: String) {
        emit(level: "INFO", message: message)
    }

    static func warning(_ message: String) {
        emit(level: "WARN", message: message)
    }

    /// 过滤装饰性 Unicode 标量（符号、修饰符、格式符、组合附加符）。
    private static func isDecoration(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .otherSymbol, .modifierSymbol, .format, .nonspacingMark:
            return true
        default:
            return false
        }
    }

    private static func stripDecorations(_ line: String) -> String {
        let scalars = line.unicodeScalars
        guard scalars.contains(where: isDecoration) else {
            return line.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var filtered = String.UnicodeScalarView()
        filtered.reserveCapacity(scalars.count)
        for scalar in scalars where !isDecoration(scalar) {
            filtered.append(scalar)
        }
        return String(filtered).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedLines(_ message: String) -> [String] {
        message.components(separatedBy: .newlines)
            .map(stripDecorations)
            .filter { !$0.isEmpty }
    }

    private static func emit(level: String, message: String) {
        for line in normalizedLines(message) {
            if level == "WARN" {
                // The owner-readable file is the diagnostic surface. Keep the
                // OSLog mirror private so bundle/window metadata is not exposed
                // as public Console fields.
                logger.warning("\(line, privacy: .private)")
            } else {
                logger.info("\(line, privacy: .private)")
            }
            mirror.write(level: level, message: line)
        }
    }

    /// 设置页「显示日志」用;崩溃管线的 log_tail 也读同一目录
    static var logDirectory: URL { LogFileMirror.directory }

    static func flush() {
        mirror.flush()
    }
}

/// 常开文件镜像:~/Library/Logs/Ledge/ledge.log,2MB 轮转保留 3 份,串行队列写。
/// O_APPEND 开文件:owner 与非 owner 实例可能同时在世,内核按写原子追加,
/// 各进程的行靠时间戳排序(Thaw 同款做法,双进程共写实证可行)。
final class LogFileMirror: @unchecked Sendable {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Ledge", isDirectory: true)
    }

    private let queue = DispatchQueue(label: "com.snowyy.ledge.logmirror", qos: .utility)
    private let fileURL = LogFileMirror.directory.appendingPathComponent("ledge.log")
    private let logger = Logger(subsystem: "com.snowyy.ledge", category: "logmirror")
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private let maxSize: UInt64 = 2 * 1024 * 1024

    private let timestamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    func write(level: String, message: String) {
        queue.async { [self] in
            openIfNeeded()
            let line = "\(timestamp.string(from: Date())) \(level) \(message)\n"
            guard let handle, let data = line.data(using: .utf8) else { return }
            do {
                try handle.write(contentsOf: data)
            } catch {
                logger.error("日志写入失败: \(error.localizedDescription, privacy: .public)")
                try? handle.close()
                self.handle = nil
                return
            }
            size += UInt64(data.count)
            if size > maxSize { rotate() }
        }
    }

    /// Drain pending lines before the process exits so the final lifecycle
    /// messages are not lost behind the asynchronous mirror queue.
    func flush() {
        queue.sync {
            handle?.synchronizeFile()
        }
    }

    private func openIfNeeded() {
        guard handle == nil else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: Self.directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        } catch {
            logger.error("日志目录创建失败: \(error.localizedDescription, privacy: .public)")
            return
        }
        // Existing files retain their old mode when opened with O_CREAT, so
        // explicitly repair the directory and file modes on every open.
        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: Self.directory.path
        )
        let fd = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: fileURL.path
        )
        size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? UInt64) ?? 0

        // 每个进程开写前落一行头:支持场景第一问永远是"什么版本、什么系统"
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let header = "\(timestamp.string(from: Date())) INFO Ledge started version=\(version) build=\(build) os=\"\(os)\" pid=\(ProcessInfo.processInfo.processIdentifier)\n"
        if let data = header.data(using: .utf8) {
            guard let handle else { return }
            do {
                try handle.write(contentsOf: data)
            } catch {
                logger.error("日志启动头写入失败: \(error.localizedDescription, privacy: .public)")
                try? handle.close()
                self.handle = nil
                return
            }
            size += UInt64(data.count)
        }
    }

    /// ledge.log → ledge.1.log → ledge.2.log,再旧的丢弃。轮转在写队列上,与写互斥。
    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        let one = Self.directory.appendingPathComponent("ledge.1.log")
        let two = Self.directory.appendingPathComponent("ledge.2.log")
        try? fm.removeItem(at: two)
        try? fm.moveItem(at: one, to: two)
        try? fm.moveItem(at: fileURL, to: one)
        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: one.path
        )
        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: two.path
        )
        size = 0
        openIfNeeded()
    }
}
