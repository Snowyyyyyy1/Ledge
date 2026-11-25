import Foundation

/// Shared, side-effect-free values used by both the synthetic target and the AX driver.
/// Keeping this file Foundation-only makes the test binary independent of AppKit and TCC.
enum AnimationExperimentConstants {
    static let schemaVersion = "animation-experiment.v1"
    static let targetBundleIdentifier = "com.snowyy.ledge.animation-experiment.target"
    static let targetWindowTitlePrefix = "Animation Experiment Target"

    // The same values are used by direct and frame-loop blocks. Do not tune one path alone.
    static let durationMilliseconds = 250.0
    static let distancePoints = 400.0
    static let frameRate = 60.0
    static let sampleIntervalMilliseconds = 8.0
    static let frameCount = Int((durationMilliseconds / 1000.0 * frameRate).rounded())
    static let defaultSeed: UInt64 = 0x4C45_4447_455F_5850 // "LEDG_EXP"
    static let defaultWarmupBlocks = 1
    static let defaultMeasuredRepeats = 3
    static let positionTolerancePoints = 1.0
    static let screenSafetyMarginPoints = 24.0
    static let curveName = "easeInOutCubic"
    static let curveScope = "exploratory_unified_not_production"
    static let endpointAXConfirmationTimeoutMilliseconds = 32.0
    /// Equal passive observation budget for both arms. This prevents a target-side
    /// EUI animation from being interrupted earlier in the frame-loop arm.
    static let postMovementObservationMilliseconds = 500.0
    /// The restore itself can be animated by an EUI=true target. Keep this
    /// longer than the passive target-side settling observed in the diagnostic
    /// trace, otherwise every otherwise-safe block is rejected during restore.
    static let restoreGeometryStabilityTimeoutMilliseconds = 500.0
    static let restoreGeometryStabilityRequiredConsecutiveSamples = 2
}

struct ExperimentParameters: Equatable, Codable {
    let durationMilliseconds: Double
    let distancePoints: Double
    let frameRate: Double
    let sampleIntervalMilliseconds: Double
    let frameCount: Int
    let curve: String
    let curveScope: String

    static let `default` = ExperimentParameters(
        durationMilliseconds: AnimationExperimentConstants.durationMilliseconds,
        distancePoints: AnimationExperimentConstants.distancePoints,
        frameRate: AnimationExperimentConstants.frameRate,
        sampleIntervalMilliseconds: AnimationExperimentConstants.sampleIntervalMilliseconds,
        frameCount: AnimationExperimentConstants.frameCount,
        curve: AnimationExperimentConstants.curveName,
        curveScope: AnimationExperimentConstants.curveScope
    )
}

enum ExperimentBlock: String, CaseIterable, Codable {
    case direct = "direct_ax"
    case frameLoop = "frame_loop_ax"
}

struct ExperimentBlockRun: Equatable, Codable {
    let cycleIndex: Int
    let blockIndex: Int
    let block: ExperimentBlock
    let warmup: Bool
    let repeatIndex: Int
}

/// A small deterministic generator. It is intentionally local to the experiment so that
/// a run can be reproduced from the JSONL seed without relying on global randomness.
struct FixedSeedRandom: Equatable {
    private var state: UInt64

    init(seed: UInt64) {
        // A zero state is valid input but not a useful xorshift state.
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        var value = state
        value ^= value << 13
        value ^= value >> 7
        value ^= value << 17
        state = value
        return value
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func shuffled<T>(_ input: [T]) -> [T] {
        var result = input
        guard result.count > 1 else { return result }
        for index in stride(from: result.count - 1, through: 1, by: -1) {
            let swapIndex = nextInt(upperBound: index + 1)
            if index != swapIndex {
                result.swapAt(index, swapIndex)
            }
        }
        return result
    }
}

enum AnimationCurve {
    /// Cubic ease-in-out used by the frame-loop path. The direct path uses t=1.0,
    /// so both paths share the same distance, duration, and curve definition.
    static func easeInOutCubic(_ progress: Double) -> Double {
        let t = min(max(progress, 0.0), 1.0)
        if t < 0.5 {
            return 4.0 * t * t * t
        }
        let remainder = -2.0 * t + 2.0
        return 1.0 - (remainder * remainder * remainder) / 2.0
    }
}

/// Pure timing and catch-up rules for the AX frame loop.
///
/// Deadlines describe the intended 15 intervals over 250 ms. Emissions are chosen from
/// real elapsed time, so a slow AX set skips stale coordinates instead of replaying them.
struct FrameLoopEmission: Equatable {
    let stepIndex: Int
    let elapsedNanoseconds: UInt64
    let progress: Double
    let skippedFrameCount: Int
}

enum FrameLoopTiming {
    static func durationNanoseconds(durationMilliseconds: Double) -> UInt64 {
        precondition(durationMilliseconds >= 0)
        return UInt64((durationMilliseconds * 1_000_000.0).rounded())
    }

