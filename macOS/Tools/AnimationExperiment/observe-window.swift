import Foundation
import AppKit
import CoreGraphics
import Darwin

private let maximumSeconds = 120.0
private let samplingTargetHz = 120
private let topologyIntervalNS: UInt64 = 500_000_000
private let samplingIntervalNS: UInt64 = 1_000_000_000 / UInt64(samplingTargetHz)

private let usage = """
Usage:
  observe-window --window-id ID --seconds N --output PATH

Options:
  --window-id ID   CGWindowID to observe (unsigned 32-bit integer)
  --seconds N      Positive finite duration, at most 120 seconds
  --output PATH    New JSONL output path; an existing file is rejected
"""

private struct Options {
    let windowID: CGWindowID
    let seconds: Double
    let outputPath: String
}

private struct Bounds: Encodable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

private struct ScreenRecord: Encodable, Equatable {
    let index: Int
    let displayID: UInt32?
    let frame: Bounds
    let visibleFrame: Bounds
    let backingScaleFactor: Double
    let refreshHz: Double?

    enum CodingKeys: String, CodingKey {
        case index
        case displayID = "display_id"
        case frame
        case visibleFrame = "visible_frame"
        case backingScaleFactor = "backing_scale_factor"
        case refreshHz = "refresh_hz"
    }
}

private struct JSONLine: Encodable {
    let schemaVersion: Int
    let event: String
    let emittedAtUTC: String
    let monotonicNS: UInt64
    let windowID: CGWindowID?
    let seconds: Double?
    let sampleIndex: Int?
    let sampleMonotonicNS: UInt64?
    let sampleUnixNS: Int64?
    let queryElapsedNS: UInt64?
    let queryError: Bool?
    let queryErrorMessage: String?
    let windowExists: Bool?
    let bounds: Bounds?
    let skippedDeadlines: UInt64?
    let topologySampleIndex: Int?
    let topologySampleMonotonicNS: UInt64?
    let topologyQueryElapsedNS: UInt64?
    let topologyChanged: Bool?
    let screenTopology: [ScreenRecord]?
    let samplingTargetHz: Int?
    let geometryNote: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case event
        case emittedAtUTC = "emitted_at_utc"
        case monotonicNS = "monotonic_ns"
        case windowID = "window_id"
        case seconds
        case sampleIndex = "sample_index"
        case sampleMonotonicNS = "sample_monotonic_ns"
        case sampleUnixNS = "sample_unix_ns"
        case queryElapsedNS = "query_elapsed_ns"
        case queryError = "query_error"
        case queryErrorMessage = "query_error_message"
        case windowExists = "window_exists"
        case bounds
        case skippedDeadlines = "skipped_deadlines"
        case topologySampleIndex = "topology_sample_index"
        case topologySampleMonotonicNS = "topology_sample_monotonic_ns"
        case topologyQueryElapsedNS = "topology_query_elapsed_ns"
        case topologyChanged = "topology_changed"
        case screenTopology = "screen_topology"
        case samplingTargetHz = "sampling_target_hz"
        case geometryNote = "geometry_note"
        case error
    }
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("Error: \(message)\n\n\(usage)\n").utf8))
    exit(2)
}

private func parseOptions(_ arguments: [String]) -> Options {
    var windowIDText: String?
    var secondsText: String?
    var outputPath: String?
    var index = 0

    while index < arguments.count {
        let flag = arguments[index]
        guard flag == "--window-id" || flag == "--seconds" || flag == "--output" else {
            fail("unknown argument '\(flag)'")
        }
        guard index + 1 < arguments.count else {
            fail("missing value for \(flag)")
        }
        let value = arguments[index + 1]
        guard !value.isEmpty, !value.hasPrefix("--") else {
            fail("missing value for \(flag)")
        }

        switch flag {
        case "--window-id":
            guard windowIDText == nil else { fail("duplicate --window-id") }
            windowIDText = value
        case "--seconds":
            guard secondsText == nil else { fail("duplicate --seconds") }
            secondsText = value
        case "--output":
            guard outputPath == nil else { fail("duplicate --output") }
            outputPath = value
        default:
            fail("unknown argument '\(flag)'")
        }
        index += 2
    }

    guard let windowIDText, let rawWindowID = UInt64(windowIDText), rawWindowID <= UInt64(UInt32.max) else {
        fail("--window-id must be an unsigned 32-bit integer")
    }
    guard let secondsText, let seconds = Double(secondsText), seconds.isFinite, seconds > 0, seconds <= maximumSeconds else {
        fail("--seconds must be positive, finite, and at most \(Int(maximumSeconds))")
    }
    guard let outputPath, outputPath != "-" else {
        fail("--output must be a new filesystem path, not stdout")
    }

    return Options(windowID: CGWindowID(rawWindowID), seconds: seconds, outputPath: outputPath)
}

