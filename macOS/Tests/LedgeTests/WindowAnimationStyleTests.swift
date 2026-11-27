import XCTest

final class WindowAnimationStyleTests: XCTestCase {
    override func tearDown() {
        MotionPolicy.reduceMotionOverride = nil
        MotionPolicy.reduceTransparencyOverride = nil
        super.tearDown()
    }

    func testClassicIsTheFirstAndDefaultStyle() {
        XCTAssertEqual(WindowAnimationStyle.allCases.first, .classic)
        XCTAssertEqual(WindowAnimationStyle(rawValue: "classic"), .classic)
    }

    func testClassicPreservesSmoothstep() {
        XCTAssertEqual(WindowAnimationStyle.classic.progress(at: 0.25), 0.15625, accuracy: 0.000001)
        XCTAssertEqual(WindowAnimationStyle.classic.progress(at: 0.5), 0.5, accuracy: 0.000001)
        XCTAssertEqual(WindowAnimationStyle.classic.progress(at: 0.75), 0.84375, accuracy: 0.000001)
    }

    func testClassicDirectionalCurvesProvideFastExpandAndCrispCollapse() {
        let expandQuarter = WindowAnimationStyle.classic.progress(at: 0.25, direction: .expand)
        let collapseQuarter = WindowAnimationStyle.classic.progress(at: 0.25, direction: .collapse)
        XCTAssertGreaterThan(expandQuarter, 0.45, "Expand ease-out should respond immediately")
        XCTAssertGreaterThan(collapseQuarter, 0.25, "Collapse should avoid sluggish ease-in start")

        for direction in [WindowAnimationDirection.expand, .collapse] {
            let samples = stride(from: 0.0, through: 1.0, by: 0.01).map {
                WindowAnimationStyle.classic.progress(at: $0, direction: direction)
            }
            XCTAssertEqual(samples.first, 0)
            XCTAssertEqual(samples.last, 1)
            XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 })
        }
    }

    func testCollapseDurationRunsFasterThanExpand() {
        let expand = MotionPolicy.effectiveDuration(0.20, direction: .expand, style: .classic, reduceMotion: false)
        let collapse = MotionPolicy.effectiveDuration(0.20, direction: .collapse, style: .classic, reduceMotion: false)
        XCTAssertEqual(expand, 0.20, accuracy: 0.0001)
        XCTAssertEqual(collapse, 0.16, accuracy: 0.0001)
    }

    func testReduceMotionCollapsesDurationToZero() {
        MotionPolicy.reduceMotionOverride = true
        XCTAssertTrue(MotionPolicy.reduceMotion)
        XCTAssertEqual(MotionPolicy.effectiveDuration(0.20, direction: .expand), 0)
        XCTAssertEqual(MotionPolicy.effectiveDuration(0.20, direction: .collapse), 0)

        MotionPolicy.reduceMotionOverride = false
        XCTAssertFalse(MotionPolicy.reduceMotion)
        XCTAssertEqual(MotionPolicy.effectiveDuration(0.20, direction: .expand), 0.20, accuracy: 0.0001)
    }

    func testReduceTransparencyOverrideIsHonored() {
        MotionPolicy.reduceTransparencyOverride = true
        XCTAssertTrue(MotionPolicy.reduceTransparency)
        MotionPolicy.reduceTransparencyOverride = false
        XCTAssertFalse(MotionPolicy.reduceTransparency)
    }

    func testBasicCurvesHaveExpectedMidpoints() {
        XCTAssertEqual(WindowAnimationStyle.linear.progress(at: 0.5), 0.5, accuracy: 0.000001)
        XCTAssertEqual(WindowAnimationStyle.easeIn.progress(at: 0.5), 0.25, accuracy: 0.000001)
        XCTAssertEqual(WindowAnimationStyle.easeOut.progress(at: 0.5), 0.75, accuracy: 0.000001)
    }

    func testAppleCurvesHaveDistinctBehavior() {
        XCTAssertGreaterThan(WindowAnimationStyle.systemDefault.progress(at: 0.5), 0.5)
        XCTAssertGreaterThan(WindowAnimationStyle.smoothSpring.progress(at: 0.5), 0.5)
        XCTAssertGreaterThan(WindowAnimationStyle.snappy.progress(at: 0.5), 0.5)
    }

    func testNotchDropDiffersFromClassicBeforeSettling() {
        XCTAssertNotEqual(
            WindowAnimationStyle.notchDrop.progress(at: 0.9),
            WindowAnimationStyle.classic.progress(at: 0.9)
        )
    }

    func testAllCurvesHaveStableBoundaries() {
        for style in WindowAnimationStyle.allCases {
            XCTAssertEqual(style.progress(at: -1), 0)
            XCTAssertEqual(style.progress(at: 0), 0)
            XCTAssertEqual(style.progress(at: 1), 1)
            XCTAssertEqual(style.progress(at: 2), 1)
        }
    }

    func testClassicIsMonotonic() {
        let samples = stride(from: 0.0, through: 1.0, by: 0.01).map {
            WindowAnimationStyle.classic.progress(at: $0)
        }
        XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 })
    }

    func testBasicCurvesAreMonotonic() {
        for style in [
            WindowAnimationStyle.linear, .easeIn, .easeOut,
            .systemDefault, .smoothSpring
        ] {
            let samples = stride(from: 0.0, through: 1.0, by: 0.01).map {
                style.progress(at: $0)
            }
            XCTAssertTrue(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 })
        }
    }

    func testSnappyHasSmallBoundedRebound() {
        let samples = stride(from: 0.0, through: 1.0, by: 0.005).map {
            WindowAnimationStyle.snappy.progress(at: $0)
        }
        XCTAssertTrue(samples.contains { $0 > 1 })
        XCTAssertLessThanOrEqual(samples.max() ?? .infinity, 1.02)
        XCTAssertGreaterThanOrEqual(samples.min() ?? -.infinity, 0)
    }

    func testNotchDropHasOnlyBoundedControlledRebound() {
        let samples = stride(from: 0.0, through: 1.0, by: 0.005).map {
            WindowAnimationStyle.notchDrop.progress(at: $0)
        }
        XCTAssertTrue(samples.contains { $0 > 1 })
        XCTAssertLessThanOrEqual(samples.max() ?? .infinity, 1.01)
        XCTAssertGreaterThanOrEqual(samples.min() ?? -.infinity, 0)
    }

    func testNotchDropHasLowInitialVelocityAtDisplaySampleRate() {
        // EUI writes are separated by about 16.7ms, while the input is the
        // normalized progress over the configured 220ms animation.
        let normalizedStep = (1.0 / 60.0) / 0.220
        let samples = stride(from: 0.0, through: 1.0, by: normalizedStep).map {
            WindowAnimationStyle.notchDrop.progress(at: $0)
        }
        XCTAssertLessThan(samples[1], 0.03)
        let maximumStep = zip(samples, samples.dropFirst())
            .map { $1 - $0 }
            .max() ?? .infinity
        XCTAssertLessThanOrEqual(maximumStep, 0.13)
    }

    func testNotchDropReboundIsSmallAndSettles() {
        let samples = stride(from: 0.0, through: 1.0, by: 0.005).map {
            WindowAnimationStyle.notchDrop.progress(at: $0)
        }
        XCTAssertGreaterThan(samples.max() ?? 0, 1)
        XCTAssertLessThanOrEqual(samples.max() ?? .infinity, 1.01)
        XCTAssertLessThanOrEqual(WindowAnimationStyle.notchDrop.progress(at: 0.75), 1.01)
    }
}
