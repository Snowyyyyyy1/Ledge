import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

private enum DriverExitCode {
    static let success: Int32 = 0
    static let usage: Int32 = 64
    static let noTarget: Int32 = 65
    static let permission: Int32 = 77
    static let failed: Int32 = 1
}

private enum DriverCommand {
    case help
    case list
    case run(RunOptions)
}

private struct RunOptions {
    let windowID: CGWindowID
    let outputPath: String?
    let seed: UInt64
    let warmupBlocks: Int
    let measuredRepeats: Int
}

private enum DriverParseResult {
    case success(DriverCommand)
    case failure(String)
}

private enum DriverCLI {
    static func parse(_ arguments: ArraySlice<String>) -> DriverParseResult {
        var arguments = Array(arguments)
        if arguments.isEmpty || arguments[0] == "--help" || arguments[0] == "-h" {
            return .success(.help)
        }

        let command = arguments.removeFirst()
        switch command {
        case "help":
            return .success(.help)
        case "list":
            if arguments.contains(where: { $0 == "--help" || $0 == "-h" }) {
                return .success(.help)
            }
            guard arguments.isEmpty else {
                return .failure("list 不接受参数: \(arguments.joined(separator: " "))")
            }
            return .success(.list)
        case "run":
            return parseRun(arguments)
        default:
            return .failure("未知命令: \(command)")
        }
    }

    private static func parseRun(_ arguments: [String]) -> DriverParseResult {
        var index = 0
        var windowID: CGWindowID?
        var outputPath: String?
        var seed = AnimationExperimentConstants.defaultSeed
        var warmup = AnimationExperimentConstants.defaultWarmupBlocks
        var repeats = AnimationExperimentConstants.defaultMeasuredRepeats

        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--help", "-h":
                return .success(.help)
            case "--window-id":
                guard index + 1 < arguments.count else { return .failure("--window-id 缺少数值") }
                guard let parsed = UInt32(arguments[index + 1]), parsed > 0 else {
                    return .failure("--window-id 必须是正的无符号整数")
                }
                windowID = parsed
                index += 2
            case "--output":
                guard index + 1 < arguments.count else { return .failure("--output 缺少路径") }
                outputPath = arguments[index + 1]
                index += 2
            case "--seed":
                guard index + 1 < arguments.count else { return .failure("--seed 缺少数值") }
                guard let parsed = UInt64(arguments[index + 1]) else {
                    return .failure("--seed 必须是无符号整数")
                }
                seed = parsed
                index += 2
            case "--warmup":
                guard index + 1 < arguments.count else { return .failure("--warmup 缺少数值") }
                guard let parsed = Int(arguments[index + 1]), parsed >= 0 else {
                    return .failure("--warmup 必须是非负整数")
                }
                warmup = parsed
                index += 2
            case "--repeats":
                guard index + 1 < arguments.count else { return .failure("--repeats 缺少数值") }
                guard let parsed = Int(arguments[index + 1]), parsed > 0 else {
                    return .failure("--repeats 必须是正整数")
                }
                repeats = parsed
                index += 2
            default:
                return .failure("未知 run 参数: \(argument)")
            }
        }

        guard let windowID else {
            return .failure("run 必须显式提供 --window-id；不会默认选择或移动任何用户窗口")
        }
        return .success(.run(RunOptions(
            windowID: windowID,
            outputPath: outputPath,
            seed: seed,
            warmupBlocks: warmup,
            measuredRepeats: repeats
        )))
    }

    static func help() -> String {
        """
        Animation Experiment Driver

        Controlled cross-process AX experiment for the synthetic target only.
        It never prompts for TCC, changes AXEnhancedUserInterface, launches or closes Ledge,
        and never defaults to a user-owned window.

        Usage:
          run-driver.sh list
          run-driver.sh run --window-id <id> [--output <path>|-]
              [--seed <uint64>] [--warmup <count>] [--repeats <count>]
          run-driver.sh --help

        Required flow:
          1. Run ./build.sh (build only; it does not launch anything).
          2. Run ./run-target.sh to start the synthetic target in a separate process.
          3. Run ./run-driver.sh list and choose a window_id from JSONL stdout.
          4. Run ./run-driver.sh run --window-id <id>.

        The run writes only synthetic target identity, AX results, monotonic timestamps,
        and CGWindowServer geometry. Geometry is not pixel/presentation evidence.
        The production proxy path is explicitly not_implemented.
        """
    }
}

private final class JSONLLogger {
    private let handle: FileHandle
    private let ownsHandle: Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var lastTimestamp: UInt64 = 0
    private var isClosed = false
    private var writeFailure: Error?

    init(outputPath: String?) throws {
        if let outputPath, outputPath != "-" {
            let url = URL(fileURLWithPath: outputPath)
            let parent = url.deletingLastPathComponent().path
            guard FileManager.default.fileExists(atPath: parent) else {
                throw LoggerError.invalidOutput("输出目录不存在: \(parent)")
            }
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw LoggerError.invalidOutput("输出文件已存在，为避免覆盖请换路径: \(url.path)")
            }
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw LoggerError.invalidOutput("无法创建输出文件: \(url.path)")
            }
            handle = try FileHandle(forWritingTo: url)
            ownsHandle = true
        } else {
            handle = .standardOutput
            ownsHandle = false
        }
    }

    deinit {
        if ownsHandle {
            try? handle.close()
        }
    }

    @discardableResult
    func emit(_ event: String, fields: [String: Any] = [:]) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }

        guard writeFailure == nil else {
            return lastTimestamp
        }

        let rawNow = DispatchTime.now().uptimeNanoseconds
        let timestamp = max(rawNow, lastTimestamp &+ 1)
        lastTimestamp = timestamp

        var object: [String: Any] = [
            "schema_version": AnimationExperimentConstants.schemaVersion,
            "event": event,
            "timestamp_monotonic_ns": timestamp
        ]
        for (key, value) in fields {
            object[key] = value
        }

        do {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            buffer.append(data)
            buffer.append(0x0A)
        } catch {
            writeFailure = error
            fputs("AnimationExperiment: JSONL 写入失败: \(error)\n", stderr)
        }
        return timestamp
    }

    private func flushLocked() {
        guard writeFailure == nil, !buffer.isEmpty else { return }
        do {
            try handle.write(contentsOf: buffer)
            // stdout may be a pipe; FileHandle.synchronize() returns EINVAL there.
            // A file output is flushed once at close, while stdout is intentionally
            // write-only and must not attempt an fsync-like operation.
            if ownsHandle {
                try handle.synchronize()
            }
            buffer.removeAll(keepingCapacity: false)
        } catch {
            writeFailure = error
            fputs("AnimationExperiment: JSONL flush 失败: \(error)\n", stderr)
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        flushLocked()
        if ownsHandle { try? handle.close() }
    }

    enum LoggerError: Error, CustomStringConvertible {
        case invalidOutput(String)

        var description: String {
            switch self {
            case .invalidOutput(let message): return message
            }
        }
    }
}

