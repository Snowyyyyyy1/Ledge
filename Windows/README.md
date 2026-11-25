# Ledge Windows Port

This directory contains the first Windows implementation slice. It is intentionally
separate from the macOS Swift target so the existing Accessibility and AppKit code
remains unchanged.

## Build the portable core

The geometry and state core has no Win32 dependency and can be checked on macOS:

```sh
cmake -S Windows -B Windows/build
cmake --build Windows/build
ctest --test-dir Windows/build --output-on-failure
```

The Core target keeps its Windows-only system dependency in CMake and remains
portable on macOS; the command above is expected to configure and test the Core
without a Win32 SDK.

## Build the native target on Windows

The Native target supports MSVC or LLVM Clang (`clang-cl`/`clang++`) with the
MSVC-compatible standard library, Windows SDK, and UCRT. MinGW/GCC-style Windows
toolchains are outside the supported build contract; CMake rejects MinGW.

Open a Visual Studio Developer PowerShell with the Desktop C++ workload installed:

```powershell
cmake -S Windows -B Windows/build -G "Visual Studio 17 2022" -A x64
cmake --build Windows/build --config Debug
```

The native target controls windows inside the current Windows session only. It does
not control windows on the macOS host when Windows is running in Parallels Desktop or
VMware Fusion.

### Pick a window from the tray

Right-click the tray icon and directly select an application/window title under the
**Take Over a Window** (接管窗口) heading in the top-level menu; no submenu is required.
The left-click flyout offers the same list from its **Take Over a Window…** row,
which opens it as a submenu. The
list refreshes each time the menu opens; it excludes existing sessions, Ledge,
shell/tool/owned/disabled windows, cloaked windows, and minimized windows (restore
those first). Selecting a row explicitly stows only that window; it does not add
its executable to the automatic takeover allowlist. If the window closes or its
identity changes while the menu is open, reopen the menu rather than acting on a
replacement window. Existing managed-window actions remain in their own section.

### Explorer taskbar click path

Taskbar-button toggling uses a separate `LedgeTaskbarHook.dll`. The DLL is loaded
into the existing Explorer taskbar UI thread through a `WH_GETMESSAGE` hook, then
uses an authenticated same-user named pipe to ask `LedgeNative.exe` to commit a
managed-window toggle. It does not use `CreateRemoteThread`, `WriteProcessMemory`,
`WH_MOUSE_LL` suppression, or UI Automation as the decision boundary.

The Explorer adapter is deliberately exact-build gated: it currently accepts only
the reviewed Windows 11 ARM64 `Taskbar.dll` manifest in
`Windows/TaskbarHookAdapter/VerifiedBuild.h`. Unknown builds pass through to
Explorer and do not receive the Ledge toggle. An ARM64 bundle using this path must contain both `LedgeNative.exe` and
`LedgeTaskbarHook.dll`; an ARM64 build without the pinned Detours checkout is not
a shippable taskbar-toggle bundle. x64 remains on the existing fail-open UIA
diagnostics path until a separate x64 Taskbar.dll manifest is reviewed.

Prepare the external dependency at the pinned commit before a Windows build:

```powershell
$pin = "adb07604aa56508448b95bf037c2a6d0d3b6831a"
git clone --no-checkout https://github.com/microsoft/Detours.git C:\src\detours
git -C C:\src\detours fetch --depth 1 origin $pin
git -C C:\src\detours checkout --detach $pin
.\Windows\tools\Build-WindowsBundle.ps1 `
  -Architecture ARM64 `
  -DetoursSourceDir C:\src\detours `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-arm64-taskbar `
  -ZipPath Windows\Artifacts\Ledge-WinUI3-arm64-taskbar.zip
```

The adapter's `DetoursPin.cmake` verifies the source hashes. The runtime gate is
independent of the build dependency: a mismatched `Taskbar.dll` never receives the
detour.

The native slice now manages up to 32 windows: each stowed window has its own controller,
rescue slot, and non-activating edge indicator. Drag-to-edge or hotkey stow, hover
expansion, click/hotkey toggle, curve-driven 220 ms animation with a 0 ms off switch,
latest-wins reversal, automatic collapse after leaving the expanded safety rectangle,
foreground handoff, minimized-while-stowed restore, fullscreen hover suppression,
display/DPI rehome, geometry-derived crowded-edge segments, deterministic same-edge
ordinals, and tray/context-menu pin/unpin are implemented. At most one window on the
same monitor edge remains expanded; an explicit coordinator collapse can also release
a pinned sibling.

