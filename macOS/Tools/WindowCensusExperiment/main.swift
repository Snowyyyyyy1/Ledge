import Foundation
import CoreGraphics

// Read-only metadata experiment. No AX writes, activation, or window contents.
func list(_ options: CGWindowListOption, _ id: CGWindowID = kCGNullWindowID) -> [[String: Any]]? {
    CGWindowListCopyWindowInfo(options, id) as? [[String: Any]]
}
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000 }
func percentile(_ values: [Double], _ fraction: Double) -> Double {
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded(.up)))]
}
let windows = (list(.optionAll) ?? []).filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
let ids = Array(Set(windows.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })).sorted()
var results: [[String: Any]] = []
for count in Array(Set([1, 8, 20].map { min($0, ids.count) })).sorted() where count > 0 {
    let targets = Array(ids.prefix(count))
    var individual: [Double] = []
    var shared: [Double] = []
    var individualCalls = 0
    for trial in 0..<24 {
        let runIndividual = {
            let start = now()
            var calls = 0
            for id in targets {
                let value = list(.optionIncludingWindow, id)
                calls += 1
                if value?.first?[kCGWindowBounds as String] == nil {
                    _ = list(.optionAll)
                    calls += 1
                }
            }
            if trial >= 4 { individual.append(now() - start); individualCalls += calls }
        }
        let runShared = {
            let start = now()
            let visible = list(.optionOnScreenOnly) ?? []
            let all = list(.optionAll) ?? []
            var bounds: [CGWindowID: Any] = [:]
            var identities = Set<CGWindowID>()
            for window in visible {
                if let id = window[kCGWindowNumber as String] as? CGWindowID,
                   let frame = window[kCGWindowBounds as String] { bounds[id] = frame }
            }
            for window in all {
                if let id = window[kCGWindowNumber as String] as? CGWindowID { identities.insert(id) }
            }
            for id in targets { _ = bounds[id]; _ = identities.contains(id) }
            if trial >= 4 { shared.append(now() - start) }
        }
        if trial.isMultiple(of: 2) { runIndividual(); runShared() }
        else { runShared(); runIndividual() }
    }
    results.append([
        "target_count": count, "samples_per_variant": individual.count,
        "individual_median_ms": percentile(individual, 0.5),
        "individual_p95_ms": percentile(individual, 0.95),
        "individual_average_cg_calls": Double(individualCalls) / Double(individual.count),
        "shared_median_ms": percentile(shared, 0.5),
        "shared_p95_ms": percentile(shared, 0.95), "shared_cg_calls": 2
    ])
}
let output: [String: Any] = [
    "schema_version": 1, "date": ISO8601DateFormatter().string(from: Date()),
    "available_layer_zero_windows": ids.count,
    "scope": "Read-only WindowServer enumeration microbenchmark on current desktop; not managed Ledge windows, not a semantic-equivalence test, not CPU/energy or GUI acceptance; warmed alternating order, 4 warmups plus 20 measurements.",
    "results": results
]
let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: data, as: UTF8.self))
