import AppKit
import CoreGraphics

// 收纳态审计(SPEC §11)。
//
// 立足点是**不信任通知**:Spike3 实测 ego lite 的 observer 全部注册成功却一条 moved
// 都不交付,Finder 的 window 级通知直接 unsupported。所以审计走 WindowServer 直读
// (零 AX IPC),两类一并覆盖,且不进目标进程——卡死的 App 也拖不住审计。
//
// 这一层放在 WindowSession 的扩展里而不是独立类型:它读写的正是 session 的核心状态
// (placement / snappedY / snappedWindowSize / 对抗计数),独立成类只会把这些状态
// 拆成两份再用回调同步——那是 fork 散落布尔状态的老路。分文件是为了让状态机主干可读。

@MainActor
extension WindowSession {

    /// 审计结论;coordinator 据此决定该 session 是否需要转入兼容轮询
    enum AuditVerdict {
        case skipped      // 非收纳态或身份不全,本轮不审
        case ok           // 几何与状态一致
        case corrected    // 抓到漂移并已重发收纳位
        /// 放弃管理(窗口恢复为普通窗口)。`recovered` = 交还时窗口是否真的回到了屏内。
        ///
        /// **成败必须由裁决带出去,不能在这里就地补救。** 上一版在审计内部直接触发
        /// 救援重放,而那一刻 coordinator 还没 removeSession——重放看见窗口"仍被管理"
        /// 就跳过了,补救等于一次都没生效;删完之后又没有第二次触发
        /// (2026-08-16 Codex 第四轮抓到:修复本身在错误的时点上)。
        case surrendered(recovered: Bool)
        case windowGone   // 窗口已消失,而销毁通知从未送达
    }

    static let compatExitStreak = 3
    /// 有界补正的上限,数的是**未解决的轮次**而不是"抢过几次"——名字曾经叫
    /// `maxPositionFights`,而它一直也在数前者;两者只有在"我们推得出去"时才相同。
    static let maxUnresolvedRounds = 3

    /// 低频审计:**零 AX IPC**,只读 WindowServer 侧几何。
    /// 不信任通知正是审计存在的理由 —— Spike3 实测 ego lite 的 observer 全部注册成功却一条
    /// moved 都不交付,Finder 的 window 级通知直接 unsupported。走 WindowServer 直读则两者都覆盖,
    /// 且不进目标进程,卡死的 App 也拖不住审计。
    /// `systemSettled = false`:系统正处于拓扑变化/唤醒后的不稳定期。此时漂移**不能按字面
    /// 解读**——位置写不进去不是目标 App 在对抗,窗口出现在屏幕中间也不是有人搬走了它,
    /// 那可能只是 rehome 跨屏搬运的中间态。两条判定因此共用这一个前提。
    ///
    /// **必填,无默认值**:它与 coordinator 的 `settling` 之间只有这一根线,而 73817f1
    /// 的事故(拓扑抖动 6 秒烧光对抗计数、三窗口全被放弃)就差在这个前提上。给默认值
    /// 意味着调用点丢了实参也照常编译、233 个测试照常全绿——静默退化的形状,不留。
    /// 救援记录的心跳。
    ///
    /// `updatedAt` 只在吸附/展开/收起/换屏时刷新,而 `RescueStore.recordTTL` 是 7 天:
    /// 一个收纳之后一直没动过的窗口,第 8 天记录就会被当成陈旧丢掉——而"长期收着没动"
    /// 恰恰是最依赖救援记录的状态,用户早就忘了它在那儿,真崩了连去哪找都不知道
    /// (2026-08-15 并行会话在存储层发现,根治点在这里)。
    ///
    /// 挂在现成的全量审计节拍上,每天最多刷一次:`commitWindowID` 只写本地存储,
    /// **零 AX IPC**,不给目标 App 添任何负担。
    func touchRescueRecordIfDue(now: TimeInterval) {
        guard case .snapped(let edge) = placement,
              let windowID, let screen = lockedScreenBox,
              now - lastRescueTouch >= Self.rescueHeartbeat,
              now >= nextRescueTouchAttempt else { return }
        let frame = CGRect(origin: CGPoint(x: 0, y: snappedY), size: snappedWindowSize)
        if commitWindowID(windowID, frame: frame, screen: screen, edge: edge) == .committed {
            lastRescueTouch = now
            nextRescueTouchAttempt = 0
        } else {
            nextRescueTouchAttempt = now + Self.rescueHeartbeatRetry
        }
    }

