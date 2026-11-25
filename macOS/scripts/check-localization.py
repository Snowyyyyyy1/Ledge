#!/usr/bin/env python3
"""查出「加了用户可见文案却没同步英文词表」的漏网之鱼。

为什么要有这道闸:`String(localized:)` 查不到键时**回落成键本身**,而本项目的键就是
中文原文。于是漏翻不会报错、不会崩、CI 不会红——英文界面上原样显示中文,而开发者
用中文界面永远看不见。2026-08-15 是靠截真窗口才发现有 19 条这样的字符串。哑失败,得让它响。

**只认精确的本地化入口**,不做"扫所有中文字面量"那种宽匹配:后者会把日志文案全捞进来
(实测 41 处命中全是日志片段)。本项目日志刻意用中文且不进词表,那不是缺陷。

**取参数区而不是"紧跟入口的那个字面量"(2026-08-16 修)。** 初版按后者写,于是漏掉:
  - 三元:`String(localized: isExpanded ? "收起" : "叫回窗口")` —— 两个都漏
  - 多行字面量(三引号形式)
  - 子目录里的源文件(初版只扫顶层 `Sources/Ledge/*.swift`)
一道**只能保证当前树、拦不住下一次**的闸比没有闸更糟——它给的是虚假信心
(这三个洞由 Codex 复审指出,当时它们都已经在树上真实存在)。
现在改为:定位入口后按括号配平取出整个参数区,再从中抽取全部字面量。
"""
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources"
RESOURCES = ROOT / "Resources"
CATALOG = ROOT / "Resources" / "en.lproj" / "Localizable.strings"

# 会把字面量当 LocalizedStringKey 查表的入口。`Text(verbatim:)` 不在其列——
# 那正是"这是专有名词,别翻"的显式声明(SPEC §14)。
ENTRY_RE = re.compile(
    r"\b(?:String\(\s*localized:|Text\(|Label\(|LabeledContent\(|Button\("
    r"|Toggle\(|Picker\(|Section\(|Stepper\(|Link\(|\.help\(|\.navigationTitle\()"
)
VERBATIM_RE = re.compile(r"\bText\(\s*verbatim:")

# 故意不进词表的。语言名必须用它自己的语言写:用户在一个读不懂的界面里找母语选项时,
# 只有母语写法认得出来(AppLanguage 里记着同一条理由)。
DELIBERATE = {"简体中文", "English"}

CJK_RE = re.compile(r"[一-鿿]")


def argument_span(src: str, open_paren: int) -> str:
    """从入口的左括号出发,按配平取出整个参数区(字符串内的括号不计)。"""
    depth = 0
    i = open_paren
    in_str = False
    in_multi = False
    while i < len(src):
        if in_multi:
            if src.startswith('"""', i):
                in_multi = False
                i += 3
                continue
        elif in_str:
            if src[i] == "\\":
                i += 2
                continue
            if src[i] == '"':
                in_str = False
        else:
            if src.startswith('"""', i):
                in_multi = True
                i += 3
                continue
            if src[i] == '"':
                in_str = True
            elif src[i] == "(":
                depth += 1
            elif src[i] == ")":
                depth -= 1
                if depth == 0:
                    return src[open_paren : i + 1]
        i += 1
    return src[open_paren:]


def literals(span: str) -> list[str]:
    """参数区里的全部字符串字面量。三引号形式先取,免得被单引号规则切碎。"""
    found = []
    for m in re.finditer(r'"""(.*?)([ \t]*)"""', span, re.S):
        body, closing_indent = m.group(1), m.group(2)
        # Swift 按**结尾定界符的缩进**剥离每一行;不照做的话取出来的键前面挂着一串空格,
        # 与词表里的键永远对不上,于是这道闸把一条已经翻译好的文案报成缺失(2026-08-16 实测)
        lines = [
            line[len(closing_indent):] if line.startswith(closing_indent) else line
            for line in body.split("\n")
        ]
        # 行尾反斜杠是续行:Swift 会吃掉那个换行,键里没有它
        found.append(re.sub(r"\\\n", "", "\n".join(lines)).strip("\n"))
    without_multi = re.sub(r'""".*?"""', "", span, flags=re.S)
    found += re.findall(r'"((?:[^"\\]|\\.)*)"', without_multi)
    return found


