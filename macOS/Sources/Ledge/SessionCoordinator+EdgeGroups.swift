import AppKit

// 融合条(SPEC §10:同边缘多窗口)。
// 它是"对 session 集合的派生视图",不属于拖拽——拖拽只是它众多触发点之一:
// 吸附、换边、解除、窗口消失、审计放弃、重新落屏都要刷新它。

extension SessionCoordinator {
    private struct EdgeGroupKey: Hashable {
        let screen: CGRect
        let edge: SnapEdge
    }

    /// 派生层是纯函数,这里只负责"喂快照 + 派发结果"。
    /// 任何改变边缘成员集合的事件都要调它:吸附、换边、解除、窗口消失、重新落屏。
    func refreshEdgeGroups() {  // ← 跨文件扩展所需
        let managed = sessions.values.filter { $0.placement.edge != nil }
        let groups = Dictionary(grouping: managed) { session in
            EdgeGroupKey(screen: session.lockedScreenFrame ?? .zero, edge: session.placement.edge!)
        }
        for (key, members) in groups {
            let blocked = EaveTerritory.blockedRanges(
                EaveTerritoryReader.shared.claims, edge: key.edge, screen: key.screen
            )
            // 独占该边、也没有邻居要让时不派分段,指示条回到"高度反映窗口高度"的自然形态
            guard members.count > 1 || !blocked.isEmpty else {
                members.first?.applyIndicatorSegment(nil, ordinal: nil)
                continue
            }
            let segments = SnapGeometry.deriveSegments(
                members: members.map {
                    SnapGeometry.EdgeMember(
                        id: $0.id, bundleID: $0.bundleID, top: $0.snappedTop, height: $0.snappedHeight
                    )
                },
                visibleFrame: ScreenGeometry.visibleFrameAX(for: key.screen),
                blocked: blocked
            )
            let byID = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
            for member in members {
                var segment = byID[member.id]
                // 独占时没让出东西就仍走自然形态:分段是快照,自然形态跟着窗口高度实时变
                if members.count == 1, segment?.top == member.snappedTop,
                   segment?.height == member.snappedHeight {
                    segment = nil
                }
                member.applyIndicatorSegment(
                    segment.map { ($0.top, $0.height) }, ordinal: segment?.ordinal
                )
            }
        }
    }

    /// 窗口收纳位的几何变了:合并到下一轮主循环重排一次。一次拖动、一次重排里的多次赋值只算一次;
    /// 结果不变时 `applyIndicatorSegment` 什么也不做,所以多排一次没有副作用。
    func setNeedsEdgeGroupRefresh() {
        guard !edgeGroupRefreshScheduled else { return }
        edgeGroupRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.edgeGroupRefreshScheduled = false
                guard self.started, !self.isShuttingDown, !self.isSystemSleeping else { return }
                self.refreshEdgeGroups()
            }
        }
    }

    /// 同边缘同时只允许一个展开:两个展开的窗口会叠在一起,谁也用不成(SPEC §10)
    func collapseSiblings(of session: WindowSession) async {  // ← 跨文件扩展所需
        guard let edge = session.placement.edge, let screen = session.lockedScreenFrame else { return }
        for other in Array(sessions.values)
        where other !== session && other.isExpanded
            && other.placement.edge == edge && other.lockedScreenFrame == screen {
            await other.collapse()
        }
    }

    /// Eave 在一条边上新开了面板:同屏同边上展开着的窗口收起来,和上面"同边只留一个展开"
    /// 是同一条规则,只是另一个展开来自邻居(SPEC §10 一边展开、另一边收起)。
    /// 固定的不收:`collapse()` 的 `.automatic` 本来就过不了固定闸,这里先滤掉免得空跑一趟。
    func collapseExpanded(beside panel: NeighborPanel) {  // ← 跨文件扩展所需
        guard started, !isShuttingDown, !isSystemSleeping else { return }
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        let targets = sessions.values.filter {
            $0.isExpanded && !$0.isPinned && $0.placement.edge == panel.edge
                && ($0.lockedScreenFrame?.contains(center) ?? false)
        }
        guard !targets.isEmpty else { return }
        AppLog.info("🧱 [Territory] Eave 在\(panel.edge.rawValue)边开了面板,收起 \(targets.map(\.tag).joined(separator: ","))")
        Task { @MainActor in
            for session in targets { await session.collapse() }
        }
    }
}