private func pointObject(_ point: ExperimentPoint) -> [String: Any] {
    ["x": point.x, "y": point.y]
}

private struct TargetWindowIdentity {
    let windowID: CGWindowID
    let pid: pid_t
    let bundleIdentifier: String
    let bounds: ExperimentBounds
}

private struct AXSetResult {
    let error: AXError
    let durationNanoseconds: UInt64

    var accepted: Bool { error == .success }
}

private struct AXPositionConfirmationResult {
    let confirmed: Bool
    let readback: ExperimentPoint?
    let attempts: Int
    let durationNanoseconds: UInt64
}

private struct EUIReadResult {
    let error: AXError
    let value: Bool?
}

private struct CGGeometryStabilityResult {
    let confirmed: Bool
    let attempts: Int
    let consecutiveStableSamples: Int
    let durationNanoseconds: UInt64
    let lastGeometry: ExperimentBounds?
    let maxWidthDriftPoints: Double
    let maxHeightDriftPoints: Double
}

private final class AXWindowIdentityBridge {
    private typealias GetWindowFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private let getWindow: GetWindowFunction?

    init() {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else {
            getWindow = nil
            return
        }
        getWindow = unsafeBitCast(symbol, to: GetWindowFunction.self)
    }

    var isAvailable: Bool { getWindow != nil }

    func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let getWindow else { return nil }
        var windowID: CGWindowID = 0
        guard getWindow(element, &windowID) == .success, windowID != 0 else { return nil }
        return windowID
    }
}

private final class AXWindowSession {
    let identity: TargetWindowIdentity
    let appElement: AXUIElement
    let windowElement: AXUIElement
    let originalPosition: ExperimentPoint
    let originalGeometry: ExperimentBounds?

    private let lock = NSLock()
    private var didRestore = false

    init(
        identity: TargetWindowIdentity,
        appElement: AXUIElement,
        windowElement: AXUIElement,
        originalPosition: ExperimentPoint,
        originalGeometry: ExperimentBounds?
    ) {
        self.identity = identity
        self.appElement = appElement
        self.windowElement = windowElement
        self.originalPosition = originalPosition
        self.originalGeometry = originalGeometry
    }

    func withExclusiveAccess<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func restoreIfNeeded(logger: JSONLLogger, reason: String) -> Bool {
        withExclusiveAccess {
            guard !didRestore else { return true }
            let restored = writePosition(
                logger: logger,
                position: originalPosition,
                kind: "restore",
                block: nil,
                stepIndex: nil,
                warmup: false,
                repeatIndex: nil,
                reason: reason
            )
            if restored { didRestore = true }
            return restored
        }
    }

    func restoreAgainForSafety(logger: JSONLLogger, reason: String) -> Bool {
        withExclusiveAccess {
            didRestore = false
            let restored = writePosition(
                logger: logger,
                position: originalPosition,
                kind: "restore",
                block: nil,
                stepIndex: nil,
                warmup: false,
                repeatIndex: nil,
                reason: reason
            )
            if restored { didRestore = true }
            return restored
        }
    }

    /// Logs and performs one AX set. The return value means only that the AX set call accepted
    /// the value; it deliberately does not read back or claim that the window landed.
    func writePosition(
        logger: JSONLLogger,
        position: ExperimentPoint,
        kind: String,
        block: ExperimentBlock?,
        stepIndex: Int?,
        warmup: Bool,
        repeatIndex: Int?,
        reason: String? = nil,
        deadlineOffsetNanoseconds: UInt64? = nil,
        waitDeadlineOffsetNanoseconds: UInt64? = nil,
        elapsedNanoseconds: UInt64? = nil,
        curveProgress: Double? = nil,
        skippedFrameCount: Int? = nil
    ) -> Bool {
        var startFields: [String: Any] = [
            "window_id": identity.windowID,
            "target_pid": identity.pid,
            "write_kind": kind,
            "requested_position": pointObject(position),
            "warmup": warmup
        ]
        if let block { startFields["block"] = block.rawValue }
        if let stepIndex { startFields["step_index"] = stepIndex }
        if let repeatIndex { startFields["repeat_index"] = repeatIndex }
        if let reason { startFields["reason"] = reason }
        if let deadlineOffsetNanoseconds {
            startFields["deadline_offset_ns"] = deadlineOffsetNanoseconds
        }
        if let waitDeadlineOffsetNanoseconds {
            startFields["wait_deadline_offset_ns"] = waitDeadlineOffsetNanoseconds
        }
        if let elapsedNanoseconds { startFields["elapsed_ns"] = elapsedNanoseconds }
        if let curveProgress { startFields["curve_progress"] = curveProgress }
        if let skippedFrameCount {
            startFields["skipped_frame_count"] = skippedFrameCount
        }
        logger.emit("position_write_start", fields: startFields)

        let setResult = setPosition(position)

        var endFields: [String: Any] = [
            "window_id": identity.windowID,
            "target_pid": identity.pid,
            "write_kind": kind,
            "requested_position": pointObject(position),
            "ax_set_error_code": setResult.error.rawValue,
            "accepted": setResult.accepted,
            "status": setResult.accepted ? "ax_set_accepted" : "ax_set_failed",
            "result": setResult.accepted ? "accepted" : "rejected",
            "ax_set_duration_ns": setResult.durationNanoseconds,
            "warmup": warmup
        ]
        if let block { endFields["block"] = block.rawValue }
        if let stepIndex { endFields["step_index"] = stepIndex }
        if let repeatIndex { endFields["repeat_index"] = repeatIndex }
        if let deadlineOffsetNanoseconds {
            endFields["deadline_offset_ns"] = deadlineOffsetNanoseconds
        }
        if let waitDeadlineOffsetNanoseconds {
            endFields["wait_deadline_offset_ns"] = waitDeadlineOffsetNanoseconds
        }
        if let elapsedNanoseconds { endFields["elapsed_ns"] = elapsedNanoseconds }
        if let curveProgress { endFields["curve_progress"] = curveProgress }
        if let skippedFrameCount {
            endFields["skipped_frame_count"] = skippedFrameCount
        }
        logger.emit("position_write_end", fields: endFields)
        return setResult.accepted
    }

