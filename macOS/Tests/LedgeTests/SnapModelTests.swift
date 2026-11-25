import XCTest

// SnapModel 纯函数测试(全部 AX 坐标系:左上原点)
final class SnapModelTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    /// 基准场景:可用区 == 物理区(Dock 在底部自动隐藏、菜单栏忽略不计)
    private var box: ScreenBox { ScreenBox(full: screen, visible: screen) }

    private let edgeMouse = CGPoint(x: 0, y: 300)          // 鼠标顶左边缘
    private let rightEdgeMouse = CGPoint(x: 1728, y: 300)  // 鼠标顶右边缘
    private let midMouse = CGPoint(x: 400, y: 300)         // 鼠标在半路

    func testSnapWithin40ptProximity() {
        // fork 语义:拖到距边 40pt 内松手即吸,含推出屏外的情况
        for x in [-120.0, -15.0, 0.0, 20.0, 39.0] {
            let frame = CGRect(x: x, y: 100, width: 400, height: 600)
            XCTAssertEqual(SnapGeometry.snapDecision(windowFrame: frame, visibleFrame: screen, mouseLocation: midMouse), .left, "x=\(x)")
        }
        let right = CGRect(x: 1728 - 400 - 39, y: 100, width: 400, height: 600)
        XCTAssertEqual(SnapGeometry.snapDecision(windowFrame: right, visibleFrame: screen, mouseLocation: midMouse), .right)
    }

    func testNoSnapBeyondProximity() {
        for x in [41.0, 300.0, 600.0] {
            let frame = CGRect(x: x, y: 100, width: 400, height: 600)
            XCTAssertNil(SnapGeometry.snapDecision(windowFrame: frame, visibleFrame: screen, mouseLocation: edgeMouse), "x=\(x)")
        }
    }

    func testBothEdgesResolvedByScore() {
        // 左侧深入 60、右侧深入 32:分数高者胜,与鼠标无关
        let frame = CGRect(x: -20, y: 100, width: 1740, height: 600)
        XCTAssertEqual(SnapGeometry.snapDecision(windowFrame: frame, visibleFrame: screen, mouseLocation: CGPoint(x: 1600, y: 300)), .left)
    }

    func testFullWidthTieResolvedByMouseHalf() {
        // 两边深入分数相同(平手):鼠标在屏幕中线哪侧就吸哪边
        let frame = CGRect(x: 0, y: 100, width: 1728, height: 600)
        XCTAssertEqual(SnapGeometry.snapDecision(windowFrame: frame, visibleFrame: screen, mouseLocation: CGPoint(x: 300, y: 300)), .left)
        XCTAssertEqual(SnapGeometry.snapDecision(windowFrame: frame, visibleFrame: screen, mouseLocation: CGPoint(x: 1500, y: 300)), .right)
    }

    func testCollapsedOriginLeavesOnePointPeek() {
        let frame = CGRect(x: -50, y: 100, width: 400, height: 600)
        let left = SnapGeometry.collapsedOrigin(edge: .left, windowFrame: frame, screen: box)
        XCTAssertEqual(left.x, -399)   // minX - width + 1
        let right = SnapGeometry.collapsedOrigin(edge: .right, windowFrame: frame, screen: box)
        XCTAssertEqual(right.x, 1727)  // maxX - 1
    }

    func testExpandedOriginFlushWithEdge() {
        let frame = CGRect(x: -50, y: 100, width: 400, height: 600)
        XCTAssertEqual(SnapGeometry.expandedOrigin(edge: .left, windowFrame: frame, visibleFrame: screen).x, 0)
        XCTAssertEqual(SnapGeometry.expandedOrigin(edge: .right, windowFrame: frame, visibleFrame: screen).x, 1328)
    }

    func testYClampedIntoScreen() {
        let tooLow = CGRect(x: -50, y: 900, width: 400, height: 600)  // 900+600 超出 1117
        let origin = SnapGeometry.collapsedOrigin(edge: .left, windowFrame: tooLow, screen: box)
        XCTAssertEqual(origin.y, 1117 - 600)
        let tooHigh = CGRect(x: -50, y: -80, width: 400, height: 600)
        XCTAssertEqual(SnapGeometry.collapsedOrigin(edge: .left, windowFrame: tooHigh, screen: box).y, 0)
    }

    func testIndicatorFrameOnEdge() {
        let frame = CGRect(x: -50, y: 100, width: 400, height: 600)
        let left = SnapGeometry.indicatorFrame(edge: .left, windowFrame: frame, visibleFrame: screen)
        XCTAssertEqual(left, CGRect(x: 0, y: 384, width: 32, height: 32))
        let right = SnapGeometry.indicatorFrame(edge: .right, windowFrame: frame, visibleFrame: screen)
        XCTAssertEqual(right.maxX, 1728)
        XCTAssertEqual(right.size, CGSize(width: 32, height: 32))
    }

    func testIndicatorFrameClampsSizeToSegmentAndVisibleFrame() {
        let segment = CGRect(x: 0, y: 0, width: 400, height: 40)
        let visible = CGRect(x: 0, y: 20, width: 800, height: 80)
        let frame = SnapGeometry.indicatorFrame(
            edge: .right,
            windowFrame: segment,
            visibleFrame: visible,
            iconSize: 64
        )

        XCTAssertEqual(frame.size, CGSize(width: 40, height: 40))
        XCTAssertEqual(frame.minY, visible.minY)
        XCTAssertEqual(frame.maxX, visible.maxX)
    }

    func testIndicatorHitFrameOnlyCoversIconAndContentSideBand() {
        let frame = CGRect(x: -50, y: 100, width: 400, height: 600)
        let left = SnapGeometry.indicatorHitFrame(
            edge: .left, windowFrame: frame, visibleFrame: screen, iconSize: 32
        )
        let right = SnapGeometry.indicatorHitFrame(
            edge: .right, windowFrame: frame, visibleFrame: screen, iconSize: 32
        )

        XCTAssertEqual(left, CGRect(x: 0, y: 384, width: 40, height: 32))
        XCTAssertEqual(right, CGRect(x: 1688, y: 384, width: 40, height: 32))
    }

    func testPhysicalEdgeTriggerIsSeparateFromIconHitFrame() {
        let physical = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let visible = CGRect(x: 80, y: 0, width: 1648, height: 1117)
        let frame = CGRect(x: -50, y: 100, width: 400, height: 600)

        let iconHit = SnapGeometry.indicatorHitFrame(
            edge: .left, windowFrame: frame, visibleFrame: visible, iconSize: 32
        )
        let edgeTrigger = SnapGeometry.indicatorEdgeTriggerFrame(
            edge: .left, windowFrame: frame, visibleFrame: visible,
            physicalFrame: physical, width: 2
        )

        XCTAssertEqual(edgeTrigger, CGRect(x: 0, y: 100, width: 2, height: 600))
        XCTAssertEqual(iconHit, CGRect(x: 80, y: 384, width: 40, height: 32))
        XCTAssertLessThan(edgeTrigger.maxX, iconHit.minX)
        let gapPoint = CGPoint(x: 40, y: 400)
        XCTAssertFalse(edgeTrigger.contains(gapPoint))
        XCTAssertFalse(iconHit.contains(gapPoint))
    }

    func testIndicatorHitFrameTracksIconSizeAndContainsIndicator() {
        let frame = CGRect(x: 100, y: 250, width: 400, height: 300)
        for iconSize in [24.0, 48.0, 64.0] {
            let hit = SnapGeometry.indicatorHitFrame(
                edge: .right,
                windowFrame: frame,
                visibleFrame: screen,
                iconSize: iconSize
            )
            let indicator = SnapGeometry.indicatorFrame(
                edge: .right,
                windowFrame: frame,
                visibleFrame: screen,
                iconSize: iconSize
            )

            XCTAssertEqual(hit.width, iconSize + SnapGeometry.indicatorHitEdgeBand)
            XCTAssertTrue(hit.contains(indicator), "iconSize=\(iconSize)")
        }
    }

    func testIndicatorHitFrameKeepsShortSegmentAndVisibleFrameSafe() {
        let segment = CGRect(x: 0, y: -40, width: 400, height: 30)
        let visible = CGRect(x: 80, y: 20, width: 600, height: 40)
        let hit = SnapGeometry.indicatorHitFrame(
            edge: .left,
            windowFrame: segment,
            visibleFrame: visible,
            iconSize: 64
        )
        let indicator = SnapGeometry.indicatorFrame(
            edge: .left,
            windowFrame: segment,
            visibleFrame: visible,
            iconSize: 64
        )

        XCTAssertEqual(hit, CGRect(x: 80, y: 20, width: 38, height: 30))
        XCTAssertTrue(hit.contains(indicator))
    }

    func testIndicatorHitFrameRejectsInvalidGeometry() {
        let frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        XCTAssertEqual(
            SnapGeometry.indicatorHitFrame(edge: .left, windowFrame: .zero, visibleFrame: screen),
            .zero
        )
        XCTAssertEqual(
            SnapGeometry.indicatorHitFrame(edge: .right, windowFrame: frame, visibleFrame: .zero),
            .zero
        )
        XCTAssertEqual(
            SnapGeometry.indicatorHitFrame(
                edge: .left,
                windowFrame: frame,
                visibleFrame: screen,
                iconSize: .infinity
            ),
            .zero
        )
    }

    func testIndicatorPreviewFrameRemainsRailGeometry() {
        let frame = CGRect(x: -50, y: 100, width: 400, height: 600)
        let preview = SnapGeometry.indicatorPreviewFrame(
            edge: .left,
            windowFrame: frame,
            visibleFrame: screen
        )

        XCTAssertEqual(preview, CGRect(x: 0, y: 100, width: 22, height: 600))
    }

    func testIndicatorIconSizeBoundsMatchSettingsContract() {
        XCTAssertEqual(ConfigBounds.indicatorIconSize, 24...64)
    }

    func testHoverToleranceContainment() {
        let frame = CGRect(x: 0, y: 100, width: 400, height: 600)
        XCTAssertTrue(SnapGeometry.isPoint(CGPoint(x: 410, y: 105), inside: frame, toleranceX: 12, toleranceY: 12))
        XCTAssertFalse(SnapGeometry.isPoint(CGPoint(x: 420, y: 105), inside: frame, toleranceX: 12, toleranceY: 12))
    }

    // MARK: - 崩溃救援落点(SPEC §8)

    /// 副屏在原点左侧(负 x),用于拓扑变化场景
    private let secondary = CGRect(x: -1512, y: 0, width: 1512, height: 982)
    private var secondaryBox: ScreenBox { ScreenBox(full: secondary, visible: secondary) }
    private let windowSize = CGSize(width: 400, height: 600)

    func testRescueOriginKeepsSafePositionWhenDisplayStillPresent() {
        // 原显示器还在 → 原样用记录里的贴边可见位
        let safe = CGPoint(x: 1328, y: 100)
        let origin = SnapGeometry.rescueOrigin(
            safeOrigin: safe, size: windowSize, recordedDisplay: screen, screens: [box, secondaryBox]
        )
        XCTAssertEqual(origin, safe)
    }

    func testRescueOriginFallsBackWhenRecordedDisplayGone() {
        // 记录的显示器已拔掉,安全位在已不存在的副屏上 → 落到现存屏幕并夹紧到屏内
        let safe = CGPoint(x: -1512, y: 100)
        let origin = SnapGeometry.rescueOrigin(
            safeOrigin: safe, size: windowSize, recordedDisplay: secondary, screens: [box]
        )
        XCTAssertEqual(origin.x, 0)     // 夹到主屏左边界
        XCTAssertEqual(origin.y, 100)
        XCTAssertTrue(SnapGeometry.isReachable(CGRect(origin: origin, size: windowSize), visibleFrames: [screen]))
    }

    func testRescueOriginClampsWindowFullyOnScreen() {
        // 安全位会让窗口右/下探出屏外 → 夹到刚好完整在屏内
        let origin = SnapGeometry.rescueOrigin(
            safeOrigin: CGPoint(x: 1700, y: 1050), size: windowSize, recordedDisplay: screen, screens: [box]
        )
        XCTAssertEqual(origin.x, 1728 - 400)
        XCTAssertEqual(origin.y, 1117 - 600)
    }

    func testRescueOriginSurvivesWindowLargerThanScreen() {
        // 窗口比屏幕还大:夹紧不能算出比左上角更靠外的值(max 兜底)
        let huge = CGSize(width: 3000, height: 2000)
        let origin = SnapGeometry.rescueOrigin(
            safeOrigin: CGPoint(x: 500, y: 500), size: huge, recordedDisplay: screen, screens: [box]
        )
        XCTAssertEqual(origin, CGPoint(x: 0, y: 0))
    }

    func testRescueOriginWithoutScreensReturnsSafeOrigin() {
        let safe = CGPoint(x: 42, y: 43)
        XCTAssertEqual(
            SnapGeometry.rescueOrigin(safeOrigin: safe, size: windowSize, recordedDisplay: screen, screens: []),
            safe
        )
    }

    func testIsReachableRejectsCollapsedPosition() {
        // 收纳位只有 1pt 在屏内 —— 正是"只拉 alpha 不移位置"留下的状态,必须判为未救回
        let collapsed = CGRect(
            origin: SnapGeometry.collapsedOrigin(
                edge: .left, windowFrame: CGRect(origin: .zero, size: windowSize), screen: box
            ),
            size: windowSize
        )
        XCTAssertFalse(SnapGeometry.isReachable(collapsed, visibleFrames: [screen]))
    }

    func testIsReachableAcceptsPartiallyVisibleWindow() {
        // 目标 App 把位置夹到自己允许的范围,只要露出足够抓取面积就算救回
        let partial = CGRect(x: -300, y: 100, width: 400, height: 600)
        XCTAssertTrue(SnapGeometry.isReachable(partial, visibleFrames: [screen]))
        // 只露 60pt 宽,不够抓
        XCTAssertFalse(SnapGeometry.isReachable(CGRect(x: -340, y: 100, width: 400, height: 600), visibleFrames: [screen]))
    }

    // MARK: - 融合条分段(SPEC §10)

    /// 不给 bundleID 就每个成员各属一个 App —— 分段派生本身与 App 归属无关,
    /// 只有序号那几条用例才需要指定
    private func member(
        _ top: CGFloat, _ height: CGFloat, _ bundleID: String = UUID().uuidString
    ) -> SnapGeometry.EdgeMember {
        SnapGeometry.EdgeMember(id: UUID(), bundleID: bundleID, top: top, height: height)
    }

    func testSingleMemberKeepsNaturalSpan() {
        let m = member(100, 600)
        let segs = SnapGeometry.deriveSegments(members: [m], visibleFrame: screen)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs[0].top, 100)
        XCTAssertEqual(segs[0].height, 600)
    }

    func testNonOverlappingMembersKeepNaturalSpans() {
        // 互不重叠时保留原样:指示条高度反映窗口高度,是有用的线索
        let a = member(0, 400)
        let b = member(500, 300)
        let segs = SnapGeometry.deriveSegments(members: [b, a], visibleFrame: screen)
        XCTAssertEqual(segs.map(\.top), [0, 500])
        XCTAssertEqual(segs.map(\.height), [400, 300])
    }

    func testOverlappingMembersSplitEvenly() {
        // 重叠意味着有窗口的入口被压住点不到 → 均分并集
        let a = member(100, 600)
        let b = member(200, 600)
        let segs = SnapGeometry.deriveSegments(members: [a, b], visibleFrame: screen)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].top, 100)
        XCTAssertEqual(segs[0].height, 350)     // 并集 100..800 均分
        XCTAssertEqual(segs[1].top, 450)
        XCTAssertEqual(segs[1].height, 350)
        // 分段之间不得再有重叠
        XCTAssertEqual(segs[0].top + segs[0].height, segs[1].top)
    }

    func testSegmentsStayOrderedByPosition() {
        // 输入顺序不影响结果顺序:轮转/派发都依赖稳定次序
        let a = member(600, 400)
        let b = member(100, 700)
        let segs = SnapGeometry.deriveSegments(members: [a, b], visibleFrame: screen)
        XCTAssertEqual(segs[0].id, b.id)
        XCTAssertEqual(segs[1].id, a.id)
    }

    // ─── 让边(Eave 要的段,SPEC §10)──────────────────────────────────────

    private func assertClear(
        _ segs: [SnapGeometry.EdgeSegment], of blocked: Range<CGFloat>, line: UInt = #line
    ) {
        for seg in segs {
            XCTAssertFalse(
                seg.top < blocked.upperBound && seg.top + seg.height > blocked.lowerBound,
                "\(seg.top)+\(seg.height) 压在 Eave 的 \(blocked) 上", line: line
            )
            XCTAssertGreaterThanOrEqual(seg.height, SnapGeometry.minSegmentHeight, line: line)
        }
    }

    func testThreeWindowsYieldTheMiddleToEave() {
        let eave: Range<CGFloat> = 500..<600
        let members = [member(0, 900), member(100, 900), member(200, 900)]
        let segs = SnapGeometry.deriveSegments(members: members, visibleFrame: screen, blocked: [eave])
        XCTAssertEqual(segs.count, 3)
        assertClear(segs, of: eave)
        // 并集 0..1100 扣掉 500..600 剩两块,三段按纵向次序填进去,互不重叠
        XCTAssertEqual(segs.map(\.top), [0, 250, 600])
        XCTAssertEqual(segs.map(\.height), [250, 250, 500])
        XCTAssertEqual(segs.map(\.id), members.map(\.id))
    }

    func testSegmentsAwayFromEaveStayAsTheyWere() {
        let members = [member(0, 400), member(500, 300)]
        let plain = SnapGeometry.deriveSegments(members: members, visibleFrame: screen)
        let yielded = SnapGeometry.deriveSegments(members: members, visibleFrame: screen, blocked: [900..<1000])
        XCTAssertEqual(plain, yielded)
    }

    func testLoneWindowShrinksToItsLargerFreePart() {
        let eave: Range<CGFloat> = 500..<600
        let segs = SnapGeometry.deriveSegments(members: [member(100, 600)], visibleFrame: screen, blocked: [eave])
        XCTAssertEqual(segs.first?.top, 100)
        XCTAssertEqual(segs.first?.height, 400)
    }

    func testLoneWindowSharesWhenTheFreePartIsTooShort() {
        // 窗口 100..200 被 Eave 120..200 压住,只剩 20pt:和 Eave 平分,并集太短就按 56pt 往下撑
        let segs = SnapGeometry.deriveSegments(members: [member(100, 100)], visibleFrame: screen, blocked: [120..<200])
        XCTAssertEqual(segs.first?.top, 100)
        XCTAssertEqual(segs.first?.height, 56)
    }

    func testMembersSpreadOverTheWholeEdgeWhenTheirUnionIsTooTight() {
        // 并集 0..200 扣掉 Eave 后放不下三段,退到整条可用边
        let eave: Range<CGFloat> = 50..<200
        let members = [member(0, 200), member(20, 180), member(40, 160)]
        let segs = SnapGeometry.deriveSegments(members: members, visibleFrame: screen, blocked: [eave])
        assertClear(segs, of: eave)
        XCTAssertEqual(segs.map(\.id), members.map(\.id))
    }

    func testNoRoomSharesTheEdgeWithEave() {
        // 让不开:Eave 那段当作一个成员一起均分并集 0..1100,四份各 275,Eave 按位置排第二
        let members = [member(0, 900), member(100, 900), member(200, 900)]
        let segs = SnapGeometry.deriveSegments(members: members, visibleFrame: screen, blocked: [60..<1100])
        XCTAssertEqual(segs.map(\.id), members.map(\.id))
        XCTAssertEqual(segs.map(\.top), [0, 550, 825])
        XCTAssertEqual(segs.map(\.height), [275, 275, 275])
    }

    func testEaveTakingTheWholeEdgeStillGetsAShare() {
        // 用户实际配置(2026-11-12):Eave 网站没设高度,公布整条右边 41..1077。
        // 不平分的话 Ledge 一寸不让,Eave 一寸都拿不到
        let eave: Range<CGFloat> = 41..<1077
        let members = [member(75, 989), member(200, 600)]
        let segs = SnapGeometry.deriveSegments(members: members, visibleFrame: screen, blocked: [eave])
        let union: Range<CGFloat> = 41..<1077
        let share = (union.upperBound - union.lowerBound) / 3
        // 按 top 排:Eave(41) 在最上,两个 Ledge 窗口拿下面两份
        XCTAssertEqual(segs.count, 2)
        for (seg, top) in zip(segs, [41 + share, 41 + 2 * share]) {
            XCTAssertEqual(seg.top, top, accuracy: 0.001)
            XCTAssertEqual(seg.height, share, accuracy: 0.001)
        }
        // Ledge 自己的两份之外,Eave 留下了一整份
        XCTAssertEqual(segs[0].top - union.lowerBound, share, accuracy: 0.001)
    }

    func testLoneWindowAgainstAWholeEdgeEaveGetsHalf() {
        // 用户要求(2026-11-12):单个 Ledge 窗口碰上 Eave 整条边,两者各分一半
        let segs = SnapGeometry.deriveSegments(members: [member(75, 989)], visibleFrame: screen, blocked: [41..<1077])
        XCTAssertEqual(segs.first?.top ?? 0, 559, accuracy: 0.001)       // 并集 41..1077,Eave 在上
        XCTAssertEqual(segs.first?.height ?? 0, 518, accuracy: 0.001)
    }

    func testSubtractingKeepsVerticalOrder() {
        let gaps = SnapGeometry.subtracting([600..<700, 100..<200], from: 0..<1000)
        XCTAssertEqual(gaps, [0..<100, 200..<600, 700..<1000])
    }

    func testTinyOverlapStillGivesUsableSegments() {
        // 三个窗口挤在很小的范围里:每段仍要放得下图标标签
        let members = [member(0, 40), member(10, 40), member(20, 40)]
        let segs = SnapGeometry.deriveSegments(members: members, visibleFrame: screen)
        XCTAssertEqual(segs.count, 3)
        for seg in segs {
            XCTAssertGreaterThanOrEqual(seg.height, SnapGeometry.minSegmentHeight - 0.001)
        }
    }

    func testSegmentsStayWithinScreen() {
        let members = [member(1000, 600), member(1050, 600)]
        let segs = SnapGeometry.deriveSegments(members: members, visibleFrame: screen)
        for seg in segs {
            XCTAssertGreaterThanOrEqual(seg.top, screen.minY)
            XCTAssertLessThanOrEqual(seg.top + seg.height, screen.maxY + 0.001)
        }
    }

    // MARK: - 同 App 序号(SPEC §10)

    func testCrossAppSegmentsGetNoOrdinal() {
        // 跨 App 靠图标与取色已经分得清,不该多出一个数字
        let segs = SnapGeometry.deriveSegments(
            members: [member(100, 600, "A"), member(200, 600, "B")], visibleFrame: screen
        )
        XCTAssertEqual(segs.map(\.ordinal), [nil, nil])
    }

    func testSameAppSegmentsNumberedTopDown() {
        // 编号跟着纵向次序走,与分段次序、快捷键轮转次序是同一个顺序
        let segs = SnapGeometry.deriveSegments(
            members: [member(700, 300, "A"), member(100, 300, "A")], visibleFrame: screen
        )
        XCTAssertEqual(segs.map(\.ordinal), [1, 2])
        XCTAssertEqual(segs.map(\.top), [100, 700])
    }

    func testOrdinalOnlyForAppsWithSiblings() {
        // 三段两个 App:只有成对的那个 App 拿到序号,落单的那个保持干净
        let segs = SnapGeometry.deriveSegments(
            members: [member(0, 200, "A"), member(300, 200, "B"), member(600, 200, "A")],
            visibleFrame: screen
        )
        XCTAssertEqual(segs.map(\.ordinal), [1, nil, 2])
    }

    func testOrdinalSurvivesEvenSplit() {
        // 重叠→均分那条分支同样要带序号,否则最需要区分的情形反而没有
        let segs = SnapGeometry.deriveSegments(
            members: [member(100, 600, "A"), member(200, 600, "A")], visibleFrame: screen
        )
        XCTAssertEqual(segs.map(\.ordinal), [1, 2])
    }

    func testLoneSegmentNeverGetsOrdinal() {
        let segs = SnapGeometry.deriveSegments(members: [member(100, 600, "A")], visibleFrame: screen)
        XCTAssertNil(segs[0].ordinal)
    }

    // MARK: - 显示器拓扑(P3a)

    /// 副屏紧贴主屏左侧:主屏左边缘对用户不是"屏幕边缘"
    private let leftNeighbor = CGRect(x: -1512, y: 0, width: 1512, height: 982)

    func testAdjacentScreenSuppressesThatEdge() {
        XCTAssertTrue(SnapGeometry.bordersAnotherScreen(edge: .left, screenFrame: screen, screens: [screen, leftNeighbor]))
        // 右边没有邻屏,照吸不误
        XCTAssertFalse(SnapGeometry.bordersAnotherScreen(edge: .right, screenFrame: screen, screens: [screen, leftNeighbor]))
    }

    func testSingleScreenHasNoAdjacency() {
        XCTAssertFalse(SnapGeometry.bordersAnotherScreen(edge: .left, screenFrame: screen, screens: [screen]))
        XCTAssertFalse(SnapGeometry.bordersAnotherScreen(edge: .right, screenFrame: screen, screens: [screen]))
    }

    func testCornerTouchingScreenIsNotAdjacent() {
        // 只在角上碰一下(垂直无重叠)不算相邻
        let above = CGRect(x: -1512, y: -982, width: 1512, height: 982)
        XCTAssertFalse(SnapGeometry.bordersAnotherScreen(edge: .left, screenFrame: screen, screens: [screen, above]))
    }

    func testRehomeKeepsScreenWhenStillPresent() {
        XCTAssertEqual(SnapGeometry.rehomeScreen(previous: screen, screens: [screen, leftNeighbor]), screen)
    }

    func testRehomePicksMostOverlappingSurvivor() {
        // 原屏被拔掉;幸存屏里与原区域重叠最多的胜出
        let gone = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let bigOverlap = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let tinyOverlap = CGRect(x: 1700, y: 1100, width: 800, height: 600)
        XCTAssertEqual(
            SnapGeometry.rehomeScreen(previous: gone, screens: [tinyOverlap, bigOverlap]),
            bigOverlap
        )
    }

    func testRehomeFallsBackWhenNothingOverlaps() {
        let gone = CGRect(x: 5000, y: 5000, width: 100, height: 100)
        XCTAssertEqual(SnapGeometry.rehomeScreen(previous: gone, screens: [screen]), screen)
        XCTAssertNil(SnapGeometry.rehomeScreen(previous: gone, screens: []))
    }

    func testClampYKeepsWindowVertically() {
        XCTAssertEqual(SnapGeometry.clampY(-50, height: 600, visibleFrame: screen), 0)
        XCTAssertEqual(SnapGeometry.clampY(900, height: 600, visibleFrame: screen), 1117 - 600)
        // 窗口比屏还高:夹到顶部而不是算出负数
        XCTAssertEqual(SnapGeometry.clampY(300, height: 2000, visibleFrame: screen), 0)
    }

    func testIsReachableRejectsFullyOffScreen() {
        XCTAssertFalse(SnapGeometry.isReachable(CGRect(x: -5000, y: 100, width: 400, height: 600), visibleFrames: [screen]))
        XCTAssertFalse(SnapGeometry.isReachable(CGRect(x: 100, y: 100, width: 400, height: 600), visibleFrames: []))
    }

    // MARK: - 漂移来源(SPEC §11:区分"App 在抗争"与"别人搬走了")

    func testCollapsedPositionIsJitterNotPlacement() {
        // 正常收纳位:只有 visualPeek 一线在屏内,任何漂移都该按 App 抗争处理
        let collapsed = SnapGeometry.collapsedOrigin(
            edge: .left, windowFrame: CGRect(x: 0, y: 100, width: 400, height: 600), screen: box
        )
        let frame = CGRect(origin: collapsed, size: CGSize(width: 400, height: 600))
        XCTAssertEqual(SnapGeometry.driftKind(actual: frame, screens: [screen]), .offscreenJitter)
    }

    func testPartiallyDriftedStillCountsAsJitter() {
        // 漂出一截但主体仍在屏外:App 只是不接受精确坐标,该继续对抗
        let frame = CGRect(x: -260, y: 100, width: 400, height: 600)   // 屏内 140/400 = 35%
        XCTAssertEqual(SnapGeometry.driftKind(actual: frame, screens: [screen]), .offscreenJitter)
    }

    func testWindowPlacedBackOnScreenIsRecognized() {
        // 被 Rectangle/Magnet 之流摆成左半屏:完整在屏内,该零对抗交还
        let halfScreen = CGRect(x: 0, y: 0, width: 864, height: 1117)
        XCTAssertEqual(SnapGeometry.driftKind(actual: halfScreen, screens: [screen]), .placedOnScreen)
    }

    func testWindowMovedToAnotherScreenIsRecognized() {
        // 搬到第二块屏:按所有屏幕取最大交集,否则会误判成"还在屏外"而白抗争三轮
        let second = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        let onSecond = CGRect(x: 1900, y: 100, width: 400, height: 600)
        XCTAssertEqual(SnapGeometry.driftKind(actual: onSecond, screens: [screen, second]), .placedOnScreen)
        XCTAssertEqual(SnapGeometry.driftKind(actual: onSecond, screens: [screen]), .offscreenJitter)
    }

    func testZeroAreaWindowFallsBackToJitter() {
        // 读到退化几何时不得判成"被搬走"——那会白白交出一个其实还受控的窗口
        XCTAssertEqual(
            SnapGeometry.driftKind(actual: CGRect(x: 0, y: 0, width: 0, height: 0), screens: [screen]),
            .offscreenJitter
        )
    }

    /// 判"落地"的尺子不能比判"正确"的尺子严:否则会有一段偏差区间,提交说没落地
    /// 而审计说位置正确——落在里面的 App 永远吸附不上,日志里却一切正常。
    func testLandedToleranceIsTheOnlyRuler() {
        XCTAssertGreaterThanOrEqual(SnapGeometry.landedTolerance, SnapGeometry.visualPeek,
                                    "容差比留白还小的话,合格的收纳位反而会被判成没落地")
    }

    // MARK: - 审计的两本账(2026-08-16 自伤回归)

    /// 事故是我自己造的:为了不把"卡住的 AX lane"误判成"App 在对抗",把计数挂在了
    /// "上一轮补正落地了吗"上面——**两个出口一起挂**。于是目标 App 彻底不响应时计数
    /// 永不增长,两条出口都不再触发,session 在兼容轮询里无限循环,还占着 `.managed`
    /// 把救援重放也挡在外面。修一个误判换来一个死循环,这几条锁的就是那次。
    func testUnresolvedCountsEvenWhenNothingWasDelivered() {
        var tally = SnapGeometry.AuditTally.clean
        for round in 1...5 {
            tally = SnapGeometry.nextTally(tally, systemSettled: true, lastCorrectionLanded: false)
            XCTAssertEqual(tally.unresolved, round, "推不出去照样是没解决,必须记账,否则边界消失")
            XCTAssertEqual(tally.fights, 0, "一次都没推出去,不能算有人在跟我们抢")
        }
    }

    func testFightsOnlyCountRoundsWeActuallyPushed() {
        var tally = SnapGeometry.AuditTally.clean
        tally = SnapGeometry.nextTally(tally, systemSettled: true, lastCorrectionLanded: true)
        tally = SnapGeometry.nextTally(tally, systemSettled: true, lastCorrectionLanded: false)
        tally = SnapGeometry.nextTally(tally, systemSettled: true, lastCorrectionLanded: true)
        XCTAssertEqual(tally.fights, 2)
        XCTAssertEqual(tally.unresolved, 3)
    }

    /// 沉降期的漂移由 SettlingWindow 负责,会自行消退。两本账都不该在那期间被烧掉——
    /// 尤其 unresolved:拔一次显示器就把"放弃管理"的额度用光,窗口会被无谓地交还。
    func testSettlingPeriodBurnsNeitherLedger() {
        var tally = SnapGeometry.AuditTally(fights: 1, unresolved: 2)
        for landed in [true, false] {
            tally = SnapGeometry.nextTally(tally, systemSettled: false, lastCorrectionLanded: landed)
        }
        XCTAssertEqual(tally, SnapGeometry.AuditTally(fights: 1, unresolved: 2))
    }

    /// 无响应的 App 必须在有界轮次内走到"放弃管理",这是有界补正的边界本身。
    func testWedgedLaneStillReachesTheGiveUpBoundary() {
        var tally = SnapGeometry.AuditTally.clean
        var rounds = 0
        while tally.unresolved <= 3, rounds < 100 {   // 3 = WindowSession.maxUnresolvedRounds
            tally = SnapGeometry.nextTally(tally, systemSettled: true, lastCorrectionLanded: false)
            rounds += 1
        }
        XCTAssertEqual(rounds, 4, "四轮之内必须越过边界;越不过就是死循环")
        XCTAssertFalse(SnapGeometry.shouldSurrenderToExternalIntent(
            actual: CGRect(x: 0, y: 0, width: 864, height: 1117), screens: [screen],
            fightStreak: tally.fights
        ), "一次都没推出去时,不能顺带判成'用户放的'")
    }

    /// 基准换了(换边/换屏/改尺寸)必须从零开始数,否则新基准下的第一次漂移
    /// 就可能直接顶过边界。这条锁的是"clean 就是全零"这个前提。
    func testCleanTallyIsAllZero() {
        XCTAssertEqual(SnapGeometry.AuditTally.clean, SnapGeometry.AuditTally(fights: 0, unresolved: 0))
    }

    // MARK: - 交还给外部意图(2026-08-07 真机事故回归)

    /// 事故:微信吸附后指示条自己消失。只凭一帧几何就交还,
    /// 把"App 抢了一下"误判成"用户要用它"。
    func testFirstObservationNeverSurrenders() {
        let onScreen = CGRect(x: 0, y: 0, width: 864, height: 1117)
        for streak in 0...1 {
            XCTAssertFalse(
                SnapGeometry.shouldSurrenderToExternalIntent(
                    actual: onScreen, screens: [screen], fightStreak: streak
                ),
                "streak=\(streak) 时不该交还:还没给过纠正的机会"
            )
        }
    }

    func testSurrendersOnceCorrectionDidNotStick() {
        // 纠正过一次仍在屏上 = 那个位置是别人要的
        let onScreen = CGRect(x: 0, y: 0, width: 864, height: 1117)
        XCTAssertTrue(SnapGeometry.shouldSurrenderToExternalIntent(
            actual: onScreen, screens: [screen], fightStreak: 2
        ))
    }

    func testNeverSurrendersWhileStillOffScreen() {
        // 仍在屏外徘徊 = App 不接受精确坐标,该继续有界补正,轮不到这条路
        let offScreen = CGRect(x: -843, y: 100, width: 862, height: 744)
        for streak in 0...5 {
            XCTAssertFalse(SnapGeometry.shouldSurrenderToExternalIntent(
                actual: offScreen, screens: [screen], fightStreak: streak
            ), "streak=\(streak)")
        }
    }

    func testVisibleRatio() {
        XCTAssertEqual(SnapGeometry.visibleRatio(of: screen, screens: [screen]), 1.0, accuracy: 0.001)
        let half = CGRect(x: -432, y: 0, width: 864, height: 1117)
        XCTAssertEqual(SnapGeometry.visibleRatio(of: half, screens: [screen]), 0.5, accuracy: 0.001)
        XCTAssertEqual(SnapGeometry.visibleRatio(of: .zero, screens: [screen]), 0)
    }

    // MARK: - 屏幕的两个矩形(Dock 在左侧 80pt、菜单栏 25pt)

    /// Dock 靠左时的可用区:左边让出 80,顶部让出菜单栏 25
    private let dockedVisible = CGRect(x: 80, y: 25, width: 1648, height: 1092)
    private var dockedBox: ScreenBox {
        ScreenBox(full: CGRect(x: 0, y: 0, width: 1728, height: 1117), visible: dockedVisible)
    }

    func testCollapsedOriginSlidesPastPhysicalEdgeNotDock() {
        // 收纳位必须落到**物理**屏外。若按可用区算(x = 80-400+1 = -319),
        // 那 1pt 会停在 x=80 —— 正好露在 Dock 右边的内容区里被用户看见。
        let frame = CGRect(x: 100, y: 100, width: 400, height: 600)
        let origin = SnapGeometry.collapsedOrigin(edge: .left, windowFrame: frame, screen: dockedBox)
        XCTAssertEqual(origin.x, -399)
        // 纵向仍要避开菜单栏
        let high = CGRect(x: 100, y: 0, width: 400, height: 600)
        XCTAssertEqual(SnapGeometry.collapsedOrigin(edge: .left, windowFrame: high, screen: dockedBox).y, 25)
    }

    func testExpandedOriginAvoidsDock() {
        let frame = CGRect(x: 100, y: 100, width: 400, height: 600)
        XCTAssertEqual(
            SnapGeometry.expandedOrigin(edge: .left, windowFrame: frame, visibleFrame: dockedVisible).x, 80
        )
        XCTAssertEqual(
            SnapGeometry.expandedOrigin(edge: .right, windowFrame: frame, visibleFrame: dockedVisible).x,
            1728 - 400
        )
    }

    func testIndicatorSitsInsideUsableAreaNotOnTopOfDock() {
        // 指示条层级高于 Dock 与菜单栏,贴物理边就会压在 Dock 图标和苹果菜单上
        let frame = CGRect(x: 100, y: 0, width: 400, height: 600)
        let left = SnapGeometry.indicatorFrame(edge: .left, windowFrame: frame, visibleFrame: dockedVisible)
        XCTAssertEqual(left.minX, 80)
        XCTAssertEqual(left.minY, 309)
        let right = SnapGeometry.indicatorFrame(edge: .right, windowFrame: frame, visibleFrame: dockedVisible)
        XCTAssertEqual(right.maxX, 1728)
    }

    func testSnapDecisionMeasuresFromUsableEdge() {
        // 用户拖到贴着 Dock(x=90,距可用边 10)就该算顶到边了;
        // 按物理边算的话他得再往 Dock 里推 80pt 才吸得上,手感是坏的
        let atDock = CGRect(x: 90, y: 100, width: 400, height: 600)
        XCTAssertEqual(
            SnapGeometry.snapDecision(windowFrame: atDock, visibleFrame: dockedVisible, mouseLocation: midMouse),
            .left
        )
    }

    func testReachabilityIgnoresAreaHiddenBehindDock() {
        // 整个躲在 Dock 后面的窗口层级上根本点不到,不能算"已救回"
        let behindDock = CGRect(x: -320, y: 100, width: 400, height: 600)   // 屏内 80pt 全在 Dock 下
        XCTAssertFalse(SnapGeometry.isReachable(behindDock, visibleFrames: [dockedVisible]))
        XCTAssertTrue(SnapGeometry.isReachable(behindDock, visibleFrames: [screen]))
    }

    // MARK: - 快捷键收纳的选边(SPEC §4)

    /// 按快捷键时窗口通常摆在屏幕中间、鼠标也不在窗上,`snapDecision` 的两个输入都不成立
    func testNearerEdgePicksSideByWindowCenter() {
        let visible = CGRect(x: 0, y: 0, width: 1728, height: 1084)
        let left = CGRect(x: 100, y: 100, width: 600, height: 700)      // 中心 400
        let right = CGRect(x: 1000, y: 100, width: 600, height: 700)    // 中心 1300
        XCTAssertEqual(SnapGeometry.nearerEdge(windowFrame: left, visibleFrame: visible), .left)
        XCTAssertEqual(SnapGeometry.nearerEdge(windowFrame: right, visibleFrame: visible), .right)
    }

    /// 恰好居中必须有定死的答案,否则连按两次会去不同的边
    func testNearerEdgeIsDeterministicWhenCentred() {
        let visible = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let centred = CGRect(x: 200, y: 0, width: 600, height: 700)     // 中心 500 = 屏幕中线
        XCTAssertEqual(SnapGeometry.nearerEdge(windowFrame: centred, visibleFrame: visible), .left)
        XCTAssertEqual(SnapGeometry.nearerEdge(windowFrame: centred, visibleFrame: visible), .left)
    }

    /// 判据必须相对**所在屏幕**,不是全局坐标——副屏上的窗口 x 很大,却可能靠该屏左边
    func testNearerEdgeIsRelativeToItsOwnScreen() {
        let secondary = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        let nearLeftOfSecondary = CGRect(x: 1800, y: 100, width: 500, height: 700)   // 中心 2050
        XCTAssertEqual(
            SnapGeometry.nearerEdge(windowFrame: nearLeftOfSecondary, visibleFrame: secondary), .left)
        let nearRightOfSecondary = CGRect(x: 3000, y: 100, width: 500, height: 700)  // 中心 3250
        XCTAssertEqual(
            SnapGeometry.nearerEdge(windowFrame: nearRightOfSecondary, visibleFrame: secondary), .right)
    }

    // MARK: - 展开态的"还在这儿"(SPEC §10 的震荡)

    // 实测数值(2026-08-09):右边缘两段 y=396 h=259 与 y=654 h=259,指示条 x=3306 宽 22
    private let seg1 = CGRect(x: 3306, y: 396, width: 22, height: 259)
    private let seg2 = CGRect(x: 3306, y: 654, width: 22, height: 259)
    /// 展开后回自然位置,与它那一段完全错开——这正是震荡的前提
    private let expandedElsewhere = CGRect(x: 2742, y: 900, width: 586, height: 380)

    func testMouseInsideExpandedWindowIsWithinReach() {
        XCTAssertTrue(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3000, y: 1000), window: expandedElsewhere, indicator: seg1,
            toleranceX: 12, toleranceY: 12))
    }

    /// 震荡的直接成因:鼠标一动没动地停在触发展开的那条指示条上,
    /// 只看窗口矩形会判成"已经移出去了"
    func testMouseStillOnItsOwnSegmentIsWithinReach() {
        XCTAssertTrue(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3317, y: 500), window: expandedElsewhere, indicator: seg1,
            toleranceX: 12, toleranceY: 12))
    }

    /// **交界处不许同时属于两段。** 段 1 是 396–655、段 2 是 654–913,首尾相接;
    /// 若给指示条 12pt 纵向容差,660 会落进段 1 的缓冲区,于是悬停段 2 时段 1 不肯收起,
    /// 而段 2 仍可能被显式展开——单窗口震荡换成两个窗口一起僵住
    func testAdjacentSegmentDoesNotCountAsOwnReach() {
        XCTAssertFalse(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3317, y: 660), window: expandedElsewhere, indicator: seg1,
            toleranceX: 12, toleranceY: 12))
        XCTAssertFalse(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3317, y: 800), window: expandedElsewhere, indicator: seg1,
            toleranceX: 12, toleranceY: 12))
        // 反过来同样成立:站在段 2 的角度,段 1 里的点也不算
        XCTAssertFalse(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3317, y: 500), window: expandedElsewhere, indicator: seg2,
            toleranceX: 12, toleranceY: 12))
    }

    /// 横向容差保留:指示条贴着屏幕边缘,那个方向没有兄弟分段可撞
    func testHorizontalToleranceStillAppliesToTheStrip() {
        XCTAssertTrue(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3298, y: 500), window: expandedElsewhere, indicator: seg1,
            toleranceX: 12, toleranceY: 12))
    }

    func testPhysicalEdgeTriggerKeepsExpandedWindowReachable() {
        let edgeTrigger = CGRect(x: 0, y: 396, width: 2, height: 259)
        XCTAssertTrue(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 1, y: 500), window: expandedElsewhere, indicator: seg1,
            edgeTrigger: edgeTrigger, toleranceX: 12, toleranceY: 12
        ))
    }

    /// 两处都不在 → 收起路径必须照常走通,否则"关不掉"比"关太快"更糟
    func testAwayFromBothStillLeaves() {
        XCTAssertFalse(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 1000, y: 500), window: expandedElsewhere, indicator: seg1,
            toleranceX: 12, toleranceY: 12))
    }

    /// 没有指示条(已解除/尚未显示)时退化成只看窗口
    func testNoIndicatorFallsBackToWindowOnly() {
        XCTAssertFalse(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3317, y: 500), window: expandedElsewhere, indicator: nil,
            toleranceX: 12, toleranceY: 12))
        XCTAssertTrue(SnapGeometry.isWithinExpandedReach(
            CGPoint(x: 3000, y: 1000), window: expandedElsewhere, indicator: nil,
            toleranceX: 12, toleranceY: 12))
    }
}

