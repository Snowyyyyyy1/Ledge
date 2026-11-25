"""Compile and run the pin tab geometry against the macOS PinControlFramesTests cases.

PinGeometry.h is Win32-free, so this runs on any host with a C++ compiler. It
covers placement and the trigger/safe contract the collapse watch relies on,
not drawing or hit testing of the real window.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

NATIVE = Path(__file__).resolve().parents[1]

CASES = r'''
#include "PinGeometry.h"
#include <cassert>
#include <cstdio>
using namespace ledge::native;

static bool In(const PinRect& r, long x, long y) {
    return x >= r.left && x < r.right && y >= r.top && y < r.bottom;
}
static bool Contains(const PinRect& outer, const PinRect& inner) {
    return inner.left >= outer.left && inner.top >= outer.top &&
           inner.right <= outer.right && inner.bottom <= outer.bottom;
}

int main() {
    for (unsigned dpi : {96u, 120u, 144u}) {
        const auto px = [dpi](long v) { return ScalePinLogical(v, dpi); };
        const PinRect screen{0, 0, px(1600), px(900)};
        const PinRect left{0, px(100), px(500), px(700)};
        const PinRect right{px(1100), px(100), px(1600), px(700)};

        // Hangs on the side away from the stow edge, flush with the window.
        const auto l = PinTabFramesFor(left, screen, false, dpi);
        const auto r = PinTabFramesFor(right, screen, true, dpi);
        assert(l && r);
        assert(l->button.left == left.right);
        assert(r->button.right == right.left);
        assert(l->button.right - l->button.left == px(kPinTabLogicalSize));

        // No gap between the window and the tab: every point from the window
        // edge to the tab centre is inside the safe rect.
        const long ly = (l->button.top + l->button.bottom) / 2;
        for (long x = left.right - 1; x <= (l->button.left + l->button.right) / 2; ++x)
            assert(In(l->safe, x, ly));
        const long ry = (r->button.top + r->button.bottom) / 2;
        for (long x = right.left; x >= (r->button.left + r->button.right) / 2; --x)
            assert(In(r->safe, x, ry));

        // The trigger reaches only 12 px into the window and the tab sits
        // below the caption row.
        assert(l->trigger.left >= left.right - px(12));
        assert(r->trigger.right <= right.left + px(12));
        assert(l->button.top >= left.top + px(28));

        // The controller tests the trigger alone; the safe rect must not
        // extend the tab where the trigger would not.
        assert(Contains(l->trigger, l->safe) && Contains(r->trigger, r->safe));

        // No room outside the window: no tab.
        assert(!PinTabFramesFor(screen, screen, false, dpi));
        assert(!PinTabFramesFor(screen, screen, true, dpi));

        // Whenever it fits, the tab stays on screen.
        for (long width = 300; width <= 1500; width += 100) {
            const PinRect w{0, px(100), px(width), px(700)};
            if (const auto f = PinTabFramesFor(w, screen, false, dpi))
                assert(Contains(screen, f->button));
        }

        // A window shorter than the tab centres it.
        const PinRect shortWindow{0, px(400), px(500), px(430)};
        const auto c = PinTabFramesFor(shortWindow, screen, false, dpi);
        assert(c);
        const long mid = (c->button.top + c->button.bottom) / 2;
        const long windowMid = (shortWindow.top + shortWindow.bottom) / 2;
        assert(mid - windowMid <= 1 && windowMid - mid <= 1);

        // A window above the work area keeps the tab reachable.
        const PinRect high{0, -px(200), px(500), px(300)};
        const auto h = PinTabFramesFor(high, screen, false, dpi);
        assert(h && h->button.top >= screen.top);
    }
    std::puts("pin geometry ok");
}
'''


class PinGeometryTests(unittest.TestCase):
    def test_matches_macos_pin_control_frames(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        self.assertIsNotNone(compiler, 'A C++ compiler is required')
        with tempfile.TemporaryDirectory(prefix='ledge-pin-geometry-') as directory:
            source = Path(directory) / 'test.cpp'
            source.write_text(CASES)
            binary = Path(directory) / 'test'
            subprocess.run([compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror',
                            '-I', str(NATIVE), str(source), '-o', str(binary)], check=True)
            result = subprocess.run([str(binary)], check=True, capture_output=True, text=True)
            self.assertIn('pin geometry ok', result.stdout)


if __name__ == '__main__':
    unittest.main()
