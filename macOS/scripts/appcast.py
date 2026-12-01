#!/usr/bin/env python3
"""把 generate_appcast 的产物改写成可以直接发布的 appcast。

两件事:

  1. **enclosure URL 指到各自那个 tag 的 release 资产。** generate_appcast 只会给所有条目
     加同一个前缀,而每个版本的包挂在自己的 release 下面,前缀对不上任何一个。

  2. **预发布条目打上 `<sparkle:channel>beta`。** 不打的话稳定通道的用户会被推送 beta——
     这是别人的更新器看过就撤不回的那一类错误,所以宁可在这里失败也不能猜。

tag 与通道都从**文件名**推导(`Ledge-0.1.1.dmg` → tag `v0.1.1`,稳定;
`Ledge-0.2.0-beta.1.dmg` → tag `v0.2.0-beta.1`,beta),不另外维护一份映射表:
少一处能对不上的地方。代价是打包时文件名必须带版本号,由 release.yml 保证。

预发布标签的判定规则与 scripts/release-channel.sh 一致,两处都必须只认 alpha/beta/rc。
这里不能复用那个脚本:它一次只判一个 tag,而这里要逐条判 appcast 里的每个历史条目。
"""
import argparse
import re
import sys
from pathlib import Path
from urllib.parse import quote
from xml.etree import ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
# 与 release-channel.sh 同一套锚定 + 拒绝前导零的 SemVer
SEMVER_RE = re.compile(
    r"^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)"
    r"(?:-(?P<prerelease>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)
PRERELEASE_LABELS = {"alpha", "beta", "rc"}


class AppcastError(Exception):
    pass


def is_prerelease(version: str) -> bool:
    match = SEMVER_RE.fullmatch(version)
    if not match:
        raise AppcastError(f"版本号 {version} 不是合法 SemVer")
    prerelease = match.group("prerelease")
    if not prerelease:
        return False
    for identifier in prerelease.split("."):
        if identifier.isdigit() and len(identifier) > 1 and identifier.startswith("0"):
            raise AppcastError(f"{version} 的数字预发布标识符不能有前导零")
    label = prerelease.split(".", 1)[0].lower()
    if label not in PRERELEASE_LABELS:
        allowed = "、".join(sorted(PRERELEASE_LABELS))
        raise AppcastError(f"{version} 的预发布标签 '{label}' 不在发布之列,应为 {allowed}")
    return True


# 新包一律 .dmg;`.zip` 只为**历史条目**保留 —— appcast 是以线上既有内容为种子生成的,
# 里面躺着 0.1.2 及更早那批 zip 资产,它们不会也不该被重新打包。只认 .dmg 的话,
# 换包格式后的第一次发版会当场死在后处理这一步(2026-08-12 拿线上 appcast 预演时抓到)。
ASSET_SUFFIXES = (".dmg", ".zip")


def version_from_filename(filename: str, prefix: str) -> str:
    """Ledge-0.1.3.dmg → 0.1.3;历史上的 Ledge-0.1.2.zip 同样解析"""
    if filename.startswith(f"{prefix}-"):
        for suffix in ASSET_SUFFIXES:
            if filename.endswith(suffix):
                return filename[len(prefix) + 1 : -len(suffix)]
    allowed = " / ".join(ASSET_SUFFIXES)
    raise AppcastError(f"资产名 {filename} 不是 {prefix}-<版本>({allowed}) 的形式")


def set_channel(item: ET.Element, prerelease: bool) -> None:
    tag = f"{{{SPARKLE_NS}}}channel"
    existing = item.find(tag)
    if prerelease:
        node = existing if existing is not None else ET.SubElement(item, tag)
        node.text = "beta"
    elif existing is not None:
        # 一个条目从预发布变回稳定不该发生,但真发生时必须把标记摘掉而不是留着
        item.remove(existing)


def build_number(item: ET.Element) -> int:
    """sparkle:version —— Sparkle 真正用来比较新旧的那个数(= CFBundleVersion)"""
    node = item.find(f"{{{SPARKLE_NS}}}version")
    text = (node.text or "").strip() if node is not None else ""
    if not text.isdigit():
        raise AppcastError(f"item 的 sparkle:version 不是整数:{text!r}")
    return int(text)


def dedupe_by_version(root: ET.Element) -> list[str]:
    """同一个 shortVersionString 只留 sparkle:version 最高的那条,返回被丢弃条目的描述。

    重推 tag 会让整条发布流水线重跑,产出同版本号但 build 更高的另一个包,并作为**新条目**
    追加进 appcast(2026-08-11 实测:改写历史后重打 v0.1.0/v0.1.1/v0.1.2,各触发一次完整发布,
    线上于是出现两条 0.1.2)。客户端取 build 最高的那条,所以低的那条不影响升级路径——
    但它会让"装着旧 build 的用户被提示更新到同一个版本号"看起来像 bug,而且每重推一次多一条。

    判据只看 shortVersionString 与 sparkle:version,**不看资产后缀**:那两条 0.1.2 都是 .zip,
    只在 .dmg 集合里找重复会漏掉。
    """
    channel = root.find("channel")
    if channel is None:
        raise AppcastError("appcast 里没有 channel")

    best: dict[str, ET.Element] = {}
    for item in channel.findall("item"):
        short = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
        key = (short.text or "").strip() if short is not None else ""
        if not key:
            raise AppcastError("item 缺 sparkle:shortVersionString,无法判重")
        if key not in best or build_number(item) > build_number(best[key]):
            best[key] = item

    dropped = []
    for item in channel.findall("item"):
        short = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
        key = (short.text or "").strip()
        if best[key] is not item:
            dropped.append(f"{key} (build {build_number(item)})")
            channel.remove(item)
    return dropped


def rewrite(appcast: Path, repo: str, prefix: str, expect_top_version: str | None = None) -> None:
    ET.register_namespace("sparkle", SPARKLE_NS)
    tree = ET.parse(appcast)
    root = tree.getroot()

    # 先去重再逐条校验:被丢弃的条目没必要验,验了反而可能因历史遗留格式白白失败
    for dropped in dedupe_by_version(root):
        print(f"▸ 同版本号的较低 build 已移除:{dropped}")

    items = list(root.iter("item"))
    if not items:
        raise AppcastError("生成的 appcast 里一个 item 都没有")

    parsed_items: list[tuple[str, bool, int]] = []
    for item in items:
        enclosure = item.find("enclosure")
        if enclosure is None:
            raise AppcastError("有 item 没有 enclosure")
        filename = enclosure.get("url", "").rsplit("/", 1)[-1]
        if not filename:
            raise AppcastError("有 enclosure 的 url 里取不出文件名")

        version = version_from_filename(filename, prefix)
        # 文件名是 tag 与通道的唯一依据,而 Sparkle 客户端显示的是包里的 shortVersionString。
        # 两者不一致意味着资产被改过名或打错了版本:下载链接会指向一个不存在的 tag,
        # 或者把 beta 当稳定版发出去。这里对不上就停,别让它流到客户端。
        short = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
        # 文件名带**完整**版本(0.2.0-beta.1),包内 CFBundleShortVersionString 只有
        # 核心段(0.2.0,release-channel.sh 按 CORE 与 project.yml 对账)——比较时
        # 剥掉预发布段。按全版本比会让每个预发布 tag 在这里硬死锁(2026-08-15 审查复现)。
        core = version.split("-", 1)[0]
        if short is None or (short.text or "").strip() != core:
            found = None if short is None else (short.text or "").strip()
            raise AppcastError(f"{filename} 的文件名版本核心段是 {core},包里却是 {found}")
        prerelease = is_prerelease(version)
        set_channel(item, prerelease)
        parsed_items.append((version, prerelease, build_number(item)))
        enclosure.set(
            "url",
            f"https://github.com/{repo}/releases/download/"
            f"{quote('v' + version, safe='')}/{quote(filename, safe='')}",
        )

        # 没有 EdDSA 签名的条目 Sparkle 会拒收(ad-hoc 包没有别的信任来源),
        # 与其发出去让客户端静默失败,不如在这里停下
        if not enclosure.get(f"{{{SPARKLE_NS}}}edSignature"):
            raise AppcastError(f"{filename} 的 enclosure 没有 EdDSA 签名")

    # 新发布的版本必须比同通道既有条目的 sparkle:version 严格更高;
    # 否则 Sparkle 客户端会把旧版当最新,静默吞掉整次发版。
    if expect_top_version:
        target = [entry for entry in parsed_items if entry[0] == expect_top_version]
        if len(target) != 1:
            raise AppcastError(f"appcast 里找不到唯一的本次版本条目 {expect_top_version}")
        _, target_pre, target_build = target[0]
        rivals = [
            (ver, bld)
            for ver, pre, bld in parsed_items
            if ver != expect_top_version and pre == target_pre and bld >= target_build
        ]
        if rivals:
            detail = ", ".join(f"{ver} (build {bld})" for ver, bld in rivals)
            raise AppcastError(
                f"本次版本 {expect_top_version} (build {target_build}) 没有严格高于同通道既有条目:{detail}"
            )

    # delta 需要把 .delta 文件也传上去并改写 URL,本项目没做;留着等于发出坏链接
    for element in root.iter():
        if "delta" in element.tag.rsplit("}", 1)[-1].lower():
            raise AppcastError("appcast 里出现了 delta 条目,但本项目不发布 delta")

    tree.write(appcast, xml_declaration=True, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="改写 generate_appcast 的产物")
    parser.add_argument("--appcast", required=True)
    parser.add_argument("--repo", required=True, help="发布仓,如 Snowyyyyyy1/Ledge-releases")
    parser.add_argument("--prefix", default="Ledge", help="资产名前缀")
    parser.add_argument("--expect-top-version", help="校验该版本在同通道中拥有严格最高的 sparkle:version")
    args = parser.parse_args()
    try:
        rewrite(Path(args.appcast), args.repo, args.prefix, args.expect_top_version)
    except AppcastError as error:
        print(f"错误: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
