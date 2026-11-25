#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
DRIVER="$ROOT/.build/bin/AnimationExperimentDriver"

if [[ ! -x "$DRIVER" ]]; then
  echo "Driver is not built. Run $ROOT/build.sh first (build only; it does not launch)." >&2
  exit 2
fi

# No arguments means help, never an experiment.
if [[ $# -eq 0 ]]; then
  exec "$DRIVER" --help
fi

exec "$DRIVER" "$@"
