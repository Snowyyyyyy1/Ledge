# Read-only window census microbenchmark

Run from `macOS/`:

```sh
xcrun swiftc Tools/WindowCensusExperiment/main.swift -o /tmp/ledge-window-census-benchmark
/tmp/ledge-window-census-benchmark > /tmp/ledge-window-census-results.json
```

No AX calls, activation, geometry writes or window-content capture. The output contains
only window counts and timing aggregates, not window titles, PIDs or IDs.

Compares the cost of individual `optionIncludingWindow` queries (with `optionAll`
fallback when bounds are missing) against two shared censuses plus indexing. Targets
are the first 1/8/20 sorted layer-zero window IDs on the current desktop, **not a
representative sample of Ledge-managed windows**. Four warmups, then 20 samples per
variant with alternating order. A nil census becomes empty only in this cost
experiment; this is NOT a production presence/deletion policy.

This establishes enumeration cost for this desktop only. It does NOT prove the two
methods have equivalent visibility/geometry semantics, actual Ledge CPU/energy gains,
or GUI correctness. Do not ship the shared path based on timings alone. Use realistic
managed-window and visibility scenarios, test snapshot lifetime/availability, and
validate semantic equivalence before production integration. Twenty samples are
insufficient for robust tail-latency claims; p95 is descriptive only.

Reference output: `docs/experiments/window-census-2026-09-12.json`.
