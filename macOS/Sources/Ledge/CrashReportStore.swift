import CryptoKit
import Foundation

// 崩溃/卡死报告的纯逻辑层(SPEC §16)。IO 一概不碰,便于编入测试 target。
//
// 两条铁律:
// - **原文只在解析期间存在于内存。** .ips 的格式变化不能阻止指纹退化为全文哈希,
//   但 pending 队列和生产上报只保留结构化摘要,不把完整崩溃原文或本机日志落盘/发出。
// - **去重要计数,不能丢弃。** 同一 bug 一天 50 次,要知道的是"50"不是"1"——
//   严重度本身就是信号。同指纹只留一份摘要,occurrences 递增。
enum CrashReportStore {
    /// 只认发布 bundle id:debug 构建的崩溃是开发噪音,不该进服务器
    static let ownBundleID = "com.snowyy.ledge"

    /// kind 只是给人看的粗分类,bug_type 原样带走才是真相。
    /// 309 = 崩溃、288 = 卡死(hangtracerd)——这两个号是经验值不是契约,认不出就 other。
    enum Kind: String, Codable {
        case crash, hang, other

        init(bugType: String?) {
            switch bugType {
            case "309": self = .crash
            case "288": self = .hang
            default: self = .other
            }
        }
    }

    struct Parsed {
        let raw: String
        let bundleID: String?
        let appVersion: String?
        let osVersion: String?
        let timestamp: String?
        let bugType: String?
        let kind: Kind
        let fingerprint: String
    }

    /// pending 目录里按指纹一个文件。启动即崩的循环里它只会原地 +1,不会堆文件。
    ///
    /// 这是故意的摘要模型:完整 .ips 只在 `Parsed` 内存对象中用于指纹退化,
    /// 绝不进入 pending JSON。自定义解码保留旧队列的兼容性:历史 JSON 中的
    /// `raw` 字段会被忽略,缺失的可选字段不会让整条队列失效。
    struct PendingEntry: Codable, Equatable {
        var fingerprint: String
        var kind: String
        var bugType: String?
        var appVersion: String?
        var osVersion: String?
        var firstTimestamp: String?
        var lastTimestamp: String?
        var occurrences: Int

        private enum CodingKeys: String, CodingKey {
            case fingerprint, kind, bugType, appVersion, osVersion
            case firstTimestamp, lastTimestamp, occurrences
        }

