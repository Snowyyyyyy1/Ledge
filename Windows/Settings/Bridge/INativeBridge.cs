using Ledge.Settings.Models;

namespace Ledge.Settings.Bridge;

public interface INativeBridge
{
    NativeBridgeDescriptor Descriptor { get; }

    Task<NativeBridgeSnapshot> ReadConfigAsync(CancellationToken cancellationToken = default);

    // Outcome of the most recent settings command on the native side: how the
    // last write ended, and whether a system-wide side effect such as a global
    // hotkey is currently unavailable.
    Task<NativeBridgeProtocol.SettingsApplyResult> ReadApplyStatusAsync(
        CancellationToken cancellationToken = default);

    Task WriteConfigAsync(AppConfig config, CancellationToken cancellationToken = default);

    Task ResetInteractionAsync(CancellationToken cancellationToken = default);

    Task AddForegroundManagedAppAsync(CancellationToken cancellationToken = default);

    // Stows the window that was frontmost before the companion took the
    // foreground. Unlike AddForegroundManagedAppAsync this returns the native
    // reply, because "nothing to stow" and "this native build does not have
    // the command" are different outcomes the page must report honestly.
    Task<NativeBridgeProtocol.StowPreviousForegroundResult> StowPreviousForegroundAsync(
        CancellationToken cancellationToken = default);

    void Shutdown();
}

public sealed record NativeBridgeDescriptor(
    string Transport,
    string Endpoint,
    int ProtocolVersion,
    bool IsConnected);

public sealed record NativeBridgeSnapshot(
    AppConfig Config,
    bool IsConnected,
    string Message);