# 自定义的转发入口:参数类型写着 LocalizedStringKey 的函数。调用点传进去的字面量
# 同样要查表,而它们不在上面那张固定表里(本项目实例:`gutterButton(_:help:)`)。
LOCAL_ENTRY_DECL_RE = re.compile(r"\bfunc\s+(\w+)\s*(?:<[^>]*>)?\s*\([^)]*LocalizedStringKey", re.S)
# 返回 LocalizedStringKey 的成员:**整个函数体**里的字面量都是面向用户的
# (本项目实例:`SettingsTab.title`,四个页签名全在里面)。
KEY_RETURNING_RE = re.compile(r"\b(?:var|func)\s+\w+[^\n{]*?LocalizedStringKey\s*\{")


def body_span(src: str, open_brace: int) -> str:
    """花括号配平取出整个函数体(字符串里的括号不计)。"""
    depth, i, in_str, in_multi = 0, open_brace, False, False
    while i < len(src):
        if in_multi:
            if src.startswith('"""', i):
                in_multi = False; i += 3; continue
        elif in_str:
            if src[i] == "\\": i += 2; continue
            if src[i] == '"': in_str = False
        else:
            if src.startswith('"""', i): in_multi = True; i += 3; continue
            if src[i] == '"': in_str = True
            elif src[i] == "{": depth += 1
            elif src[i] == "}":
                depth -= 1
                if depth == 0: return src[open_brace : i + 1]
        i += 1
    return src[open_brace:]


# 界面文件:声明了 SwiftUI View,或本身就是界面层。这类文件里的中文字面量**默认都是文案**,
# 日志极少(实测宽扫全库 View 文件只命中 1 条,还是故意不翻的语言名)。
IS_UI_FILE = re.compile(
    r":\s*View\b|import SwiftUI"
    # AppKit 那半同样是界面:NSMenuItem(title:)、NSAlert 的文案、NSPanel 上的标题都直接
    # 面向用户,而它们此前只靠 `String(localized:)` 入口扫描侥幸没漏——哪天有人裸写
    # `NSMenuItem(title: "中文")` 就绕过去了(2026-08-16 Codex 第六轮)
    r"|NSMenuItem\(|NSAlert\(|NSStatusItem|NSPanel\("
)


def ui_file_strings(path, src: str) -> list[tuple[str, int, str]]:
    """界面文件用**宽匹配**:凡中文字面量一律要查表,除非显式豁免。

    **枚举入口这条路已经输了三次。** 固定入口表补过 LabeledContent、Stepper、Link、
    navigationTitle,每补一轮 Codex 都能再举出 TextField / DatePicker / .alert / Menu /
    NavigationLink / .confirmationDialog / .accessibilityLabel / NSLocalizedString……
    只要 SwiftUI 还在加接受 LocalizedStringKey 的 API,白名单就永远落后一步,
    而落后的那一步恰恰是"下一个人写的代码"(2026-08-16 Codex 第五轮)。

    所以在界面文件里反过来:默认全查,豁免靠 `Text(verbatim:)`(专有名词的既有写法)、
    行尾 `// i18n-ok`(与 print 闸的 `// print-ok` 同一哲学:豁免要 grep 得到、
    在 review 里看得见),以及 DELIBERATE 里的语言名。
    """
    out = []
    for i, line in enumerate(src.splitlines(), 1):
        stripped = line.lstrip()
        if stripped.startswith(("//", "/*", "*")):
            continue
        if "AppLog" in line or "verbatim" in line or "i18n-ok" in line:
            continue
        for lit in re.findall(r'"((?:[^"\\\n]|\\.)*)"', line):
            if CJK_RE.search(lit) and lit not in DELIBERATE:
                out.append((path, i, lit))
    return out


