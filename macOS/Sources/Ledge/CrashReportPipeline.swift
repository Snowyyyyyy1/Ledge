import AppKit
import Foundation

/// 崩溃报告上传的同意状态(SPEC §16)。默认 unasked,首次发现报告才询问——
/// 不静默上传是合议底线,三个选项把"这次"与"以后"分开。
enum CrashReportConsent: String, CaseIterable, Identifiable, Sendable {
    case unasked
    case always
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .unasked: String(localized: "每次询问")
        case .always: String(localized: "自动上传")
        case .never: String(localized: "从不上传")
        }
    }
}

// 崩溃/卡死报告管线的 IO 壳(SPEC §16):扫描系统诊断目录 → 并入 pending 队列 →
// 按同意状态上传。判定逻辑全在 `CrashReportStore`(纯函数,编入测试 target)。
//
// **「从不上传」= 不扫、不存、清空已囤**(2026-08-16 改,Codex 审出:旧行为"照常排队
// 留着改主意"听着体贴,实际是用户明确说不之后我们还把完整崩溃原文囤在他盘上,
// 且没有清除入口——可发售标准下这是隐私硬伤)。用户日后改主意时,系统
// DiagnosticReports 里还没被清理的报告自然会被重新扫到,不需要我们私藏副本。
enum CrashReportPipeline {
    private static let endpoint = URL(string: "https://ledge.snw.moe/report")!
    /// 软密钥:随 App 分发,防扫描器与误投,不防有心人(SPEC §16)。
    /// 轮换 = 改服务器 /opt/ledge-crash/.env + 这里,一起发版。
    private static let token = "765613bfad304489e10028332ec09f5d892459f1fdf651e0"
    private static let processedKey = "LedgeCrashProcessedReports"
    /// 已处理文件名的记忆上限。系统自己会滚动清理 DiagnosticReports,
    /// 这个数只要大于目录常见存量,就不会把老报告重复上报。
    private static let processedCap = 300

    private static var reportDirs: [URL] {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        // 系统会把报告归档进 Retired/(2026-08-15 实测当前目录 0 份、归档里全量),两处都扫
        return [base, base.appendingPathComponent("Retired", isDirectory: true)]
    }

