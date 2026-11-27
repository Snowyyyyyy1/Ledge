import AppKit

// 拖拽落点 → session 语义(SPEC §4)。
// 传输(全局 monitor)与落点(SnapDragController)不在这里;这里只回答"落点意味着什么",
// 因为只有 coordinator 知道这个窗口是不是已经在管。

extension SessionCoordinator {
    /// controller 只说"窗口落在哪儿",这里决定那意味着什么——它才知道窗口是不是已经在管
    func applyDrop(_ drop: SnapDragController.Drop) async {  // ← 跨文件扩展所需
        let existing = windowIndex[drop.windowID].flatMap { sessions[$0] }

        guard let edge = drop.edge else {
            // 已管理窗口被拖离边缘松手 = 解除吸附,窗口留在用户放置的位置(SPEC §4)
            guard let existing else { return }
            AppLog.info("↩️ [Coordinator] \(existing.tag) 拖离边缘,解除吸附")
            // 交还失败同样要补救:窗口可能还在屏外,而 session 马上就没了
            // (与 restoreAndRelease 同一形状,上一轮只修了那一半;2026-08-16 Codex 复审)
            // `.superseded` 不回收:交还途中窗口又被拖回边缘吸上了,这个 session 归那一轮所有
            let outcome = await existing.detachInPlace()
            guard outcome != .superseded else { return refreshEdgeGroups() }
            removeSession(existing)
            retryStranded(count: outcome == .stranded ? 1 : 0, context: "拖离边缘")
            refreshEdgeGroups()
            return
        }

        // 已管理窗口再次拖到边缘 = 同一 session 内原子重吸附(支持换边;HARDENING §4)
        if let existing {
            AppLog.info("🔁 [Coordinator] \(existing.tag) 重新吸附到 \(edge.rawValue)")
            // `.superseded` 不回收:那个 session 已经归更新的一轮所有,这里删掉它
            // 等于把一个藏起来的窗口从账本上抹掉(见 WindowSession.SnapOutcome)
            switch await existing.resnap(
                to: edge, windowFrame: drop.frame, screen: drop.screen, window: drop.window
            ) {
            case .snapped, .superseded: break
            case .failed:
                let recovery = await existing.detachInPlace()
                guard recovery != .superseded else { break }
                removeSession(existing)
                retryStranded(
                    count: recovery == .stranded ? 1 : 0,
                    context: "重新吸附失败"
                )
            }
            refreshEdgeGroups()
            return
        }

        // 仅因存在临时收纳会话而放行的同进程其他未受管窗口，拖到边缘不应新建吸附
        guard allowedBundleIDs.contains(drop.bundleID) else { return }

        let session = WindowSession(
            pid: drop.pid, bundleID: drop.bundleID, window: drop.window, rescueStore: rescueStore
        )
        wireSession(session)
        sessions[session.id] = session
        // 同步占位二级索引:snap() 首次 await 期间若再有拖拽或快捷键命中同一窗口，不得新建重复 session
        windowIndex[drop.windowID] = session.id
        // 同上:被后一次拖拽取代时,session 归那一轮所有,删掉它窗口就没人管了
        if case .failed = await session.snap(to: edge, windowFrame: drop.frame, screen: drop.screen) {
            let recovery = await session.detachInPlace()
            guard recovery != .superseded else {
                refreshEdgeGroups()
                return
            }
            removeSession(session)
            retryStranded(count: recovery == .stranded ? 1 : 0, context: "吸附失败")
        }
        refreshEdgeGroups()
    }
}
