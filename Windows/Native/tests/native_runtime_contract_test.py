#!/usr/bin/env python3
"""Static source-contract tests for the native/WinUI single-process boundary.

These tests intentionally do not claim Windows GUI or DLL runtime acceptance.
They catch ABI drift, unsafe lifecycle shortcuts, and maintenance-policy source
regressions before the Windows VM build.
"""
from pathlib import Path
from controller_source import controller_source

ROOT = Path(__file__).resolve().parents[1]
APP = (ROOT / "App.cpp").read_text(encoding="utf-8")
API = (ROOT / "ledge_native_api.cpp").read_text(encoding="utf-8")
HEADER = (ROOT / "include" / "ledge_native.h").read_text(encoding="utf-8")
CMAKE = (ROOT / "CMakeLists.txt").read_text(encoding="utf-8")
TRAY = (ROOT / "Tray.cpp").read_text(encoding="utf-8")
UPDATE = (ROOT / "Update.cpp").read_text(encoding="utf-8")
VERSION = (ROOT / "version.h.in").read_text(encoding="utf-8")
WINDOW = controller_source()


def require(text: str, needle: str, label: str) -> None:
    if needle not in text:
        raise AssertionError(f"missing {label}: {needle}")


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


# ABI shape and event value are intentionally explicit and readable.
require(HEADER, "LEDGE_NATIVE_EVENT_SETTINGS_CLOSE_REQUESTED = 6", "close event")
for symbol in (
    "ledge_native_create(",
    "ledge_native_run(",
    "ledge_native_request_stop(",
    "ledge_native_request_settings(",
    "ledge_native_get_message_window(",
    "ledge_native_register_settings_window(",
    "ledge_native_unregister_settings_window(",
    "ledge_native_is_settings_open(",
    "ledge_native_destroy(",
):
    require(HEADER, symbol, f"ABI export {symbol}")

# Readiness is published after Initialize, and partial initialization is cleaned.
init = APP.index("initialized = Initialize(moduleInstance);")
ready = APP.index("embeddedReady_.store(true", init)
shutdown = APP.index("shutdownOk = Shutdown();", ready)
if not init < ready < shutdown:
    raise AssertionError("embedded readiness/shutdown order is unsafe")
require(APP, 'EmitEmbeddedEvent(6, "settings close requested")', "async settings close")
require(APP, "embeddedRegisterSettingsMessage_", "native-thread registration transport")
require(APP, "embeddedUnregisterSettingsMessage_", "native-thread unregistration transport")
require(APP, "IsRegisteredSettingsSender(reinterpret_cast<HWND>(wParam))", "exact WM_COPYDATA sender check")

# API calls are serialized and destroy waits for a run before freeing App.
for needle, label in (
    ("std::mutex mutex", "API mutex"),
    ("std::condition_variable runFinished", "run completion condition"),
    ("runFinished.wait", "destroy join guard"),
    ("catch (...)", "C ABI exception containment"),
    ("RunEmbedded(\n", "module-aware embedded run"),
):
    require(API, needle, label)

if API.count("#define LEDGE_NATIVE_BUILD"):
    raise AssertionError("LEDGE_NATIVE_BUILD must be supplied by CMake only")
require(APP, "Initialize will publish readiness and enqueue this durable intent", "pre-ready stop durability")
require(APP, "if (!embeddedReady_.load(std::memory_order_acquire))", "pre-ready stop admission")
require(APP, "embeddedStopPending_.store(true, std::memory_order_release);", "latched stop intent")
require(APP, "while (IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_)", "shutdown settings hold")
require(APP, "ClearEmbeddedSettingsWindow posts a fresh quit", "close-before-cleanup ordering")
require(APP, "embeddedReady_.store(false, std::memory_order_release);", "shutdown readiness revocation")
require(APP, "ParseCommandLine(GetCommandLineW())", "host command-line parsing")
require(APP, "if (!initialized && duplicateRequestDelivered_)", "duplicate settings forwarding success")
require(APP, "ForwardSettingsRequestToExistingInstance()", "duplicate settings forwarding path")

# Settings readiness is a UI presentation marker, not a native registration
# prerequisite. Native registration still requires the exact identity marker,
# current PID, and native-thread validation.
if "kSettingsWindowReadinessPropertyName" in APP or "kSettingsWindowReadinessMarker" in APP:
    raise AssertionError("UI readiness property must not gate native registration")
message_handler = function(APP, "LRESULT App::HandleMessage(")
register = message_handler.split(
    "if (embeddedMode_ && message == embeddedRegisterSettingsMessage_", 1
)[1].split("if (embeddedMode_ && message == embeddedUnregisterSettingsMessage_", 1)[0]
for needle, label in (
    ("processId != GetCurrentProcessId()", "same-process settings registration"),
    ("kSettingsWindowPropertyName", "settings identity marker"),
    ("embeddedSettingsOpen_.store(true", "registered settings state"),
):
    require(register, needle, label)

require(APP, "Initialize will publish readiness and enqueue this durable intent", "pre-ready stop durability")
require(APP, "if (!embeddedReady_.load(std::memory_order_acquire))", "pre-ready stop admission")
require(APP, "while (IsEmbeddedSettingsOpen() || embeddedSettingsLaunchPending_)", "shutdown settings hold")
require(APP, "ClearEmbeddedSettingsWindow posts a fresh quit", "close-before-cleanup ordering")
require(APP, "embeddedReady_.store(false, std::memory_order_release);", "shutdown readiness revocation")

# Runtime DLL and maintenance helper have disjoint source ownership.
helper_start = CMAKE.index("add_executable(LedgeNative WIN32")
helper_end = CMAKE.index("add_library(LedgeNativeRuntime SHARED")
helper = CMAKE[helper_start:helper_end]
runtime = CMAKE[helper_end:]
if "ledge_native_api.cpp" in helper or "SettingsBridge.cpp" in helper:
    raise AssertionError("maintenance helper must not contain DLL API or SettingsBridge")
require(runtime, "ledge_native_api.cpp", "runtime API source")
require(runtime, "add_library(LedgeNativeRuntime SHARED", "runtime DLL target")

# Maintenance accepts modern resident + legacy helper without weakening root checks.
for needle in ("Ledge.exe", "LedgeNative.exe", "senderIsLegacyHelper"):
    require(APP, needle, f"maintenance identity guard {needle}")
maintenance = APP.split(
    "maintenance::Reply App::HandleMaintenanceRequest(", 1
)[1]
if "sameRoot" in maintenance or "senderRoot" in maintenance or "residentRoot" in maintenance:
    raise AssertionError("resident request validation must support staged helper paths")
require(APP, "!maintenanceCommand.valid || !maintenanceCommand.maintenance", "helper-only normal startup")
require(TRAY, "CreateProductIcon(HINSTANCE instance)", "DLL module-aware tray resource")
if "GetModuleHandleW(nullptr)" in TRAY:
    raise AssertionError("tray resource lookup must not use host EXE module")
require(UPDATE, "LEDGE_WINDOWS_VERSION_W", "wide WinSparkle version")
require(VERSION, "LEDGE_WINDOWS_VERSION_W", "generated wide version macro")
for executable in ("Ledge.exe", "LedgeNative.exe", "LedgeSettings.exe"):
    require(WINDOW, f'EqualsExecutableName(*imagePath, "{executable}")',
            f"own-window executable name {executable}")

print("native runtime source contracts passed")
