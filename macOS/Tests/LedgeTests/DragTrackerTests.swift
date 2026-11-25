import XCTest

final class DragTrackerTests: XCTestCase {
    private let frameA = CGRect(x: 100, y: 100, width: 400, height: 300)
    private let frameMoved = CGRect(x: 200, y: 100, width: 400, height: 300)
    private let frameBarely = CGRect(x: 103, y: 100, width: 400, height: 300)

    func testArmedAfterDisplacement() {
        var t = DragTracker()
        let g = t.begin(pid: 1)
        XCTAssertFalse(t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5))   // baseline
        XCTAssertTrue(t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameMoved, minimumDrag: 5))
        XCTAssertEqual(t.phase, .armed)
    }

    func testNotArmedBelowMinimumDrag() {
        var t = DragTracker()
        let g = t.begin(pid: 1)
        _ = t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5)
        XCTAssertFalse(t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameBarely, minimumDrag: 5))
        XCTAssertEqual(t.phase, .tracking)
    }

    func testStaleGenerationSampleRejected() {
        var t = DragTracker()
        let g1 = t.begin(pid: 1)
        _ = t.finish(generation: g1)
        let g2 = t.begin(pid: 1)
        XCTAssertFalse(t.acceptSample(generation: g1, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5))
        XCTAssertNil(t.baseline, "陈旧样本不得污染新一轮 baseline")
        _ = t.acceptSample(generation: g2, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5)
        XCTAssertEqual(t.baseline, frameA)
    }

    func testSampleAfterFinishRejected() {
        var t = DragTracker()
        let g = t.begin(pid: 1)
        _ = t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5)
        XCTAssertTrue(t.finish(generation: g))
        XCTAssertFalse(t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameMoved, minimumDrag: 5),
                       "probe 晚于 mouse-up 的结果必须被拒绝")
    }

    func testDoubleFinishRejected() {
        var t = DragTracker()
        let g = t.begin(pid: 1)
        XCTAssertTrue(t.finish(generation: g))
        XCTAssertFalse(t.finish(generation: g), "mouseUp 与释放轮询双通道只允许一次生效")
    }

    func testCrossRoundNoPollution() {
        var t = DragTracker()
        let g1 = t.begin(pid: 1)
        _ = t.acceptSample(generation: g1, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5)
        _ = t.acceptSample(generation: g1, pid: 1, windowID: 10, frame: frameMoved, minimumDrag: 5)
        _ = t.finish(generation: g1)
        let g2 = t.begin(pid: 2)
        XCTAssertEqual(t.phase, .tracking)
        XCTAssertNil(t.windowID)
        XCTAssertNil(t.baseline)
        XCTAssertFalse(t.acceptSample(generation: g2, pid: 1, windowID: 10, frame: frameMoved, minimumDrag: 5),
                       "pid 不匹配的样本必须拒绝")
    }

    func testWindowSwitchResetsBaseline() {
        var t = DragTracker()
        let g = t.begin(pid: 1)
        _ = t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5)
        XCTAssertFalse(t.acceptSample(generation: g, pid: 1, windowID: 20, frame: frameMoved, minimumDrag: 5),
                       "焦点窗口变化应重建 baseline 而不是直接 armed")
        XCTAssertEqual(t.windowID, 20)
        XCTAssertEqual(t.baseline, frameMoved)
    }

    func testFinishKeepsIdentityForCleanup() {
        var t = DragTracker()
        let g = t.begin(pid: 1)
        _ = t.acceptSample(generation: g, pid: 1, windowID: 10, frame: frameA, minimumDrag: 5)
        _ = t.finish(generation: g)
        XCTAssertEqual(t.windowID, 10, "finish 后身份保留供收尾(拖离解除)读取")
    }
}
