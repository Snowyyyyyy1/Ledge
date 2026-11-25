"""Source-level regression checks for App::Initialize taskbar startup gates.

These checks intentionally avoid pretending that a macOS host can validate the
Windows hooks. They protect the Windows source contract and immediate-error
capture ordering.
"""
import unittest
from pathlib import Path


SOURCE = Path(__file__).resolve().parents[1] / "App.cpp"


def initialize_body(source: str) -> str:
    signature = "bool App::Initialize(HINSTANCE instance)"
    start = source.index(signature)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start : index + 1]
    raise AssertionError("unterminated App::Initialize")


class TaskbarInitializationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = SOURCE.read_text(encoding="utf-8")
        cls.body = initialize_body(cls.source)

    def test_preserves_sta_hresult_and_pairing(self):
        self.assertIn(
            "const HRESULT taskbarComResult = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);",
            self.body,
        )
        self.assertIn("taskbarComInitialized_ = SUCCEEDED(taskbarComResult);", self.body)
        self.assertIn("HRESULT=0x%08lX", self.body)
        self.assertIn("CoInitializeEx(taskbar STA) succeeded", self.body)
        self.assertIn("if (taskbarComInitialized_) CoUninitialize();", self.source)
        self.assertNotIn("taskbarComLastError", self.body)

    def test_captures_each_failure_error_immediately(self):
        expected = (
            ("censusHookLastError", "taskbar census"),
            ("keyboardHookLastError", "keyboard input"),
            ("mouseHookLastError", "mouse input"),
        )
        for variable, diagnostic in expected:
            with self.subTest(variable=variable):
                declaration = f"const DWORD {variable} = GetLastError();"
                capture = self.body.index(declaration)
                next_statement = self.body.find(";", capture) + 1
                log = self.body.find("Log(", next_statement)
                self.assertNotEqual(log, -1)
                self.assertIn(diagnostic, self.body[log : self.body.find(");", log) + 2])
                self.assertLess(capture, log)

        self.assertIn("const bool taskbarCacheStarted = taskbarCache_.Start();", self.body)
        self.assertIn('Log(L"Taskbar cache Start failed")', self.body)
        self.assertIn('Log(L"Taskbar cache Start succeeded")', self.body)
        self.assertNotIn("cacheStartLastError", self.body)
        cache_and_hooks = self.body[self.body.index("const bool taskbarCacheStarted") : self.body.index("if (taskbarCacheStarted)")]
        self.assertNotIn("GetLastError", cache_and_hooks)

        for needle in (
            "if (!taskbarCensusHook_ || !taskbarCensusNameHook_)",
            "if (!keyboardInputHook_)",
            "if (!mouseInputHook_)",
        ):
            self.assertIn(needle, self.body)
        self.assertIn("taskbarCensusHook_ && keyboardInputHook_ && mouseInputHook_", self.body)

    def test_census_hooks_exclude_location_and_focus_events(self):
        # CREATE..NAMECHANGE would also deliver every system-wide cursor move
        # (LOCATIONCHANGE) out of context to this process.
        self.assertNotIn("SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_NAMECHANGE", self.body)
        self.assertIn("SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_HIDE,", self.body)
        self.assertIn("SetWinEventHook(EVENT_OBJECT_NAMECHANGE,\n                    EVENT_OBJECT_NAMECHANGE", self.body)
        start = self.source.index("void CALLBACK App::TaskbarCensusEventProc(")
        proc = self.source[start:self.source.index("\n}\n", start)]
        self.assertIn("GetAncestor(window, GA_ROOT) != window", proc)
        self.assertLess(proc.index("event != EVENT_OBJECT_DESTROY &&"), proc.index("GetAncestor"))

    def test_success_diagnostic_is_explicit_and_not_ui_ready_claim(self):
        marker = "Taskbar hooks installed"
        self.assertIn(
            'Log(L"Taskbar hooks installed; UIA hit testing and physical clicks not validated")',
            self.body,
        )
        diagnostic = self.body[self.body.index(marker) : self.body.index(marker) + 160]
        self.assertIn("UIA hit testing and physical clicks not validated", diagnostic)
        self.assertNotIn("active", diagnostic.lower())


if __name__ == "__main__":
    unittest.main()
