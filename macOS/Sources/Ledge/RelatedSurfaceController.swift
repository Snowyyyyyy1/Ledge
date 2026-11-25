import AppKit
import CoreGraphics

// 关联表面的 alpha 管理(SPEC §3)。
//
// Electron/Chromium 类 App 的一个窗口在 WindowServer 里往往是**多个表面**(阴影层、边框层、
// popover)。只对主窗口设 alpha 会留下可见"鬼影"——一圈阴影浮在屏幕上,窗口本体却不见了。
//
// 与 session 分开的理由:这一层只跟 (pid, windowID, frame) 打交道,不需要知道
// placement 或 generation。它有自己的性能约束,也只有它需要关心:
// 全系统窗口枚举实测 6–21ms,绝不能进展开/收起的关键路径。

struct RelatedSurfaceHandoff {
    let token: UInt64
    let surfaceIDs: [CGWindowID]
}

@MainActor
final class RelatedSurfaceController {
    /// 缓存刷新的最小间隔:枚举虽已移出主线程,但仍是与 WindowServer 的同步通信,
    /// 而 WindowServer 同时在合成我们的窗口移动。表面集合不会频繁变,没必要每次都问。
    private static let refreshInterval: TimeInterval = 2.0

    private let pid: pid_t
    private var cachedIDs: [CGWindowID] = []
    private var lastRefreshAt: UInt64 = 0
    /// 刷新轮次:异步枚举回来时若已作废(session 换代/释放)则丢弃
    private var generation: UInt64 = 0
    /// 收起代理期间被隐藏的精确表面集合。新事务开始后旧事务不得再恢复它们。
    private var handoffToken: UInt64 = 0
    /// The handoff can outlive the first WindowServer enumeration. Keep the
    /// mutable set here so surfaces discovered by the refresh task can still
    /// be restored if the geometry commit later fails.
    private var activeHandoffSurfaceIDs: Set<CGWindowID> = []
    private var activeHandoffAlpha: Float?

    init(pid: pid_t) {
        self.pid = pid
    }

    /// 首次吸附时同步建立缓存:此刻窗口刚可见、表面最完整,
    /// 且吸附路径不在意一次性 20ms(展开/收起才在意)
    func prime(primary: CGWindowID, visibleFrame: CGRect) {
        cachedIDs = WindowSurfaces.relatedWindowIDs(primary: primary, pid: pid, frameHint: visibleFrame)
    }

    /// 用缓存立即施加(主线程零阻塞),同时后台重算缓存并补设新出现的表面
    func apply(_ alpha: Float, primary: CGWindowID, frameHint: CGRect) {
        // **每次 alpha 变更都必须作废进行中的刷新**:它捕获的是旧 alpha,完成得晚就把旧值
        // 抹到新发现的表面上。作废原本只写在 `refresh` 内部,而 `refresh` 开头有节流——
        // 节流命中时直接 return,压根走不到那句 `generation += 1`,旧刷新于是活了下来。
        // 具体后果:收起(捕获 0.01)后在节流窗口内立刻展开,主窗口亮了,新冒出来的
        // 阴影/popover 层却被那次旧刷新按成 0.01;反过来则留下可见鬼影
        // (2026-08-15 Codex 审查发现)。
        generation += 1
        for id in cachedIDs where id != primary {
            PrivateAPI.setWindowAlpha(windowID: id, alpha: alpha)
        }
        refresh(applying: alpha, primary: primary, frameHint: frameHint)
    }

    /// 为一次代理交接冻结当前已知的表面集合。这个快照只用于回滚,避免旧事务在
    /// generation 失效后依赖“当前 windowID”而误碰新窗口。交接开始时强制发起一次
    /// 后台枚举,因为缓存可能恰好处在两秒节流窗口内,而新出现的阴影/popover 不能等
    /// 下一次普通 alpha 刷新才被纳入交接。
    func beginHandoff(primary: CGWindowID, frameHint: CGRect?) -> RelatedSurfaceHandoff {
        handoffToken &+= 1
        generation &+= 1
        var ids = [primary]
        for id in cachedIDs where id != primary && !ids.contains(id) {
            ids.append(id)
        }
        activeHandoffSurfaceIDs = Set(ids)
        activeHandoffAlpha = nil
        refresh(
            applying: nil,
            primary: primary,
            frameHint: frameHint,
            force: true,
            handoffToken: handoffToken
        )
        return RelatedSurfaceHandoff(token: handoffToken, surfaceIDs: ids)
    }

