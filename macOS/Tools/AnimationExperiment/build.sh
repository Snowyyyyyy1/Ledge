#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
BUILD_DIR="$ROOT/.build"
TARGET_APP="$BUILD_DIR/AnimationExperimentTarget.app"
BIN_DIR="$BUILD_DIR/bin"
TARGET_BIN="$TARGET_APP/Contents/MacOS/AnimationExperimentTarget"
DRIVER_BIN="$BIN_DIR/AnimationExperimentDriver"
TEST_BIN="$BIN_DIR/AnimationExperimentTests"

mkdir -p "$BUILD_DIR" "$TARGET_APP/Contents/MacOS" "$TARGET_APP/Contents/Resources" "$BIN_DIR"
cp "$ROOT/TargetInfo.plist" "$TARGET_APP/Contents/Info.plist"

SWIFTC_FLAGS=(
  -swift-version 6
  -parse-as-library
  -O
)

printf '%s\n' '▸ compiling synthetic AppKit target'
swiftc "${SWIFTC_FLAGS[@]}" \
  -o "$TARGET_BIN" \
  "$ROOT/AnimationExperimentModel.swift" \
  "$ROOT/AnimationExperimentTarget.swift" \
  -framework AppKit \
  -framework Foundation

printf '%s\n' '▸ compiling cross-process AX driver'
swiftc "${SWIFTC_FLAGS[@]}" \
  -o "$DRIVER_BIN" \
  "$ROOT/AnimationExperimentModel.swift" \
  "$ROOT/AnimationExperimentDriver.swift" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework Foundation

printf '%s\n' '▸ compiling pure-data test binary'
swiftc \
  -swift-version 6 \
  -parse-as-library \
  -o "$TEST_BIN" \
  "$ROOT/AnimationExperimentModel.swift" \
  "$ROOT/AnimationExperimentTests.swift" \
  -framework Foundation

printf '%s\n' '▸ ad-hoc signing the isolated target bundle and driver binary'
codesign --force --sign - "$TARGET_APP" >/dev/null
codesign --force --sign - "$DRIVER_BIN" >/dev/null

printf '\nBuilt (not launched):\n  %s\n  %s\n  %s\n' "$TARGET_APP" "$DRIVER_BIN" "$TEST_BIN"