    /// The only AX position readback in the movement path. It is bounded and used only after
    /// the endpoint set. A match confirms the AX-reported position; it does not claim that
    /// WindowServer geometry or pixels have landed.
    func confirmAXPosition(
        expected: ExperimentPoint,
        timeoutMilliseconds: Double,
        pollIntervalMilliseconds: Double
    ) -> AXPositionConfirmationResult {
        let started = DispatchTime.now().uptimeNanoseconds
        let timeoutNanoseconds = UInt64(max(timeoutMilliseconds, 0) * 1_000_000.0)
        let deadline = started &+ timeoutNanoseconds
        let pollInterval = max(pollIntervalMilliseconds, 0) / 1000.0
        var attempts = 0
        var lastReadback: ExperimentPoint?

        while true {
            attempts += 1
            lastReadback = readPosition()
            if let lastReadback,
               abs(lastReadback.x - expected.x) <= AnimationExperimentConstants.positionTolerancePoints,
               abs(lastReadback.y - expected.y) <= AnimationExperimentConstants.positionTolerancePoints {
                let ended = DispatchTime.now().uptimeNanoseconds
                return AXPositionConfirmationResult(
                    confirmed: true,
                    readback: lastReadback,
                    attempts: attempts,
                    durationNanoseconds: ended >= started ? ended - started : 0
                )
            }

            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { break }
            if pollInterval > 0 { Thread.sleep(forTimeInterval: pollInterval) }
        }

        let ended = DispatchTime.now().uptimeNanoseconds
        return AXPositionConfirmationResult(
            confirmed: false,
            readback: lastReadback,
            attempts: attempts,
            durationNanoseconds: ended >= started ? ended - started : 0
        )
    }

    private func setPosition(_ position: ExperimentPoint) -> AXSetResult {
        var requested = CGPoint(x: position.x, y: position.y)
        guard let axValue = AXValueCreate(.cgPoint, &requested) else {
            return AXSetResult(error: .illegalArgument, durationNanoseconds: 0)
        }

        let started = DispatchTime.now().uptimeNanoseconds
        let error = AXUIElementSetAttributeValue(
            windowElement,
            kAXPositionAttribute as CFString,
            axValue
        )
        let ended = DispatchTime.now().uptimeNanoseconds
        return AXSetResult(
            error: error,
            durationNanoseconds: ended >= started ? ended - started : 0
        )
    }

    private func readPosition() -> ExperimentPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            windowElement,
            kAXPositionAttribute as CFString,
            &raw
        ) == .success,
        let raw,
        CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }

        var point = CGPoint.zero
        guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cgPoint, &point) else {
            return nil
        }
        return ExperimentPoint(x: point.x, y: point.y)
    }
}

private final class SignalRestorer {
    private var sources: [DispatchSourceSignal] = []

    func install(session: AXWindowSession, logger: JSONLLogger) {
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global(qos: .userInitiated))
            source.setEventHandler {
                let reason = signalNumber == SIGINT ? "SIGINT" : "SIGTERM"
                let restored = session.restoreIfNeeded(logger: logger, reason: reason)
                logger.emit("experiment_interrupted", fields: [
                    "signal": reason,
                    "restore_status": restored ? "success_or_already_restored" : "failed"
                ])
                logger.close()
                exit(128 + signalNumber)
            }
            source.resume()
            sources.append(source)
        }
    }

    func cancel() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }
}

private enum AnimationExperimentDriver {
    static func run(command: DriverCommand) -> Int32 {
        switch command {
        case .help:
            print(DriverCLI.help())
            return DriverExitCode.success
        case .list:
            return listTargets()
        case .run(let options):
            return runExperiment(options)
        }
    }

    private static func listTargets() -> Int32 {
        let logger: JSONLLogger
        do {
            logger = try JSONLLogger(outputPath: nil)
        } catch {
            fputs("AnimationExperiment: 无法初始化 JSONL 输出: \(error)\n", stderr)
            return DriverExitCode.failed
        }
        defer { logger.close() }

        let candidates = targetWindowIdentities()
        if candidates.isEmpty {
            logger.emit("target_not_found", fields: [
                "target_bundle_identifier": AnimationExperimentConstants.targetBundleIdentifier,
                "message": "Start the synthetic target explicitly with run-target.sh."
            ])
            return DriverExitCode.noTarget
        }

        for candidate in candidates {
            logger.emit("window_candidate", fields: [
                "window_id": candidate.windowID,
                "driver_pid": getpid(),
                "target_pid": candidate.pid,
                "different_process": getpid() != candidate.pid,
                "owner_bundle_identifier": candidate.bundleIdentifier,
                "synthetic_target": true,
                "select_with": "run --window-id",
                "bounds": boundsObject(candidate.bounds),
                "evidence_kind": "CGWindowServer_geometry_not_pixels"
            ])
        }
        return DriverExitCode.success
    }

