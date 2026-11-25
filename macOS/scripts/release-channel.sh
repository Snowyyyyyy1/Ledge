#!/bin/bash
# 判定一个 tag 是不是预发布,并拒绝"看起来像版本号"的东西。
#
# 三件事必须同时成立才允许出包,而它们都来自解析同一个字符串,所以放在一起而不是拆成
# 几个各自漂移的 workflow 步骤:
#
#   1. tag 是合法 SemVer。`v1.0` 或 `v1.0.0.1` 会被静默打包,版本号却写进 Info.plist。
#   2. 预发布标签是我们真的会发的那几个。`v1.0.1-beata.1` 是合法 SemVer,
#      会被当成正式版发出去——这是唯一一种别人的更新器看过就撤不回的错误。
#   3. 与 project.yml 的 CFBundleShortVersionString 一致。打 v0.2.0 而 project.yml
#      还写着 0.1.0,发出去的包装上仍会提示"有新版本",因为更新检查比的是内部版本号。
#
# stdout 只输出 GITHUB_OUTPUT 需要的键值对,人看的信息一律走 stderr,两者不混。
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_DIR"

TAG="${1:?usage: release-channel.sh <tag>}"
# 必须带 v 前缀:workflow 的触发过滤是 'v*',裸 tag 只有手工调用可达,而它会让
# appcast 的下载 URL(无条件加 v)指向不存在的 release——在入口就拒绝
if [[ "$TAG" != v* ]]; then
    echo "Tag $TAG 缺少 v 前缀。应为 v1.2.3。" >&2
    exit 1
fi
VERSION="${TAG#v}"

# 锚定核心版本,并按 SemVer 规范检查预发布标识符。
if [[ ! "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-([0-9A-Za-z.-]+))?$ ]]; then
    echo "Tag $TAG 不是合法 SemVer。应为 v1.2.3,预发布用 v1.2.3-beta.1。" >&2
    exit 1
fi

PRERELEASE_LABEL="${BASH_REMATCH[5]:-}"
CORE="${VERSION%%-*}"

if [ -n "$PRERELEASE_LABEL" ]; then
    # SemVer 的 prerelease 是非空、点分隔的标识符;数字标识符不得有前导零。
    if [[ "$PRERELEASE_LABEL" == .* || "$PRERELEASE_LABEL" == *. || "$PRERELEASE_LABEL" == *..* ]]; then
        echo "Tag $TAG 的预发布段不是合法 SemVer。" >&2
        exit 1
    fi
    IFS='.' read -r -a PRERELEASE_PARTS <<< "$PRERELEASE_LABEL"
    for part in "${PRERELEASE_PARTS[@]}"; do
        if [[ ! "$part" =~ ^[0-9A-Za-z-]+$ || "$part" =~ ^0[0-9]+$ ]]; then
            echo "Tag $TAG 的预发布段不是合法 SemVer。" >&2
            exit 1
        fi
    done
    LABEL="${PRERELEASE_PARTS[0]}"
    case "$(echo "$LABEL" | tr '[:upper:]' '[:lower:]')" in
        alpha|beta|rc) PRERELEASE=true ;;
        *)
            echo "Tag $TAG 的预发布标签是 '$LABEL',不在发布之列。应为 alpha、beta 或 rc。" >&2
            exit 1
            ;;
    esac
else
    PRERELEASE=false
fi

PROJECT_VERSION="$(sed -n 's/^[[:space:]]*CFBundleShortVersionString: *"\(.*\)"/\1/p' project.yml)"
if [ -z "$PROJECT_VERSION" ]; then
    echo "在 project.yml 里找不到 CFBundleShortVersionString。" >&2
    exit 1
fi
# source of truth 必须只有一个匹配,否则版本策略已经漂移。
if [ "$(grep -c '^[[:space:]]*CFBundleShortVersionString:' project.yml)" -ne 1 ]; then
    echo "project.yml 里 CFBundleShortVersionString 必须恰好出现一次。" >&2
    exit 1
fi
if [ "$CORE" != "$PROJECT_VERSION" ]; then
    echo "Tag $TAG 与 project.yml 的版本 $PROJECT_VERSION 不一致。" >&2
    exit 1
fi

echo "$TAG → 版本 $VERSION,预发布 $PRERELEASE" >&2
echo "prerelease=$PRERELEASE"
# 输出**完整**版本(含预发布段),不是 CORE。资产名、channel 判定、下载 URL 的 tag
# 都从它推导:剥掉预发布段的话,beta 包会以稳定版文件名出包——appcast 不打
# <sparkle:channel>beta(稳定用户被推 beta)、URL 指向不存在的 v$CORE tag,全程静默。
# 与 project.yml 的一致性检查(上面)仍按 CORE 比:Info.plist 里只写核心版本。
echo "version=$VERSION"