// 展开态固定按钮的几何(SPEC §2 的 pinMode 有了一个鼠标入口)。
//
// 这一组钉的是**一个错法**:按钮浮在窗口外面,而"鼠标还在不在窗口上"决定窗口收不收起。
// 安全区少算一块,用户伸手去点的路上窗口就先收走、按钮跟着消失——一颗永远点不到的按钮,
// 而它不报错、不崩,只是"这个功能好像时灵时不灵"。
final class PinControlFramesTests: XCTestCase {
    /// AX 坐标:y 向下。屏幕 1600×900,窗口贴左边、宽 500
    private let screen = CGRect(x: 0, y: 0, width: 1600, height: 900)
    private func leftWindow(width: CGFloat = 500) -> CGRect {
        CGRect(x: 0, y: 100, width: width, height: 600)
    }

    func testButtonSitsOnTheSideAwayFromTheSnappedEdge() {
        let w = leftWindow()
        let left = SnapGeometry.pinControlLayout(edge: .left, window: w, screen: screen)
        XCTAssertNotNil(left)
        // 收在左边 → 按钮在窗口右外侧;摆在吸附边那一侧等于摆到屏幕外面去
        XCTAssertGreaterThanOrEqual(left!.button.minX, w.maxX, "按钮应在窗口右外侧")

        let rw = CGRect(x: 1100, y: 100, width: 500, height: 600)
        let right = SnapGeometry.pinControlLayout(edge: .right, window: rw, screen: screen)
        XCTAssertNotNil(right)
        XCTAssertLessThanOrEqual(right!.button.maxX, rw.minX, "按钮应在窗口左外侧")
    }