    static func deadlineNanoseconds(
        durationNanoseconds: UInt64,
        step: Int,
        frameCount: Int
    ) -> UInt64 {
        precondition(durationNanoseconds > 0)
        precondition(frameCount > 0)
        precondition(step >= 0 && step <= frameCount)
        let numerator = durationNanoseconds.multipliedReportingOverflow(by: UInt64(step))
        precondition(!numerator.overflow, "frame deadline overflow")
        return numerator.partialValue / UInt64(frameCount)
    }

    static func elapsedNanoseconds(started: UInt64, now: UInt64) -> UInt64 {
        now >= started ? now - started : 0
    }

    static func progress(
        elapsedNanoseconds: UInt64,
        durationNanoseconds: UInt64
    ) -> Double {
        precondition(durationNanoseconds > 0)
        return min(1.0, Double(elapsedNanoseconds) / Double(durationNanoseconds))
    }

    static func stepIndex(
        elapsedNanoseconds: UInt64,
        durationNanoseconds: UInt64,
        frameCount: Int
    ) -> Int {
        precondition(durationNanoseconds > 0)
        precondition(frameCount > 0)
        guard elapsedNanoseconds < durationNanoseconds else { return frameCount }
        let numerator = elapsedNanoseconds.multipliedReportingOverflow(by: UInt64(frameCount))
        if numerator.overflow { return frameCount }
        return min(frameCount, Int(numerator.partialValue / durationNanoseconds))
    }

    /// Deterministic scheduler model used by regression tests. Each supplied duration is the
    /// elapsed time consumed by one accepted AX set. It never emits a historical frame twice.
    static func simulate(
        durationNanoseconds: UInt64,
        frameCount: Int,
        writeDurationsNanoseconds: [UInt64]
    ) -> [FrameLoopEmission] {
        precondition(durationNanoseconds > 0)
        precondition(frameCount > 0)
        precondition(!writeDurationsNanoseconds.isEmpty)

        var elapsed: UInt64 = 0
        var nextStep = 0
        var writeIndex = 0
        var emissions: [FrameLoopEmission] = []

        while true {
            let deadline = deadlineNanoseconds(
                durationNanoseconds: durationNanoseconds,
                step: nextStep,
                frameCount: frameCount
            )
            elapsed = max(elapsed, deadline)

            let elapsedStep = stepIndex(
                elapsedNanoseconds: elapsed,
                durationNanoseconds: durationNanoseconds,
                frameCount: frameCount
            )
            let step = min(frameCount, max(nextStep, elapsedStep))
            emissions.append(FrameLoopEmission(
                stepIndex: step,
                elapsedNanoseconds: elapsed,
                progress: progress(
                    elapsedNanoseconds: elapsed,
                    durationNanoseconds: durationNanoseconds
                ),
                skippedFrameCount: max(0, step - nextStep)
            ))

            let duration = writeDurationsNanoseconds[
                min(writeIndex, writeDurationsNanoseconds.count - 1)
            ]
            elapsed &+= duration
            writeIndex += 1

            if step == frameCount { break }
            nextStep = step + 1
        }

        return emissions
    }
}

struct ExperimentPoint: Equatable, Codable {
    let x: Double
    let y: Double

    init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

struct ExperimentBounds: Equatable, Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    var maxX: Double { x + width }
    var maxY: Double { y + height }
}

struct GeometryStabilityObservation: Equatable {
    let originDriftXPoints: Double
    let originDriftYPoints: Double
    let widthDriftPoints: Double
    let heightDriftPoints: Double
    let matchesExpectedGeometry: Bool

