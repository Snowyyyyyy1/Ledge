"""Source-level contract tests for the WinSparkle install/restart handoff.

These tests run on any host. They do not replace a Windows run with the
release WinSparkle DLL and the NSIS installer.
"""
from pathlib import Path
import unittest
from controller_source import controller_source

NATIVE = Path(__file__).resolve().parents[1]


def read_utf8(path: Path) -> str:
    return path.read_text(encoding="utf-8-sig")


UPDATE = read_utf8(NATIVE / "Update.cpp")
UPDATE_HEADER = read_utf8(NATIVE / "Update.h")
APP = read_utf8(NATIVE / "App.cpp")
COORDINATOR = read_utf8(NATIVE / "WindowCoordinator.cpp")
COORDINATOR_HEADER = read_utf8(NATIVE / "WindowCoordinator.h")
CONTROLLER = controller_source()
CONTROLLER_HEADER = read_utf8(NATIVE / "WindowController.h")
MAINTENANCE_HEADER = read_utf8(NATIVE / "Maintenance.h")
INSTALLER = read_utf8(NATIVE.parent / "tools" / "LedgeSetup.nsi")
MAINTENANCE = read_utf8(NATIVE.parent / "tools" / "Invoke-Maintenance.ps1")


def function(source: str, signature: str) -> str:
    start = source.index(signature)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[start:index + 1]
    raise AssertionError(f"unterminated function: {signature}")


