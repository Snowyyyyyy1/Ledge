import Foundation
import XCTest

// 崩溃报告纯逻辑(SPEC §16)。这层算错的代价是"丢报"或"重复轰炸服务器",
// 两个方向都要钉:
// - **指纹的两面**:同一崩溃点必须同指纹(否则去重失效),不同崩溃点/不同版本必须
//   不同指纹(否则不同 bug 被并成一条,occurrences 变成假证);
// - **解析失败不丢报**:结构认不出时指纹退化为全文哈希、kind 退化 other,
//   上传资格不受影响,但原文只在解析期间留在内存;
// - **merge 的计数语义**:occurrences 递增、firstTimestamp 不动,只保留结构化摘要;
// - **候选筛选的前缀陷阱**:"Ledge-" 必须带连字符,假想的 LedgeHelper 不能混进来。
//
// 只测纯函数,不碰 CrashReportPipeline(IO 壳)——文件系统与网络在这里都是噪音。
final class CrashReportStoreTests: XCTestCase {

    private func ips(
        bugType: String = "309",
        version: String = "0.1.6",
        bundleID: String = "com.snowyy.ledge",
        exception: Bool = true,
        frames: [String] = ["objc_msgSend", "frameA", "frameB"]
    ) -> String {
        let header: [String: Any] = [
            "app_name": "Ledge", "bug_type": bugType, "app_version": version,
            "bundleID": bundleID, "os_version": "macOS 27.0 (26A5406e)",
            "timestamp": "2026-08-15 16:00:00.00 +0800",
        ]
        var body: [String: Any] = [
            "faultingThread": 0,
            "threads": [["frames": frames.map { ["symbol": $0, "imageIndex": 1, "imageOffset": 42] }]],
        ]
        if exception {
            body["exception"] = ["type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"]
        }
        let h = String(data: try! JSONSerialization.data(withJSONObject: header), encoding: .utf8)!
        let b = String(data: try! JSONSerialization.data(withJSONObject: body), encoding: .utf8)!
        return h + "\n" + b
    }

    // MARK: - 解析

    func testParseExtractsHeaderFields() {
        let parsed = CrashReportStore.parse(raw: ips())
        XCTAssertEqual(parsed.bundleID, "com.snowyy.ledge")
        XCTAssertEqual(parsed.appVersion, "0.1.6")
        XCTAssertEqual(parsed.bugType, "309")
        XCTAssertEqual(parsed.kind, .crash)
        XCTAssertEqual(parsed.timestamp, "2026-08-15 16:00:00.00 +0800")
    }

    func testKindMapping() {
        XCTAssertEqual(CrashReportStore.parse(raw: ips(bugType: "288")).kind, .hang)
        XCTAssertEqual(CrashReportStore.parse(raw: ips(bugType: "999")).kind, .other)
    }

    // MARK: - 指纹

    func testSameCrashSiteSameFingerprint() {
        XCTAssertEqual(
            CrashReportStore.parse(raw: ips()).fingerprint,
            CrashReportStore.parse(raw: ips()).fingerprint
        )
    }

    func testDifferentTopFrameDifferentFingerprint() {
        XCTAssertNotEqual(
            CrashReportStore.parse(raw: ips(frames: ["objc_msgSend", "frameA", "frameB"])).fingerprint,
            CrashReportStore.parse(raw: ips(frames: ["swift_retain", "frameA", "frameB"])).fingerprint
        )
    }

    func testDifferentVersionDifferentFingerprint() {
        XCTAssertNotEqual(
            CrashReportStore.parse(raw: ips(version: "0.1.6")).fingerprint,
            CrashReportStore.parse(raw: ips(version: "0.1.7")).fingerprint
        )
    }

    /// 卡死报告的形状:没有 exception 段、没有 faultingThread,但有主线程栈。
    /// 必须按帧走结构化指纹——退化成全文哈希的话,同一个卡死 50 次就是 50 条
    /// 独立上传,计数去重对本 App 最常见的故障形状恰好失效。
    func testHangShapeFingerprintsByFrames() {
        let hangA = ips(bugType: "288", exception: false, frames: ["mach_msg2_trap", "AXUIElementSetAttributeValue"])
        let hangB = ips(bugType: "288", exception: false, frames: ["mach_msg2_trap", "AXUIElementSetAttributeValue"])
        let hangC = ips(bugType: "288", exception: false, frames: ["mach_msg2_trap", "CGSSetWindowAlpha"])
        XCTAssertEqual(
            CrashReportStore.parse(raw: hangA).fingerprint,
            CrashReportStore.parse(raw: hangB).fingerprint
        )
        XCTAssertNotEqual(
            CrashReportStore.parse(raw: hangA).fingerprint,
            CrashReportStore.parse(raw: hangC).fingerprint
        )
    }

    /// "半认出"(有异常类型、没有栈帧)必须退化为全文哈希:光靠 EXC_BAD_ACCESS
    /// 归并会把不同崩溃点并成一条,occurrences 变假证
    func testExceptionWithoutFramesFallsBackToRawHash() {
        let a = ips(exception: true, frames: [])
        XCTAssertNotEqual(
            CrashReportStore.parse(raw: a).fingerprint,
            CrashReportStore.parse(raw: a + " ").fingerprint
        )
    }

