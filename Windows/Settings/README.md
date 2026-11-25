# Ledge WinUI Settings Host

The Windows Settings UI is hosted by the single-process `Ledge.exe` application.
`Ledge.exe` loads the existing native runtime from `LedgeNative.dll` and runs it on
a dedicated native thread. There is no Settings companion process and no Settings
mutex or companion startup path.

The native runtime remains the authority for tray state, window management, hotkey
registration, configuration persistence, and runtime side effects. The WinUI host
owns the Settings presentation, the hidden process-lifetime window, and the
managed/native bridge needed by the Settings UI.

## Current scope

- C# / WinUI 3 on `net8.0-windows10.0.22621.0`
- Windows App SDK `2.4.0`
- unpackaged (`WindowsPackageType=None`)
- x64 and ARM64
- product assembly/output name `Ledge` / `Ledge.exe`
- WinUI Composition Mica backdrop with Desktop Acrylic/opaque fallbacks, custom title bar
  with the product icon (`ProductIcon`, shared with the About block), NavigationView
  tabs across the top, and one ScrollViewer owned by the window
- Windows 11 settings layout: grouped cards, list rows separated by hairline
  dividers, compact right-aligned combo boxes, switches without on/off text
  (sized by `SettingRowLayout`), and a colour swatch per app row
