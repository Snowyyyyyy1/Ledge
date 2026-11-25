#!/usr/bin/env bash
# 渲染真实设置界面或吸附预览,不需要任何系统权限。
# 用法:./Tools/preview.sh [zh-Hans|en] [apps|edge|system|snap|pin] [dark]
set -euo pipefail
cd "$(dirname "$0")/.."
LANG_ARG="${1:-zh-Hans}"
TAB_ARG="${2:-apps}"
THEME_ARG="${3:-}"
xcodegen generate >/dev/null
xcodebuild -project Ledge.xcodeproj -scheme LedgePreview -configuration Debug \
  -derivedDataPath build CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" build 2>&1 | grep -E "error:|BUILD" | head -5
APP=build/Build/Products/Debug/LedgePreview.app
# 必须在 open 之前:bundle 的本地化在进程启动时解析,进程内再改不生效(理由见 Tools/main.swift)
defaults write com.snowyy.ledge.preview AppleLanguages -array "$LANG_ARG"
open -n "$APP" --args "$LANG_ARG" "$TAB_ARG" $THEME_ARG
echo "已启动($LANG_ARG / $TAB_ARG)"
