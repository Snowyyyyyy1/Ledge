#!/usr/bin/env python3
"""裸 print 闸:App 源码里的 print() 必须走 AppLog。

与本地化闸同一个道理的另一半:漏翻是"英文界面才现形"的哑失败,漏 print 是
"发布版根本不打印"的哑失败——用户报问题时我们手上没有那一行,而那正是
日志门面存在的理由(SPEC §12,2026-08-16)。

词边界必须处理:`fingerprint(` 含子串 `print(`,裸 grep 会误报(当天实测)。
确有正当理由的行,行尾标 `// print-ok` 显式豁免——豁免要能被 grep 到,
不藏在这脚本的白名单里。
"""
import re
import sys
from pathlib import Path

SRC = Path(__file__).resolve().parent.parent / "Sources" / "Ledge"
# 点号排除是为了躲 method call(logger.print),但 Swift.print( 是同一个裸 print 的
# 限定名写法,必须单列;debugPrint/NSLog 同为绕过门面的旁路(2026-08-16 反向测试补洞:
# 一道能认证今天、拦不住明天的闸比没有闸更糟)。
PATTERNS = [
    re.compile(r"(?<![A-Za-z0-9_.])print\("),
    re.compile(r"(?<![A-Za-z0-9_])Swift\.print\("),
    re.compile(r"(?<![A-Za-z0-9_.])debugPrint\("),
    re.compile(r"(?<![A-Za-z0-9_.])NSLog\("),
]

violations = []
for f in sorted(SRC.rglob("*.swift")):
    for i, line in enumerate(f.read_text(encoding="utf-8").splitlines(), 1):
        code = line.split("//")[0]
        if not any(p.search(code) for p in PATTERNS):
            continue
        if "print-ok" in line:
            continue
        violations.append(f"{f.relative_to(SRC.parent.parent)}:{i}: 用 AppLog.info/warning 代替 print/debugPrint/NSLog")

if violations:
    print("❌ 发现裸 print(发布版进黑洞,用户报问题时拿不出这一行):")
    print("\n".join(violations))
    sys.exit(1)
print("✅ 无裸 print,日志都走 AppLog")
