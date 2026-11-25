namespace Ledge.Settings.Bridge;

/// <summary>
/// Small portable surface consumed by the WM_COPYDATA bridge. The WinUI/native
/// threading implementation stays behind this boundary so protocol tests do
/// not need Microsoft.UI or the native DLL.
/// </summary>
public interface INativeRuntimeEndpoint
{
    string ConfigPath { get; }
    nint MessageWindowHandle { get; }
    bool IsRunning { get; }
    bool RegisterSettingsWindow(nint windowHandle, uint processId);
    bool UnregisterSettingsWindow(nint windowHandle, uint processId);
}