    private static var pendingDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ledge/CrashPending", isDirectory: true)
    }

    /// 「从不上传」的撤回必须是**原子**的(2026-08-16,Codex 第三轮阻塞项):
    /// 上一版的"清空 pending"没有覆盖两条并发路——已在飞的扫描会把刚清掉的队列
    /// 重新建回来;已启动的上传任务照样把原始 .ips 发出去。解法:
    /// - 扫描/清空全部排进**同一条串行链**,每个任务开头重读同意状态——切到 never
    ///   之后入队的清空必然排在在飞扫描之后,把它可能重建的东西一并抹掉;
    /// - 上传持句柄可取消,且**逐条发送前**做最后一刻同意检查。已经离开本机的
    ///   那一份收不回,这是物理边界;保证的是"切换之后不再有新的发出"。
    @MainActor private static var chain: Task<Void, Never>?
    @MainActor private static var uploadTask: Task<Void, Never>?
    /// 6h 重扫循环。存句柄不是现在要取消它,是**不许有停不下来的后台循环**——
    /// App 里其他长驻任务(audit/spaceRefresh/hover/expandedWatch)全部持句柄可取消,
    /// 唯一的例外就是下一个读代码的人会踩的坑(2026-08-16 peer 提议)。
    @MainActor private static var rescanTask: Task<Void, Never>?

    @MainActor
    private static func enqueue(_ body: @escaping @Sendable () async -> Void) {
        let previous = chain
        chain = Task(priority: .utility) {
            await previous?.value
            await body()
        }
    }

    /// AppDelegate 启动时调用;与更新检查同类——不依赖辅助功能,只有 owner 实例做。
    @MainActor
    static func start() {
        // App lifecycle paths can converge on start more than once. Keep one
        // initial scan and one cancellable six-hour loop per process.
        guard rescanTask == nil else { return }
        enqueue { await round(mayPrompt: true) }
        rescanTask = Task.detached(priority: .utility) {
            // 长驻 App 的卡死报告在**运行中**生成,只扫启动那一次会等到下次重启——
            // 对几乎不退出的菜单栏 App 可能是几周后。周期重扫只补传,不弹询问:
            // 打断用户的资格只给启动那一次(2026-08-15 全库审查自审发现)。
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(6 * 3600))
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { enqueue { await round(mayPrompt: false) } }
            }
        }
    }

    private static func round(mayPrompt: Bool) async {
        let consent = await MainActor.run { AppConfig.shared.crashReportConsent }
        guard consent != .never else {
            await purgePending()
            return
        }
        scanIntoQueue()
        let pending = pendingEntries()
        guard !pending.isEmpty else { return }
        if consent == .always {
            await MainActor.run { startUpload(pending) }
        } else if mayPrompt {
            // 询问弹窗**不进链**:runModal 要等用户点按钮,挂在链上会把后续扫描/
            // 清空/上传全部堵死——首崩弹窗开着不点 = 管线瘫痪(2026-08-16 Codex
            // 第五轮)。弹窗的结果动作(上传/清空)各走自己的入口回流,链不必等它。
            await MainActor.run { scheduleResolve(pending) }
        }
    }

    @MainActor private static var prompting = false

    /// 弹窗游离在串行链外,就要自己防重入:6h 重扫不弹,但权限恢复等路径
    /// 可能再触发 start 流程,弹两个询问框是对用户撒泼。
    @MainActor
    private static func scheduleResolve(_ pending: [CrashReportStore.PendingEntry]) {
        guard !prompting else { return }
        prompting = true
        Task { @MainActor in
            defer { prompting = false }
            resolve(pending: pending)
        }
    }

    /// 同意变更的唯一反应点,由 AppConfig.didSet 结构性触发——设置页改、弹窗改、
    /// 将来任何代码改,都到这里。切到 never:取消在途上传 + 入队清空
    /// (串行链保证它排在任何在飞扫描之后)。
    ///
    /// 检查与发送之间的 TOCTOU 残余靠三层收敛:cancel 即时打断 URLSession 的
    /// 在飞请求;任务内逐条 isCancelled + 同意复查;didSet 漏斗保证没有
    /// "改了同意却没人取消"的路径。翻转发生在最后一条指令与网络栈之间的
    /// 纳秒窗口物理上无法消除,能保证的是:取消信号必然发出,且发出即生效。
    @MainActor
    static func consentDidChange() {
        guard AppConfig.shared.crashReportConsent == .never else { return }
        uploadTask?.cancel()
        enqueue { await purgePending() }
    }

    /// 上传成功后的对账删除。跑在串行链上——与扫描互斥,"删的时候有人在并"
    /// 的窗口不存在。计数比上传快照多 = 扫描已并入新 occurrence:留着,
    /// 下轮带新计数重传(服务器按指纹去重,SPEC §16 的 at-least-once)。
    private static func reconcileAfterUpload(fingerprint: String, uploadedOccurrences: Int) async {
        let file = pendingDir.appendingPathComponent("\(fingerprint).json")
        guard let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(CrashReportStore.PendingEntry.self, from: data) else {
            // 文件没了(purge 先到)或读不懂(上传已成功,残骸无保留价值)
            try? FileManager.default.removeItem(at: file)
            return
        }
        if entry.occurrences <= uploadedOccurrences {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func purgePending() async {
        // **执行时刻**复查,不信入队时刻的判断:排队的清空可能在链上等了很久
        // (前面有慢任务),用户可能已经从「从不」改回「总是」——让一条陈旧的清空
        // 指令删掉用户现在想上传的报告,就是"修复造成伤害"的标准形状
        // (2026-08-16 Codex 第五轮)。round() 的"任务开头重读同意"本来就该
        // 覆盖到这里,当时漏了。
        let stillNever = await MainActor.run { AppConfig.shared.crashReportConsent == .never }
        guard stillNever else { return }
        // A never-consent transition discards our local queue and its filename
        // ledger together. If the user later opts in, reports still present in
        // DiagnosticReports must be eligible for a fresh scan.
        UserDefaults.standard.removeObject(forKey: processedKey)
        try? FileManager.default.removeItem(at: pendingDir)
    }

    // MARK: - 扫描与排队

    private static func scanIntoQueue() {
        let fm = FileManager.default
        var processed = UserDefaults.standard.stringArray(forKey: processedKey) ?? []
        var processedSet = Set(processed)
        // Array() 不是多余的:suffix 返回 ArraySlice,不是合法的 plist 类型,直接 set 会抛
        // NSInvalidArgumentException 把进程打死——本管线的第一份真实捕获就是这一行自己(2026-08-15)
        defer { UserDefaults.standard.set(Array(processed.suffix(processedCap)), forKey: processedKey) }

        for dir in reportDirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in CrashReportStore.newCandidates(fileNames: names, processed: processedSet) {
                // 读失败**不**记为已处理:下次启动再试,而不是永久放弃这份报告
                guard let raw = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) else {
                    continue
                }
                let parsed = CrashReportStore.parse(raw: raw)
                guard parsed.bundleID == CrashReportStore.ownBundleID else {
                    // 前缀撞名的别家报告(以及 debug 构建),看过即记,不再反复读
                    processed.append(name); processedSet.insert(name)
                    continue
                }
                try? fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
                let file = pendingDir.appendingPathComponent("\(parsed.fingerprint).json")
                let existing = (try? Data(contentsOf: file))
                    .flatMap { try? JSONDecoder().decode(CrashReportStore.PendingEntry.self, from: $0) }
                let merged = CrashReportStore.merge(parsed, into: existing)
                guard let out = try? JSONEncoder().encode(merged),
                      (try? out.write(to: file, options: .atomic)) != nil else { continue }
                processed.append(name); processedSet.insert(name)
                AppLog.info("📮 [Crash] 已排队 \(merged.kind) ×\(merged.occurrences) (\(merged.fingerprint.prefix(8)))")
            }
        }
    }

    private static func pendingEntries() -> [CrashReportStore.PendingEntry] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: pendingDir.path) else { return [] }
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            (try? Data(contentsOf: pendingDir.appendingPathComponent(name)))
                .flatMap { try? JSONDecoder().decode(CrashReportStore.PendingEntry.self, from: $0) }
        }
    }

    // MARK: - 同意与上传

    @MainActor
    private static func resolve(pending: [CrashReportStore.PendingEntry]) {
        switch AppConfig.shared.crashReportConsent {
        case .never:
            enqueue { await purgePending() }
            return
        case .always:
            startUpload(pending)
        case .unasked:
            // LSUIElement 没有前台身份,弹窗会开在别人后面——UpdaterService 同款坑同款解法
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = String(localized: "发现 Ledge 的崩溃/卡死报告")
            alert.informativeText = String(localized: """
            要把崩溃摘要上传给开发者吗?上传内容仅为结构化故障摘要、版本、系统版本、时间、指纹和发生次数，\
            不上传原始 .ips 文件或 Ledge 日志尾部。此选择可随时在设置中更改。
            """)
            alert.addButton(withTitle: String(localized: "自动上传"))
            alert.addButton(withTitle: String(localized: "仅这次"))
            alert.addButton(withTitle: String(localized: "不上传"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                AppConfig.shared.crashReportConsent = .always
                startUpload(pending)
            case .alertSecondButtonReturn:
                startUpload(pending)   // 同意状态留在 unasked:下次新崩溃再问
            default:
                // 取消在途 + 清空由 AppConfig.didSet 漏斗触发,这里不重复动作
                AppConfig.shared.crashReportConsent = .never
            }
        }
    }

    /// 上传持句柄(consentDidChange 要能取消在途批次);逐条发送前重读同意——
    /// 批次可能很长,用户中途反悔时后续条目一份都不该再出门。
    ///
    /// **单飞**:新批次先取消旧批次。句柄只有一个,叠批会让早先那批脱缰
    /// (2026-08-16 Codex 第六轮);被取消批次的剩余条目还在 pending,下轮照传。
    @MainActor
    private static func startUpload(_ entries: [CrashReportStore.PendingEntry]) {
        uploadTask?.cancel()
        uploadTask = Task.detached(priority: .utility) {
            // 不读取本机日志尾部:生产上报只发送结构化摘要。
            // 不走 UpdaterService.currentVersionString:它是 MainActor 隔离的,这里在后台
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            for entry in entries {
                // **每条之前复查。** 这个循环可能跑好几秒(多条 pending、网络慢),
                // 用户中途切到「从不」时:consentDidChange 会 cancel 本任务(在途的那次
                // POST 也随 URLSession 一起取消),这里的复查兜住取消信号迟到的缝隙。
                // "我说了不要"之后还在发,是这条管线最不能出的错(2026-08-16 Codex 复审)。
                guard !Task.isCancelled else { return }
                let stillAllowed = await MainActor.run {
                    AppConfig.shared.crashReportConsent != .never
                }
                guard stillAllowed else {
                    AppLog.info("📮 [Crash] 上报中途用户改为「从不」,停止发送(清空由串行链上的任务负责)")
                    return
                }
                guard let body = CrashReportStore.summaryPayload(
                    entry: entry, uploaderVersion: version
                ) else { continue }
                var request = URLRequest(url: endpoint)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = body
                do {
                    let (_, response) = try await URLSession.shared.data(for: request)
                    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                    guard (200..<300).contains(statusCode) else {
                        AppLog.info("📮 [Crash] 上报被拒(\(statusCode)),留待下次")
                        continue
                    }
                    // 删除**不在这里做**:上传在链外,扫描在链上,这里无条件删会把
                    // 扫描并发合入的新 occurrence 连文件带走——那份报告已标 processed,
                    // 丢了就是永久丢(2026-08-16 Codex 第八轮 P1)。删除挪到链上按
                    // 快照计数对账;逐条入队,批次中途被取消也不漏掉已传成功的。
                    let snapshot = entry.occurrences
                    let fingerprint = entry.fingerprint
                    await MainActor.run {
                        enqueue { await reconcileAfterUpload(fingerprint: fingerprint, uploadedOccurrences: snapshot) }
                    }
                    AppLog.info("📮 [Crash] 已上报 \(entry.kind) ×\(snapshot) (\(fingerprint.prefix(8)))")
                } catch {
                    // 离线/服务器不在:pending 原样保留,下次启动重试
                    AppLog.info("📮 [Crash] 上报失败留待下次: \(error.localizedDescription)")
                }
            }
        }
    }

}