    private static func runExperiment(_ options: RunOptions) -> Int32 {
        let logger: JSONLLogger
        do {
            logger = try JSONLLogger(outputPath: options.outputPath)
        } catch {
            fputs("AnimationExperiment: \(error)\n", stderr)
            return DriverExitCode.usage
        }
        defer { logger.close() }

        guard AXIsProcessTrusted() else {
            logger.emit("permission_not_granted", fields: [
                "permission": "Accessibility",
                "action_taken": "none",
                "tcc_prompted": false,
                "message": "Grant Accessibility manually to the chosen driver/terminal; this tool never changes TCC."
            ])
            fputs("AnimationExperiment: Accessibility 权限未授予；不会弹窗、不会写窗口、不会更改 TCC。\n", stderr)
            return DriverExitCode.permission
        }

        guard let identity = targetWindowIdentities().first(where: { $0.windowID == options.windowID }) else {
            logger.emit("window_selection_rejected", fields: [
                "window_id": options.windowID,
                "reason": "The selected ID is not a currently visible synthetic target window."
            ])
            fputs("AnimationExperiment: window-id 不属于当前可见的 synthetic target，拒绝写入。\n", stderr)
            return DriverExitCode.noTarget
        }

        guard identity.pid != getpid() else {
            logger.emit("process_boundary_rejected", fields: [
                "window_id": identity.windowID,
                "driver_pid": getpid(),
                "target_pid": identity.pid,
                "different_process": false,
                "reason": "The AX target must be a different process; refusing same-process animation."
            ])
            fputs("AnimationExperiment: 目标进程与 AX driver 相同，拒绝执行。\n", stderr)
            return DriverExitCode.failed
        }

        let bridge = AXWindowIdentityBridge()
        guard bridge.isAvailable else {
            logger.emit("identity_bridge_unavailable", fields: [
                "window_id": identity.windowID,
                "target_pid": identity.pid,
                "reason": "_AXUIElementGetWindow is unavailable; refusing to guess an AX window."
            ])
            fputs("AnimationExperiment: 无法安全把 AX 窗口映射到已选择的 CGWindowID，拒绝写入。\n", stderr)
            return DriverExitCode.failed
        }

        let appElement = AXUIElementCreateApplication(identity.pid)
        AXUIElementSetMessagingTimeout(appElement, 1.0)
        guard let axWindow = matchingAXWindow(
            appElement: appElement,
            selectedWindowID: identity.windowID,
            bridge: bridge
        ) else {
            logger.emit("ax_window_not_found", fields: [
                "window_id": identity.windowID,
                "target_pid": identity.pid,
                "reason": "The explicit CGWindowID was not found in the target app's AX window list."
            ])
            fputs("AnimationExperiment: AX 列表里找不到已选择的窗口，拒绝写入。\n", stderr)
            return DriverExitCode.failed
        }
        AXUIElementSetMessagingTimeout(axWindow, 1.0)

        guard let originalPosition = readAXPosition(axWindow) else {
            logger.emit("original_position_unavailable", fields: [
                "window_id": identity.windowID,
                "target_pid": identity.pid
            ])
            fputs("AnimationExperiment: 读不到原始 AX position，拒绝写入。\n", stderr)
            return DriverExitCode.failed
        }

        let session = AXWindowSession(
            identity: identity,
            appElement: appElement,
            windowElement: axWindow,
            originalPosition: originalPosition,
            originalGeometry: readCGWindowBounds(windowID: identity.windowID)
        )
        let signalRestorer = SignalRestorer()
        signalRestorer.install(session: session, logger: logger)
        defer {
            signalRestorer.cancel()
            _ = session.restoreIfNeeded(logger: logger, reason: "normal_exit")
        }

        let parameters = ExperimentParameters.default
        guard let destinationX = destinationX(
            originalPosition: originalPosition,
            geometry: identity.bounds,
            distance: parameters.distancePoints
        ) else {
            logger.emit("safe_travel_rejected", fields: [
                "window_id": identity.windowID,
                "target_pid": identity.pid,
                "reason": "No horizontal destination keeps the complete synthetic window inside its display."
            ])
            fputs("AnimationExperiment: 当前显示器没有足够空间完成安全位移，未写入。\n", stderr)
            return DriverExitCode.failed
        }

        let originalGeometry = session.originalGeometry
        let euiRead = readEnhancedUserInterface(appElement)
        logger.emit("eui_read", fields: [
            "window_id": identity.windowID,
            "target_pid": identity.pid,
            "attribute": "AXEnhancedUserInterface",
            "read_only": true,
            "available": euiRead.value != nil,
            "ax_error_code": euiRead.error.rawValue,
            "value": euiRead.value ?? NSNull()
        ])
        logger.emit("experiment_start", fields: [
            "window_id": identity.windowID,
            "driver_pid": getpid(),
            "target_pid": identity.pid,
            "different_process": getpid() != identity.pid,
            "control_boundary": "cross_process_ax",
            "owner_bundle_identifier": identity.bundleIdentifier,
            "synthetic_target": true,
            "parameters": parametersObject(parameters),
            "seed": options.seed,
            "warmup_blocks": options.warmupBlocks,
            "measured_repeats": options.measuredRepeats,
            "original_position": pointObject(originalPosition),
            "original_geometry": originalGeometry.map(boundsObject) ?? NSNull(),
            "target_position": pointObject(ExperimentPoint(x: destinationX, y: originalPosition.y)),
            "geometry_evidence": "CGWindowListCopyWindowInfo; WindowServer geometry only; not pixel presentation evidence",
            "tcc_prompted": false,
            "eui_changed": false,
            "eui_read_only": true,
            "eui_read_status": euiRead.value == nil ? "unavailable" : "value_read",
            "eui_value": euiRead.value ?? NSNull(),
            "production_proxy_status": ProductionAnimationPathStatus.notImplemented.rawValue,
            "production_proxy_reason": "No proxy or substitute metric is implemented in this isolated tool."
        ])

        let plan = ExperimentPlan.make(
            seed: options.seed,
            warmupBlocks: options.warmupBlocks,
            measuredRepeats: options.measuredRepeats
        )
        logger.emit("block_plan", fields: [
            "seed": options.seed,
            "blocks": plan.map {
                [
                    "cycle_index": $0.cycleIndex,
                    "block_index": $0.blockIndex,
                    "block": $0.block.rawValue,
                    "warmup": $0.warmup,
                    "repeat_index": $0.repeatIndex
                ]
            }
        ])

        for blockRun in plan {
            let blockSucceeded = session.withExclusiveAccess {
                runBlock(
                    session: session,
                    logger: logger,
                    parameters: parameters,
                    originalPosition: originalPosition,
                    targetPosition: ExperimentPoint(x: destinationX, y: originalPosition.y),
                    blockRun: blockRun
                )
            }
            if !blockSucceeded {
                logger.emit("experiment_abort", fields: [
                    "reason": "A required AX set, AX position confirmation, or CG geometry restore barrier failed; aborting without continuing.",
                    "block_index": blockRun.blockIndex,
                    "valid_for_comparison": false
                ])
                return DriverExitCode.failed
            }
        }

        let restored = session.restoreAgainForSafety(logger: logger, reason: "experiment_end_safety_restore")
        logger.emit("experiment_end", fields: [
            "window_id": identity.windowID,
            "target_pid": identity.pid,
            "restore_status": restored ? "success_or_already_restored" : "failed",
            "production_proxy_status": ProductionAnimationPathStatus.notImplemented.rawValue
        ])
        return restored ? DriverExitCode.success : DriverExitCode.failed
    }

