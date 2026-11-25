import CoreGraphics
import XCTest

// 关联表面判定(SPEC §3)。这里钉的是一条**几何单独解不了**的分界:
// 同一个 App 的另一个标准窗口在几何上与阴影层没法区分,只有"在不在 AX 窗口列表里"能分。
final class RelatedSurfacePolicyTests: XCTestCase {
    private let primary: CGWindowID = 2010
    private let sibling: CGWindowID = 2011
    private let shadow: CGWindowID = 2012

    /// 实测坐标(TextEdit 两个同尺寸窗口,同一块副屏):w1 展开着,w2 收纳在右缘外
    private let target = CGRect(x: 2672, y: 396, width: 656, height: 422)
    private let stowedSibling = CGRect(x: 3327, y: 425, width: 656, height: 422)

    private func surface(_ id: CGWindowID, _ bounds: CGRect) -> RelatedSurfacePolicy.Surface {
        RelatedSurfacePolicy.Surface(id: id, bounds: bounds)
    }

    // MARK: - 几何:它确实说"是",而且必须继续说"是"

    /// 展开位向外扩 24pt 得到 x[2648,3352],收纳位 x[3327,3983] —— 只重叠 25pt 就算命中。
    /// 三道过滤全部落空:两窗同尺寸(面积过滤 1.75× 不成立)、横向重叠率 0.038(nearTopBottom 不成立)、
    /// 左右边距 655pt(nearSide 的 96pt 不成立)。唯一命中的是没有任何重叠率要求的 `intersects`。
    ///
    /// 故意断言"几何说是":将来谁要是以为收紧几何就够、把 AX 排除删掉,这条会先红。
    func testGeometryAloneStillMatchesTheSiblingWindow() {
        let matched = RelatedSurfacePolicy.geometricCandidates(
            primary: primary, target: target,
            surfaces: [surface(primary, target), surface(sibling, stowedSibling)]
        )
        XCTAssertEqual(matched, [primary, sibling])
    }

    /// 命中区就那么大:收纳位再往右挪 26pt 就完全落在扩展命中区之外,几何也不认了。
    /// 钉住这个边界,免得有人改 -24/-96 时以为无关紧要。
    func testSiblingJustBeyondTheExpandedHitBoxIsNotMatched() {
        let matched = RelatedSurfacePolicy.geometricCandidates(
            primary: primary, target: target,
            surfaces: [surface(primary, target), surface(sibling, stowedSibling.offsetBy(dx: 26, dy: 0))]
        )
        XCTAssertEqual(matched, [primary])
    }

    /// 贴在窗口正上方的边条(整宽、30pt 高、与顶边相接)—— 这是关联表面本来要照顾的形态,
    /// 排除判据不能连它一起改掉
    func testAdjacentEdgeStripIsMatched() {
        let strip = CGRect(x: target.minX, y: target.minY - 30, width: target.width, height: 30)
        let matched = RelatedSurfacePolicy.geometricCandidates(
            primary: primary, target: target,
            surfaces: [surface(primary, target), surface(shadow, strip)]
        )
        XCTAssertEqual(matched, [primary, shadow])
    }

    // MARK: - AX 排除:几何说"是"之后由它说"不"

    /// 兄弟窗口在 AX 窗口列表里 → 剔除;主窗口自己在列表里也必须留下
    func testSiblingStandardWindowIsDroppedBecauseItIsAnAXWindow() {
        let kept = RelatedSurfacePolicy.excludingAXWindows(
            [primary, sibling], primary: primary, axWindowIDs: [primary, sibling]
        )
        XCTAssertEqual(kept, [primary])
    }

    /// 附属层不在 AX 窗口列表里 → 保留。排除判据不能把关联表面这个功能一起关掉
    func testAttachedSurfaceSurvivesBecauseItIsNotAnAXWindow() {
        let kept = RelatedSurfacePolicy.excludingAXWindows(
            [primary, shadow], primary: primary, axWindowIDs: [primary]
        )
        XCTAssertEqual(kept, [primary, shadow])
    }

    /// 混在一起时各归各:兄弟窗口走,阴影层留
    func testSiblingAndShadowAreSeparated() {
        let kept = RelatedSurfacePolicy.excludingAXWindows(
            [primary, sibling, shadow], primary: primary, axWindowIDs: [primary, sibling]
        )
        XCTAssertEqual(kept, [primary, shadow])
    }

    /// 读不到 AX 窗口列表 = 判不了。此时一个候选都不留:
    /// 漏掉阴影层只是留下鬼影,把用户的窗口写成 alpha 0.01 是不可逆的隐形
    func testUnreadableAXWindowListKeepsOnlyThePrimary() {
        let kept = RelatedSurfacePolicy.excludingAXWindows(
            [primary, sibling, shadow], primary: primary, axWindowIDs: nil
        )
        XCTAssertEqual(kept, [primary])
    }

    /// 连主窗口身份都没有时不得凭空放行任何表面
    func testUnknownPrimaryKeepsNothingWhenAXIsUnreadable() {
        XCTAssertEqual(
            RelatedSurfacePolicy.excludingAXWindows([shadow], primary: nil, axWindowIDs: nil), []
        )
    }
}
