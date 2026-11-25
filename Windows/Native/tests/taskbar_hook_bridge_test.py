"""Portable source-contract tests for the Explorer hook bridge.

These checks do not load a hook DLL, inject Explorer, or claim Windows GUI
acceptance. They protect the ownership and fail-open boundaries that can be
verified from the shared checkout on a non-Windows host.
"""
from pathlib import Path
import unittest

WINDOWS = Path(__file__).resolve().parents[2]
NATIVE = WINDOWS / "Native"
ADAPTER = WINDOWS / "TaskbarHookAdapter"


class TaskbarHookBridgeContracts(unittest.TestCase):
    def read(self, path):
        return path.read_text(encoding="utf-8")

    def test_transport_and_hook_targets_are_wired_without_duplicate_ipc(self):
        cmake = self.read(ADAPTER / "CMakeLists.txt")
        self.assertIn("add_library(ledge_taskbar_ipc STATIC CommitIpc.cpp)", cmake)
        self.assertIn("add_library(LedgeTaskbarHook SHARED", cmake)
        self.assertIn("HookEntry.cpp", cmake)
        self.assertIn("ThreadMessageLoader.cpp", cmake)
        hook_block = cmake.split("add_library(LedgeTaskbarHook SHARED", 1)[1].split(")", 1)[0]
        self.assertNotIn("CommitIpc.cpp", hook_block)

    def test_native_owns_the_cross_directory_post_build_copy(self):
        cmake = self.read(NATIVE / "CMakeLists.txt")
        self.assertIn("add_dependencies(LedgeNative LedgeTaskbarHook)", cmake)
        self.assertIn("add_custom_command(TARGET LedgeNative POST_BUILD", cmake)
        self.assertNotIn("add_custom_command(TARGET LedgeTaskbarHook POST_BUILD", cmake)

    def test_loader_export_and_exact_install_message(self):
        entry = self.read(ADAPTER / "HookEntry.cpp")
        loader = self.read(ADAPTER / "ThreadMessageLoader.cpp")
        self.assertIn("__declspec(dllexport) LRESULT CALLBACK LedgeTaskbarGetMessageProc", entry)
        self.assertIn("IsInstallMessage", entry)
        self.assertIn("LedgeTaskbarInstallDefault()", entry)
        self.assertIn("client.Close();", entry)
        self.assertIn("if (LedgeTaskbarInstalled()) {", entry)
        self.assertIn("result = ERROR_ALREADY_EXISTS;", entry)
        self.assertLess(entry.index("result = ERROR_ALREADY_EXISTS;"),
                        entry.index("client.ReportInstallStatus(result)"))
        self.assertIn("message.hwnd == nullptr", loader)
        self.assertIn("message.message == ipc::kInstallMessage", loader)
        self.assertIn("message.wParam == 0", loader)
        self.assertIn("message.lParam == 0", loader)
        self.assertIn("client.ReportInstallStatus(result)", entry)

    def test_bridge_fails_open_and_stops_server_before_context_clear(self):
        bridge = self.read(NATIVE / "TaskbarHookBridge.cpp")
        start = bridge.split("bool TaskbarHookBridge::Start", 1)[1]
        self.assertIn("if (!server_.Start", start)
        self.assertIn("WaitNamedPipeW(taskbarhook::ipc::kPipeName", start)
        self.assertIn("server_.Stop();", start)
        stop = bridge.split("void TaskbarHookBridge::Stop", 1)[1]
        self.assertLess(stop.index("stopping_ = true;"), stop.index("server_.Stop();"))
        self.assertLess(stop.index("server_.Stop();"), stop.index("action_ = nullptr;"))
        self.assertNotIn("FlushFileBuffers", self.read(ADAPTER / "CommitIpc.cpp"))
        ipc = self.read(ADAPTER / "CommitIpc.cpp")
        self.assertIn("GetOverlappedResult(pipe, &overlapped, &completed, TRUE)", ipc)
        self.assertIn("PIPE_REJECT_REMOTE_CLIENTS", ipc)
        self.assertIn("currentSession == hello.sessionId", ipc)
        self.assertIn("FILE_FLAG_FIRST_PIPE_INSTANCE", ipc)
        self.assertIn("IsCanonicalExplorerPath", ipc)
        self.assertIn("IsExpectedLedgeServer", ipc)
        self.assertIn("GetNamedPipeServerProcessId", ipc)
        self.assertIn("ValidResponse", ipc)
        self.assertIn("CommitStatusAction", self.read(ADAPTER / "CommitIpc.h"))
        self.assertNotIn("kMaxRequestsPerConnection", ipc)
        self.assertNotIn("const_cast<RequestPacket*>", ipc)
        self.assertIn("CancelIoEx(activePipe, nullptr)", ipc)

    def test_native_path_has_one_owner_and_identity_gate(self):
        app = self.read(NATIVE / "App.cpp")
        coordinator = self.read(NATIVE / "WindowCoordinator.cpp")
        self.assertIn(
            "if (taskbarHookBridge_.available() && !taskbarHookBridge_.rejectedBuild()) return false;",
            app)
        self.assertIn("taskbarHookBridge_.HandleMessage(message, wParam, lParam)", app)
        self.assertIn("taskbarHookBridge_.Stop();", app)
        header = self.read(NATIVE / "App.h")
        self.assertEqual(1, header.count("CommitTaskbarHookClick("))
        self.assertEqual(1, header.count("taskbarHookStarted_"))
        self.assertIn("RefreshTaskbarHook();", app)
        bridge = self.read(NATIVE / "TaskbarHookBridge.cpp")
        self.assertIn('FindWindowW(L"Shell_TrayWnd", nullptr)', bridge)
        self.assertNotIn("const HWND shell = GetShellWindow();", bridge)
        self.assertIn("remoteInstalled_", self.read(NATIVE / "TaskbarHookBridge.h"))
        self.assertIn("kCommitCookie", self.read(NATIVE / "TaskbarHookBridge.h"))
        self.assertIn("server_.running()", self.read(NATIVE / "TaskbarHookBridge.h"))
        self.assertIn("EnsureServer()", bridge)
        self.assertIn("SetExpectedPeer", self.read(ADAPTER / "CommitIpc.h"))
        self.assertIn("pending_", self.read(NATIVE / "TaskbarHookBridge.h"))
        self.assertNotIn("reinterpret_cast<Pending*>(lParam)", bridge)
        self.assertIn(
            "ValidateEventToken(target, session, processId, processCreationTime,",
            coordinator)
        self.assertIn("InterlockedCompareExchange(claimState, 1, 0)", coordinator)
        self.assertIn("controller->ToggleTaskbar()", coordinator)


if __name__ == "__main__":
    unittest.main()
