import XCTest

// Ledge 公布给 Eave 的边缘占用(EdgeTerritory.swift)。对方只认偏好里的字典格式,
// 所以测的是写出来的字典:字段名、坐标系、顺序稳定,内容不变不重复写,退出时删掉。
@MainActor
final class EdgeTerritoryTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "EdgeTerritoryTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private let stowed = EdgeTerritoryRail(
        edge: .right, expanded: false, frame: CGRect(x: 1917, y: 300, width: 3, height: 400), windowID: 812
    )
    private let expanded = EdgeTerritoryRail(
        edge: .left, expanded: true, frame: CGRect(x: 0, y: 100, width: 3, height: 500), windowID: nil
    )

    func testPayloadUsesTheContractFields() {
        let payload = EdgeTerritory.payload(rails: [stowed], pid: 42, railWidth: 3)
        XCTAssertEqual(payload["pid"] as? Int, 42)
        XCTAssertEqual(payload["railWidth"] as? Double, 3)
        let rails = try? XCTUnwrap(payload["rails"] as? [[String: Any]])
        XCTAssertEqual(rails?.count, 1)
        let rail = rails?.first
        XCTAssertEqual(rail?["edge"] as? String, "right")
        XCTAssertEqual(rail?["state"] as? String, "stowed")
        XCTAssertEqual(rail?["x"] as? Double, 1917)
        XCTAssertEqual(rail?["y"] as? Double, 300)
        XCTAssertEqual(rail?["width"] as? Double, 3)
        XCTAssertEqual(rail?["height"] as? Double, 400)
        XCTAssertEqual(rail?["id"] as? Int, 812)
    }

    func testRailWithoutAWindowIDOmitsTheID() {
        // Eave 拿 id 认"刚展开的窗口";认不出窗口时宁可不写,也不能写一个会撞上别的窗口的值
        let rails = EdgeTerritory.payload(rails: [expanded], pid: 1, railWidth: 3)["rails"] as? [[String: Any]]
        XCTAssertNil(rails?.first?["id"])
    }

    func testExpandedRailsAreStillPublished() {
        let rails = EdgeTerritory.payload(rails: [expanded], pid: 1, railWidth: 3)["rails"] as? [[String: Any]]
        XCTAssertEqual(rails?.first?["state"] as? String, "expanded")
    }

    func testOrderDoesNotDependOnEnumeration() {
        let one = EdgeTerritory.payload(rails: [stowed, expanded], pid: 1, railWidth: 3) as NSDictionary
        let two = EdgeTerritory.payload(rails: [expanded, stowed], pid: 1, railWidth: 3) as NSDictionary
        XCTAssertEqual(one, two)
    }

    func testPublishWritesOnlyChangesAndClearRemovesTheKey() {
        let publisher = EdgeTerritoryPublisher(defaults: defaults, domain: suiteName, pid: 7)
        var rails = [stowed]
        publisher.source = { rails }
        publisher.publish()
        XCTAssertEqual((defaults.dictionary(forKey: EdgeTerritory.defaultsKey)?["rails"] as? [Any])?.count, 1)

        // 内容不变:不重写。先手动删掉键,能看出 publish 有没有再写一次
        defaults.removeObject(forKey: EdgeTerritory.defaultsKey)
        publisher.publish()
        XCTAssertNil(defaults.object(forKey: EdgeTerritory.defaultsKey))

        rails = [stowed, expanded]
        publisher.publish()
        XCTAssertEqual((defaults.dictionary(forKey: EdgeTerritory.defaultsKey)?["rails"] as? [Any])?.count, 2)

        publisher.clear()
        XCTAssertNil(defaults.object(forKey: EdgeTerritory.defaultsKey))

        // 退出途中 sessions 还在变:清掉以后不能再写回去
        rails = [expanded]
        publisher.publish()
        XCTAssertNil(defaults.object(forKey: EdgeTerritory.defaultsKey))
    }

    func testRailWidthIsPublishedEvenWithoutRails() {
        // Eave 没有 Ledge 的段可对照时,也要知道细边该画多宽
        let publisher = EdgeTerritoryPublisher(defaults: defaults, domain: suiteName, pid: 7)
        var width = 4.5
        publisher.railWidth = { width }
        publisher.publish()
        XCTAssertEqual(defaults.dictionary(forKey: EdgeTerritory.defaultsKey)?["railWidth"] as? Double, 4.5)
        width = 6
        publisher.publish()
        XCTAssertEqual(defaults.dictionary(forKey: EdgeTerritory.defaultsKey)?["railWidth"] as? Double, 6)
    }

    // ─── 读 Eave 的 EaveEdgeTerritory ─────────────────────────────────────

    private func eaveSpan(_ edge: String, x: Double, y: Double, height: Double) -> [String: Any] {
        ["edge": edge, "x": x, "y": y, "width": 3.0, "height": height]
    }

    func testEaveParseReadsTheContractFieldsAndSkipsBrokenSpans() {
        let value: [String: Any] = [
            "pid": 99,
            "spans": [
                eaveSpan("right", x: 1917, y: 300, height: 200),
                ["edge": "top", "x": 0.0, "y": 0.0, "width": 3.0, "height": 100.0],  // 没有这条边
                ["edge": "left", "x": 0.0, "y": 10.0, "width": 3.0],                  // 缺 height
            ],
        ]
        let parsed = EaveTerritory.parse(value)
        XCTAssertEqual(parsed?.pid, 99)
        XCTAssertEqual(parsed?.claims, [EdgeClaim(edge: .right, frame: CGRect(x: 1917, y: 300, width: 3, height: 200))])
        XCTAssertNil(EaveTerritory.parse(["spans": []]))
        XCTAssertNil(EaveTerritory.parse(nil))
    }

    func testEaveParseReadsOpenPanelsAndToleratesTheirAbsence() {
        // 旧版 Eave 没有 open 键:等于没有面板开着,段照常读
        XCTAssertEqual(EaveTerritory.parse(["pid": 1, "spans": [eaveSpan("left", x: 0, y: 0, height: 80)]])?.panels, [])

        var panel = eaveSpan("right", x: 1500, y: 200, height: 600)
        panel["width"] = 400.0
        panel["id"] = "A"
        let parsed = EaveTerritory.parse([
            "pid": 1,
            "spans": [],
            "open": [panel, eaveSpan("right", x: 1500, y: 200, height: 600)],  // 第二个缺 id,跳过
        ])
        XCTAssertEqual(parsed?.panels, [
            NeighborPanel(id: "A", edge: .right, frame: CGRect(x: 1500, y: 200, width: 400, height: 600)),
        ])
    }

    func testOnlyPanelsWithANewIDCountAsNewlyOpened() {
        let open = NeighborPanel(id: "A", edge: .right, frame: CGRect(x: 1500, y: 200, width: 400, height: 600))
        let dragged = NeighborPanel(id: "A", edge: .right, frame: CGRect(x: 1500, y: 260, width: 360, height: 600))
        let other = NeighborPanel(id: "B", edge: .left, frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        XCTAssertEqual(EaveTerritoryReader.newlyOpened([open], since: []), [open])
        // 开着的面板被拖动或换宽:不是新开,不能再收一次 Ledge 刚展开的窗口
        XCTAssertEqual(EaveTerritoryReader.newlyOpened([dragged], since: [open]), [])
        XCTAssertEqual(EaveTerritoryReader.newlyOpened([dragged, other], since: [open]), [other])
    }

    func testEaveRangesBelongToTheirOwnScreenAndEdge() {
        let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let claims = EaveTerritory.parse([
            "pid": 1,
            "spans": [
                eaveSpan("right", x: 1917, y: 300, height: 200),
                eaveSpan("left", x: 0, y: 100, height: 50),
                eaveSpan("right", x: 3837, y: 300, height: 200),  // 右侧另一块屏
            ],
        ])?.claims ?? []
        XCTAssertEqual(EaveTerritory.blockedRanges(claims, edge: .right, screen: main), [300..<500])
        XCTAssertEqual(EaveTerritory.blockedRanges(claims, edge: .left, screen: main), [100..<150])
    }
}