    func applyHandoffAlpha(_ alpha: Float, handoff: RelatedSurfaceHandoff) {
        guard handoff.token == handoffToken, !activeHandoffSurfaceIDs.isEmpty else { return }
        activeHandoffAlpha = alpha
        for id in activeHandoffSurfaceIDs {
            PrivateAPI.setWindowAlpha(windowID: id, alpha: alpha)
        }
    }

    /// 只允许仍拥有这次交接的事务回滚,并同时作废已排队的旧刷新。
    func restoreHandoff(_ handoff: RelatedSurfaceHandoff, alpha: Float = 1.0) {
        guard handoff.token == handoffToken, !activeHandoffSurfaceIDs.isEmpty else { return }
        let ids = activeHandoffSurfaceIDs
        activeHandoffSurfaceIDs.removeAll(keepingCapacity: true)
        activeHandoffAlpha = nil
        generation &+= 1
        for id in ids {
            PrivateAPI.setWindowAlpha(windowID: id, alpha: alpha)
        }
    }

    /// A successful collapse no longer has a rollback owner. Clearing the
    /// snapshot prevents a late caller from restoring an already-snapped
    /// window's surfaces.
    func completeHandoff(_ handoff: RelatedSurfaceHandoff) {
        guard handoff.token == handoffToken else { return }
        activeHandoffSurfaceIDs.removeAll(keepingCapacity: true)
        activeHandoffAlpha = nil
    }

    /// session 换代/释放时作废进行中的刷新
    func invalidate() {
        generation += 1
        handoffToken &+= 1
        activeHandoffSurfaceIDs.removeAll(keepingCapacity: true)
        activeHandoffAlpha = nil
    }

    private func refresh(
        applying alpha: Float?,
        primary: CGWindowID,
        frameHint: CGRect?,
        force: Bool = false,
        handoffToken: UInt64? = nil
    ) {
        guard force || WindowGeometryDriver.secondsSince(lastRefreshAt) > Self.refreshInterval else { return }
        lastRefreshAt = DispatchTime.now().uptimeNanoseconds
        generation += 1
        let gen = generation
        let refreshHandoffToken = handoffToken
        let currentPID = pid
        Task { @MainActor [weak self] in
            let ids = await Task.detached(priority: .userInitiated) {
                WindowSurfaces.relatedWindowIDs(primary: primary, pid: currentPID, frameHint: frameHint)
            }.value
            guard let self else { return }
            let generationMatches = self.generation == gen
            let handoffMatches = refreshHandoffToken.map { self.handoffToken == $0 } ?? false
            // A forced discovery belongs to the active handoff token. A normal alpha
            // update may advance `generation` while that enumeration is in flight;
            // the discovered surfaces must still join the same rollback set instead
            // of being discarded as stale.
            guard generationMatches || handoffMatches else { return }
            let added = ids.filter { !self.cachedIDs.contains($0) }
            self.cachedIDs = ids
            if handoffMatches, !self.activeHandoffSurfaceIDs.isEmpty {
                self.activeHandoffSurfaceIDs.formUnion(ids)
                if let handoffAlpha = self.activeHandoffAlpha {
                    for id in added where id != primary {
                        PrivateAPI.setWindowAlpha(windowID: id, alpha: handoffAlpha)
                    }
                }
            } else if generationMatches, let handoffAlpha = self.activeHandoffAlpha {
                self.activeHandoffSurfaceIDs.formUnion(added)
                for id in added where id != primary {
                    PrivateAPI.setWindowAlpha(windowID: id, alpha: handoffAlpha)
                }
            } else if generationMatches, let alpha {
                // 缓存期间新出现的表面(新开的 popover/阴影层)补设,否则会留下可见鬼影
                for id in added where id != primary {
                    PrivateAPI.setWindowAlpha(windowID: id, alpha: alpha)
                }
            }
        }
    }
}