    /// 走廊必须连通:窗口边缘到按钮之间**不能有缝**。有缝就意味着鼠标横穿时会有一拍
    /// 既不在窗口里也不在安全区里,而那一拍就足以起算移出计时
    func testSafeRectBridgesTheGapBetweenWindowAndButton() {
        let w = leftWindow()
        let f = SnapGeometry.pinControlLayout(edge: .left, window: w, screen: screen)!
        XCTAssertLessThanOrEqual(f.safe.minX, w.maxX, "安全区左缘要搭上窗口右缘,中间不能断开")
        XCTAssertGreaterThanOrEqual(f.safe.maxX, f.button.maxX, "安全区要盖住整颗按钮")
        // 从窗口边缘走到按钮中心,沿途每一点都得在安全区里
        let y = f.button.midY
        for x in stride(from: w.maxX, through: f.button.midX, by: 1) {
            XCTAssertTrue(f.safe.contains(CGPoint(x: x, y: y)), "x=\(x) 掉出安全区,窗口会在这一拍开始计时收起")
        }
    }

    func testSafeRectBridgesTheGapOnRightSide() {
        let w = CGRect(x: 1100, y: 100, width: 500, height: 600)
        let f = SnapGeometry.pinControlLayout(edge: .right, window: w, screen: screen)!

        XCTAssertLessThanOrEqual(f.safe.minX, f.button.midX, "右侧安全区要覆盖到按钮中心")
        XCTAssertGreaterThanOrEqual(f.safe.maxX, w.minX, "右侧安全区要搭上窗口左缘")

        let y = f.button.midY
        // CGRect 的 maxX 边界不属于矩形;窗口本身负责接住 x == minX,
        // 安全区只需覆盖刚进入走廊的点以及按钮方向的整条路径。
        for x in stride(from: w.minX - 0.5, through: f.button.midX, by: -1) {
            XCTAssertTrue(
                f.safe.contains(CGPoint(x: x, y: y)),
                "x=\(x) 掉出安全区,窗口会在这一拍开始计时收起"
            )
        }
    }

