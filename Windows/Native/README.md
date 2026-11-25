# Windows native runtime

`LedgeNative.dll` is the native runtime for the modern Windows application. The
WinUI 3 `Ledge.exe` host loads the DLL, creates one native handle, and runs the
native Win32 message loop on a dedicated thread. Native window control,
configuration, rescue persistence, hooks, tray ownership, update gates, and
maintenance request handling stay in the C++ runtime.

The exported C ABI is in `include/ledge_native.h`. The host lifecycle is:

1. `ledge_native_create(callbacks, config_path)` creates an owned runtime.
2. The host starts one dedicated thread calling blocking
   `ledge_native_run(handle)`.
3. `ledge_native_get_message_window` returns `NULL` until native
   initialization has fully succeeded, including config/rescue/hooks and tray
   setup. The returned HWND is native-thread owned.
4. The host registers the exact Settings HWND and owning PID with
   `ledge_native_register_settings_window`. Native validates that pair on its
   own message thread before accepting `WM_COPYDATA` settings traffic.
5. Settings callbacks are enqueue-only. When native exit needs Settings to
   close, it emits `LEDGE_NATIVE_EVENT_SETTINGS_CLOSE_REQUESTED`; the host
   asynchronously flushes Settings, then unregisters the exact HWND/PID.
   Native does not destroy state until the run thread has stopped and the
   Settings window is no longer registered.
6. The host joins the run thread before calling `ledge_native_destroy`.

`LEDGE_NATIVE_EVENT_SETTINGS_CLOSE_REQUESTED` has value `6`. Event callbacks
are protected at the DLL boundary; callback exceptions are contained and do
not unwind into native code or WinUI.

## Legacy maintenance helper

`LedgeNative.exe` remains only for installer compatibility. It accepts
`--maintenance` (optionally with the installer-scoped `--maintenance-root`)
and targets a same-session, identity-checked resident. The helper side validates
the resident against the explicit install root, PID, session, and creation-time
identity before sending. The resident side keeps the baseline sender-name and
same-session/creation checks, without requiring the staged helper to share the
resident's parent directory. It accepts either a legacy `LedgeNative.exe`
resident or the modern `Ledge.exe` resident.
A normal invocation of the legacy helper, including
`LedgeNative.exe --settings`, is rejected and never creates a second resident
process or launches a Settings companion. A modern `Ledge.exe --settings`
startup is parsed by the embedded runtime; if the singleton already exists, it
forwards the request to that resident and exits successfully without reporting
an initialization failure.

The helper is self-contained and does **not** link against or require
`LedgeNative.dll`. The `LedgeNativeRuntime` CMake target is the DLL; the
`LedgeNative` executable target is the maintenance helper.

## Configure and build on Windows

From the repository root in a Visual Studio 2022 Developer PowerShell:

```powershell
cmake -S Windows -B Windows/build -G "Visual Studio 17 2022" -A x64
cmake --build Windows/build --config Debug --target LedgeNative LedgeNativeRuntime
ctest --test-dir Windows/build -C Debug --output-on-failure
```

For ARM64 use `-A ARM64`. The native targets are intentionally Windows-only;
portable Core tests can still be configured on other hosts, but they do not
prove native compilation or WinUI/VM interaction behavior.

Do not run `LedgeNative.exe` as the resident application. Normal application
startup is `Ledge.exe`, which hosts the DLL. Do not release, sign, package, or
install from this directory as part of a compile check.

## WindowController source layout

`WindowController` owns one managed window. Its declaration is
`WindowController.h`; its methods are split by responsibility, one class over
several translation units:

| File | Methods |
|---|---|
| `WindowController.cpp` | Lifetime, target identity, focus candidates, foreground activity sampling for the expanded watcher, maximize and fullscreen suspension |
| `WindowControllerMotion.cpp` | `MoveTarget`, indicator placement, the animated move transaction |
| `WindowControllerRescue.cpp` | Rescue-record persistence, rollback retries, restore rects |
| `WindowControllerStow.cpp` | Stow entry points, release, resize reconcile, re-stow |
| `WindowControllerReplay.cpp` | Update handoff capture/restore, startup rescue replay |
| `WindowControllerExpand.cpp` | Restore, toggle, pin, expand, collapse |
| `WindowControllerMinimize.cpp` | Minimize handling and its placement/focus retries |
| `WindowControllerEvents.cpp` | `Tick`, focus return, foreground/destroy events, teardown |
| `WindowControllerGeometry.cpp` | Stowed-geometry audit, display settling, `RepositionStowed` |

`WindowControllerSupport.h` holds the free helpers and constants the method
files share, in `controller_support`. Only `WindowController*.cpp` includes it.
Native tests read the whole split through `tests/controller_source.py`, so a
method can move between these files without breaking text extraction.