    private static func runBlock(
        session: AXWindowSession,
        logger: JSONLLogger,
        parameters: ExperimentParameters,
        originalPosition: ExperimentPoint,
        targetPosition: ExperimentPoint,
        blockRun: ExperimentBlockRun
    ) -> Bool {
        logger.emit("block_start", fields: [
            "window_id": session.identity.windowID,
            "target_pid": session.identity.pid,
            "block": blockRun.block.rawValue,
            "block_index": blockRun.blockIndex,
            "cycle_index": blockRun.cycleIndex,
            "warmup": blockRun.warmup,
            "repeat_index": blockRun.repeatIndex,
            "parameters": parametersObject(parameters),
            "scheduler": blockRun.block == .frameLoop
                ? "monotonic_deadline_loop"
                : "single_ax_write"
        ])

        var samples: [ExperimentBounds] = []
        var samplingDurationsNanoseconds: [UInt64] = []
        sampleGeometry(
            session: session,
            logger: logger,
            blockRun: blockRun,
            phase: "before_write",
            samples: &samples,
            samplingDurationsNanoseconds: &samplingDurationsNanoseconds
        )

        let movementAccepted: Bool
        switch blockRun.block {
        case .direct:
            movementAccepted = session.writePosition(
                logger: logger,
                position: targetPosition,
                kind: "direct",
                block: blockRun.block,
                stepIndex: 0,
                warmup: blockRun.warmup,
                repeatIndex: blockRun.repeatIndex
            )
            sampleGeometry(
                session: session,
                logger: logger,
                blockRun: blockRun,
                phase: "after_write",
                samples: &samples,
                samplingDurationsNanoseconds: &samplingDurationsNanoseconds
            )
        case .frameLoop:
            movementAccepted = runFrameLoop(
                session: session,
                logger: logger,
                parameters: parameters,
                originalPosition: originalPosition,
                targetPosition: targetPosition,
                blockRun: blockRun,
                samples: &samples,
                samplingDurationsNanoseconds: &samplingDurationsNanoseconds
            )
        }

        var endpointAXConfirmed = false
        if movementAccepted {
            let confirmation = session.confirmAXPosition(
                expected: targetPosition,
                timeoutMilliseconds: AnimationExperimentConstants.endpointAXConfirmationTimeoutMilliseconds,
                pollIntervalMilliseconds: parameters.sampleIntervalMilliseconds
            )
            var confirmationFields: [String: Any] = [
                "window_id": session.identity.windowID,
                "target_pid": session.identity.pid,
                "block": blockRun.block.rawValue,
                "block_index": blockRun.blockIndex,
                "warmup": blockRun.warmup,
                "repeat_index": blockRun.repeatIndex,
                "expected_position": pointObject(targetPosition),
                "ax_position_confirmed": confirmation.confirmed,
                "ax_position_confirmation_status": confirmation.confirmed
                    ? "confirmed"
                    : "timeout_or_mismatch",
                "readback_attempts": confirmation.attempts,
                "ax_position_confirmation_duration_ns": confirmation.durationNanoseconds,
                "ax_position_confirmation_timeout_ms": AnimationExperimentConstants.endpointAXConfirmationTimeoutMilliseconds,
                "readback_limit": "bounded_endpoint_ax_confirmation_only; no per-frame readback",
                "presentation_claim": "none"
            ]
            if let readback = confirmation.readback {
                confirmationFields["readback_position"] = pointObject(readback)
            }
            logger.emit("ax_position_confirmed", fields: confirmationFields)
            endpointAXConfirmed = confirmation.confirmed
        }

        if movementAccepted && endpointAXConfirmed {
            sampleForDuration(
                session: session,
                logger: logger,
                blockRun: blockRun,
                durationMilliseconds: AnimationExperimentConstants.postMovementObservationMilliseconds,
                samples: &samples,
                samplingDurationsNanoseconds: &samplingDurationsNanoseconds,
                phase: "post_movement_observation"
            )
        }

        let restored = session.writePosition(
            logger: logger,
            position: originalPosition,
            kind: "block_restore",
            block: blockRun.block,
            stepIndex: nil,
            warmup: blockRun.warmup,
            repeatIndex: blockRun.repeatIndex,
            reason: "restore_after_block"
        )
        sampleGeometry(
            session: session,
            logger: logger,
            blockRun: blockRun,
            phase: "after_restore",
            samples: &samples,
            samplingDurationsNanoseconds: &samplingDurationsNanoseconds
        )

        let restoreBarrier = waitForStableCGGeometry(
            session: session,
            logger: logger,
            blockRun: blockRun,
            expectedGeometry: session.originalGeometry,
            samples: &samples,
            samplingDurationsNanoseconds: &samplingDurationsNanoseconds
        )
        var stabilityFields: [String: Any] = [
            "window_id": session.identity.windowID,
            "target_pid": session.identity.pid,
            "block": blockRun.block.rawValue,
            "block_index": blockRun.blockIndex,
            "warmup": blockRun.warmup,
            "repeat_index": blockRun.repeatIndex,
            "confirmed": restoreBarrier.confirmed,
            "status": restoreBarrier.confirmed
                ? "stable_at_original_geometry"
                : (session.originalGeometry == nil
                    ? "not_run_original_geometry_unavailable"
                    : "not_stable_at_original_geometry"),
            "attempts": restoreBarrier.attempts,
            "consecutive_stable_samples": restoreBarrier.consecutiveStableSamples,
            "required_consecutive_stable_samples": AnimationExperimentConstants.restoreGeometryStabilityRequiredConsecutiveSamples,
            "stability_duration_ns": restoreBarrier.durationNanoseconds,
            "stability_timeout_ms": AnimationExperimentConstants.restoreGeometryStabilityTimeoutMilliseconds,
            "evidence_kind": "WindowServer geometry only; not pixel presentation evidence",
            "sampling_limit": "bounded_restore_barrier; CGWindow geometry only; no pixel capture",
            "max_width_drift_points": restoreBarrier.maxWidthDriftPoints,
            "max_height_drift_points": restoreBarrier.maxHeightDriftPoints,
            "dimension_drift_detected": restoreBarrier.maxWidthDriftPoints > AnimationExperimentConstants.positionTolerancePoints ||
                restoreBarrier.maxHeightDriftPoints > AnimationExperimentConstants.positionTolerancePoints
        ]
        if let expectedGeometry = session.originalGeometry {
            stabilityFields["expected_geometry"] = boundsObject(expectedGeometry)
        } else {
            stabilityFields["expected_geometry"] = NSNull()
        }
        if let lastGeometry = restoreBarrier.lastGeometry {
            stabilityFields["last_geometry"] = boundsObject(lastGeometry)
        }
        logger.emit("cg_geometry_stability", fields: stabilityFields)

        let summary = geometrySummary(samples)
        let dimensionDriftDetected = summary["dimension_drift_detected"] as? Bool ?? false
        let blockSucceeded = movementAccepted && endpointAXConfirmed && restored && restoreBarrier.confirmed
        let validForComparison = blockSucceeded && !dimensionDriftDetected
        let validityReason: String
        if validForComparison {
            validityReason = "AX write and CG geometry restore barriers passed; this remains WindowServer geometry evidence, not pixel/presentation evidence."
        } else if dimensionDriftDetected {
            validityReason = "CGWindow width/height drift was observed; the block is invalid for comparison and the run must not be interpreted as a direct-path win."
        } else {
            validityReason = "A required AX set, AX position confirmation, or CG geometry restore barrier failed; the block is invalid for comparison."
        }
        logger.emit("block_end", fields: [
            "window_id": session.identity.windowID,
            "target_pid": session.identity.pid,
            "block": blockRun.block.rawValue,
            "block_index": blockRun.blockIndex,
            "warmup": blockRun.warmup,
            "repeat_index": blockRun.repeatIndex,
            "ax_set_status": movementAccepted ? "accepted" : "failed",
            "endpoint_ax_confirmation_status": endpointAXConfirmed
                ? "confirmed"
                : "not_confirmed_or_not_run",
            "restore_status": restored ? "accepted" : "failed",
            "restore_barrier_status": restoreBarrier.confirmed
                ? "stable_at_original_geometry"
                : "not_stable_or_not_run",
            "ax_writes_status": blockSucceeded ? "success" : "failed",
            "valid_for_comparison": validForComparison,
            "validity_reason": validityReason,
            "geometry_summary": summary,
            "sampling_summary": samplingSummary(
                samplingDurationsNanoseconds,
                requestedIntervalMilliseconds: parameters.sampleIntervalMilliseconds
            ),
            "evidence_kind": "WindowServer geometry only; not pixel presentation evidence"
        ])
        return blockSucceeded
    }