private func nowMonotonicNS() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

private func utcString(_ date: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

private func unixNanoseconds(_ date: Date = Date()) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1_000_000_000).rounded())
}

private func bounds(from value: Any?) -> Bounds? {
    guard let object = value as? NSDictionary else { return nil }
    var rect = CGRect.zero
    guard CGRectMakeWithDictionaryRepresentation(object as CFDictionary, &rect) else { return nil }
    return Bounds(
        x: Double(rect.origin.x),
        y: Double(rect.origin.y),
        width: Double(rect.size.width),
        height: Double(rect.size.height)
    )
}

private func screenTopology() -> [ScreenRecord] {
    NSScreen.screens.enumerated().map { index, screen in
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { $0.uint32Value }
        let refreshHz: Double? = displayID.flatMap { id in
            guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            return mode.refreshRate
        }
        return ScreenRecord(
            index: index,
            displayID: displayID,
            frame: Bounds(
                x: Double(screen.frame.origin.x),
                y: Double(screen.frame.origin.y),
                width: Double(screen.frame.size.width),
                height: Double(screen.frame.size.height)
            ),
            visibleFrame: Bounds(
                x: Double(screen.visibleFrame.origin.x),
                y: Double(screen.visibleFrame.origin.y),
                width: Double(screen.visibleFrame.size.width),
                height: Double(screen.visibleFrame.size.height)
            ),
            backingScaleFactor: screen.backingScaleFactor,
            refreshHz: refreshHz
        )
    }
}

private func makeLine(
    event: String,
    monotonicNS: UInt64 = nowMonotonicNS(),
    windowID: CGWindowID? = nil,
    seconds: Double? = nil,
    sampleIndex: Int? = nil,
    sampleMonotonicNS: UInt64? = nil,
    sampleUnixNS: Int64? = nil,
    queryElapsedNS: UInt64? = nil,
    queryError: Bool? = nil,
    queryErrorMessage: String? = nil,
    windowExists: Bool? = nil,
    bounds: Bounds? = nil,
    skippedDeadlines: UInt64? = nil,
    topologySampleIndex: Int? = nil,
    topologySampleMonotonicNS: UInt64? = nil,
    topologyQueryElapsedNS: UInt64? = nil,
    topologyChanged: Bool? = nil,
    screenTopology: [ScreenRecord]? = nil,
    samplingTargetHz: Int? = nil,
    geometryNote: String? = nil,
    error: String? = nil
) -> JSONLine {
    JSONLine(
        schemaVersion: 1,
        event: event,
        emittedAtUTC: utcString(),
        monotonicNS: monotonicNS,
        windowID: windowID,
        seconds: seconds,
        sampleIndex: sampleIndex,
        sampleMonotonicNS: sampleMonotonicNS,
        sampleUnixNS: sampleUnixNS,
        queryElapsedNS: queryElapsedNS,
        queryError: queryError,
        queryErrorMessage: queryErrorMessage,
        windowExists: windowExists,
        bounds: bounds,
        skippedDeadlines: skippedDeadlines,
        topologySampleIndex: topologySampleIndex,
        topologySampleMonotonicNS: topologySampleMonotonicNS,
        topologyQueryElapsedNS: topologyQueryElapsedNS,
        topologyChanged: topologyChanged,
        screenTopology: screenTopology,
        samplingTargetHz: samplingTargetHz,
        geometryNote: geometryNote,
        error: error
    )
}

private func writeLine(_ line: JSONLine, using encoder: JSONEncoder, to handle: FileHandle) throws {
    var data = try encoder.encode(line)
    data.append(0x0A)
    try handle.write(contentsOf: data)
}

private func createExclusiveOutput(at path: String) throws -> FileHandle {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else {
        if errno == EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "output file already exists"])
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "cannot create output file"])
    }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
}

private let options = parseOptions(Array(CommandLine.arguments.dropFirst()))
private let encoder = JSONEncoder()
private let output: FileHandle