The native process is tray-only. It registers a `Ledge Windows` notification-area
icon with a product-specific Ledge mark (Windows 11 may initially put it in the
hidden overflow). A single left click opens a flyout (`Native/TrayFlyout.cpp`, the counterpart of the
macOS status-item popover) listing stowed windows with call-back/tuck-away and per-window `⋯` actions;
right-click and keyboard selection open the classic menu. Both expose managed windows,
individual reveal, `全部放回`, pin/unpin, `设置...`, and exit. The menu also retains
an explicit `收纳 / 切换当前窗口` command. The settings window uses a Windows 11-style sidebar, card surfaces, an animated
interaction preview, custom toggles, and the same three sections as macOS:
applications, edge (indicator + interaction) and system (shortcuts + general). It clearly labels Windows-only boundaries such as
manual updates, debug/file diagnostics, integrity-level restrictions, and the fact
that macOS ScreenCapture mirror fixing is not a Windows feature. There is intentionally
no main window to appear when the EXE is double-clicked; a second launch reports that
the existing tray instance is already running. Settings are opened from the explicit
`设置...` menu item, so the first click is responsive and does not wait for a
double-click timeout.

As of 2026-08-27, the portable Core tests pass locally. A real Intel Windows x64
environment previously completed the CMake/Ninja build using LLVM with the MSVC SDK and
passed the Core tests. This does not imply that the W-01..W-10 interaction matrix has
been recorded or passed.

The remaining product gaps are cross-HWND rescue after a target application restart,
and a crash-report service. Release packaging, a one-click installer, and an automatic
update channel are implemented (see "Release, update, and one-click install" below):
`LedgeSetup-<ver>-<arch>.exe` (NSIS, per-user) plus WinSparkle updates via the public
appcast at `https://snowyyyyyy1.github.io/Ledge-releases/windows-appcast.xml`. The
Windows pin entry is both a dedicated
non-activating control beside the expanded window and a tray/indicator menu action.
ScreenCapture overlay/mirror fixing remains intentionally macOS-only rather than an
unimplemented-looking Windows toggle.

## UI direction

`Ledge.exe` is the WinUI 3 application host. The existing C++ window-control
implementation runs on a dedicated thread inside `LedgeNative.dll`, in the **same
process**. WinUI owns the settings windows and application lifetime; Native remains
responsible for `HWND`, hooks, tray, geometry, hotkeys, and configuration persistence.
Closing settings must not stop the resident runtime. Native cleanup must finish before
the host exits. Settings commands remain serialized on the native message thread;
this is an in-process thread boundary, not a second settings application.

`LedgeNative.exe` is retained only as a short-lived maintenance helper for installer
handshakes with current and legacy installations. It is not the user launch target.
The helper must remain usable from a staged installer without loading the installed
runtime DLL. No resident helper or separate `LedgeSettings.exe` is required.

One resident process is **not** a single-file executable: WinUI, Windows App SDK,
.NET, resources, and the native DLL still ship together. This migration does not
claim lower memory use, a smaller package, or improved animation performance.

## Where the macOS gaps are tracked

`Windows/docs/parity.md` (development repository only) is the single ledger of
behavior differences against `macOS/SPEC.md`, with `file:line` evidence on both sides and one of four states
per row. Read it before claiming Windows matches macOS, and update the affected
row as part of the change that closes a gap rather than opening a second list.

## VM validation

Use either Parallels Desktop or VMware Fusion on an Apple Silicon Mac with a Windows
11 ARM virtual machine. Run the complete `Ledge.exe` host inside the VM and record the exact
Windows build, VM product/version, display scaling, monitor topology, and whether the
target application is elevated.

The Windows behavior is not considered production-verified until the W-01..W-10 test
matrix has been executed and its observed results, evidence, and environment have
been recorded. The current build/Core-test result must not be promoted to a manual
interaction result, and no manual pass is claimed here.

## Build, publish, and validate a complete bundle

Ledge is an unpackaged single-resident-process application. A runnable bundle contains
`Ledge.exe`, `LedgeNative.dll`, and the maintenance-only `LedgeNative.exe`, along with the
generated `.pri` resources, .NET metadata, and self-contained Windows App SDK runtime
files. Do not copy one EXE out of a publish directory; run the application from the
complete bundle directory.

The supported release path is one Windows PowerShell 5.1 script. Run it from a Visual
Studio Developer PowerShell with CMake, CTest, and the .NET 8 SDK available. It keeps
the CMake build tree separate from a fresh staging directory, runs the Release tests,
publishes the self-contained WinUI host, copies the matching native runtime and helper,
writes `bundle.manifest.json`, validates every file, and creates a zip with a clean
root. Existing bundle directories and zip files are never removed or overwritten.

