import XCTest

final class AdaptiveFrameWritePolicyTests: XCTestCase {
    func testOriginStepIsNeverWorthARoundTrip() {
        // 进度 0 那一格写在窗口本来就在的位置:没人看得见它,却要付一次 AX 往返。
        // 2026-09-10 那次 2 帧的展开里,第一帧就是这样烧掉的。
        XCTAssertFalse(
            AdaptiveFrameWritePolicy.isStepWorthWriting(
                eased: 0, written: 0, affordableSteps: 2
            )
        )
    }

    func testOnlyEndpointLeftMeansStopAndCommit() {
        XCTAssertFalse(
            AdaptiveFrameWritePolicy.isStepWorthWriting(
                eased: 0.99, written: 0.9, affordableSteps: 1
            )
        )
    }

    func testStepMustCoverItsShareOfTheRemainingTravel() {
        // 还剩 2 格:这一格至少要吃掉剩余位移的一半
        XCTAssertFalse(
            AdaptiveFrameWritePolicy.isStepWorthWriting(
                eased: 0.49, written: 0, affordableSteps: 2
            )
        )
        XCTAssertTrue(
            AdaptiveFrameWritePolicy.isStepWorthWriting(
                eased: 0.5, written: 0, affordableSteps: 2
            )
        )
        // 还剩 10 格:门槛降到十分之一
        XCTAssertFalse(
            AdaptiveFrameWritePolicy.isStepWorthWriting(
                eased: 0.54, written: 0.5, affordableSteps: 10
            )
        )
        XCTAssertTrue(
            AdaptiveFrameWritePolicy.isStepWorthWriting(
                eased: 0.55, written: 0.5, affordableSteps: 10
            )
        )
    }

    func testAffordableStepsCountsTheEndpointItself() {
        let policy = AdaptiveFrameWritePolicy()

        // 剩余时间装不下一格 → 只剩终点提交
        XCTAssertEqual(policy.affordableSteps(remaining: 0.008), 1)
        XCTAssertEqual(policy.affordableSteps(remaining: 0.016), 1)
        XCTAssertEqual(policy.affordableSteps(remaining: 0.048), 3)
    }

    func testSlowWriteShrinksTheStepCountItCanAfford() {
        var policy = AdaptiveFrameWritePolicy()

        // 现场数字:一次 78.9ms 的往返,命令时长 222ms → 只付得起两格(一格中间 + 终点)
        policy.recordStep(measured: 0.0789)

        XCTAssertEqual(policy.affordableSteps(remaining: 0.222), 2)
    }

    func testSlowWriteRaisesBudgetImmediately() {
        var policy = AdaptiveFrameWritePolicy()

        policy.recordStep(measured: 0.069)

        XCTAssertEqual(policy.stepCost, 0.069, accuracy: 0.000_000_1)
        XCTAssertEqual(policy.affordableSteps(remaining: 0.220), 3)
    }

    func testFastWriteAfterSlowWriteDoesNotImmediatelyCollapseBudget() {
        var policy = AdaptiveFrameWritePolicy()
        policy.recordStep(measured: 0.069)

        // A single fast return must not turn the next budget into 1ms.
        policy.recordStep(measured: 0.001)

        XCTAssertEqual(policy.stepCost, 0.052, accuracy: 0.000_000_1)
        XCTAssertEqual(policy.affordableSteps(remaining: 0.220), 4)
    }

    func testRepeatedFastWritesRecoverBudgetGradually() {
        var policy = AdaptiveFrameWritePolicy()
        policy.recordStep(measured: 0.069)

        policy.recordStep(measured: 0.001)
        let afterOneFastWrite = policy.stepCost
        policy.recordStep(measured: 0.001)

        XCTAssertLessThan(policy.stepCost, afterOneFastWrite)
        XCTAssertGreaterThan(policy.stepCost, 0.001)
    }

    func testInvalidMeasurementDoesNotChangeBudget() {
        var policy = AdaptiveFrameWritePolicy()
        policy.recordStep(measured: 0.069)
        let budget = policy.stepCost

        policy.recordStep(measured: .nan)
        policy.recordStep(measured: -0.001)

        XCTAssertEqual(policy.stepCost, budget, accuracy: 0.000_000_1)
    }

    func testResetRestoresNominalBudget() {
        var policy = AdaptiveFrameWritePolicy()
        policy.recordStep(measured: 0.069)

        policy.reset()

        XCTAssertEqual(policy.stepCost, AdaptiveFrameWritePolicy.nominalStepCost)
    }
}
