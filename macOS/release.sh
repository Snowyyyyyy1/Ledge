#!/bin/zsh
# 打包 → 签名 → 公证 → 装订。成功后原子替换 build/release/Ledge.zip 与 Ledge.app。
# 失败时保留已有 release 目录和产物。
#
# 前置(缺一不可,见 PLAN §0):
#   1. 付费 Apple Developer Program 会员;
#   2. **Developer ID Application** 证书装进钥匙串
#      (「Apple Development」证书不行——那只能本机跑,不能对外分发);
#   3. 公证凭据存进钥匙串一次:
#        xcrun notarytool store-credentials ledge-notary \
#          --apple-id <你的 Apple ID> --team-id <TEAMID> --password <App 专用密码>
#
# 用法: ./release.sh [钥匙串凭据名,默认 ledge-notary]
set -euo pipefail
cd "$(dirname "$0")"

PROFILE="${1:-ledge-notary}"
BUILD_ROOT="build"
OUT="$BUILD_ROOT/release"
STAMP="$(date +%Y%m%d-%H%M%S)-$$"
STAGE="$BUILD_ROOT/.release-stage-$STAMP"
DERIVED_DATA="$BUILD_ROOT/.release-dd-$STAMP"
APP="$STAGE/Ledge.app"
ZIP="$STAGE/Ledge.zip"
OLD_OUT="$BUILD_ROOT/.release-previous-$STAMP"
OLD_MOVED=false

restore_previous() {
  if [[ "$OLD_MOVED" == true && ! -e "$OUT" && -e "$OLD_OUT" ]]; then
    if mv "$OLD_OUT" "$OUT"; then
      echo "⚠ 已恢复旧 release 目录: $OUT" >&2
    else
      echo "✗ 新 release 安装失败,且旧 release 无法恢复: $OUT" >&2
    fi
  fi
}
cleanup() {
  local status=$?
  if [[ "$status" -ne 0 ]]; then
    restore_previous
  fi
  [ -z "$STAGE" ] || rm -rf "$STAGE" || true
  rm -rf "$DERIVED_DATA" || true
  # 只有新 release 已成功替换后才清理旧备份;清理失败不应破坏已安装的新产物。
  if [[ -e "$OLD_OUT" && -e "$OUT" && "$OLD_MOVED" == true ]]; then
    rm -rf "$OLD_OUT" || echo "⚠ 旧 release 备份未能清理: $OLD_OUT" >&2
  fi
  return "$status"
}
trap cleanup EXIT

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n 's/.*"\(Developer ID Application[^"]*\)".*/\1/p' | head -1 || true)"
if [ -z "$IDENTITY" ]; then
  echo "✗ 钥匙串里没有 Developer ID Application 证书。"
  echo "  只有 Apple Development 是不够的:它签出来的包别人打不开,也不能公证。"
  echo "  去 developer.apple.com → Certificates 申请(需付费会员)。"
  exit 1
fi
echo "▸ 签名身份: $IDENTITY"

# project.yml 是版本唯一来源;最终 bundle 还会在下面按同一路径复核。
CFBundleShortVersionString=$(sed -n 's/^[[:space:]]*CFBundleShortVersionString: *"\(.*\)"/\1/p' project.yml)
if [ -z "$CFBundleShortVersionString" ] || [ "$(grep -c '^[[:space:]]*CFBundleShortVersionString:' project.yml)" -ne 1 ]; then
  echo "✗ project.yml 必须提供唯一 CFBundleShortVersionString。" >&2
  exit 1
fi

mkdir -p "$BUILD_ROOT" "$STAGE"
xcodegen generate --quiet
# 加固运行时由 project.yml 打开(公证的硬性要求);已实测不影响私有符号解析与 AX 写
xcodebuild -project Ledge.xcodeproj -scheme Ledge -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGN_IDENTITY="$IDENTITY" CODE_SIGN_STYLE=Manual \
  -quiet build
cp -R "$DERIVED_DATA/Build/Products/Release/Ledge.app" "$APP"

# 在签名、公证之前先验证版本闸,避免把无效产物送进不可逆的出货链。
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
if [ "$BUNDLE_VERSION" != "$CFBundleShortVersionString" ]; then
  echo "✗ 最终 bundle 版本 $BUNDLE_VERSION 与 project.yml CFBundleShortVersionString $CFBundleShortVersionString 不一致。" >&2
  exit 1
fi

# 重签一次,确保用的是 Developer ID 而不是构建期可能挑中的其他身份
codesign --force --options runtime --timestamp \
  --entitlements Ledge.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# 先在临时目录完成整个签名/公证/装订流程;旧 release 在此期间不动。
ditto -c -k --keepParent "$APP" "$ZIP"
echo "▸ 提交公证(几分钟)…"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
# 装订到 .app 再重新打包:装订的是 app,不是 zip
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

# 最终 bundle 闸:版本必须从 project.yml 经过 Xcode 构建变量进入产物。
BUNDLE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
if [ "$BUNDLE_VERSION" != "$CFBundleShortVersionString" ]; then
  echo "✗ 最终 bundle 版本 $BUNDLE_VERSION 与 project.yml CFBundleShortVersionString $CFBundleShortVersionString 不一致。" >&2
  exit 1
fi
plutil -lint "$APP/Contents/Info.plist"

echo "▸ 最终校验(模拟别人下载后首次打开)"
spctl --assess --type execute --verbose=4 "$APP"
xcrun stapler validate "$APP"

# 只在所有校验成功后切换目录。旧目录先改名，失败时 EXIT trap 会恢复它。
if [ -e "$OUT" ]; then
  mv "$OUT" "$OLD_OUT"
  OLD_MOVED=true
fi
if ! mv "$STAGE" "$OUT"; then
  restore_previous
  exit 1
fi
# 新目录已经就位;旧备份由 EXIT trap 尝试清理,失败只留诊断痕迹。
# 成功提交后不再由 trap 清掉新的 release 目录。
STAGE=""
echo "✓ $OUT/Ledge.zip"
