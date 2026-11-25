#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"

printf '%s\n' '▸ Swift syntax check (no launch, no TCC interaction)'
for source in "$ROOT"/*.swift; do
  swiftc -swift-version 6 -parse "$source"
done

printf '%s\n' '▸ build'
"$ROOT/build.sh"

printf '%s\n' '▸ pure-data unit tests'
"$ROOT/.build/bin/AnimationExperimentTests"

printf '%s\n' 'Validation passed (the target app and driver were not launched).'