- resident background/tray host even when the Settings window is closed
- Settings open/reopen through the native runtime callback and the WinUI dispatcher
- three sections like macOS: Applications (managed apps, then running apps to add
  with one click); Edge (a live stage preview, feel and motion presets, the edge
  icon's appearance, and the raw values with reset under a collapsed Advanced); and
  System (shortcuts, startup and language, update checks, then about)
- the applications page keeps two separate lists: the automatic-takeover list
  (`managedProcessPaths`) and the applications Native has explicitly stowed at
  least once (`knownApp`). Both offer a per-application indicator colour; only
  the first one takes windows over at a screen edge. Stowing the window that
  was frontmost before Settings opened is left to the tray.
- explicit light/dark semantic resources; the current host launches in the
  product's dark theme by default
- read-only config-file loading plus a real in-process `WM_COPYDATA` bridge for
  writes and reset
- `LedgeNative.dll` remains the only runtime authority that writes `config.v1.ini`,
  updates hotkeys, or changes login startup

### Validation status

Managed protocol and layout tests pass. The ARM64 host publish has been completed
in the VM. **Real GUI/runtime acceptance has not been completed yet**: the final
runtime smoke is pending a fresh build of `LedgeNative.dll` and must use an
isolated configuration/profile. Do not treat `--validate-startup` as proof that
the tray runtime was initialized.

## Configuration model

The settings model mirrors every field currently persisted by Native `AppConfig`. The
collapsed indicator is an icon-only rounded surface by default; `indicatorIconSize`
is persisted in logical pixels and clamped to 24..64. `indicatorRailWidth` remains
in the protocol only so older builds can continue to read/write the payload.


```text
hoverDelayMs
hoverToleranceX
hoverToleranceY
collapseDwellMs
slideDurationMs
animationStyle
indicatorShowTab
indicatorOpacity
indicatorIconSize
indicatorRailWidth (legacy compatibility)
indicatorUsesCustomColor
indicatorCustomColor
pinnedWindowOutline
revealHotkeyEnabled
revealHotkeyModifiers
revealHotkeyVirtualKey
stowHotkeyEnabled
stowHotkeyModifiers
stowHotkeyVirtualKey
launchAtLogin
language
updateCheckFrequency   (never | everyLaunch | weekly)
appIndicatorColor=<#RRGGBB>|<absolute exe path>   (repeated)
managedProcessPaths=<; separated absolute exe paths>
```

`knownApp=<absolute exe path>` (repeated) is read by the host and **never written
by it**. Native appends one entry per application it has explicitly stowed (tray
row, global stow hotkey, or the Settings stow action) and keeps the list bounded.
The Applications page lists those entries separately from `managedProcessPaths`
so their indicator colour can be overridden while the application stays outside
automatic takeover. Setting a colour writes only `appIndicatorColor=`, and an
entry in `managedProcessPaths` is the *only* thing that makes drag-to-edge take a
window over.

## Native runtime and bridge contract

`NativeRuntimeHost` owns the in-process `LedgeNative.dll` handle and starts the
blocking native `Run` call on a dedicated managed-created thread. The native
callback never touches WinUI directly; it enqueues events onto the WinUI
`DispatcherQueue`.

The current C ABI is:

```text
ledge_native_get_abi_version()
ledge_native_create(callbacks, wchar config_path)
ledge_native_run(handle)                         # blocking
ledge_native_request_stop(handle)
ledge_native_request_settings(handle)
ledge_native_get_message_window(handle)
ledge_native_register_settings_window(handle, hwnd, pid)
ledge_native_unregister_settings_window(handle, hwnd, pid)
ledge_native_is_settings_open(handle)
ledge_native_destroy(handle)
```

`ledge_native_get_message_window` remains unavailable until native initialization
has completed. Settings registration uses the actual WinUI `HWND` and current
process ID. Native validates the exact `HWND` with `IsWindow` and
`GetWindowThreadProcessId`; managed window properties are only diagnostic/readiness
markers and are not a security boundary.

Native callback events include:

```text
1  settings requested
2  settings window registered
3  settings window unregistered
4  native stopped (informational)
5  error
6  settings close requested
```

Event 6 requests an asynchronous Settings close. The host flushes pending saves,
unregisters the exact Settings `HWND`/PID, and only then releases the Settings
bridge. Native cleanup remains owned by the native run-completion path.

Each Apply action sends a UTF-16 `WM_COPYDATA` message to the native message window:

- `dwData`: `0x4C454447` (`LEDG`)
- payload prefix: `LEDGE_SETTINGS_APPLY_V1\n`
- payload: `version=1` followed by the same key/value fields as `AppConfig`
- maximum payload: 64 KiB

Reset uses the `LEDGE_SETTINGS_RESET_V1` command. Native validates the message
sender, normalizes the candidate, updates runtime state, atomically persists the
config, and owns all registry/hotkey side effects. The UI never writes the INI or
registry directly.

Two commands are actions rather than settings transactions, and neither of them
touches the remembered outcome of the last write:

- `LEDGE_SETTINGS_ADD_FOREGROUND_MANAGED_APP_V1` adds the last remembered external
  foreground window's executable to `managedProcessPaths` and answers `TRUE`/`FALSE`.
- `LEDGE_SETTINGS_STOW_PREVIOUS_FOREGROUND_V1` stows that same window and answers
  with `StowPreviousForegroundResult`: `1` stowed, `2` no usable remembered target.
  `0` is how an older native build answers, and the host reports that as
  unsupported instead of claiming a stow that never happened.

Both use the same target rule as the tray's `收纳当前窗口` row and the global stow
hotkey: the last external, non-Ledge foreground window is revalidated by process
identity immediately before acting. Ledge's own message window and the WinUI
Settings window are never candidates.

An Apply answers with a plain success/failure value for compatibility. The current
host can then ask `LEDGE_SETTINGS_APPLY_STATUS_V1`, which reports the most recent
command outcome and specific refusal reasons. `0` means that native has nothing
to report, so older native builds fall back to the generic message.

## Launch and lifetime behavior

- `Ledge.exe --background` starts the resident host/runtime without requesting the
  Settings window.
- `Ledge.exe --settings` requests Settings through the native callback path.
- `Ledge.exe --validate-startup` validates WinUI resource closure only; it does not
  start the native runtime or claim tray initialization.
- `Ledge.exe --validate-runtime --config <isolated-config-path>` exercises native
  readiness, Settings open, close, reopen, and safe shutdown. Set
  `LEDGE_DIAGNOSTICS_DIR` to an absolute isolated directory for bounded logs and
  `runtime-validation.json`; otherwise the report is placed beside the explicit
  config path.

Settings strings use .NET `ResourceManager` with neutral English resources in
`Resources/UiStrings.resx` and a Simplified Chinese satellite in
`Resources/UiStrings.zh-Hans.resx`. The complete bundle must retain
`zh-Hans/Ledge.resources.dll`; startup checks its presence. XAML and C# use the
same resource inventory. The System page exposes `system`, `zh-Hans`, and `en`.
Language changes follow the ordinary Native Apply transaction; after a successful
save, closing and reopening Settings reads the committed choice. The resident
runtime need not restart. The host never changes Windows language preferences,
`CurrentUICulture`, the registry, or the configuration file to select its resources.
Unsupported system display languages fall back to English.

Closing Settings flushes pending configuration, unregisters the exact Settings
window, releases Settings-only state while the XAML tree is alive, and destroys
the Settings window. The command lock and Native unregister acknowledgement are
awaited on a worker, keeping the UI dispatcher available. Flush or unregister
failure preserves the live window for retry; failure after teardown starts leaves
Settings disabled and reports a terminal close error instead of reviving a shut-down
page. It does **not** exit `Ledge.exe`; the hidden lifetime window
keeps the resident host and tray runtime alive for later reopen requests.

Native manual exit uses event 6 for asynchronous Settings close. The host does not
block the native message loop with a synchronous close operation. The process exits
only after the blocking native `Run` call has returned and the dedicated native
thread has been joined. No native thread is force-terminated.

## Build on Windows

Prerequisites:

- Windows 11 or Windows 10 2004+
- Visual Studio 2022 with the .NET desktop development workload, or a compatible
  .NET SDK installed on the build VM
- Windows 10/11 SDK 10.0.22621.0 or newer

From a Developer PowerShell:

```powershell
dotnet restore Windows\Settings\Ledge.Settings.csproj
dotnet build Windows\Settings\Ledge.Settings.csproj -c Debug -p:Platform=x64
dotnet build Windows\Settings\Ledge.Settings.csproj -c Debug -p:Platform=ARM64
```

Run the protocol checks:

```powershell
dotnet run --project Windows\Settings\tests\Ledge.Settings.ProtocolTests.csproj -c Release
```

Publish an unpackaged self-contained Windows App SDK host:

```powershell
dotnet publish Windows\Settings\Ledge.Settings.csproj -c Release -p:Platform=x64 -r win-x64 --self-contained true -o Windows\Artifacts\Ledge-host-x64
dotnet publish Windows\Settings\Ledge.Settings.csproj -c Release -p:Platform=ARM64 -r win-arm64 --self-contained true -o Windows\Artifacts\Ledge-host-arm64
```

The publish output contains `Ledge.exe` and `Ledge.pri`. Place the matching
`LedgeNative.dll` beside the host executable. `LedgeNative.exe` is not a Settings
companion and must not be launched for normal/background/settings startup.

The legacy static `LedgeNative.exe` helper is retained only for maintenance flows
that explicitly require it; it is not part of the resident single-process runtime
contract.

Validate the complete host directories before running or sharing them:

```powershell
& Windows\tools\Validate-WindowsBundle.ps1 -BundlePath Windows\Artifacts\Ledge-host-x64 -Architecture x64
& Windows\tools\Validate-WindowsBundle.ps1 -BundlePath Windows\Artifacts\Ledge-host-arm64 -Architecture ARM64
```

The validator emits structured JSON and exits non-zero if `Ledge.exe`,
`LedgeNative.dll`, `Ledge.pri`, .NET runtime metadata, or a required Windows App
SDK/WinUI runtime file is missing. Do not copy only an EXE out of `publish`; this
is an unpackaged host plus native DLL and must be run from the complete bundle
directory.

## Settings architecture boundary

`Ledge.exe` is the single resident process and owns WinUI application lifetime,
the hidden lifetime window, and the Settings window. `LedgeNative.dll` owns the
tray menu, external `HWND` control, hotkeys, persistence, update/maintenance
coordination, and runtime side effects on its dedicated native thread.

`LedgeNative.exe` is maintenance-only legacy helper compatibility. It must not be
used as a second resident process or as a Settings launcher.

Pages use one scroll surface, cached page instances, and one centered content
column so resizing or mixed-DPI display changes do not create duplicate visual
trees or competing scroll regions.

The backdrop policy is deliberately ordered: Mica on supported Windows 11
compositors, Desktop Acrylic on older supported Windows App SDK environments, and
an opaque surface when composition is unavailable or the process is running through
Remote Desktop. The native DLL and tray do not depend on this optional material.

## Language and closing

Settings uses English neutral resources and a `zh-Hans/Ledge.resources.dll`
satellite, both required by bundle/startup validation. Native persists
`system`, `en` or `zh-Hans` through the existing Apply command. A successful
language save takes effect when Settings is closed and reopened; resource
selection does not change Windows user language settings.

Closing flushes pending saves, then awaits exact HWND/PID unregistration on a
worker before dismantling XAML and destroying the window. A live Native rejection
keeps the current page usable for retry. After teardown starts, a failure is
terminal and does not revive pages whose bridge or subscriptions are gone.