    private static func waitForStableCGGeometry(
        session: AXWindowSession,
        logger: JSONLLogger,
        blockRun: ExperimentBlockRun,
        expectedGeometry: ExperimentBounds?,
        samples: inout [ExperimentBounds],
        samplingDurationsNanoseconds: inout [UInt64]
    ) -> CGGeometryStabilityResult {
        let started = DispatchTime.now().uptimeNanoseconds
        guard let expectedGeometry else {
            return CGGeometryStabilityResult(
                confirmed: false,
                attempts: 0,
                consecutiveStableSamples: 0,
                durationNanoseconds: 0,
                lastGeometry: nil,
                maxWidthDriftPoints: 0,
                maxHeightDriftPoints: 0
            )
        }

        let timeoutNanoseconds = UInt64(
            max(AnimationExperimentConstants.restoreGeometryStabilityTimeoutMilliseconds, 0) * 1_000_000.0
        )
        let deadline = started &+ timeoutNanoseconds
        var attempts = 0
        var consecutiveStableSamples = 0
        var previous: ExperimentBounds?
        var lastGeometry: ExperimentBounds?
        var maxWidthDriftPoints = 0.0
        var maxHeightDriftPoints = 0.0

        while true {
            attempts += 1
            let geometry = sampleGeometry(
                session: session,
                logger: logger,
                blockRun: blockRun,
                phase: "restore_barrier",
                expectedGeometry: expectedGeometry,
                stabilityStatus: "candidate",
                stabilitySampleIndex: attempts,
                samples: &samples,
                samplingDurationsNanoseconds: &samplingDurationsNanoseconds
            )
            if let geometry {
                let observation = GeometryStability.observe(
                    current: geometry,
                    expected: expectedGeometry,
                    tolerance: AnimationExperimentConstants.positionTolerancePoints
                )
                maxWidthDriftPoints = max(maxWidthDriftPoints, abs(observation.widthDriftPoints))
                maxHeightDriftPoints = max(maxHeightDriftPoints, abs(observation.heightDriftPoints))
                if let previous, GeometryStability.isConsecutiveStable(
                    current: geometry,
                    previous: previous,
                    expected: expectedGeometry,
                    tolerance: AnimationExperimentConstants.positionTolerancePoints
                ) {
                    consecutiveStableSamples += 1
                } else {
                    consecutiveStableSamples = observation.matchesExpectedGeometry ? 1 : 0
                }
                previous = geometry
                lastGeometry = geometry
                if consecutiveStableSamples >= AnimationExperimentConstants.restoreGeometryStabilityRequiredConsecutiveSamples {
                    break
                }
            } else {
                consecutiveStableSamples = 0
                previous = nil
            }

            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { break }
            Thread.sleep(forTimeInterval: AnimationExperimentConstants.sampleIntervalMilliseconds / 1000.0)
        }

        let ended = DispatchTime.now().uptimeNanoseconds
        return CGGeometryStabilityResult(
            confirmed: consecutiveStableSamples >= AnimationExperimentConstants.restoreGeometryStabilityRequiredConsecutiveSamples,
            attempts: attempts,
            consecutiveStableSamples: consecutiveStableSamples,
            durationNanoseconds: ended >= started ? ended - started : 0,
            lastGeometry: lastGeometry,
            maxWidthDriftPoints: maxWidthDriftPoints,
            maxHeightDriftPoints: maxHeightDriftPoints
        )
    }

    /// Deadline-paced frame loop. It deliberately uses DispatchTime/Thread.sleep rather than
    /// an in-process NSWindow animation: every step is a separate cross-process AX position write.
    private static func runFrameLoop(
        session: AXWindowSession,
        logger: JSONLLogger,
        parameters: ExperimentParameters,
        originalPosition: ExperimentPoint,
        targetPosition: ExperimentPoint,
        blockRun: ExperimentBlockRun,
        samples: inout [ExperimentBounds],
        samplingDurationsNanoseconds: inout [UInt64]
    ) -> Bool {
        let started = DispatchTime.now().uptimeNanoseconds
        let durationNanoseconds = FrameLoopTiming.durationNanoseconds(
            durationMilliseconds: parameters.durationMilliseconds
        )
        let lastStep = parameters.frameCount
        var nextStep = 0

        while true {
            let deadlineOffsetNanoseconds = FrameLoopTiming.deadlineNanoseconds(
                durationNanoseconds: durationNanoseconds,
                step: nextStep,
                frameCount: lastStep
            )
            sleepUntil(started &+ deadlineOffsetNanoseconds)

            let now = DispatchTime.now().uptimeNanoseconds
            let elapsedNanoseconds = FrameLoopTiming.elapsedNanoseconds(started: started, now: now)
            let elapsedStep = FrameLoopTiming.stepIndex(
                elapsedNanoseconds: elapsedNanoseconds,
                durationNanoseconds: durationNanoseconds,
                frameCount: lastStep
            )
            let step = min(lastStep, max(nextStep, elapsedStep))
            let selectedDeadlineOffsetNanoseconds = FrameLoopTiming.deadlineNanoseconds(
                durationNanoseconds: durationNanoseconds,
                step: step,
                frameCount: lastStep
            )
            let elapsedProgress = FrameLoopTiming.progress(
                elapsedNanoseconds: elapsedNanoseconds,
                durationNanoseconds: durationNanoseconds
            )
            let progress = AnimationCurve.easeInOutCubic(elapsedProgress)
            let position = ExperimentPoint(
                x: originalPosition.x + (targetPosition.x - originalPosition.x) * progress,
                y: originalPosition.y + (targetPosition.y - originalPosition.y) * progress
            )
            let skippedFrameCount = max(0, step - nextStep)
            guard session.writePosition(
                logger: logger,
                position: position,
                kind: "frame_loop",
                block: blockRun.block,
                stepIndex: step,
                warmup: blockRun.warmup,
                repeatIndex: blockRun.repeatIndex,
                deadlineOffsetNanoseconds: selectedDeadlineOffsetNanoseconds,
                waitDeadlineOffsetNanoseconds: deadlineOffsetNanoseconds,
                elapsedNanoseconds: elapsedNanoseconds,
                curveProgress: progress,
                skippedFrameCount: skippedFrameCount
            ) else {
                return false
            }
            sampleGeometry(
                session: session,
                logger: logger,
                blockRun: blockRun,
                phase: "after_write",
                stepIndex: step,
                progress: progress,
                samples: &samples,
                samplingDurationsNanoseconds: &samplingDurationsNanoseconds
            )

            if step == lastStep { break }
            nextStep = step + 1
        }
        return true
    }