Use a new output name for each release attempt:

```powershell
.\Windows\tools\Build-WindowsBundle.ps1 `
  -Architecture x64 `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-x64-20260904 `
  -ZipPath Windows\Artifacts\Ledge-WinUI3-x64-20260904.zip
```

For ARM64, change only `-Architecture` and the output names:

```powershell
.\Windows\tools\Build-WindowsBundle.ps1 `
  -Architecture ARM64 `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-arm64-20260904 `
  -ZipPath Windows\Artifacts\Ledge-WinUI3-arm64-20260904.zip
```

The script invokes the equivalent of CMake Release, CTest, and `dotnet publish` in
this order. `-BuildRoot` can point at a pre-existing architecture-specific CMake
build directory; it is reused in place and is not deleted. `-Generator` defaults to
`Visual Studio 17 2022`.

Pass `-SourceCommit` and `-SourceDirty` when the build runs inside the VM. The
manifest asks git for the source commit, and a `prlctl exec` session has no git
on its `PATH`, so those builds write `"commit": null` and
`"reproducibility": "not-reproducible"`: the bundle keeps no way back to the
source that produced it. Read both values on the macOS side first,

```sh
git -C ~/Code/Ledge rev-parse HEAD                  # the 40 hex characters
git -C ~/Code/Ledge status --porcelain -- Windows    # any output at all means dirty
```

then add them to the invocation:

```powershell
.\Windows\tools\Build-WindowsBundle.ps1 `
  -Architecture ARM64 `
  -SourceCommit <40 hex characters> `
  -SourceDirty false `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-arm64-20260906 `
  -ZipPath Windows\Artifacts\Ledge-WinUI3-arm64-20260906.zip
```

`-SourceDirty` is a string, one of `true`, `false`, or `unknown`, and defaults
to `unknown`; it is not a switch. It matters as much as the commit. With
`-SourceDirty false` the manifest claims `commit-pinned-status-unverified`, and
a bundle that pins a commit while the tree was in fact dirty is worse than one
that admits it knows nothing.

The bundle validator can also be run independently:

```powershell
& Windows\tools\Validate-WindowsBundle.ps1 `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-x64-20260904 -Architecture x64
```

The validator prints one structured JSON object. A successful result has
`"ok": true`; a missing file, malformed manifest, hash mismatch, invalid PE, duplicate
or nested entry point, or x64/ARM64 mismatch prints `"ok": false` and exits with code
`1`. It inspects every `.exe` and `.dll` in the bundle. CLR metadata assemblies with
the neutral `0x014C` machine are accepted as architecture-neutral; native PE files
must match the requested architecture.

One exception, and only for dependencies: an ARM64EC/ARM64X image — machine
`0xAA64` with a non-zero `CHPEMetadataPointer` in its load-config directory — is
accepted inside an x64 bundle, reported as `"actual": "ARM64EC"` with
`"chpeMetadata": true`. The Windows App SDK's own x64 payload ships exactly one,
`Microsoft.Windows.Workloads.Resources_ec.dll`, beside the plain x64 file; the
loader picks it only when an x64 process runs on ARM64 Windows, so it does not
make the bundle unusable on an Intel machine. The two entry points stay strict:
an ARM64EC `Ledge.exe` would run on ARM64 Windows and not on Intel, which
is precisely what an x64 bundle must not be able to ship.

## Release, update, and one-click install

The native app ships with **WinSparkle** (the Windows counterpart of Sparkle) so
installed builds self-update from a public appcast. The one-click distribution
is a per-user, no-UAC **NSIS** installer (`LedgeSetup-<ver>-<arch>.exe`) that
installs to `%LOCALAPPDATA%\Programs\Ledge`, creates a Start Menu shortcut, and
preserves the user configuration in `%LOCALAPPDATA%\Ledge` across upgrades.

