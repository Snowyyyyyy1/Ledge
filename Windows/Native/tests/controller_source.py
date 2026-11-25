"""Source text of the WindowController split, for the text-extracting tests.

WindowController's methods live in several WindowController*.cpp files and
its free helpers live in WindowControllerSupport.h. Tests that pull a real
function body out of the source search this concatenation, so a method moving
between those files does not break them.
"""
from pathlib import Path

NATIVE = Path(__file__).resolve().parents[1]


def controller_files():
    return [NATIVE / "WindowControllerSupport.h", *sorted(NATIVE.glob("WindowController*.cpp"))]


def controller_source():
    return "\n".join(path.read_text(encoding="utf-8") for path in controller_files())