    /// 结构认不出(无 exception 段)→ 退化为全文哈希:同文同纹、异文异纹,照样可传
    func testUnrecognizedStructureFallsBackToRawHash() {
        let garbageA = "not json at all"
        let garbageB = "also not json"
        XCTAssertEqual(
            CrashReportStore.parse(raw: garbageA).fingerprint,
            CrashReportStore.parse(raw: garbageA).fingerprint
        )
        XCTAssertNotEqual(
            CrashReportStore.parse(raw: garbageA).fingerprint,
            CrashReportStore.parse(raw: garbageB).fingerprint
        )
        // 只有头没有异常段:parts 凑不满,也必须走全文哈希(两份只差正文一个字节)
        let headerOnlyA = ips(exception: false, frames: [])
        XCTAssertNotEqual(
            CrashReportStore.parse(raw: headerOnlyA).fingerprint,
            CrashReportStore.parse(raw: headerOnlyA + " ").fingerprint
        )
    }

    // MARK: - 合并计数

    func testMergeCountsAndStoresOnlyStructuredSummary() throws {
        let first = CrashReportStore.parse(raw: ips())
        var entry = CrashReportStore.merge(first, into: nil)
        XCTAssertEqual(entry.occurrences, 1)
        XCTAssertEqual(entry.firstTimestamp, "2026-08-15 16:00:00.00 +0800")

        var laterHeader = ips()
        laterHeader = laterHeader.replacingOccurrences(
            of: "2026-08-15 16:00:00.00 +0800", with: "2026-08-15 17:00:00.00 +0800")
        let second = CrashReportStore.parse(raw: laterHeader)
        entry = CrashReportStore.merge(second, into: entry)

        XCTAssertEqual(entry.occurrences, 2)
        XCTAssertEqual(entry.firstTimestamp, "2026-08-15 16:00:00.00 +0800", "首见时间不许被覆盖")
        XCTAssertEqual(entry.lastTimestamp, "2026-08-15 17:00:00.00 +0800")

        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(entry), encoding: .utf8))
        XCTAssertFalse(encoded.contains("objc_msgSend"))
        XCTAssertFalse(encoded.contains("ips"))
    }

    func testLegacyPendingJSONIgnoresHistoricalRawField() throws {
        let legacy = """
        {
          "fingerprint": "abc123",
          "kind": "crash",
          "bugType": "309",
          "appVersion": "0.1.6",
          "osVersion": "macOS test",
          "firstTimestamp": "2026-08-15T16:00:00Z",
          "lastTimestamp": "2026-08-15T16:00:00Z",
          "occurrences": 2,
          "raw": "PRIVATE_RAW_IPS_WITH_WINDOW_TITLE"
        }
        """
        let entry = try JSONDecoder().decode(
            CrashReportStore.PendingEntry.self,
            from: Data(legacy.utf8)
        )
        XCTAssertEqual(entry.fingerprint, "abc123")
        XCTAssertEqual(entry.occurrences, 2)

        let reencoded = try XCTUnwrap(String(data: JSONEncoder().encode(entry), encoding: .utf8))
        XCTAssertFalse(reencoded.contains("PRIVATE_RAW_IPS_WITH_WINDOW_TITLE"))
        XCTAssertFalse(reencoded.contains("\"raw\""))
    }

    // MARK: - 候选筛选

    func testCandidateFilter() {
        let names = [
            "Ledge-2026-08-15-160000.ips",      // ✓
            "Ledge-2026-08-15-160001.hang",     // ✓ hang 扩展名也收
            "LedgeHelper-2026-08-15.ips",       // ✗ 前缀必须带连字符
            "WeChat-2026-08-15.ips",            // ✗ 别家
            "Ledge-2026-08-15-old.ips",         // ✗ 已处理
            "Ledge-2026-08-15.diag",            // ✗ 扩展名不认
        ]
        let fresh = CrashReportStore.newCandidates(
            fileNames: names, processed: ["Ledge-2026-08-15-old.ips"])
        XCTAssertEqual(
            Set(fresh),
            ["Ledge-2026-08-15-160000.ips", "Ledge-2026-08-15-160001.hang"]
        )
    }

    // MARK: - 载荷

    func testSummaryPayloadContainsSchemaAndNoRawOrLogTail() throws {
        let entry = CrashReportStore.merge(CrashReportStore.parse(raw: ips()), into: nil)
        let data = try XCTUnwrap(CrashReportStore.summaryPayload(entry: entry, uploaderVersion: "0.1.7"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["schema_version"] as? Int, 1)
        XCTAssertEqual(body["occurrences"] as? Int, 1)
        XCTAssertNil(body["ips"])
        XCTAssertNil(body["log_tail"])
        XCTAssertFalse(String(data: data, encoding: .utf8)?.contains("objc_msgSend") == true)
    }
}
