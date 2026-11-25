using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using System.Diagnostics;
using System.Runtime.InteropServices;
using WinRT;

namespace Ledge.Settings;

/// <summary>
/// Owns the lifetime of the WinUI Mica backdrop for one window.
/// The service deliberately fails closed: if the compositor, controller, or
/// target is unavailable, the caller keeps its opaque background.
/// </summary>
internal sealed class BackdropService : IDisposable
{
    private const int SmRemoteSession = 0x1000;

    private readonly Window _window;
    private readonly FrameworkElement _themeSource;
    private ICompositionSupportsSystemBackdrop? _target;
    private SystemBackdropConfiguration? _configuration;
    private MicaController? _micaController;
    private DesktopAcrylicController? _acrylicController;
    private bool _disposed;
    private bool _applyAttempted;

    public BackdropService(Window window, FrameworkElement themeSource)
    {
        _window = window ?? throw new ArgumentNullException(nameof(window));
        _themeSource = themeSource ?? throw new ArgumentNullException(nameof(themeSource));

        _window.Activated += Window_Activated;
        _window.Closed += Window_Closed;
        _themeSource.ActualThemeChanged += ThemeSource_ActualThemeChanged;
    }

    public bool IsActive { get; private set; }
    public bool IsApplied => _applyAttempted;

    public void Apply()
    {
        if (_disposed || _applyAttempted)
        {
            return;
        }

        _applyAttempted = true;
        IsActive = false;
        DisposeController();
        _window.SystemBackdrop = null;

        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041) || IsRemoteSession())
        {
            return;
        }

        try
        {
            _target = _window.As<ICompositionSupportsSystemBackdrop>();
            _configuration = new SystemBackdropConfiguration
            {
                IsInputActive = true,
                Theme = ToBackdropTheme(_themeSource.ActualTheme),
            };

            if (MicaController.IsSupported())
            {
                _micaController = new MicaController
                {
                    Kind = MicaKind.Base,
                };
                _micaController.AddSystemBackdropTarget(_target);
                _micaController.SetSystemBackdropConfiguration(_configuration);
            }
            else if (DesktopAcrylicController.IsSupported())
            {
                _acrylicController = new DesktopAcrylicController
                {
                    Kind = DesktopAcrylicKind.Base,
                };
                _acrylicController.AddSystemBackdropTarget(_target);
                _acrylicController.SetSystemBackdropConfiguration(_configuration);
            }
            else
            {
                return;
            }

            IsActive = true;
        }
        catch (Exception exception)
        {
            Debug.WriteLine($"Mica backdrop unavailable: {exception}");
            IsActive = false;
            DisposeController();
            _window.SystemBackdrop = null;
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _window.Activated -= Window_Activated;
        _window.Closed -= Window_Closed;
        _themeSource.ActualThemeChanged -= ThemeSource_ActualThemeChanged;
        IsActive = false;
        _window.SystemBackdrop = null;
        DisposeController();
        GC.SuppressFinalize(this);
    }

    private void DisposeController()
    {
        try
        {
            _micaController?.Dispose();
        }
        catch (Exception exception)
        {
            Debug.WriteLine($"Mica controller dispose failed: {exception.Message}");
        }

        _micaController = null;
        try
        {
            _acrylicController?.Dispose();
        }
        catch (Exception exception)
        {
            Debug.WriteLine($"Acrylic controller dispose failed: {exception.Message}");
        }

        _acrylicController = null;
        _target = null;
        _configuration = null;
    }

    private void Window_Activated(object sender, WindowActivatedEventArgs args)
    {
        if (_disposed || _configuration is null)
        {
            return;
        }

        _configuration.IsInputActive =
            args.WindowActivationState != WindowActivationState.Deactivated;
    }

    private void ThemeSource_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (_disposed || _configuration is null)
        {
            return;
        }

        _configuration.Theme = ToBackdropTheme(sender.ActualTheme);
    }

    private void Window_Closed(object sender, WindowEventArgs args)
    {
        Dispose();
    }

    private static SystemBackdropTheme ToBackdropTheme(ElementTheme theme) =>
        theme switch
        {
            ElementTheme.Light => SystemBackdropTheme.Light,
            ElementTheme.Dark => SystemBackdropTheme.Dark,
            _ => SystemBackdropTheme.Default,
        };

    private static bool IsRemoteSession()
    {
        try
        {
            return GetSystemMetrics(SmRemoteSession) != 0;
        }
        catch (Exception exception)
        {
            // A probe failure should disable optional glass rather than risk a
            // white-frame or compositor crash in an unknown session type.
            Debug.WriteLine($"Remote-session probe failed: {exception.Message}");
            return true;
        }
    }

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int index);

}