        init(
            fingerprint: String,
            kind: String,
            bugType: String?,
            appVersion: String?,
            osVersion: String?,
            firstTimestamp: String?,
            lastTimestamp: String?,
            occurrences: Int
        ) {
            self.fingerprint = fingerprint
            self.kind = kind
            self.bugType = bugType
            self.appVersion = appVersion
            self.osVersion = osVersion
            self.firstTimestamp = firstTimestamp
            self.lastTimestamp = lastTimestamp
            self.occurrences = occurrences
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            fingerprint = try container.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
            kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? Kind.other.rawValue
            bugType = try container.decodeIfPresent(String.self, forKey: .bugType)
            appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion)
            osVersion = try container.decodeIfPresent(String.self, forKey: .osVersion)
            firstTimestamp = try container.decodeIfPresent(String.self, forKey: .firstTimestamp)
            lastTimestamp = try container.decodeIfPresent(String.self, forKey: .lastTimestamp)
            occurrences = try container.decodeIfPresent(Int.self, forKey: .occurrences) ?? 1
        }
    }

    // MARK: - 解析

    /// .ips = 首行 JSON 摘要 + 余下 JSON 正文。任何一段解析失败都不影响上传资格。
    static func parse(raw: String) -> Parsed {
        let pieces = raw.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let header = (try? JSONSerialization.jsonObject(with: Data(pieces[0].utf8))) as? [String: Any] ?? [:]
        let body: [String: Any] = pieces.count > 1
            ? ((try? JSONSerialization.jsonObject(with: Data(pieces[1].utf8))) as? [String: Any] ?? [:])
            : [:]

        let bugType = header["bug_type"] as? String
        return Parsed(
            raw: raw,
            bundleID: header["bundleID"] as? String,
            appVersion: header["app_version"] as? String,
            osVersion: header["os_version"] as? String,
            timestamp: header["timestamp"] as? String,
            bugType: bugType,
            kind: Kind(bugType: bugType),
            fingerprint: fingerprint(header: header, body: body, raw: raw)
        )
    }

    /// 指纹 = bug_type + 版本 + 异常类型/信号(如有)+ 责任线程前 5 帧。
    /// 帧无符号时用 imageIndex+imageOffset——offset 是映像内偏移,跨 ASLR 稳定。
    /// 认不出结构就退化为全文哈希:宁可去重变粗(每份都传),不可静默丢报。
    static func fingerprint(header: [String: Any], body: [String: Any], raw: String) -> String {
        var parts: [String] = []
        if let bugType = header["bug_type"] as? String { parts.append(bugType) }
        if let version = header["app_version"] as? String { parts.append(version) }
        if let exception = body["exception"] as? [String: Any] {
            parts.append(exception["type"] as? String ?? "")
            parts.append(exception["signal"] as? String ?? "")
        }
        // 卡死报告没有 exception 段、faultingThread 也可能缺席(卡住的主角就是主线程),
        // 缺省取 0——按帧指纹对两类报告同样成立:同栈 = 同站点。
        var frameCount = 0
        let faulting = body["faultingThread"] as? Int ?? 0
        if let threads = body["threads"] as? [[String: Any]],
           threads.indices.contains(faulting),
           let frames = threads[faulting]["frames"] as? [[String: Any]] {
            for frame in frames.prefix(5) {
                if let symbol = frame["symbol"] as? String {
                    parts.append(symbol)
                } else {
                    let index = frame["imageIndex"] as? Int ?? -1
                    let offset = frame["imageOffset"] as? Int ?? -1
                    parts.append("i\(index)+\(offset)")
                }
                frameCount += 1
            }
        }
        // **一帧都没认出来 = 结构没读懂**,退化为全文哈希。只有异常类型没有栈的
        // "半认出"也算没读懂:光靠 EXC_BAD_ACCESS 归并会把不同崩溃点并成一条,
        // occurrences 就成了假证(2026-08-15 全库审查自审发现)。
        let material = frameCount > 0 ? parts.joined(separator: "|") : raw
        return SHA256.hash(data: Data(material.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 筛选与合并

    /// 文件名先粗筛(前缀 + 扩展名),bundleID 在解析后精验——
    /// 光靠前缀会把假想的 "LedgeHelper-*.ips" 也捞进来。
    static func isCandidate(fileName: String) -> Bool {
        fileName.hasPrefix("Ledge-") && (fileName.hasSuffix(".ips") || fileName.hasSuffix(".hang"))
    }

    static func newCandidates(fileNames: [String], processed: Set<String>) -> [String] {
        fileNames.filter { isCandidate(fileName: $0) && !processed.contains($0) }
    }

    static func merge(_ report: Parsed, into existing: PendingEntry?) -> PendingEntry {
        guard var entry = existing else {
            return PendingEntry(
                fingerprint: report.fingerprint,
                kind: report.kind.rawValue,
                bugType: report.bugType,
                appVersion: report.appVersion,
                osVersion: report.osVersion,
                firstTimestamp: report.timestamp,
                lastTimestamp: report.timestamp,
                occurrences: 1
            )
        }
        entry.occurrences += 1
        entry.lastTimestamp = report.timestamp
        return entry
    }

    // MARK: - 上报载荷

    /// Minimal production payload. The raw .ips and local log tail never enter
    /// the pending queue and are never included in the upload body.
    static func summaryPayload(entry: PendingEntry, uploaderVersion: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: summaryDictionary(
            entry: entry,
            uploaderVersion: uploaderVersion
        ))
    }

    private static func summaryDictionary(
        entry: PendingEntry,
        uploaderVersion: String
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "schema_version": 1,
            "app": "Ledge",
            "bundle": ownBundleID,
            "kind": entry.kind,
            "fingerprint": entry.fingerprint,
            "occurrences": entry.occurrences,
            "uploader_version": uploaderVersion,
        ]
        dict["bug_type"] = entry.bugType
        dict["report_version"] = entry.appVersion
        dict["os_version"] = entry.osVersion
        dict["first_ts"] = entry.firstTimestamp
        dict["last_ts"] = entry.lastTimestamp
        return dict
    }
}
