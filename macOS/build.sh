#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
xcodegen generate --quiet
xcodebuild -project Ledge.xcodeproj -scheme Ledge -configuration Debug -derivedDataPath build -quiet build
echo "Built: build/Build/Products/Debug/Ledge.app"