class UpdatePolicyTest(unittest.TestCase):
    def test_explicit_check_uses_install_and_relaunch_path(self):
        check = function(UPDATE, "void Update::CheckWithUI()")
        self.assertIn("win_sparkle_check_update_with_ui_and_install()", check)
        self.assertNotIn("win_sparkle_check_update_with_ui();", check)
        # Tray rows are localized through NativeStrings.h (parity D-14).
        self.assertIn("TrayLabel::checkForUpdates", APP)
        strings = (Path(__file__).resolve().parents[1] / "NativeStrings.h").read_text(encoding="utf-8")
        self.assertIn('L"检查并安装更新…"', strings)

    def test_winsparkle_callbacks_are_registered_before_start(self):
        init = function(UPDATE, "void Update::Init(")
        self.assertIn("win_sparkle_set_error_callback", init)
        self.assertIn("win_sparkle_set_update_cancelled_callback", init)
        self.assertLess(
            init.index("win_sparkle_set_can_shutdown_callback"),
            init.index("win_sparkle_init()"),
        )
        self.assertLess(
            init.index("win_sparkle_set_shutdown_request_callback"),
            init.index("win_sparkle_init()"),
        )
        self.assertIn("kShutdownRequestMessage = WM_APP + 105", UPDATE_HEADER)
        self.assertIn("kApplicationActivityRefreshMessage = WM_APP + 106", APP)
        self.assertEqual(1, APP.count("void App::RefreshUpdateShutdownGate()"))
        self.assertNotIn("settingsBridge_", APP)

    def test_worker_callbacks_do_not_restore_windows_or_quit_directly(self):
        can_shutdown = function(UPDATE, "int __cdecl Update::CanShutdown()")
        try_settings = function(UPDATE, "bool Update::TryBeginSettingsLaunch()")
        request_shutdown = function(UPDATE, "void __cdecl Update::RequestShutdown()")
        report_error = function(UPDATE, "void __cdecl Update::ReportError()")
        report_cancelled = function(UPDATE, "void __cdecl Update::ReportCancelled()")
        self.assertIn("shutdownAllowed_.load", can_shutdown)
        self.assertIn("std::lock_guard", can_shutdown)
        self.assertIn("shutdownHandoffApproved_ = true", can_shutdown)
        self.assertIn("std::lock_guard", try_settings)
        self.assertIn("shutdownHandoffApproved_", try_settings)
        self.assertNotIn("PostQuitMessage", can_shutdown)
        self.assertIn("PostMessageW", request_shutdown)
        self.assertNotIn("PostQuitMessage", request_shutdown)
        self.assertNotIn("DestroyWindow", request_shutdown)
        self.assertNotIn("windows_", request_shutdown)
        self.assertIn("shutdownRequestPosted_ = false", report_error)
        self.assertIn("shutdownRequestPosted_ = false", report_cancelled)
        self.assertIn("installerLaunchObserved_", report_error)
        self.assertIn("before installer shutdown handoff", UPDATE)
        self.assertIn("update flow was cancelled", UPDATE)

    def test_app_handles_shutdown_on_native_message_loop(self):
        handler = APP.split("LRESULT App::HandleMessage", 1)[1]
        self.assertIn("case Update::kShutdownRequestMessage:", handler)
        update_case = handler.split("case Update::kShutdownRequestMessage:", 1)[1].split(
            "case kExitMessage:", 1
        )[0]
        self.assertIn("RefreshUpdateShutdownGate();", update_case)
        self.assertIn("ShutdownHandoffApproved();", update_case)
        self.assertIn("PostQuitMessage(0);", update_case)
        self.assertIn("Update::Cleanup();", APP)

    def test_update_shutdown_prepares_layout_before_quit(self):
        update_case = APP.split("case Update::kShutdownRequestMessage:", 1)[1].split(
            "case kExitMessage:", 1
        )[0]
        self.assertIn("windows_.PrepareUpdateHandoff()", update_case)
        self.assertIn("Update::SetShutdownAllowed(false);", update_case)
        self.assertLess(
            update_case.index("windows_.PrepareUpdateHandoff()"),
            update_case.index("PostQuitMessage(0);"),
        )

    def test_handoff_replay_is_strict_and_non_activating(self):
        replay = function(CONTROLLER, "WindowController::RestoreFromUpdateHandoff(")
        for proof in (
            "record.windowHandle",
            "record.processId",
            "record.processCreationTime",
            "record.imagePath",
            "FindMonitorWithBounds",
        ):
            self.assertIn(proof, replay)
        self.assertIn("SWP_NOACTIVATE", CONTROLLER)
        self.assertNotIn("ActivateTargetForReveal", replay)
        self.assertIn("update_handoff_store.hpp", CONTROLLER_HEADER)

    def test_coordinator_consumes_each_record_only_after_success(self):
        self.assertIn("updateHandoffStore_.save(records, RescueNow())", COORDINATOR)
        self.assertIn("updateHandoffStore_.loadAll(RescueNow())", COORDINATOR)
        replay = COORDINATOR.split("const auto handoffRead", 1)[1].split(
            "ReflowIndicators();", 1
        )[0]
        self.assertIn("RestoreFromUpdateHandoff(record)", replay)
        self.assertLess(
            replay.rindex("RestoreFromUpdateHandoff(record)"),
            replay.rindex("updateHandoffStore_.remove(record)"),
        )
        self.assertIn("PrepareUpdateHandoff", COORDINATOR_HEADER)
        self.assertIn("CancelUpdateHandoff", COORDINATOR_HEADER)

    def test_settings_pending_and_registered_states_block_until_unregister(self):
        open_settings = function(APP, "bool App::OpenSettings()")
        message_handler = function(APP, "LRESULT App::HandleMessage(")
        gate = function(APP, "void App::RefreshUpdateShutdownGate()")
        maintenance = function(
            APP,
            "maintenance::Reply App::HandleMaintenanceRequest("
        )
        clear_settings = function(APP, "void App::ClearEmbeddedSettingsWindow(")

        # The host request is admitted onto the native message-loop thread;
        # the pending state must close the update/maintenance window before a
        # Settings HWND exists.
        self.assertIn("RequestEmbeddedSettings()", open_settings)
        self.assertIn("embeddedSettingsLaunchPending_ = true", message_handler)
        self.assertIn("updateShutdownGateBlocked_ = true", message_handler)
        self.assertIn("Update::TryBeginSettingsLaunch()", message_handler)

        # Registration transitions pending -> open only after the exact HWND/PID
        # checks, and remains a maintenance/update blocker while registered.
        register = message_handler.split(
            "embeddedRegisterSettingsMessage_", 1
        )[1].split("embeddedUnregisterSettingsMessage_", 1)[0]
        self.assertIn("embeddedSettingsOpen_.store(true", register)
        self.assertIn("embeddedSettingsLaunchPending_ = false", register)
        self.assertIn("RefreshUpdateShutdownGate();", register)
        self.assertIn(
            "if (maintenanceMode_ || IsEmbeddedSettingsOpen() ||",
            maintenance,
        )
        self.assertIn("embeddedSettingsLaunchPending_", maintenance)

        # Only the exact registered pair can unregister; clearing it releases
        # both gates and lets a pending stop finish.
        unregister = message_handler.split(
            "embeddedUnregisterSettingsMessage_", 1
        )[1]
        self.assertIn("settingsWindow == embeddedSettingsWindow_", unregister)
        self.assertIn("processId == embeddedSettingsProcessId_", unregister)
        self.assertIn("ClearEmbeddedSettingsWindow", unregister)
        self.assertIn("embeddedSettingsOpen_.store(false", clear_settings)
        self.assertIn("embeddedSettingsLaunchPending_ = false", clear_settings)
        self.assertIn("RefreshUpdateShutdownGate();", clear_settings)
        self.assertIn(
            "IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_",
            gate,
        )
        self.assertIn("Update::SetShutdownAllowed(!maintenanceMode_ && !settingsBlocked)", gate)

        timer = APP.split("case WM_TIMER:", 1)[1].split("case kTaskbarClickMessage:", 1)[0]
        self.assertIn("if (updateShutdownGateBlocked_) RefreshUpdateShutdownGate();", timer)

    def test_installer_stays_fail_closed_and_relaunches(self):
        self.assertNotIn("taskkill.exe", INSTALLER)
        self.assertNotIn("nsExec::", INSTALLER)
        self.assertNotIn("Stop-Process", MAINTENANCE)
        self.assertNotIn(".Kill(", MAINTENANCE)
        self.assertIn("SetErrorLevel 1", INSTALLER)
        self.assertIn('Exec \'"$INSTDIR\\${APP_EXE}"\'', INSTALLER)
        self.assertIn("StrCpy $0 \"25\"", INSTALLER)
        self.assertIn("exit 25", MAINTENANCE)
        self.assertIn("launcherFailure = 25", MAINTENANCE_HEADER)
        self.assertIn("有窗口或救援记录未能安全恢复", INSTALLER)
        self.assertIn("IfSilent +2\n    MessageBox MB_OK|MB_ICONSTOP", INSTALLER)

    def test_nsis_script_is_utf8_with_bom_for_unicode_messages(self):
        self.assertTrue(
            (NATIVE.parent / "tools" / "LedgeSetup.nsi").read_bytes().startswith(
                b"\xef\xbb\xbf"
            )
        )


if __name__ == "__main__":
    unittest.main()