    func testSafeRectCountsAsStillWithinReach() {
        let w = leftWindow()
        let f = SnapGeometry.pinControlLayout(edge: .left, window: w, screen: screen)!
        let onButton = CGPoint(x: f.button.midX, y: f.button.midY)
        // 不传安全区 = 旧行为:鼠标在按钮上被判成"已经移出窗口"
        XCTAssertFalse(SnapGeometry.isWithinExpandedReach(
            onButton, window: w, indicator: nil, toleranceX: 12, toleranceY: 12
        ), "没有安全区时,按钮上这一点本该判成移出——这正是要修的那个洞")
        XCTAssertTrue(SnapGeometry.isWithinExpandedReach(
            onButton, window: w, indicator: nil, pinControlSafe: f.safe,
            toleranceX: 12, toleranceY: 12
        ))
    }

    /// 标签是从窗口里伸出来的:内侧边必须正好贴着窗口外沿,留缝就又成了一颗浮在旁边的按钮
    func testTabIsFlushWithTheWindowEdge() {
        let w = leftWindow()
        let left = SnapGeometry.pinControlLayout(edge: .left, window: w, screen: screen)!
        XCTAssertEqual(left.button.minX, w.maxX)
        let rw = CGRect(x: 1100, y: 100, width: 500, height: 600)
        let right = SnapGeometry.pinControlLayout(edge: .right, window: rw, screen: screen)!
        XCTAssertEqual(right.button.maxX, rw.minX)
    }

