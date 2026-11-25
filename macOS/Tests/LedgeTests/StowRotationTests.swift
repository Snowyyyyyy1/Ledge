import XCTest

// 收纳窗口的轮转次序(SPEC §4)。
// 这段规则原先挂在"此刻有没有展开的成员"上,于是 2.5s 宽限一过就退化成反复叫同一个窗口——
// 用手速决定行为是测不出来的,所以判据必须先离开时间。
final class StowRotationTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()
    private let c = UUID()
    private var ordered: [UUID] { [a, b, c] }
    private var all: Set<UUID> { Set(ordered) }

    func testStartsAtHeadWhenCursorIsUnset() {
        XCTAssertEqual(StowRotation.next(after: nil, ordered: ordered, eligible: all), a)
    }

    func testAdvancesOneStep() {
        XCTAssertEqual(StowRotation.next(after: a, ordered: ordered, eligible: all), b)
        XCTAssertEqual(StowRotation.next(after: b, ordered: ordered, eligible: all), c)
    }

    func testWrapsAround() {
        XCTAssertEqual(StowRotation.next(after: c, ordered: ordered, eligible: all), a)
    }

    /// 只有一个成员时轮转指回自己——快捷键在那种情形下就是纯粹的开关
    func testSingleMemberPointsBackAtItself() {
        XCTAssertEqual(StowRotation.next(after: a, ordered: [a], eligible: [a]), a)
    }

    /// 游标指向的 session 已被解除吸附:从头开始,不能因此一个都不给
    func testUnknownCursorRestartsAtHead() {
        XCTAssertEqual(StowRotation.next(after: UUID(), ordered: ordered, eligible: all), a)
    }

    /// 唤回只在"未展开的候选"里挑;正展开的那个要跳过去
    func testSkipsIneligibleMembers() {
        XCTAssertEqual(StowRotation.next(after: a, ordered: ordered, eligible: [c]), c)
        XCTAssertEqual(StowRotation.next(after: b, ordered: ordered, eligible: [a]), a)
    }

    func testReturnsNilWhenNothingIsEligible() {
        XCTAssertNil(StowRotation.next(after: a, ordered: ordered, eligible: []))
    }

    func testReturnsNilWhenThereAreNoMembers() {
        XCTAssertNil(StowRotation.next(after: nil, ordered: [], eligible: all))
    }

    /// 连按 N 次要走遍全部成员再回到起点,不能原地打转
    func testRepeatedStepsVisitEveryMemberInOrder() {
        var cursor: UUID?
        var visited: [UUID] = []
        for _ in 0..<4 {
            guard let next = StowRotation.next(after: cursor, ordered: ordered, eligible: all) else {
                return XCTFail("轮转中途断了")
            }
            visited.append(next)
            cursor = next
        }
        XCTAssertEqual(visited, [a, b, c, a])
    }
}