The Ed25519 key pair is **shared with the macOS Sparkle channel** — one secret
signs both platforms, so users trust the same publisher on each. Release runs
from `.github/workflows/windows-release.yml` (a manual run builds **x64** on
GitHub-hosted `windows-2022`, signs with Authenticode, produces the setup exe,
and publishes the appcast to the mirror repo's gh-pages). Windows ships on
demand rather than on a `v*` tag: the two platforms are released separately, so
a tag cut for the mac must not fire a Windows build from that commit. The
release is x64-only: the x64 install runs natively on Intel and under emulation on Windows
11 ARM, so no separate ARM64 build is shipped. ARM64 remains buildable locally
via the scripts (for VM validation) but is not part of the CI release.

```powershell
# Build installers locally (inside a Windows Developer PowerShell):
.\Windows\tools\Build-WindowsBundle.ps1 `
  -Architecture x64 -SourceCommit <sha> -SourceDirty false `
  -AppcastUrl https://snowyyyyyy1.github.io/Ledge-releases/windows-appcast.xml `
  -EddsaPublicKey <base64> `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-x64-<date> \
  -ZipPath Windows\Artifacts\Ledge-WinUI3-x64-<date>.zip

.\Windows\tools\Build-WindowsInstaller.ps1 `
  -BundlePath Windows\Artifacts\Ledge-WinUI3-x64-<date> `
  -Architecture x64 -Version 0.1.0 -OutputDir Windows\Artifacts `
  -CertBase64 <base64 pfx> -CertPassword <password>
```

The update client is baked into `LedgeNative.dll` (`Update.cpp`): it reads the
appcast URL and EdDSA public key injected at release time, checks on startup via
WinSparkle's own consent prompt, and exposes a tray "检查并安装更新…" row. That
explicit tray action uses WinSparkle's install-and-relaunch path: it downloads the
signed update, launches the silent NSIS installer, asks the native message loop
to shut down cleanly, lets the installer wait for the exact resident process exit,
then replaces the bundle and starts Ledge again. The native shutdown gate stays
closed while settings are open or being created, and any restore/exit failure aborts
the install instead of force-killing a process. Background checks still respect
WinSparkle's persisted user consent; Windows is not forced to restart while the
user is working. A build without those values (a bare cmake build) reports the
channel unavailable. The tray app must never be copied alone out of the bundle;
the installer ships the whole directory so `WinSparkle.dll` sits beside
`Ledge.exe` and `LedgeNative.dll`.

**实现与验收边界：**上面的“自动安装并重启”是已落地的代码路径，不代表已经在
真实 Windows 上完成验收。当前 macOS 主机只能做源码契约、PowerShell/NSIS 语法和
Core 回归检查；Windows x64/ARM64 的真实 WinSparkle 下载、取消后重试、设置窗口阻断、
安装替换、进程退出握手和真实重启结果，仍需在 Windows VM/真机中记录证据。

**Currently a self-signed Authenticode certificate** (matching the macOS release
identity decision) — a fresh Windows machine will show the SmartScreen "More
info → Run anyway" prompt on first install, then trust it afterwards. Swap in a
real OV/EV cert or Azure Trusted Signing later by changing only the
`LEDGE_WIN_SIGNING_CERT_P12` secret.

## Run the product

Extract the complete bundle and launch `Ledge.exe`. The resident is tray-only;
settings are opened from the tray menu (or the explicit `--settings` option).
Closing the settings window leaves the native runtime resident in the same process.
Do not copy an individual EXE or DLL out of the bundle.

```text
Ledge-WinUI3-x64/
  Ledge.exe                 # user-facing WinUI host
  Ledge.dll
  Ledge.pri
  Ledge.deps.json
  Ledge.runtimeconfig.json
  LedgeNative.dll           # native window runtime, same process
  LedgeNative.exe           # maintenance-only helper, not a launch target
  ... Windows App SDK / WinUI / .NET runtime files ...
  bundle.manifest.json
```

Windows may initially put the notification-area icon in the hidden tray overflow.
The tray menu provides settings, managed-window reveal/collapse, pin/unpin,
`全部放回`, and exit. Singleton ownership remains with the native runtime, including
compatibility with an already-running legacy installation.

The single-process migration must be validated separately for native build, WinUI
resource startup, runtime startup, settings close/reopen, and safe shutdown. Existing
W-01..W-10 manual results must not be inferred from these automated checks.

## Single-process migration validation status (2026-09-12)

This migration is staged in an isolated source snapshot pending hash-guarded
integration with the concurrent update-handoff work. Intermediate ARM64 MSVC
runtime/helper builds, seven native C++ tests, and WinUI publish succeeded. The
last Windows rebuild after review fixes was interrupted when the VM was externally
suspended; it is not final-source build evidence. Runtime smoke refused to start
because a separate diagnostic resident was running. Final Windows rebuild, full
bundle validation, x64 validation, UI lifecycle and installer/update acceptance
remain open. No installed app was replaced, and no release was made.
