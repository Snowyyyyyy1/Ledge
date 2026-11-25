#!/bin/zsh
# 一次性:生成 Sparkle 的 EdDSA 签名密钥,并打印要填进 GitHub Secrets 的两个值。
#
# 这对密钥是**更新通路唯一的信任来源**。包是 ad-hoc 签名的,没有 Developer ID,
# Sparkle 判断"这个更新是不是我发的"就只看 appcast 里的 EdDSA 签名:
#   - 公钥编进 app 的 Info.plist(CI 从 SPARKLE_PUBLIC_ED_KEY 注入)
#   - 私钥只在 CI 里给 generate_appcast 签 appcast 用(SPARKLE_PRIVATE_ED_KEY)
#
# 私钥丢了 = 已经装出去的版本再也收不到更新(它们只认那把公钥),换钥匙得让所有人手动重装。
# generate_keys 把私钥存在**本机钥匙串**里,这里导出一份是为了填进 CI —— 别提交进仓库。
set -euo pipefail
cd "$(dirname "$0")/.."

# `find | head` 在 pipefail 下会被 SIGPIPE 打成非零退出,必须兜住
BIN="$(find build-release/SourcePackages/artifacts build/sparkle-dd/SourcePackages/artifacts \
        -name generate_keys -type f 2>/dev/null | head -1 || true)"
if [ -z "$BIN" ]; then
  echo "✗ 找不到 generate_keys。先构建一次让 SPM 解析出 Sparkle:"
  echo "    xcodegen generate && xcodebuild -project Ledge.xcodeproj -scheme Ledge \\"
  echo "      -configuration Release -derivedDataPath build/sparkle-dd build"
  exit 1
fi

# **专属钥匙串条目。** 不加 --account 会落到默认条目上,而那把钥匙已经在给 MenuStatus
# 签更新了 —— Sparkle 官方说一把够用,但共用意味着同一把私钥要进两个仓库的 secrets,
# 任一处泄露两个 App 的更新通路一起失守。这里换一把,把信任域分开。
ACCOUNT="ledge"

echo "▸ 用 $BIN(钥匙串条目 $ACCOUNT)"
echo "  已有密钥时会沿用,不会覆盖(覆盖等于让已装出去的版本全部失联)。"
echo

# -p 只查已有公钥;没有就走默认模式创建一把
PUBLIC="$("$BIN" --account "$ACCOUNT" -p 2>/dev/null || true)"
if [ -z "$PUBLIC" ]; then
  "$BIN" --account "$ACCOUNT"
  PUBLIC="$("$BIN" --account "$ACCOUNT" -p)"
fi

# 私钥**不往终端打**。它一旦进了滚动缓冲区就进了会话记录、进了 shell history 的邻居,
# 而这把钥匙丢了等于已装出去的版本全部失联。落成 600 的文件,用完自己删。
PRIVATE_FILE="${TMPDIR:-/tmp}/sparkle-private-ed-key.txt"
umask 077
"$BIN" --account "$ACCOUNT" -x "$PRIVATE_FILE" >/dev/null
chmod 600 "$PRIVATE_FILE"

cat <<EOF

公钥(可以公开,本来就编进 app 里):
  $PUBLIC

私钥已写到(权限 600,**不要提交、不要贴进聊天**):
  $PRIVATE_FILE

直接灌进代码仓的 Actions secrets:

  gh secret set SPARKLE_PUBLIC_ED_KEY  --repo Snowyyyyyy1/Ledge --body '$PUBLIC'
  gh secret set SPARKLE_PRIVATE_ED_KEY --repo Snowyyyyyy1/Ledge < '$PRIVATE_FILE'
  rm -f '$PRIVATE_FILE'

两个必须成对。只配公钥的话 generate_appcast 只打一行 warning 就产出**没有签名**的
appcast,而 Sparkle 客户端会拒收——workflow 里因此加了成对校验。

另需一次性配置(appcast 托管在镜像仓的 Pages):
  1. Snowyyyyyy1/Ledge-releases 建一个 gh-pages 分支
  2. 该仓库 Settings → Pages,源指向 gh-pages
  3. 确认 https://snowyyyyyy1.github.io/Ledge-releases/appcast.xml 能匿名访问
EOF