    /// 触发区只许向窗口里探一小步。旧版探进 56pt,正好盖住红绿灯和工具栏,
    /// 用户去点关闭按钮时图钉弹出来挡路(2026-10-14 改成标签的起因之一)
    func testTriggerBarelyReachesIntoTheWindow() {
        let w = leftWindow()
        let left = SnapGeometry.pinControlLayout(edge: .left, window: w, screen: screen)!
        XCTAssertGreaterThanOrEqual(left.trigger.minX, w.maxX - 12)
        let rw = CGRect(x: 1100, y: 100, width: 500, height: 600)
        let right = SnapGeometry.pinControlLayout(edge: .right, window: rw, screen: screen)!
        XCTAssertLessThanOrEqual(right.trigger.maxX, rw.minX + 12)
        // 标签挂在标题栏下方,不和红绿灯同一行
        XCTAssertGreaterThanOrEqual(left.button.minY, w.minY + 28)
    }

    /// 摆不下就不摆。硬塞一颗探到屏幕外面的按钮,比没有按钮更糟
    func testReturnsNilWhenThereIsNoRoomOutsideTheWindow() {
        let full = CGRect(x: 0, y: 0, width: 1600, height: 900)
        XCTAssertNil(SnapGeometry.pinControlLayout(edge: .left, window: full, screen: screen))
    }