    var dimensionDriftDetected: Bool {
        abs(widthDriftPoints) > 0 || abs(heightDriftPoints) > 0
    }
}

enum GeometryStability {
    static func observe(
        current: ExperimentBounds,
        expected: ExperimentBounds,
        tolerance: Double
    ) -> GeometryStabilityObservation {
        let originDriftX = current.x - expected.x
        let originDriftY = current.y - expected.y
        let widthDrift = current.width - expected.width
        let heightDrift = current.height - expected.height
        let allowed = max(tolerance, 0)
        return GeometryStabilityObservation(
            originDriftXPoints: originDriftX,
            originDriftYPoints: originDriftY,
            widthDriftPoints: widthDrift,
            heightDriftPoints: heightDrift,
            matchesExpectedGeometry:
                abs(originDriftX) <= allowed &&
                abs(originDriftY) <= allowed &&
                abs(widthDrift) <= allowed &&
                abs(heightDrift) <= allowed
        )
    }

    static func isConsecutiveStable(
        current: ExperimentBounds,
        previous: ExperimentBounds,
        expected: ExperimentBounds,
        tolerance: Double
    ) -> Bool {
        let currentObservation = observe(
            current: current,
            expected: expected,
            tolerance: tolerance
        )
        guard currentObservation.matchesExpectedGeometry else { return false }
        let allowed = max(tolerance, 0)
        return abs(current.x - previous.x) <= allowed &&
            abs(current.y - previous.y) <= allowed &&
            abs(current.width - previous.width) <= allowed &&
            abs(current.height - previous.height) <= allowed
    }
}

/// Pure safety calculation shared by the driver and unit tests. It only returns a horizontal
/// destination when the full synthetic window can remain inside the chosen display bounds.
enum SafeTravel {
    static func horizontalDestination(
        originX: Double,
        windowWidth: Double,
        display: ExperimentBounds,
        distance: Double,
        margin: Double
    ) -> Double? {
        let right = originX + distance
        if right + windowWidth <= display.maxX - margin {
            return right
        }

        let left = originX - distance
        if left >= display.x + margin {
            return left
        }

        return nil
    }
}

enum ExperimentPlan {
    static func make(seed: UInt64, warmupBlocks: Int, measuredRepeats: Int) -> [ExperimentBlockRun] {
        precondition(warmupBlocks >= 0)
        precondition(measuredRepeats > 0)

        var random = FixedSeedRandom(seed: seed)
        var runs: [ExperimentBlockRun] = []
        var blockIndex = 0
        let totalCycles = warmupBlocks + measuredRepeats

        for cycleIndex in 0..<totalCycles {
            let warmup = cycleIndex < warmupBlocks
            let repeatIndex = warmup ? cycleIndex : cycleIndex - warmupBlocks
            let order = random.shuffled(ExperimentBlock.allCases)
            for block in order {
                runs.append(ExperimentBlockRun(
                    cycleIndex: cycleIndex,
                    blockIndex: blockIndex,
                    block: block,
                    warmup: warmup,
                    repeatIndex: repeatIndex
                ))
                blockIndex += 1
            }
        }
        return runs
    }
}

/// The production proxy path is deliberately not implemented in this isolated tool.
/// This is an extension point for a future test that can call a real production-owned path;
/// it is not replaced with pixel-like or timing-like substitute metrics here.
enum ProductionAnimationPathStatus: String, Codable {
    case notImplemented = "not_implemented"
}

struct ProductionAnimationPathRequest: Equatable, Codable {
    let parameters: ExperimentParameters
    let originalPosition: ExperimentPoint
    let targetPosition: ExperimentPoint
}

struct ProductionAnimationPathResult: Equatable, Codable {
    let status: ProductionAnimationPathStatus
    let reason: String
}

protocol ProductionAnimationPathAdapter {
    var identifier: String { get }
    func run(_ request: ProductionAnimationPathRequest) -> ProductionAnimationPathResult
}

struct NotImplementedProductionAnimationPath: ProductionAnimationPathAdapter {
    let identifier = "production_proxy"

    func run(_ request: ProductionAnimationPathRequest) -> ProductionAnimationPathResult {
        _ = request
        return ProductionAnimationPathResult(
            status: .notImplemented,
            reason: "Proxy/production animation is intentionally not exercised by this isolated tool."
        )
    }
}
