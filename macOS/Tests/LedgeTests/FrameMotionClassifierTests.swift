import CoreGraphics
import XCTest

final class FrameMotionClassifierTests: XCTestCase {
    /// 走一格的横向位移:从 x=0 写到 x=100
    private func steppingClassifier() -> FrameMotionClassifier {
        var classifier = FrameMotionClassifier()
        classifier.beginStep(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: 0))
        return classifier
    }

    func testWindowBetweenTheTwoStepsMeansItIsTweening() {
        var classifier = steppingClassifier()

        // 窗口被看见停在两者之间 = 它自己在从上一格走向这一格
        XCTAssertEqual(classifier.observe(CGPoint(x: 40, y: 0)), .tween)
    }

    func testWindowSittingAtTheWrittenPositionMeansItTeleports() {
        var classifier = steppingClassifier()

        XCTAssertNil(classifier.observe(CGPoint(x: 100, y: 0)), "第一拍还不足以定性")
        XCTAssertNil(classifier.observe(CGPoint(x: 100, y: 0)))
        XCTAssertEqual(classifier.observe(CGPoint(x: 100, y: 0)), .teleport)
    }

    func testWindowStillAtThePreviousPositionIsNotAVerdict() {
        var classifier = steppingClassifier()

        // 目标 App 还没处理那一笔:停在上一格既不叫补间,也不叫瞬移
        for _ in 0..<5 {
            XCTAssertNil(classifier.observe(CGPoint(x: 0, y: 0)))
        }
    }

    func testSettledRunIsBrokenByAnyMovement() {
        var classifier = steppingClassifier()

        XCTAssertNil(classifier.observe(CGPoint(x: 100, y: 0)))
        XCTAssertEqual(classifier.observe(CGPoint(x: 60, y: 0)), .tween)
    }

    func testTinyStepsAreNotClassified() {
        var classifier = FrameMotionClassifier()
        classifier.beginStep(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 4, y: 0))

        // 只挪 4pt:分不出"停在中间"和"还没开始动",攒够再判
        XCTAssertNil(classifier.observe(CGPoint(x: 2, y: 0)))
        XCTAssertNil(classifier.observe(CGPoint(x: 4, y: 0)))
    }

    func testVerticalEdgesAreJudgedOnTheVerticalAxis() {
        var classifier = FrameMotionClassifier()
        classifier.beginStep(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: 100))

        XCTAssertEqual(classifier.observe(CGPoint(x: 0, y: 30)), .tween)
    }

    func testNewStepClearsThePreviousEvidence() {
        var classifier = steppingClassifier()
        XCTAssertNil(classifier.observe(CGPoint(x: 100, y: 0)))

        // 换一格之后,上一格的静止拍不能算数
        classifier.beginStep(from: CGPoint(x: 100, y: 0), to: CGPoint(x: 200, y: 0))

        XCTAssertNil(classifier.observe(CGPoint(x: 200, y: 0)))
        XCTAssertNil(classifier.observe(CGPoint(x: 200, y: 0)))
        XCTAssertEqual(classifier.observe(CGPoint(x: 200, y: 0)), .teleport)
    }

    func testPositionsOutsideTheWrittenStepAreNotTweenEvidence() {
        // Clamping or another move can place the window outside this step.
        // Only a position strictly between its endpoints is tween evidence.
        for direction in [CGFloat(-1), 1] {
            for vertical in [false, true] {
                func point(_ offset: CGFloat) -> CGPoint {
                    vertical ? CGPoint(x: 0, y: offset) : CGPoint(x: offset, y: 0)
                }
                var classifier = FrameMotionClassifier()
                classifier.beginStep(from: .zero, to: point(direction * 100))

                XCTAssertNil(classifier.observe(point(direction * 120)))
                XCTAssertNil(classifier.observe(point(direction * -20)))
                XCTAssertEqual(classifier.observe(point(direction * 40)), .tween)
            }
        }
    }

    func testEndpointToleranceStillAllowsSlightOvershoot() {
        for direction in [CGFloat(-1), 1] {
            var classifier = FrameMotionClassifier()
            classifier.beginStep(from: .zero, to: CGPoint(x: direction * 100, y: 0))
            let observed = CGPoint(
                x: direction * (100 + FrameMotionClassifier.landedEpsilon), y: 0
            )

            XCTAssertNil(classifier.observe(observed))
            XCTAssertNil(classifier.observe(observed))
            XCTAssertEqual(classifier.observe(observed), .teleport)
        }
    }

    func testOutOfRangeSampleResetsConsecutiveSettledEvidence() {
        var classifier = steppingClassifier()
        let target = CGPoint(x: 100, y: 0)
        XCTAssertNil(classifier.observe(target))
        XCTAssertNil(classifier.observe(target))
        XCTAssertNil(classifier.observe(CGPoint(x: 120, y: 0)))

        XCTAssertNil(classifier.observe(target))
        XCTAssertNil(classifier.observe(target))
        XCTAssertEqual(classifier.observe(target), .teleport)
    }
}
