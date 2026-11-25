#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
APP="$ROOT/.build/AnimationExperimentTarget.app"
BINARY="$APP/Contents/MacOS/AnimationExperimentTarget"

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  exec "$BINARY" --help
fi

if [[ ! -x "$BINARY" ]]; then
  echo "Target is not built. Run $ROOT/build.sh first (build only; it does not launch)." >&2
  exit 2
fi

# This is an explicit target start. It never starts Ledge and never moves an existing window.
open -n "$APP" --args "$@"
printf '%s\n' "Started synthetic target only: $APP"
printf '%s\n' 'Next: run ./run-driver.sh list, then select a window_id explicitly.'