    func testButtonStaysInsideTheScreen() {
        for width in stride(from: 300.0, through: 1500.0, by: 100.0) {
            let w = CGRect(x: 0, y: 100, width: width, height: 600)
            guard let f = SnapGeometry.pinControlLayout(edge: .left, window: w, screen: screen) else { continue }
            XCTAssertTrue(screen.contains(f.button), "窗口宽 \(width) 时按钮跑出屏幕: \(f.button)")
        }
    }

    /// 窗口比按钮还矮时按钮改为居中,否则它会探出窗口上沿、悬在无处依附的地方
    func testShortWindowCentersTheButton() {
        let short = CGRect(x: 0, y: 400, width: 500, height: 30)
        let f = SnapGeometry.pinControlLayout(edge: .left, window: short, screen: screen)!
        XCTAssertEqual(f.button.midY, short.midY, accuracy: 0.5)
    }

    func testAppKitFrameUsesTheCurrentDisplayCoordinateSpace() {
        // 主屏在下方,副屏位于其下,两套全局坐标的原点与 y 方向不同。
        let secondaryAX = CGRect(x: 1728, y: 900, width: 1920, height: 1080)
        let secondaryAppKit = CGRect(x: 1728, y: -1080, width: 1920, height: 1080)
        let buttonAX = CGRect(x: 1800, y: 1000, width: 34, height: 34)

        let appKit = SnapGeometry.appKitFrame(
            forAXRect: buttonAX,
            screenAXFrame: secondaryAX,
            appKitScreenFrame: secondaryAppKit
        )

        XCTAssertEqual(appKit, CGRect(x: 1800, y: -134, width: 34, height: 34))
        XCTAssertTrue(secondaryAppKit.contains(appKit))
    }

    func testAppKitFrameKeepsAnUpperDisplayInItsOwnSpace() {
        let upperAX = CGRect(x: 1728, y: -1080, width: 1920, height: 1080)
        let upperAppKit = CGRect(x: 1728, y: 900, width: 1920, height: 1080)
        let buttonAX = CGRect(x: 1800, y: -980, width: 34, height: 34)

        let appKit = SnapGeometry.appKitFrame(
            forAXRect: buttonAX,
            screenAXFrame: upperAX,
            appKitScreenFrame: upperAppKit
        )

        XCTAssertEqual(appKit, CGRect(x: 1800, y: 1846, width: 34, height: 34))
        XCTAssertTrue(upperAppKit.contains(appKit))
    }
}