    /// 交还结局 → 审计裁决。**`.superseded` 必须落到 `.skipped`**:那意味着交还途中
    /// 有新一轮接管了这个 session,报 `.surrendered` 会让协调器把新一轮的 session 删掉,
    /// 窗口重新收好了却没人管(2026-08-16 Codex 第八轮)。
    private func verdict(for outcome: DetachOutcome) -> AuditVerdict {
        switch outcome {
        case .recovered: return .surrendered(recovered: true)
        case .stranded: return .surrendered(recovered: false)
        case .superseded: return .skipped
        }
    }

    func auditSnappedGeometry(systemSettled: Bool) async -> AuditVerdict {
        guard !isSuspendedForSleep, !isAwaitingAXRecovery else { return .skipped }
        guard case .snapped(let edge) = placement,
              let screen = lockedScreenBox,
              let windowID else { return .skipped }
        guard let actual = WindowSurfaces.bounds(of: windowID) else {
            // 读不到 ≠ 不存在。`bounds` 走的 `optionIncludingWindow` **只答屏上窗口**:
            // App 被 ⌘H 隐藏、窗口被最小化时它都返回 nil,而窗口分明还在。
            // 实测(2026-08-10):收纳中的 TextEdit 被 ⌘H,下一次全量审计就判"窗口已消失",
            // 而进程活着 → 记录被当作"确证无可救"删掉;取消隐藏后窗口停在屏外,线索已经没了。
            // `presence` 用 `optionAll` 再问一次(同样零 AX IPC),把"看不见"摘出去。
            switch WindowSurfaces.presence(windowID: windowID, pid: pid) {
            case .present:
                noteInvisible()
                return .skipped
            case .unavailable:
                enterCompatPolling(reason: "WindowServer 窗口列表不可用")
                return .skipped
            case .absent:
                // 唤醒/换屏的现成沉降期也保护销记录,不只保护位置对抗计数。
                guard systemSettled else { return .skipped }
            }
            // 查不到窗口有两种成因,处置**相反**:
            //  · 进程还活着 → 用户关掉了这个窗口,确证没了,记录可以删;
            //  · 进程已经死了 → 窗口同样查不到,但它会随 App 重启**原样回到收纳位**
            //    (2026-08-10 实测:TextEdit 收纳在 x=1727,kill -9 重开后仍在 x=1727),
            //    记录一删就再没有线索,窗口永久滞留屏外。
            // 这条判定比 `appTerminated` 先跑到(审计是定时的),不在这里分开就等于没修。
            AppLog.info("🔎 [Audit] \(tag) 已消失(销毁通知未送达),释放 session"
                + (ownerAlive ? "" : ",进程已退出 → 保留救援记录待收编"))
            releaseAfterWindowGone(reason: "audit-window-gone", dropRescueRecord: ownerAlive)
            return .windowGone
        }

        noteVisibleAgain()

        // 期望收纳位按**实测尺寸**重算:App 自行改尺寸会让原收纳位失真
        // (本该留 1pt,变成留一大块可见、或整个窗口飞到屏外更远处)
        let expected = SnapGeometry.collapsedOrigin(
            edge: edge,
            windowFrame: CGRect(origin: CGPoint(x: 0, y: snappedY), size: actual.size),
            screen: screen
        )
        guard abs(actual.minX - expected.x) > SnapGeometry.landedTolerance ||
              abs(actual.minY - expected.y) > SnapGeometry.landedTolerance else {
            auditTally = .clean
            lastCorrectionLanded = true   // 没有漂移 = 基准干净,下一轮从头算
            noteCleanAudit()
            return .ok
        }

        // 漂移被审计抓到 = 这条通道漏了事件,无论 observer 说自己注册得多成功
        snappedWindowSize = actual.size

        auditTally = SnapGeometry.nextTally(
            auditTally, systemSettled: systemSettled, lastCorrectionLanded: lastCorrectionLanded
        )

        // 判据见 shouldSurrenderToExternalIntent:窗口在屏上**且已经纠正过仍在屏上**
        if systemSettled, SnapGeometry.shouldSurrenderToExternalIntent(
            actual: actual, screens: ScreenGeometry.allFramesAX(), fightStreak: auditTally.fights
        ) {
            AppLog.info("🔎 [Audit] \(tag) 纠正后窗口仍被放在屏上,判定为外部意图,交还管理权")
            return verdict(for: await detachInPlace())
        }

        guard auditTally.unresolved <= Self.maxUnresolvedRounds else {
            // 有界补正的边界:打不过就别打了。留着"状态说已收纳、窗口却在屏上晃"是最坏的结果,
            // 老实交出管理权,让窗口变回普通窗口。
            // 把"抢不过"和"推不出去"在日志里分开:两者的处置一样(交还),
            // 但事后复盘要问的问题完全不同——一个去查那个 App 的窗口管理,
            // 一个去查它的 AX lane 为什么卡住
            AppLog.info("🔎 [Audit] \(tag) 连续 \(auditTally.unresolved) 轮没能收回收纳位,放弃管理"
                + (auditTally.fights == 0 ? "(补正一次都没送到,目标 App 无响应)" : "(补正送到过 \(auditTally.fights) 次仍被搬回)"))
            // 索引清理由 coordinator 做,不走 onWindowGone(那条路的日志说的是"窗口消失")
            return verdict(for: await detachInPlace())
        }
        // 可见占比是"谁搬的"那条判定的唯一输入,一并记下来,否则事后无从复盘
        let visible = Int(SnapGeometry.visibleRatio(
            of: actual, screens: ScreenGeometry.allFramesAX()
        ) * 100)
        AppLog.info("🔎 [Audit] \(tag) 收纳位漂移 实际x=\(Int(actual.minX)) 期望x=\(Int(expected.x))"
            + " 可见\(visible)%,重发"
            + (systemSettled ? "(第 \(auditTally.unresolved) 轮未解决,其中 \(auditTally.fights) 轮推到位过)" : "(系统沉降期,不计次)"))
        enterCompatPolling(reason: "审计抓到漂移")
        // 轮次在这次 await 期间可能已经翻过(rehome/resnap 会清账并建立新基准),
        // 此时写回去等于把旧基准的结论盖在新基准的干净账本上
        let gen = generation
        let landed = await commitPosition(
            expected,
            patient: true,
            isCurrent: { [weak self] in self?.generation == gen }
        )
        guard generation == gen else { return .skipped }
        lastCorrectionLanded = landed
        if !lastCorrectionLanded {
            AppLog.warning("⚠️ [Audit] \(tag) 补正未落地(目标 App 无响应),本轮不计入对抗次数")
        }
        return .corrected
    }

