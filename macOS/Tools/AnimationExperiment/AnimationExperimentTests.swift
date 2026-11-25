import Foundation

@main
@MainActor
struct AnimationExperimentTestsMain {
    private static var failures = 0

    static func main() {
        testCurveEndpointsAndMonotonicity()
        testFrameDeadlinesSpanTheFullDuration()
        testSlowWritesSkipOverdueFrames()
        testSeededPlanIsDeterministic()
        testPlanCountsWarmupsAndRepeats()
        testSafeTravelChoosesAnInBoundsDestination()
        testSafeTravelRejectsInsufficientRoom()
        testCGRestoreBarrierRequiresStableOriginalGeometry()
        testCGRestoreBarrierRecordsDimensionDrift()
        testProductionProxyIsExplicitlyNotImplemented()

        if failures == 0 {
            print("AnimationExperimentTests: PASS")
        } else {
            fputs("AnimationExperimentTests: FAIL (\(failures))\n", stderr)
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard !condition() else { return }
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }

    private static func testCurveEndpointsAndMonotonicity() {
        expect(AnimationCurve.easeInOutCubic(0) == 0, "curve starts at zero")
        expect(AnimationCurve.easeInOutCubic(1) == 1, "curve ends at one")

        let samples = stride(from: 0.0, through: 1.0, by: 0.05).map(AnimationCurve.easeInOutCubic)
        for pair in zip(samples, samples.dropFirst()) {
            expect(pair.1 >= pair.0, "curve is monotonic")
        }
    }

    private static func testFrameDeadlinesSpanTheFullDuration() {
        let durationNanoseconds = FrameLoopTiming.durationNanoseconds(
            durationMilliseconds: 250.0
        )
        let frameCount = 15
        let deadlines = (0...frameCount).map {
            FrameLoopTiming.deadlineNanoseconds(
                durationNanoseconds: durationNanoseconds,
                step: $0,
                frameCount: frameCount
            )
        }
        let gaps = zip(deadlines, deadlines.dropFirst()).map { $1 - $0 }

        expect(deadlines.first == 0, "frame loop starts at the zero deadline")
        expect(deadlines.last == 250_000_000, "last deadline is exactly 250 ms")
        expect(gaps.allSatisfy { (16_666_666...16_666_667).contains($0) }, "adjacent deadlines are 16.67 ms apart")
    }

    private static func testSlowWritesSkipOverdueFrames() {
        let emissions = FrameLoopTiming.simulate(
            durationNanoseconds: 250_000_000,
            frameCount: 15,
            writeDurationsNanoseconds: [0, 40_000_000, 260_000_000]
        )
        let progress = emissions.map(\.progress)
        let steps = emissions.map(\.stepIndex)
        let endpoints = emissions.filter { $0.stepIndex == 15 }

        expect(progress == progress.sorted(), "real-elapsed progress is monotonic")
        expect(steps == Array(Set(steps)).sorted(), "no frame step is emitted twice")
        expect(emissions.contains { $0.skippedFrameCount > 0 }, "overdue frames are skipped rather than replayed")
        expect(endpoints.count == 1, "slow writes still emit exactly one endpoint")
        expect(endpoints.first?.progress == 1.0, "endpoint progress is one")
    }

    private static func testSeededPlanIsDeterministic() {
        let first = ExperimentPlan.make(seed: 42, warmupBlocks: 1, measuredRepeats: 3)
        let second = ExperimentPlan.make(seed: 42, warmupBlocks: 1, measuredRepeats: 3)
        let different = ExperimentPlan.make(seed: 43, warmupBlocks: 1, measuredRepeats: 3)

        expect(first == second, "same seed produces the same block order")
        expect(first != different, "different seed changes the deterministic order")
        expect(first.map(\.block).allSatisfy { ExperimentBlock.allCases.contains($0) }, "plan contains only known blocks")
        expect(
            ExperimentParameters.default.curveScope == "exploratory_unified_not_production",
            "curve scope is explicitly exploratory, not production-representative"
        )
        expect(
            AnimationExperimentConstants.postMovementObservationMilliseconds == 500,
            "both arms use the same 500ms passive post-movement observation budget"
        )
        expect(
            AnimationExperimentConstants.restoreGeometryStabilityTimeoutMilliseconds == 500,
            "restore barrier allows the same bounded target-side settling budget"
        )
    }

    private static func testPlanCountsWarmupsAndRepeats() {
        let plan = ExperimentPlan.make(seed: 1, warmupBlocks: 2, measuredRepeats: 4)
        expect(plan.count == 12, "two blocks per cycle")
        expect(plan.filter(\.warmup).count == 4, "warmup block count")
        expect(plan.filter { !$0.warmup }.count == 8, "measured block count")
        expect(plan.filter { !$0.warmup && $0.repeatIndex == 0 }.count == 2, "first measured repeat")
        expect(AnimationExperimentConstants.frameCount == 15, "250ms at 60Hz gives 15 intervals")
    }

    private static func testSafeTravelChoosesAnInBoundsDestination() {
        let display = ExperimentBounds(x: 0, y: 0, width: 1440, height: 900)
        let destination = SafeTravel.horizontalDestination(
            originX: 440,
            windowWidth: 560,
            display: display,
            distance: 400,
            margin: 24
        )
        expect(destination == 840, "safe travel prefers the right side when it fits")
    }

    private static func testSafeTravelRejectsInsufficientRoom() {
        let display = ExperimentBounds(x: 0, y: 0, width: 900, height: 900)
        let destination = SafeTravel.horizontalDestination(
            originX: 170,
            windowWidth: 560,
            display: display,
            distance: 400,
            margin: 24
        )
        expect(destination == nil, "safe travel refuses to leave the display")
    }

    private static func testCGRestoreBarrierRequiresStableOriginalGeometry() {
        let expected = ExperimentBounds(x: 584, y: 216, width: 560, height: 352)
        let first = ExperimentBounds(x: 584, y: 216, width: 560, height: 352)
        let second = ExperimentBounds(x: 584.5, y: 216, width: 560, height: 352)
        expect(
            GeometryStability.isConsecutiveStable(
                current: second,
                previous: first,
                expected: expected,
                tolerance: 1.0
            ),
            "restore barrier accepts two consecutive near-identical original geometries"
        )

        let moving = ExperimentBounds(x: 645, y: 216, width: 564, height: 352)
        expect(
            !GeometryStability.isConsecutiveStable(
                current: expected,
                previous: moving,
                expected: expected,
                tolerance: 1.0
            ),
            "restore barrier does not accept a sample immediately after a moving sample"
        )
    }

    private static func testCGRestoreBarrierRecordsDimensionDrift() {
        let expected = ExperimentBounds(x: 584, y: 216, width: 560, height: 352)
        let observed = ExperimentBounds(x: 629, y: 216, width: 564, height: 352)
        let observation = GeometryStability.observe(
            current: observed,
            expected: expected,
            tolerance: 1.0
        )
        expect(!observation.matchesExpectedGeometry, "dimension drift prevents restore confirmation")
        expect(observation.dimensionDriftDetected, "dimension drift is explicitly detectable")
        expect(observation.widthDriftPoints == 4, "width drift is retained as a four-point observation")

        let shrunk = ExperimentBounds(x: 584, y: 216, width: 559, height: 352)
        expect(
            GeometryStability.observe(current: shrunk, expected: expected, tolerance: 1.0).dimensionDriftDetected,
            "negative dimension drift is not hidden"
        )
    }

    private static func testProductionProxyIsExplicitlyNotImplemented() {
        let adapter = NotImplementedProductionAnimationPath()
        let result = adapter.run(ProductionAnimationPathRequest(
            parameters: .default,
            originalPosition: ExperimentPoint(x: 0, y: 0),
            targetPosition: ExperimentPoint(x: 400, y: 0)
        ))
        expect(adapter.identifier == "production_proxy", "future production hook has a stable identifier")
        expect(result.status == .notImplemented, "proxy status is not implemented")
    }
}