    private static func sampleForDuration(
        session: AXWindowSession,
        logger: JSONLLogger,
        blockRun: ExperimentBlockRun,
        durationMilliseconds: Double,
        samples: inout [ExperimentBounds],
        samplingDurationsNanoseconds: inout [UInt64],
        phase: String = "trace"
    ) {
        let end = DispatchTime.now().uptimeNanoseconds &+
            UInt64(max(durationMilliseconds, 0) * 1_000_000.0)
        while DispatchTime.now().uptimeNanoseconds < end {
            sampleGeometry(
                session: session,
                logger: logger,
                blockRun: blockRun,
                phase: phase,
                samples: &samples,
                samplingDurationsNanoseconds: &samplingDurationsNanoseconds
            )
            Thread.sleep(forTimeInterval: AnimationExperimentConstants.sampleIntervalMilliseconds / 1000.0)
        }
    }

    @discardableResult
    private static func sampleGeometry(
        session: AXWindowSession,
        logger: JSONLLogger,
        blockRun: ExperimentBlockRun,
        phase: String,
        stepIndex: Int? = nil,
        progress: Double? = nil,
        expectedGeometry: ExperimentBounds? = nil,
        stabilityStatus: String? = nil,
        stabilitySampleIndex: Int? = nil,
        samples: inout [ExperimentBounds],
        samplingDurationsNanoseconds: inout [UInt64]
    ) -> ExperimentBounds? {
        let samplingStarted = DispatchTime.now().uptimeNanoseconds
        let geometry = readCGWindowBounds(windowID: session.identity.windowID)
        let samplingEnded = DispatchTime.now().uptimeNanoseconds
        let samplingDurationNanoseconds = samplingEnded >= samplingStarted
            ? samplingEnded - samplingStarted
            : 0
        samplingDurationsNanoseconds.append(samplingDurationNanoseconds)
        var fields: [String: Any] = [
            "window_id": session.identity.windowID,
            "target_pid": session.identity.pid,
            "block": blockRun.block.rawValue,
            "block_index": blockRun.blockIndex,
            "warmup": blockRun.warmup,
            "repeat_index": blockRun.repeatIndex,
            "phase": phase,
            "source": "CGWindowListCopyWindowInfo",
            "evidence_kind": "window_server_geometry_not_pixels",
            "available": geometry != nil,
            "sampling_duration_ns": samplingDurationNanoseconds,
            "sampling_interval_limit_ms": AnimationExperimentConstants.sampleIntervalMilliseconds,
            "sampling_limit": "best_effort_window_server_geometry; no pixel capture"
        ]
        if let stepIndex { fields["step_index"] = stepIndex }
        if let progress { fields["curve_progress"] = progress }
        if let stabilityStatus { fields["stability_status"] = stabilityStatus }
        if let stabilitySampleIndex { fields["stability_sample_index"] = stabilitySampleIndex }
        if let expectedGeometry {
            fields["expected_bounds"] = boundsObject(expectedGeometry)
        }
        if let geometry {
            fields["bounds"] = boundsObject(geometry)
            samples.append(geometry)
            if let expectedGeometry {
                let observation = GeometryStability.observe(
                    current: geometry,
                    expected: expectedGeometry,
                    tolerance: AnimationExperimentConstants.positionTolerancePoints
                )
                fields["origin_drift_x_points"] = observation.originDriftXPoints
                fields["origin_drift_y_points"] = observation.originDriftYPoints
                fields["width_drift_points"] = observation.widthDriftPoints
                fields["height_drift_points"] = observation.heightDriftPoints
                fields["geometry_matches_expected"] = observation.matchesExpectedGeometry
                fields["dimension_drift_detected"] = observation.dimensionDriftDetected
            }
        }
        logger.emit("cgwindow_geometry_sample", fields: fields)
        return geometry
    }

    private static func geometrySummary(_ samples: [ExperimentBounds]) -> [String: Any] {
        guard let first = samples.first else {
            return [
                "sample_count": 0,
                "distinct_origins": 0,
                "max_step_points": NSNull(),
                "initial_width": NSNull(),
                "initial_height": NSNull(),
                "final_width": NSNull(),
                "final_height": NSNull(),
                "max_width_drift_points": NSNull(),
                "max_height_drift_points": NSNull(),
                "dimension_drift_detected": false,
                "interpretation": "no_window_server_geometry_available"
            ]
        }

        var distinct: Set<String> = []
        var maxStep = 0.0
        var previous = first
        var maxWidthDrift = 0.0
        var maxHeightDrift = 0.0
        for sample in samples {
            let key = "\(sample.x.rounded(toPlaces: 2)),\(sample.y.rounded(toPlaces: 2))"
            distinct.insert(key)
            let dx = sample.x - previous.x
            let dy = sample.y - previous.y
            maxStep = max(maxStep, sqrt(dx * dx + dy * dy))
            maxWidthDrift = max(maxWidthDrift, abs(sample.width - first.width))
            maxHeightDrift = max(maxHeightDrift, abs(sample.height - first.height))
            previous = sample
        }
        return [
            "sample_count": samples.count,
            "distinct_origins": distinct.count,
            "max_step_points": maxStep,
            "initial_width": first.width,
            "initial_height": first.height,
            "final_width": samples.last?.width ?? first.width,
            "final_height": samples.last?.height ?? first.height,
            "max_width_drift_points": maxWidthDrift,
            "max_height_drift_points": maxHeightDrift,
            "dimension_drift_detected": maxWidthDrift > AnimationExperimentConstants.positionTolerancePoints ||
                maxHeightDrift > AnimationExperimentConstants.positionTolerancePoints,
            "interpretation": "window_server_geometry_only_not_pixel_evidence"
        ]
    }

