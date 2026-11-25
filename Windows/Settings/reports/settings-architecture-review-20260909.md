# Windows Settings / Tray Entry Review — 2026-09-09

## Scope

Reviewed the WinUI 3 settings companion against the current macOS settings-window
and menu-bar behavior, while preserving the existing Native C++ boundary. This pass
only changes `Windows/Settings/**` and the Windows architecture documentation.

## Findings and changes

1. **Settings duplicate instances**
   - Added a per-user named mutex for `LedgeSettings.exe`.
   - A second launch now finds the existing settings HWND through its registered
     window property, restores it, and brings it to the foreground.
   - A repeated activation in the same WinUI process reuses the existing
     `MainWindow` instead of constructing another visual tree.

2. **Navigation/page lifetime**
   - Kept the existing explicit page dictionary, which matches macOS's stable
     settings controller behavior.
   - WinUI 3's `Frame` does not expose a `NavigationCacheMode` property; page
     reuse is therefore owned by `MainWindow`'s dictionary rather than unsupported
     XAML, preserving page instances and scroll state without relying on a
     framework property that does not compile on Windows.

3. **Layout and width**
   - Constrained the settings content column to 1040 DIP and centered it.
   - Kept one vertical scroll surface per page and consistent control minimums.
   - Added shared TextBox and ToggleSwitch sizing so pages do not develop different
     control widths or cramped hit targets.

4. **Material lifecycle**
   - Preserved Mica as the Windows 11 first choice.
   - Added Desktop Acrylic as a composition fallback before the opaque fallback.
   - Both controllers are disposed on close and theme/activation synchronization is
     still owned by the per-window `BackdropService`.
   - Remote Desktop intentionally uses the opaque surface to avoid unstable glass
     rendering and excessive composition cost.

5. **Architecture boundary**
   - `LedgeNative.exe` remains the owner of tray, external HWND control, hotkeys,
     persistence, and runtime side effects.
   - `LedgeSettings.exe` remains a presentation/bridge companion; no tray or window
     management logic was moved into WinUI.

## Validation

- XAML XML parse: passed for `App.xaml` and `MainWindow.xaml`.
- Source text/static checks: passed.
- `git diff --check`: passed.
- Settings protocol checks: passed under the available .NET runtime using
  `DOTNET_ROLL_FORWARD=Major`.
- Full WinUI build was not claimed on macOS. The local host cannot execute the
  Windows App SDK XAML compiler (`XamlCompiler.exe` is Windows-only); the final
  ARM64 build must be run in the Windows VM/remote Windows environment.

## Manual acceptance still required

On Windows, verify: opening Settings twice focuses one window; closing/reopening
does not duplicate pages; resizing the window keeps one centered readable column;
switching pages preserves scroll state; Mica/Acrylic appears only when supported;
and the tray Settings command still opens the same companion window.