def declared_strings() -> list[tuple[str, int, str]]:
    out = []
    for path in sorted(SOURCES.rglob("*.swift")):
        src = path.read_text(encoding="utf-8")
        lines = src.splitlines()
        rel = str(path.relative_to(SOURCES))

        # 界面文件走宽匹配,不再依赖入口白名单
        if IS_UI_FILE.search(src):
            out += ui_file_strings(rel, src)

        # 返回 LocalizedStringKey 的成员:整个体都算参数区
        for m in KEY_RETURNING_RE.finditer(src):
            brace = src.find("{", m.end() - 1)
            if brace < 0:
                continue
            line_no = src[: m.start()].count("\n") + 1
            for lit in literals(body_span(src, brace)):
                if CJK_RE.search(lit) and lit not in DELIBERATE:
                    out.append((str(path.relative_to(SOURCES)), line_no, lit))

        # 本文件里自定义的转发入口,并进固定入口一起扫
        local = [rf"\b{re.escape(n)}\(" for n in set(LOCAL_ENTRY_DECL_RE.findall(src))]
        entry_re = re.compile("|".join([ENTRY_RE.pattern] + local)) if local else ENTRY_RE

        for m in entry_re.finditer(src):
            line_no = src[: m.start()].count("\n") + 1
            row = lines[line_no - 1]
            # 豁免标记必须两条扫描路都认。只在宽匹配里认的话,界面文件里带 `// i18n-ok`
            # 的 `Text("…")` 仍会被固定入口那条路捞出来——豁免形同虚设
            # (2026-08-16 实测:标了标记依然报红)
            if row.lstrip().startswith("//") or "i18n-ok" in row:
                continue
            if VERBATIM_RE.match(src, m.start()):
                continue
            # 从**入口起点**找左括号,不是从匹配末尾:`String(localized:` 的括号在
            # `localized:` 之前,从末尾找会跳到后面某个无关括号上,于是整个参数区取错、
            # 三元里的字面量一个都抽不出来——这道闸因此对三元静默失效(2026-08-16 反向测试抓到)
            paren = src.find("(", m.start())
            if paren < 0:
                continue
            for lit in literals(argument_span(src, paren)):
                if not CJK_RE.search(lit) or lit in DELIBERATE:
                    continue
                out.append((str(path.relative_to(SOURCES)), line_no, lit))
    return out


def main() -> int:
    catalog_keys: dict[Path, list[str]] = {}
    duplicate_keys: dict[Path, list[str]] = {}
    for catalog in sorted(RESOURCES.glob("*.lproj/Localizable.strings")):
        text = catalog.read_text(encoding="utf-8")
        declared = re.findall(r'^"((?:[^"\\]|\\.)*)"\s*=', text, re.M)
        catalog_keys[catalog] = declared
        duplicate_keys[catalog] = sorted(
            key for key, count in Counter(declared).items() if count > 1
        )

    english_keys = set(catalog_keys.get(CATALOG, []))
    missing = [(f, n, s) for f, n, s in declared_strings() if s not in english_keys]
    has_duplicates = any(duplicate_keys.values())
    catalog_mismatches = {
        catalog: {
            "missing": sorted(english_keys - set(keys)),
            "extra": sorted(set(keys) - english_keys),
        }
        for catalog, keys in catalog_keys.items()
        if catalog != CATALOG
        and (english_keys - set(keys) or set(keys) - english_keys)
    }
    if not missing and not has_duplicates and not catalog_mismatches:
        print("✅ 用户可见文案全部有英文条目")
        return 0
    for catalog, duplicates in duplicate_keys.items():
        if not duplicates:
            continue
        print(f"❌ {catalog.parent.name} 存在重复键:", file=sys.stderr)
        for key in duplicates:
            print(f"   {key}", file=sys.stderr)
    if missing:
        print(
            f"❌ {len(missing)} 条用户可见文案缺少 en.lproj 条目:\n",
            file=sys.stderr,
        )
        for name, line, literal in missing:
            print(f"   {name}:{line}\n      {literal}", file=sys.stderr)
        print(
            "\n漏翻不会报错——查不到键就回落成键本身,英文界面于是显示中文原文。"
            "\n补进 Resources/en.lproj/Localizable.strings 即可;"
            "\n确实不该翻的(如语言名)加进本脚本的 DELIBERATE。",
            file=sys.stderr,
        )
    for catalog, mismatch in catalog_mismatches.items():
        print(f"❌ {catalog.parent.name} 与 en.lproj 词表不对称:", file=sys.stderr)
        if mismatch["missing"]:
            print("   缺少:", file=sys.stderr)
            for key in mismatch["missing"]:
                print(f"      {key}", file=sys.stderr)
        if mismatch["extra"]:
            print("   多余:", file=sys.stderr)
            for key in mismatch["extra"]:
                print(f"      {key}", file=sys.stderr)
        print(
            "\n本地化目录应与 en.lproj 保持同一组键,避免语言切换时静默回落或残留旧文案。",
            file=sys.stderr,
        )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