encoder.outputFormatting = [.sortedKeys]
do {
    output = try createExclusiveOutput(at: options.outputPath)
} catch {
    fail("cannot create output path '\(options.outputPath)': \(error.localizedDescription)")
}

let geometryNote = "WindowServer geometry in screen points; not pixel or presentation evidence."
let runStart = nowMonotonicNS()
let durationNS = UInt64((options.seconds * 1_000_000_000).rounded(.up))
let runEnd = runStart + durationNS
var nextSampleDeadline = runStart
var nextTopologyDeadline = runStart
var sampleIndex = 0
var topologySampleIndex = 0
private var previousTopology: [ScreenRecord]? = nil

do {
    try writeLine(
        makeLine(
            event: "observation_start",
            windowID: options.windowID,
            seconds: options.seconds,
            samplingTargetHz: samplingTargetHz,
            geometryNote: geometryNote
        ),
        using: encoder,
        to: output
    )

    while nowMonotonicNS() < runEnd {
        let now = nowMonotonicNS()
        let nextDeadline = min(nextSampleDeadline, nextTopologyDeadline)
        if nextDeadline > now {
            Thread.sleep(forTimeInterval: Double(nextDeadline - now) / 1_000_000_000)
        }

        let current = nowMonotonicNS()
        if current >= nextTopologyDeadline {
            let topologySampleMonotonic = current
            let topologyQueryStart = nowMonotonicNS()
            let topology = screenTopology()
            let topologyQueryElapsed = nowMonotonicNS() - topologyQueryStart
            let changed = previousTopology.map { $0 != topology } ?? true
            try writeLine(
                makeLine(
                    event: "screen_topology_sample",
                    monotonicNS: topologySampleMonotonic,
                    topologySampleIndex: topologySampleIndex,
                    topologySampleMonotonicNS: topologySampleMonotonic,
                    topologyQueryElapsedNS: topologyQueryElapsed,
                    topologyChanged: changed,
                    screenTopology: topology,
                    samplingTargetHz: samplingTargetHz,
                    geometryNote: geometryNote
                ),
                using: encoder,
                to: output
            )
            previousTopology = topology
            topologySampleIndex += 1
            let skippedTopologyDeadlines = ((current - nextTopologyDeadline) / topologyIntervalNS) + 1
            nextTopologyDeadline += skippedTopologyDeadlines * topologyIntervalNS
        }

        let sampleNow = nowMonotonicNS()
        guard sampleNow < runEnd else { break }
        guard sampleNow >= nextSampleDeadline else { continue }

        let skippedDeadlines = ((sampleNow - nextSampleDeadline) / samplingIntervalNS)
        let sampleMonotonic = sampleNow
        let sampleDate = Date()
        let queryStart = nowMonotonicNS()
        let infos = CGWindowListCopyWindowInfo(.optionIncludingWindow, options.windowID) as? [[String: Any]]
        let queryElapsed = nowMonotonicNS() - queryStart

        let queryError = infos == nil
        let matchingInfo = infos?.first { rawInfo in
            guard let number = rawInfo[kCGWindowNumber as String] as? NSNumber else { return false }
            return CGWindowID(number.uint32Value) == options.windowID
        }
        let exists = queryError ? nil : (matchingInfo != nil)
        let frame = queryError ? nil : bounds(from: matchingInfo?[kCGWindowBounds as String])

        try writeLine(
            makeLine(
                event: "window_sample",
                windowID: options.windowID,
                sampleIndex: sampleIndex,
                sampleMonotonicNS: sampleMonotonic,
                sampleUnixNS: unixNanoseconds(sampleDate),
                queryElapsedNS: queryElapsed,
                queryError: queryError,
                queryErrorMessage: queryError ? "CGWindowListCopyWindowInfo returned nil" : nil,
                windowExists: exists,
                bounds: frame,
                skippedDeadlines: skippedDeadlines,
                samplingTargetHz: samplingTargetHz,
                geometryNote: geometryNote
            ),
            using: encoder,
            to: output
        )
        sampleIndex += 1
        nextSampleDeadline += (skippedDeadlines + 1) * samplingIntervalNS
    }

    try writeLine(
        makeLine(
            event: "observation_end",
            windowID: options.windowID,
            seconds: options.seconds,
            samplingTargetHz: samplingTargetHz,
            geometryNote: geometryNote
        ),
        using: encoder,
        to: output
    )
    try output.close()
} catch {
    try? output.close()
    fail("failed to write JSONL: \(error)")
}
