# Isolated macOS Animation Experiment

This directory is an independent, non-production experiment for the animation question in
`macOS/SPEC.md`. It has two separate processes:

- `AnimationExperimentTarget.app`: a synthetic AppKit window with bright border/corner/edge
  markers. It contains no chat, document, or user content.
- `AnimationExperimentDriver`: a command-line process that discovers only the target bundle,
  requires an explicit `CGWindowID`, and writes that window's `AXPosition` across the process
  boundary.

The driver does **not**:

- modify `TCC` or call the Accessibility prompt;
- write `AXEnhancedUserInterface` (it only records a read-only AX value when available);
- select or move a default user window;
- launch, close, or attach to formal Ledge;
- pretend that an in-process `NSWindow` animation is an AX result;
- implement the production proxy path.

The JSONL output marks the production proxy path as `not_implemented`. No substitute metric is
presented as a proxy result. `ProductionAnimationPathAdapter` in
`AnimationExperimentModel.swift` is the future integration hook for a real production-owned
path test.

## Commands

Run all commands from this directory:

```zsh
./build.sh
./run-target.sh
./run-driver.sh list
./run-driver.sh run --window-id <window_id> --output /tmp/ledge-animation-experiment.jsonl
```

`build.sh` compiles and ad-hoc signs the isolated target bundle and driver. It does not launch
anything. `run-driver.sh` with no arguments prints help and never starts a run.

`list` emits JSONL candidates on stdout. Select the `window_id` explicitly. `run` refuses any ID
that is not a currently visible normal-layer window owned by
`com.snowyy.ledge.animation-experiment.target`.

Optional reproducibility controls:

```zsh
./run-driver.sh run --window-id <window_id> \
  --seed 5495873993172801616 --warmup 1 --repeats 3
```

The defaults are a fixed seed, one warmup cycle, three measured cycles, a 400-point horizontal
travel, the `easeInOutCubic` curve, and 250 ms at 60 Hz. This is explicitly an
`exploratory_unified_not_production` curve choice; it does not represent the production
animation curve. The frame loop uses deadlines `duration_ns * step / frame_count`, so its 15
intervals span the full 250 ms. It uses real elapsed time to choose the current progress and
skips overdue historical coordinates instead of issuing a burst of catch-up writes. Direct AX
mode performs exactly one position set to the endpoint; frame-loop AX mode performs one set per
selected current frame, with skipped-frame counts recorded. Both modes restore the original AX
position after every block and again on exit. After either arm reaches its logical endpoint, the
driver passively observes WindowServer geometry for the same 500 ms budget before restoring. This
equal budget prevents an `AXEnhancedUserInterface=true` target-side animation from being cut off
earlier in the frame-loop arm. It is still geometry-only evidence, not a smoothness claim. A block
cannot advance after an accepted restore write until a bounded `cg_geometry_stability` barrier
observes the original CGWindow geometry for consecutive samples; the restore barrier has the same
500 ms bound because the restore write can itself be animated by EUI=true. A mismatch or timeout
aborts the run instead of continuing.

## Output contract

`animation-experiment.schema.json` is the JSON Schema for one JSON object per output line.
Every event contains:

- `schema_version`;
- a strictly non-decreasing `timestamp_monotonic_ns` from `DispatchTime`;
- synthetic target identity and block metadata where relevant;
- buffered write start/end events with the AX set error, `accepted`, and the duration of the AX
  set boundary only;
- frame-loop selected `deadline_offset_ns`, the waited deadline, real `elapsed_ns`, `curve_progress`, and
  `skipped_frame_count`;
- a read-only `eui_read` event plus corresponding `experiment_start` fields. This never writes
  `AXEnhancedUserInterface`; an unavailable value is recorded as unavailable;
- `post_movement_observation_ms: 500` in the parameters. This is an equal passive observation
  budget for both arms, not a claim that the target has visually finished;
- a separate bounded `ax_position_confirmed` event (32 ms logical AX readback window). The
  confirmation means only that AX reported the expected position. It is not named or interpreted
  as landed, stable, or pixel-presented; frame writes do not read back synchronously;
- a bounded `cg_geometry_stability` barrier after each block restore. It records the expected
  origin, consecutive-sample requirement, query cost, timeout, and dimension drift.
  `CGWindowListCopyWindowInfo` remains WindowServer geometry only, never pixels;
- `cgwindow_geometry_sample` events from `CGWindowListCopyWindowInfo`, including per-sample
  query cost and the best-effort sampling limit.

CGWindow samples are explicitly **WindowServer geometry, not pixel/presentation evidence**. They
cannot establish what was rendered on screen or prove visual smoothness. The tool deliberately
emits no screenshot, OCR, chat text, document text, or proxy-quality claim.

JSONL events are buffered in memory and flushed on close rather than synchronously writing every
frame event to disk. This keeps logging and disk I/O outside the measured AX set duration. File
output is synchronized once at close; stdout/pipe output is not synchronized because `fsync`-like
`FileHandle.synchronize()` is invalid on a pipe. The bounded AX confirmation is the only endpoint
position readback; frame writes do not read back synchronously.

A block emits `valid_for_comparison: false` when a safety barrier fails or CGWindow dimensions
drift. The current smoke batch is therefore invalid. A direct trace must not be described as
winning over a frame loop from a batch that contains rejected/aborted restore barriers,
AX-confirmed-only endpoints, or CG geometry dimension drift.

The first fresh smoke also read `AXEnhancedUserInterface=true` on the synthetic AppKit target.
That value is retained as an explicit experimental stratum. It is not changed by this tool, and
the frame-loop arm must not be interpreted as a clean animation-free baseline while the target's
own AppKit interpolation is active. The equal passive observation budget fixes a sequencing
confound; it does not turn WindowServer geometry into pixel or presentation evidence.

The output file must not already exist; this prevents accidental overwrite. Use `-` or omit
`--output` for stdout.

## Permissions and interruption safety

The exact AX-window identity bridge uses `_AXUIElementGetWindow` only to match the explicitly selected
CGWindowID. If that bridge is unavailable, the driver refuses to guess an AX element and emits
`identity_bridge_unavailable` without writing.

The driver checks `AXIsProcessTrusted()` without prompting. If Accessibility is not granted, it
emits `permission_not_granted` and performs no write. Grant permission manually to the process
that is actually trusted on the machine (often the terminal or the signed driver binary) before
running an experiment. The tool never changes TCC.

Before any write, the driver stores the original AX position. It restores after each block, on
normal exit, and on `SIGINT`/`SIGTERM` when the process gets a chance to handle the signal. A
forced kill or WindowServer/target crash is outside that guarantee and must remain an explicit
manual boundary.

## Validation

```zsh
./validate.sh
```

This runs a Swift syntax parse for every Swift file, builds all three binaries, and runs only the
Foundation-only data tests. It does not launch the target, invoke the driver, request TCC, or
change any production source.
