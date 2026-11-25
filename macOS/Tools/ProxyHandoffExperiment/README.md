# Proxy handoff experiment

This is a diagnostic companion to the existing `screenCaptureOverlay` backend. It does not
change the release default and it must not be treated as pixel-level acceptance by itself.

## Frozen-vs-live content A/B

The production proxy already advances its visible motion from `DisplayFrameClock`; capture
callbacks only replace `contentLayer.contents` and report capture health. A Debug build can
hold the first valid capture frame so that content replacement is the only changed variable:

```zsh
LEDGE_PROXY_CONTENT_MODE=live   LEDGE_PROXY_TRACE=1 <debug-Ledge-launch-command>
LEDGE_PROXY_CONTENT_MODE=frozen LEDGE_PROXY_TRACE=1 <debug-Ledge-launch-command>
```

`frozen` is ignored outside `DEBUG` builds. The frozen arm renders the first IOSurface into an
independent `CGImage`; it does not retain a capture-pool surface that may be reused.

With `LEDGE_PROXY_TRACE=1`, sparse `[ProxyTrace]` stage markers are written to the normal Debug
log. They are submission/ordering timestamps, **not compositor-presented timestamps** and not a
smoothness metric.

## Geometric exposure check

`coverage.py` analyzes recorded rectangular bounds without modifying the input file:

```zsh
python3 -B coverage.py samples.jsonl
python3 -B test_coverage.py
```

Input lines contain `screen`, `cover`, and `real` rectangles, with optional `phase` and `time`.
The result reports optimistic rectangular-cover exposure only. It does not prove pixel coverage,
account for shadows/transparency/z-order, or support monitor arrays.
