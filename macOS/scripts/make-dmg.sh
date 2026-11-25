#!/bin/bash
# 把 Ledge.app 打成带拖拽安装布局的 DMG。
#
# 为什么换掉 zip:zip 解压出来是一个孤零零的 .app,用户得自己知道"要拖进应用程序"。
# DMG 挂载后左边是 App、右边是「应用程序」的软链,这句话由布局自己说完。
# 体积也没变差(实测 1.9M vs zip 2.0M,UDZO 压得比 deflate 好一点)。
#
# **用的是 andreyvit/create-dmg(homebrew 那个 bash 脚本),不是 sindresorhus 的同名
# Node 包。** 两者只是重名,参数完全不同。选前者的三个理由:
#   ① 输出文件名由我们指定 —— appcast.py 正是从文件名推导 tag 与发布通道,
#      而 sindresorhus 版固定输出 "Ledge 0.1.3.dmg"(带空格),要额外改名和 URL 编码;
#   ② 支持 --background,将来要在 DMG 上写 Gatekeeper 提示时不必换工具;
#   ③ 不依赖 Node。
#
# 用法: make-dmg.sh <app 路径> <版本号> <输出 dmg 路径>
set -euo pipefail

APP="${1:?usage: make-dmg.sh <app> <version> <out.dmg>}"
VERSION="${2:?缺版本号}"
OUT="${3:?缺输出路径}"

[ -d "$APP" ] || { echo "✗ 找不到 $APP"; exit 1; }

if ! command -v create-dmg >/dev/null 2>&1; then
  # 不退回 hdiutil 朴素镜像:那样产出的 DMG 没有布局也没有卷图标,与本脚本承诺的东西
  # 不是一回事,而 CI 会照常"成功"。宁可当场失败。
  echo "✗ 找不到 create-dmg。CI 应先 brew install create-dmg;"
  echo "  注意要的是 andreyvit 那个 bash 版,不是 npm 上的同名 Node 包。"
  exit 1
fi

ICON="$(dirname "$0")/../Resources/AppIcon.icns"
rm -f "$OUT"

# --no-internet-enable:internet-enable 会让浏览器下载后自动挂载并把 App 拷出来,
#   已被 macOS 废弃多年,留着只会在新系统上打一行警告。
# --hide-extension:显示成「Ledge」而不是「Ledge.app」。
# 图标坐标按 600×400 窗口居中排:App 在左、箭头位置留给 Applications 软链。
create-dmg \
  --volname "Ledge $VERSION" \
  --volicon "$ICON" \
  --window-pos 200 120 \
  --window-size 600 400 \
  --icon-size 110 \
  --icon "Ledge.app" 150 190 \
  --hide-extension "Ledge.app" \
  --app-drop-link 450 190 \
  --no-internet-enable \
  --hdiutil-quiet \
  "$OUT" "$APP"

# 签名必须扛过 DMG 往返 —— 这是整个换包格式里唯一可能出事的地方:
# 打包过程会复制 .app,而复制若丢了扩展属性或符号链接,签名当场失效,
# 而用户要到双击那一刻才发现。构建期断言掉它。
MNT="$(hdiutil attach "$OUT" -nobrowse -readonly | tail -1 | awk -F'\t' '{print $NF}')"
trap 'hdiutil detach "$MNT" -quiet 2>/dev/null || true' EXIT
codesign --verify --deep --strict "$MNT/Ledge.app" || {
  echo "::error::DMG 里的 Ledge.app 签名校验失败,这个包装上去打不开"
  exit 1
}
[ -L "$MNT/Applications" ] || { echo "::error::DMG 里缺少「应用程序」软链"; exit 1; }
echo "✓ $OUT ($(du -h "$OUT" | cut -f1)),签名与拖拽布局均已校验"
