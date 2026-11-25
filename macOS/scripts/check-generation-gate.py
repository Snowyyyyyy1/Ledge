#!/usr/bin/env python3
"""查出「await 之后不重校验轮次就写跨轮次状态」的地方。

2026-08-16 这一个缺陷类在一天里现形**六次**,每次的表现都不同,而形状完全一样:

| 函数 | 漏掉的后果 |
|---|---|
| `expand()` | 旧轮藏了指示条、写了 `.expanded`,动画却因过期不再写入——状态说展开、没有看守、窗口没动 |
| `collapse()` | 旧轮把刚展开的窗口设成 alpha 0.01 并写成 `.snapped` |
| `detachInPlace()` | 旧轮把 placement 按回 `.floating`,调用方随即 removeSession——窗口收好了没人管 |
| `restoreAndRelease()` | 同上,姊妹函数修了它没修 |
| `reconcileSize()` | 旧轮的尺寸写进新基准,期望收纳位从此算错 |
| `rehome()` / 审计补正 | 旧基准的账本结论盖在新基准清干净的账上 |

**为什么靠人看不住:** 闸和它保护的写之间常隔着几十行,而"这中间有没有 await"要顺着
调用链读才知道。更刁的是 `reconcileSize` 那次——它**看起来有闸**,调用方在它返回之后
就检查了轮次;但账本跨轮次存活,调用方看的时候脏值已经写进去了。
装在被保护状态写入之后的闸,是装饰。

判据:在 `async` 函数体内,从任一 `await` 到下一个 `guard generation == gen` 之间,
不得出现对 `FIELDS` 里那些字段的赋值。`generation += 1`(自己抢轮次 = 重新建立基准)
重置判定。豁免写行尾 `// gen-ok`,与 `// print-ok`、`// i18n-ok` 同一哲学:
豁免要 grep 得到、在 review 里看得见。
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# 被 generation 保护的跨轮次状态:期望几何的基准、生命周期状态、审计账本。
# 局部变量与任务句柄不在此列——它们不跨轮次存活,写脏了也只影响当前这一轮。
FIELDS = [
    "placement", "snappedWindowSize", "snappedY", "sizeCompatMode", "windowID",
    "lockedScreenFrame", "lockedScreen", "preferredSize",
    "auditTally", "lastCorrectionLanded", "isPinned", "needsCompatPolling", "cleanAuditStreak",
]
# 破坏性动作**不是赋值也算**。`releaseAfterMinimize` 就是这么漏过第一版闸的:
# 它两次 await 之后调 `releaseAfterWindowGone`,而那个函数会删救援记录——
# 删记录是唯一不可撤销的动作,别的都还能被下一轮修正,它不能。
CALLS = ["releaseAfterWindowGone", "onWindowGone", "onNeedsRelease"]
DESTRUCTIVE = re.compile(r"^\s*(?:self\.)?(?:" + "|".join(CALLS) + r")[?(]|^\s*rescueStore\.remove\(")
ASSIGN = re.compile(r"^\s*(?:self\.)?(" + "|".join(FIELDS) + r")\s*(?:=|\+=|-=)[^=]")
# A transaction helper is equivalent to the inline generation check, while
# also validating the window identity and task cancellation state.
GATE = re.compile(r"(?:generation\s*==\s*gen\b|isCurrentTeardown\s*\()")
BUMP = re.compile(r"^\s*generation\s*\+=")
FUNC = re.compile(r"\s*(?:@discardableResult\s*)?(?:private |fileprivate |)?func ")


def offenders() -> list[tuple[str, int, str, str]]:
    out = []
    for path in sorted((ROOT / "Sources" / "Ledge").glob("WindowSession*.swift")):
        lines = path.read_text(encoding="utf-8").splitlines()
        starts = [i for i, l in enumerate(lines) if FUNC.match(l)]
        for si, i in enumerate(starts):
            body = lines[i : starts[si + 1] if si + 1 < len(starts) else len(lines)]
            # 同步 AX 回调里也可能创建 Task 闭包;这些闭包正是最容易漏掉
            # 事件发生时 token 的地方,所以不能把整个同步函数跳过。
            if " async" not in body[0] and "Task {" not in "\n".join(body):
                continue
            seen_await, gated = False, True
            for off, line in enumerate(body):
                if BUMP.search(line):
                    seen_await, gated = False, True
                if GATE.search(line):
                    gated = True
                stripped = line.strip()
                if "await" in line and not stripped.startswith("//"):
                    seen_await, gated = True, False
                m = ASSIGN.match(line) or DESTRUCTIVE.match(line)
                if m and seen_await and not gated and "gen-ok" not in line:
                    what = m.group(1) if m.re is ASSIGN else "破坏性调用(删记录/通知释放)"
                    out.append((path.name, i + off + 1, what, stripped[:72]))
    return out


def main() -> int:
    bad = offenders()
    if not bad:
        print("✅ 跨轮次状态的写入都在轮次闸之后")
        return 0
    print(f"❌ {len(bad)} 处在 await 之后、无轮次闸就写跨轮次状态:\n", file=sys.stderr)
    for name, line, field, code in bad:
        print(f"   Ledge/{name}:{line}\n      {field} ← {code}", file=sys.stderr)
    print(
        "\n这中间目标 App 可能已经被交还、重新吸附或迁屏,那一轮已经建立了新基准。"
        "\n旧轮继续写下去 = 状态、看守、窗口三者不一致,而它不会报错、不会崩。"
        "\n在赋值前补 `guard generation == gen else { ... }`;"
        "\n确实无害的(如终止路径)在该行末尾标 `// gen-ok` 并写明理由。",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