    private static func samplingSummary(
        _ durationsNanoseconds: [UInt64],
        requestedIntervalMilliseconds: Double
    ) -> [String: Any] {
        let total = durationsNanoseconds.reduce(0, &+)
        return [
            "sample_count": durationsNanoseconds.count,
            "total_sampling_duration_ns": total,
            "max_sampling_duration_ns": durationsNanoseconds.max() ?? 0,
            "requested_interval_ms": requestedIntervalMilliseconds,
            "sampling_limit": "best_effort_window_server_geometry; no pixel capture"
        ]
    }

    private static func targetWindowIdentities() -> [TargetWindowIdentity] {
        let runningTargetPIDs = Set(
            NSWorkspace.shared.runningApplications.compactMap { application -> pid_t? in
                guard application.bundleIdentifier == AnimationExperimentConstants.targetBundleIdentifier else {
                    return nil
                }
                return application.processIdentifier
            }
        )
        guard !runningTargetPIDs.isEmpty else { return [] }

        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []

        return windows.compactMap { info in
            let pid = windowOwnerPID(info)
            guard runningTargetPIDs.contains(pid),
                  (info[kCGWindowLayer as String] as? Int ?? 1) == 0,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = boundsFromInfo(info) else {
                return nil
            }
            return TargetWindowIdentity(
                windowID: windowID,
                pid: pid,
                bundleIdentifier: AnimationExperimentConstants.targetBundleIdentifier,
                bounds: bounds
            )
        }
        .sorted { $0.windowID < $1.windowID }
    }

    private static func matchingAXWindow(
        appElement: AXUIElement,
        selectedWindowID: CGWindowID,
        bridge: AXWindowIdentityBridge
    ) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &raw) == .success,
              let raw,
              let windows = raw as? [AXUIElement] else {
            return nil
        }
        for window in windows where bridge.windowID(for: window) == selectedWindowID {
            return window
        }
        return nil
    }

    private static func readAXPosition(_ window: AXUIElement) -> ExperimentPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cgPoint, &point) else {
            return nil
        }
        return ExperimentPoint(x: point.x, y: point.y)
    }

    private static func readEnhancedUserInterface(_ appElement: AXUIElement) -> EUIReadResult {
        var raw: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            appElement,
            "AXEnhancedUserInterface" as CFString,
            &raw
        )
        return EUIReadResult(error: error, value: raw as? Bool)
    }

    private static func readCGWindowBounds(windowID: CGWindowID) -> ExperimentBounds? {
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]] ?? []
        guard let info = list.first else { return nil }
        return boundsFromInfo(info)
    }

    private static func boundsFromInfo(_ info: [String: Any]) -> ExperimentBounds? {
        guard let raw = info[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
        return ExperimentBounds(
            x: Double(raw["X"] ?? 0),
            y: Double(raw["Y"] ?? 0),
            width: Double(raw["Width"] ?? 0),
            height: Double(raw["Height"] ?? 0)
        )
    }

    private static func windowOwnerPID(_ info: [String: Any]) -> pid_t {
        if let pid = info[kCGWindowOwnerPID as String] as? pid_t { return pid }
        if let pid = info[kCGWindowOwnerPID as String] as? Int { return pid_t(pid) }
        return -1
    }

    private static func destinationX(
        originalPosition: ExperimentPoint,
        geometry: ExperimentBounds,
        distance: Double
    ) -> Double? {
        var displayCount: UInt32 = 0
        var displays = Array<CGDirectDisplayID>(repeating: 0, count: 16)
        let result = CGGetActiveDisplayList(UInt32(displays.count), &displays, &displayCount)
        guard result == .success else { return nil }

        let displayBounds = displays.prefix(Int(displayCount)).map { CGDisplayBounds($0) }
        let containing = displayBounds.first(where: { display in
            display.minX <= geometry.x && geometry.x < display.maxX
        }) ?? displayBounds.first
        guard let containing else { return nil }

        let display = ExperimentBounds(
            x: containing.minX,
            y: containing.minY,
            width: containing.width,
            height: containing.height
        )
        return SafeTravel.horizontalDestination(
            originX: originalPosition.x,
            windowWidth: geometry.width,
            display: display,
            distance: distance,
            margin: AnimationExperimentConstants.screenSafetyMarginPoints
        )
    }

    private static func sleepUntil(_ deadline: UInt64) {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return }
            let remaining = deadline - now
            Thread.sleep(forTimeInterval: min(Double(remaining) / 1_000_000_000.0, 0.002))
        }
    }

    private static func pointObject(_ point: ExperimentPoint) -> [String: Any] {
        ["x": point.x, "y": point.y]
    }

    private static func boundsObject(_ bounds: ExperimentBounds) -> [String: Any] {
        [
            "x": bounds.x,
            "y": bounds.y,
            "width": bounds.width,
            "height": bounds.height
        ]
    }

    private static func parametersObject(_ parameters: ExperimentParameters) -> [String: Any] {
        [
            "duration_ms": parameters.durationMilliseconds,
            "distance_points": parameters.distancePoints,
            "frame_rate": parameters.frameRate,
            "sample_interval_ms": parameters.sampleIntervalMilliseconds,
            "frame_count": parameters.frameCount,
            "post_movement_observation_ms": AnimationExperimentConstants.postMovementObservationMilliseconds,
            "curve": parameters.curve,
            "curve_scope": parameters.curveScope
        ]
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let factor = pow(10.0, Double(places))
        return (self * factor).rounded() / factor
    }
}

@main
struct AnimationExperimentDriverMain {
    static func main() {
        switch DriverCLI.parse(CommandLine.arguments.dropFirst()) {
        case .success(let command):
            exit(AnimationExperimentDriver.run(command: command))
        case .failure(let message):
            fputs("AnimationExperiment: \(message)\n\n\(DriverCLI.help())\n", stderr)
            exit(DriverExitCode.usage)
        }
    }
}
