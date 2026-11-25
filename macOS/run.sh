#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
./stop.sh
readonly dev_app="$PWD/build/Build/Products/Debug/Ledge.app"
if [[ ! -d "$dev_app" ]]; then
    print -u2 "开发构建不存在: $dev_app"
    exit 1
fi
open -n "$dev_app"