    func enterCompatPolling(reason: String) {
        cleanAuditStreak = 0
        guard !needsCompatPolling else { return }
        needsCompatPolling = true
        AppLog.info("🔎 [Audit] \(tag) 转入兼容轮询: \(reason)")
    }

    /// 窗口存在但不在屏上:审计对它的几何一无所知,只能整轮跳过。跳过必须留下痕迹,
    /// 否则一个 session 可以长时间不被审计而无人知晓(SPEC §12);但也不必每个节拍说一遍。
    private func noteInvisible() {
        // 指示条是这个窗口的代理,窗口不在屏上它就不该留着(§11)。⌘H 有专门的通知走这条路
        // (那里更快),但通知不是每个 App 都给——审计这一层本来就是为"通知靠不住"存在的。
        //
        // **每一拍都收**,不跟着下面的日志去重:不可见期间照样有别的路径会把它显示回来
        // (`rehome` 换屏、`applyIndicatorSegment` 融合分段变化、展开态收起),
        // 只在第一拍收一次的话,那之后它就永久留在屏上了。`hide()` 幂等,重复调用没有代价。
        indicator.hide()
        guard !invisibleReported else { return }
        invisibleReported = true
        AppLog.info("🔎 [Audit] \(tag) 存在但不在屏上"
            + "(最小化 / App 已隐藏),暂停审计并收起指示条——不当作窗口消失,救援记录保留")
    }

    private func noteVisibleAgain() {
        guard invisibleReported else { return }
        invisibleReported = false
        if case .snapped(let edge) = placement { showIndicator(edge: edge) }
        AppLog.info("🔎 [Audit] \(tag) 重新出现在屏上,恢复审计")
    }

    func noteCleanAudit() {
        guard needsCompatPolling else { return }
        cleanAuditStreak += 1
        guard cleanAuditStreak >= Self.compatExitStreak else { return }
        needsCompatPolling = false
        cleanAuditStreak = 0
        AppLog.info("🔎 [Audit] \(tag) 连续 \(Self.compatExitStreak) 轮一致,退出兼容轮询")
    }

}
