// [INPUT]: INativeBridge for config and HWND registration; SettingsViewModel; ProductIcon; AppWindow / backdrop APIs
// [OUTPUT]: MainWindow, the Settings window shell: title bar, backdrop, tab navigation, status bar, close lifecycle
// [POS]: the only Settings window; hosts ApplicationsPage, EdgePage and SystemPage in one scrolling frame
// [PROTOCOL]: Update this header on change, then check Windows/Settings/README.md

using Ledge.Settings.Bridge;
using Ledge.Settings.ViewModels;
using Ledge.Settings.Views;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Windows.Graphics;
using WinRT.Interop;

namespace Ledge.Settings;

public sealed partial class MainWindow : Window
{
    internal const string SettingsWindowPropertyName = "Ledge.Settings.MainWindow.v1";
    private const string SettingsWindowReadinessPropertyName = "Ledge.Settings.MainWindow.Ready.v1";
    private static readonly nint SettingsWindowPropertyMarker = (nint)1;
    private static readonly nint SettingsWindowReadinessMarker = (nint)1;
    private const double DefaultWidthDip = 860;
    private const double DefaultHeightDip = 720;
    private const double MinimumWidthDip = 600;
    private const double MinimumHeightDip = 520;
    private const double WorkAreaMarginDip = 32;
    private static readonly TimeSpan AutoSaveDelay = TimeSpan.FromMilliseconds(180);
    private const byte BackdropVeilAlpha = 128;
    private readonly AppWindow _appWindow;
    private readonly INativeBridge _nativeBridge;
    private readonly SettingsViewModel _viewModel;
    private readonly Dictionary<string, Page> _pages;
    private readonly CancellationTokenSource _lifetimeCancellation = new();
    private DispatcherQueueTimer? _bridgeStatusTimer;
    private DispatcherQueueTimer? _autoSaveTimer;
    private XamlRoot? _observedXamlRoot;
    private bool _windowConfigured;
    private bool _titleBarUpdateQueued;
    private bool _systemBackdropActive;
    private BackdropService? _backdropService;
    // Set once by FinalizeCloseState and never cleared: the window is gone.
    private bool _isClosed;
    private bool _windowDestroyed;
    private bool _closeStarted;
    private bool _closeCompletionQueued;
    private nint _windowHandle;
    private bool _windowPropertyRegistered;
    private bool _windowReadinessPublished;
    private bool _readinessPublishQueued;
    private bool _settingsChangedAttached;
    private string? _currentPageTag;
    private TaskCompletionSource<bool>? _hostCloseCompletion;
    private bool _hostCloseRequested;
    private Exception? _terminalCloseFailure;

    internal event EventHandler? ReadyForInteraction;

    public MainWindow(INativeBridge nativeBridge)
    {
        InitializeComponent();
        _nativeBridge = nativeBridge;
        Title = Strings.Get("SettingsWindowTitle");
        RootGrid.Language = Strings.DisplayCultureName;
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        TitleBarIcon.Source = ProductIcon.Create(TitleBarIcon.Width);

        var windowHandle = WindowNative.GetWindowHandle(this);
        _windowHandle = windowHandle;
        if (!RegisterSettingsWindow(windowHandle))
        {
            throw new InvalidOperationException("Settings HWND identity marker could not be registered.");
        }

        ConfigureBackdrop();
        if (nativeBridge is NativeBridge bridge && !bridge.AttachSenderWindow(windowHandle))
        {
            UnregisterSettingsWindow();
            throw new InvalidOperationException("Native rejected the settings HWND registration.");
        }

        var windowId = Win32Interop.GetWindowIdFromWindow(windowHandle);
        _appWindow = AppWindow.GetFromWindowId(windowId);
        _appWindow.Closing += AppWindow_Closing;
        ConfigureTitleBar();
        ConfigureWindowBounds(windowHandle, windowId);

        _viewModel = new SettingsViewModel(nativeBridge);
        RootGrid.DataContext = _viewModel;
        // Changes save on their own, so the retry button only shows while a
        // save is waiting; a permanently disabled button reads as broken. The bar
        // itself shows only when the status needs attention.
        void UpdateStatusBar()
        {
            RetryButton.Visibility = _viewModel.CanApply ? Visibility.Visible : Visibility.Collapsed;
            StatusBar.Visibility = _viewModel.HasStatusToShow ? Visibility.Visible : Visibility.Collapsed;
        }
        _viewModel.PropertyChanged += (_, e) =>
        {
            if (string.IsNullOrEmpty(e.PropertyName) ||
                e.PropertyName is nameof(SettingsViewModel.CanApply) or nameof(SettingsViewModel.HasStatusToShow))
                UpdateStatusBar();
        };
        UpdateStatusBar();
        _viewModel.RefreshBridgeStatus();

        _pages = new Dictionary<string, Page>(StringComparer.Ordinal)
        {
            ["applications"] = new ApplicationsPage(_viewModel),
            ["edge"] = new EdgePage(_viewModel),
            ["system"] = new SystemPage(_viewModel),
        };

        RootGrid.ActualThemeChanged += RootGrid_ActualThemeChanged;
        Closed += MainWindow_Closed;
        Navigation.SelectedItem = Navigation.MenuItems[0];
        ShowPage("applications");
        UpdateTitleBarColors();
        UpdateTitleBarLayoutMetrics();

        RootGrid.Loaded += RootGrid_Loaded;
    }

    private void Navigation_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (!_isClosed && args.SelectedItemContainer?.Tag is string tag)
        {
            ShowPage(tag);
        }
    }

    internal Task CloseForHostShutdownAsync()
    {
        if (_terminalCloseFailure is not null) return Task.FromException(_terminalCloseFailure);
        if (_isClosed)
        {
            return Task.CompletedTask;
        }

        _hostCloseCompletion ??= new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        _hostCloseRequested = true;
        if (!_closeStarted)
        {
            try
            {
                // Window.Close() is the WinUI lifetime API. AppWindow exposes
                // Destroy(), but not a Close() method; this enters the same
                // synchronous AppWindow.Closing/save-flush path as the user
                // close button.
                Close();
            }
            catch (Exception exception)
            {
                _hostCloseCompletion.TrySetException(exception);
            }
        }

        return _hostCloseCompletion.Task;
    }

    internal void ActivateExistingWindow()
    {
        if (_isClosed)
        {
            return;
        }

        _appWindow.Show();
        Activate();
    }

    private void ShowPage(string tag)
    {
        if (_isClosed)
        {
            return;
        }

        switch (tag)
        {
            case "applications":
                PageTitle.Text = Strings.Get("Applications");
                PageSubtitle.Text = Strings.Get("ChooseWhichDesktopAppsLedgeCanStow");
                break;
            case "system":
                PageTitle.Text = Strings.Get("System");
                PageSubtitle.Text = Strings.Get("SystemPageSubtitle");
                break;
            default:
                tag = "edge";
                PageTitle.Text = Strings.Get("Edge");
                PageSubtitle.Text = Strings.Get("EdgePageSubtitle");
                break;
        }

        if (string.Equals(_currentPageTag, tag, StringComparison.Ordinal))
        {
            return;
        }

        _currentPageTag = tag;
        ContentFrame.Content = _pages[tag];
        PageScrollViewer.ChangeView(null, 0, null, disableAnimation: true);
    }

    private async void ApplyButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _closeStarted)
        {
            return;
        }

        try
        {
            _autoSaveTimer?.Stop();
            await _viewModel.SaveAsync(_lifetimeCancellation.Token);
        }
        catch (OperationCanceledException) when (_lifetimeCancellation.IsCancellationRequested)
        {
            // Closing the window cancels an in-flight bridge write. There is no
            // visible error to report after the window has already gone away.
        }
    }

    private void RootGrid_ActualThemeChanged(FrameworkElement sender, object args)
    {
        _systemBackdropActive = _backdropService?.IsActive == true;
        ApplyWindowBackground();
        UpdateTitleBarColors();
    }

    private async void RootGrid_Loaded(object sender, RoutedEventArgs args)
    {
        if (_isClosed)
        {
            return;
        }

        AttachXamlRoot();
        _backdropService?.Apply();
        _systemBackdropActive = _backdropService?.IsActive == true;
        ApplyWindowBackground();
        UpdateTitleBarLayoutMetrics();
        UpdatePreferredMinimumSize();
        var cancellationToken = _lifetimeCancellation.Token;
        try
        {
            await _viewModel.LoadAsync(cancellationToken);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            return;
        }

        if (_isClosed || cancellationToken.IsCancellationRequested)
        {
            return;
        }

        AttachAutoSave();

        // Loaded establishes the first layout pass. Native registration already
        // succeeded in the constructor; readiness below is presentation state,
        // not a second registration attempt or a substitute for registration.
        // Yield once more, then use a low-priority dispatcher turn so the
        // activation/layout handoff can settle before publishing readiness.
        // Readiness identifies the explicit HWND/control plane; it intentionally
        // does not require the native visibility transition to have completed.
        await Task.Yield();
        if (_isClosed || cancellationToken.IsCancellationRequested)
        {
            return;
        }

        QueueSettingsWindowReadiness();
        StartBridgeStatusTimer();
        ReadyForInteraction?.Invoke(this, EventArgs.Empty);
    }

    private void AttachAutoSave()
    {
        if (_settingsChangedAttached || _isClosed || _closeStarted)
        {
            return;
        }

        _settingsChangedAttached = true;
        _viewModel.SettingsChanged += ViewModel_SettingsChanged;
    }

    private void ViewModel_SettingsChanged(object? sender, EventArgs args)
    {
        if (_isClosed || _closeStarted || !_settingsChangedAttached)
        {
            return;
        }

        _autoSaveTimer ??= CreateAutoSaveTimer();
        _autoSaveTimer.Stop();
        _autoSaveTimer.Start();
    }

    private DispatcherQueueTimer CreateAutoSaveTimer()
    {
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = AutoSaveDelay;
        timer.IsRepeating = false;
        timer.Tick += AutoSaveTimer_Tick;
        return timer;
    }

    private async void AutoSaveTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        sender.Stop();
        if (_isClosed || _closeStarted)
        {
            return;
        }

        try
        {
            await _viewModel.SaveAsync(_lifetimeCancellation.Token);
        }
        catch (OperationCanceledException) when (_lifetimeCancellation.IsCancellationRequested)
        {
            // Closing the settings window owns cancellation.
        }
    }

    private void QueueSettingsWindowReadiness()
    {
        if (_isClosed || _windowReadinessPublished || _readinessPublishQueued ||
            !_windowPropertyRegistered || _windowHandle == 0)
        {
            return;
        }

        _readinessPublishQueued = true;
        if (DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
            {
                _readinessPublishQueued = false;
                if (!_isClosed)
                {
                    PublishSettingsWindowReadiness();
                }
            }))
        {
            return;
        }

        _readinessPublishQueued = false;
        PublishSettingsWindowReadiness();
    }

    private void AttachXamlRoot()
    {
        var xamlRoot = RootGrid.XamlRoot;
        if (ReferenceEquals(_observedXamlRoot, xamlRoot))
        {
            return;
        }

        if (_observedXamlRoot is not null)
        {
            _observedXamlRoot.Changed -= XamlRoot_Changed;
        }

        _observedXamlRoot = xamlRoot;
        if (_observedXamlRoot is not null)
        {
            _observedXamlRoot.Changed += XamlRoot_Changed;
        }
    }

    private void XamlRoot_Changed(XamlRoot sender, XamlRootChangedEventArgs args)
    {
        // Monitor moves and DPI changes can raise several XamlRoot events in a
        // burst. One queued update produces the same final title-bar metrics.
        if (_titleBarUpdateQueued)
        {
            return;
        }

        _titleBarUpdateQueued = true;
        if (!DispatcherQueue.TryEnqueue(() =>
            {
                try
                {
                    if (_isClosed)
                    {
                        return;
                    }

                    AttachXamlRoot();
                    UpdateTitleBarLayoutMetrics();
                    UpdateTitleBarColors();
                    UpdatePreferredMinimumSize();
                }
                finally
                {
                    _titleBarUpdateQueued = false;
                }
            }))
        {
            _titleBarUpdateQueued = false;
        }
    }

    private void ConfigureWindowBounds(nint windowHandle, WindowId windowId)
    {
        if (_windowConfigured) return;

        // AppWindow.Resize and Move consume physical pixels. Do this before
        // activation so a high-DPI or short work area never shows an oversized
        // first frame and then visibly jumps into place after Loaded.
        var dpi = GetDpiForWindow(windowHandle);
        var scale = dpi == 0 ? 1.0 : dpi / 96.0;
        var displayArea = DisplayArea.GetFromWindowId(windowId, DisplayAreaFallback.Primary);
        var workArea = displayArea.WorkArea;
        var margin = DipToPixels(WorkAreaMarginDip, scale);
        var availableWidth = Math.Max(1, workArea.Width - margin * 2);
        var availableHeight = Math.Max(1, workArea.Height - margin * 2);
        var minimumWidth = Math.Min(DipToPixels(MinimumWidthDip, scale), availableWidth);
        var minimumHeight = Math.Min(DipToPixels(MinimumHeightDip, scale), availableHeight);
        var width = DipToPixels(DefaultWidthDip, scale);
        var height = DipToPixels(DefaultHeightDip, scale);

        width = Math.Max(minimumWidth, Math.Min(width, availableWidth));
        height = Math.Max(minimumHeight, Math.Min(height, availableHeight));
        ConfigureWindowMinimumSize(minimumWidth, minimumHeight);
        _appWindow.Resize(new SizeInt32(width, height));
        _appWindow.Move(new PointInt32(
            workArea.X + Math.Max(0, (workArea.Width - width) / 2),
            workArea.Y + Math.Max(0, (workArea.Height - height) / 2)));
        _windowConfigured = true;
    }

    private void ConfigureWindowMinimumSize(int minimumWidth, int minimumHeight)
    {
        if (_appWindow.Presenter is not OverlappedPresenter presenter)
        {
            presenter = OverlappedPresenter.Create();
            _appWindow.SetPresenter(presenter);
        }

        presenter.PreferredMinimumWidth = minimumWidth;
        presenter.PreferredMinimumHeight = minimumHeight;
    }

    private void UpdatePreferredMinimumSize()
    {
        if (_isClosed)
        {
            return;
        }

        var scale = RootGrid.XamlRoot?.RasterizationScale ?? 1.0;
        var displayArea = DisplayArea.GetFromWindowId(_appWindow.Id, DisplayAreaFallback.Primary);
        var workArea = displayArea.WorkArea;
        var margin = DipToPixels(WorkAreaMarginDip, scale);
        var availableWidth = Math.Max(1, workArea.Width - margin * 2);
        var availableHeight = Math.Max(1, workArea.Height - margin * 2);
        var minimumWidth = Math.Min(DipToPixels(MinimumWidthDip, scale), availableWidth);
        var minimumHeight = Math.Min(DipToPixels(MinimumHeightDip, scale), availableHeight);
        ConfigureWindowMinimumSize(minimumWidth, minimumHeight);
    }

    private void UpdateTitleBarLayoutMetrics()
    {
        var titleBar = _appWindow.TitleBar;
        var scale = RootGrid.XamlRoot?.RasterizationScale ?? 1.0;
        var leftInsetDip = titleBar.LeftInset / scale;
        var rightInsetDip = titleBar.RightInset / scale;
        TitleBarLeftInsetColumn.Width = new GridLength(Math.Max(56, leftInsetDip));
        TitleBarRightInsetColumn.Width = new GridLength(Math.Max(0, rightInsetDip));
    }

    private void UpdateTitleBarColors()
    {
        var titleBar = _appWindow.TitleBar;
        titleBar.ButtonBackgroundColor = Colors.Transparent;
        titleBar.ButtonInactiveBackgroundColor = Colors.Transparent;
        var isLightTheme = RootGrid.ActualTheme == ElementTheme.Light;
        titleBar.ButtonForegroundColor = isLightTheme ? Colors.Black : Colors.White;
        titleBar.ButtonInactiveForegroundColor = isLightTheme
            ? Windows.UI.Color.FromArgb(153, 0, 0, 0)
            : Windows.UI.Color.FromArgb(153, 255, 255, 255);
    }

    private void ConfigureTitleBar()
    {
        try
        {
            // Tall is available in the current Windows App SDK and keeps the
            // custom title-bar content aligned with the system caption buttons.
            _appWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        }
        catch (Exception exception)
        {
            // Older SDK/runtime combinations can omit the option. The custom
            // title bar remains usable with the default height.
            Debug.WriteLine($"Tall title bar unavailable: {exception.Message}");
        }
    }

    private void StartBridgeStatusTimer()
    {
        if (_isClosed || _closeStarted || _bridgeStatusTimer is not null)
        {
            return;
        }

        _bridgeStatusTimer = DispatcherQueue.CreateTimer();
        _bridgeStatusTimer.Interval = TimeSpan.FromSeconds(1);
        _bridgeStatusTimer.IsRepeating = true;
        _bridgeStatusTimer.Tick += BridgeStatusTimer_Tick;
        _bridgeStatusTimer.Start();
    }

    private void BridgeStatusTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (_isClosed || _closeStarted)
        {
            return;
        }

        _viewModel.RefreshBridgeStatus();
    }

    private void AppWindow_Closing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (_isClosed)
        {
            return;
        }

        if (_closeStarted)
        {
            // The first close already owns the bounded flush. A repeated close
            // must not abandon that write or tear down the native registration;
            // keep the HWND alive and let the original completion decide whether
            // the window can close safely.
            args.Cancel = true;
            Debug.WriteLine("Repeated settings close request ignored while save flush is pending.");
            return;
        }

        // AppWindow.Closing is synchronous by design. Cancel the native
        // close request first, keep the HWND alive while the final bridge
        // write completes, then destroy the AppWindow explicitly.
        args.Cancel = true;

        _closeStarted = true;
        _readinessPublishQueued = false;
        _titleBarUpdateQueued = false;

        // Hit testing blocks pointers, not a focused control's keyboard input.
        // Navigation owns every settings page; disabling it also disables its
        // focused descendants. The footer retry handler is gated separately.
        RootGrid.IsHitTestVisible = false;
        Navigation.IsEnabled = false;

        _autoSaveTimer?.Stop();
        _bridgeStatusTimer?.Stop();
        if (_settingsChangedAttached)
        {
            _viewModel.SettingsChanged -= ViewModel_SettingsChanged;
            _settingsChangedAttached = false;
        }

        // Finish on a queued dispatcher turn, never inside this notification.
        // With nothing pending the close flush completes inline, so awaiting it
        // here would run AppWindow.Destroy() re-entrantly inside the framework's
        // own close dispatch, and the teardown that follows then touches a
        // window whose HWND is already gone. That faulted as an access
        // violation (observed exit code 0xC0000005) and left the process alive
        // until Windows Error Reporting finished with it, which in turn made an
        // immediate "open settings again" hit a companion that still held the
        // single-instance mutex.
        QueueCloseCompletion();
    }

    private void QueueCloseCompletion()
    {
        if (_closeCompletionQueued || _isClosed)
        {
            return;
        }

        _closeCompletionQueued = true;
        if (DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Normal, () =>
            {
                _closeCompletionQueued = false;
                _ = CompleteCloseAsync();
            }))
        {
            return;
        }

        _closeCompletionQueued = false;
        _ = CompleteCloseAsync();
    }

    private async Task CompleteCloseAsync()
    {
        string? closeFailure = null;
        try
        {
            using var closeCancellation =
                CancellationTokenSource.CreateLinkedTokenSource(_lifetimeCancellation.Token);
            closeCancellation.CancelAfter(TimeSpan.FromSeconds(2));
            if (!await _viewModel.FlushPendingSaveAsync(closeCancellation.Token))
            {
                closeFailure = _viewModel.StatusMessage;
            }
        }
        catch (OperationCanceledException)
        {
            Debug.WriteLine("Settings save flush was cancelled while closing.");
            closeFailure = Strings.Get("SavingTimedOutOrWasCanceled");
        }
        catch (Exception exception)
        {
            Debug.WriteLine($"Settings save flush failed while closing: {exception}");
            closeFailure = exception.Message;
        }

        if (_isClosed)
        {
            return;
        }
        if (closeFailure is not null)
        {
            RestoreAfterFailedClose(closeFailure);
            return;
        }

        try
        {
            if (_nativeBridge is NativeBridge registrar && !await registrar.DetachSenderWindowAsync())
            {
                RestoreAfterFailedClose(Strings.Get("SettingsCouldNotDisconnectTryClosingAgain"));
                return;
            }
        }
        catch (Exception exception)
        {
            RestoreAfterFailedClose(exception.Message);
            return;
        }

        try
        {
            // Do Ledge's own teardown while the window and its XAML tree are
            // still alive (unsubscribe, dispose the Composition backdrop,
            // release the bridge), then destroy the window last. Touching any
            // of that after the HWND is gone faulted inside coreclr
            // (0xC0000005, fixed offset, every close - Windows Error Reporting
            // then kept the process alive for ~10 s).
            FinalizeCloseState();
            _appWindow.Destroy();
            CompleteHostClose();
        }
        catch (Exception exception)
        {
            Debug.WriteLine($"Settings AppWindow destroy failed after close flush: {exception}");
            // Teardown is irreversible. Never revive pages whose bridge,
            // subscriptions or backdrop have already been shut down.
            _terminalCloseFailure = exception;
            _hostCloseCompletion?.TrySetException(exception);
            StartupDiagnostics.RecordException("settings-close-teardown", exception);
            if (!_windowDestroyed)
            {
                try { _viewModel.ReportTerminalCloseFailure(Strings.Get("TheSettingsWindowCouldNotCloseRestart")); }
                catch (Exception reportFailure) { StartupDiagnostics.RecordException("settings-close-report", reportFailure); }
            }
        }

    }

    private void RestoreAfterFailedClose(string reason)
    {
        _closeStarted = false;
        RootGrid.IsHitTestVisible = true;
        Navigation.IsEnabled = true;
        AttachAutoSave();
        _bridgeStatusTimer?.Start();
        QueueSettingsWindowReadiness();
        if (_hostCloseRequested)
        {
            _hostCloseRequested = false;
            _hostCloseCompletion?.TrySetException(
                new InvalidOperationException($"Settings close flush failed: {reason}"));
        }
        _hostCloseCompletion = null;
        _viewModel.ReportCloseFailure(reason);
    }

    private void MainWindow_Closed(object sender, WindowEventArgs args)
    {
        _windowDestroyed = true;
        // AppWindow.Closing normally intercepts user-initiated close requests.
        // Keep this as an idempotent safety net for destruction initiated by
        // the host or by a process-level shutdown path.
        if (!_isClosed)
        {
            // This HWND is already destroyed. Cleanup is a safety net only;
            // it must not synchronously wait behind a bridge command on UI.
            if (_nativeBridge is NativeBridge registrar) _ = registrar.DetachSenderWindowAsync();
            FinalizeCloseState();
        }

        CompleteHostClose();
    }

    private void CompleteHostClose()
    {
        _hostCloseCompletion?.TrySetResult(true);
    }

    private void FinalizeCloseState()
    {
        if (_isClosed)
        {
            return;
        }

        _isClosed = true;
        _readinessPublishQueued = false;
        _titleBarUpdateQueued = false;
        _viewModel.StopRetries();
        _lifetimeCancellation.Cancel();
        _nativeBridge.Shutdown();
        UnregisterSettingsWindow();

        _appWindow.Closing -= AppWindow_Closing;
        if (_settingsChangedAttached)
        {
            _viewModel.SettingsChanged -= ViewModel_SettingsChanged;
            _settingsChangedAttached = false;
        }
        RootGrid.ActualThemeChanged -= RootGrid_ActualThemeChanged;
        RootGrid.Loaded -= RootGrid_Loaded;
        Navigation.SelectionChanged -= Navigation_SelectionChanged;

        _bridgeStatusTimer?.Stop();
        if (_bridgeStatusTimer is not null)
        {
            _bridgeStatusTimer.Tick -= BridgeStatusTimer_Tick;
            _bridgeStatusTimer = null;
        }

        if (_autoSaveTimer is not null)
        {
            _autoSaveTimer.Stop();
            _autoSaveTimer.Tick -= AutoSaveTimer_Tick;
            _autoSaveTimer = null;
        }

        if (_observedXamlRoot is not null)
        {
            _observedXamlRoot.Changed -= XamlRoot_Changed;
            _observedXamlRoot = null;
        }

        DisposeBackdrop();
    }

    // Idempotent: the normal close path releases the backing material before
    // Destroy(), and the Closed safety net calls this again for a window torn
    // down by the host.
    private void DisposeBackdrop()
    {
        _backdropService?.Dispose();
        _backdropService = null;
    }

    private void ConfigureBackdrop()
    {
        _backdropService = new BackdropService(this, RootGrid);
        // Do not attach a system backdrop from the Window constructor. The
        // XAML tree is not loaded yet at that point, which can produce a
        // white/transparent first frame and a visible material rebind. The
        // first Loaded pass is the stable lifecycle boundary for Mica.
        _systemBackdropActive = false;
        ApplyWindowBackground();
    }

    private void ApplyWindowBackground()
    {
        // System backdrops are optional. Keep the fallback opaque, while the
        // active material gets a restrained translucent veil in the root gaps.
        var color = RootGrid.ActualTheme == ElementTheme.Light
            ? Windows.UI.Color.FromArgb(_systemBackdropActive ? BackdropVeilAlpha : (byte)255, 244, 246, 248)
            : Windows.UI.Color.FromArgb(_systemBackdropActive ? BackdropVeilAlpha : (byte)255, 27, 31, 37);
        RootGrid.Background = new SolidColorBrush(color);
    }

    private static int DipToPixels(double value, double scale) =>
        Math.Max(1, (int)Math.Round(value * scale));

    private bool RegisterSettingsWindow(nint windowHandle)
    {
        if (windowHandle == 0)
        {
            Debug.WriteLine("Ledge settings HWND is unavailable; Native registration cannot proceed.");
            return false;
        }

        if (!SetPropW(windowHandle, SettingsWindowPropertyName, SettingsWindowPropertyMarker))
        {
            Debug.WriteLine($"SetPropW(settings HWND registration) failed: {Marshal.GetLastWin32Error()}");
            return false;
        }

        if (GetPropW(windowHandle, SettingsWindowPropertyName) != SettingsWindowPropertyMarker)
        {
            Debug.WriteLine("SetPropW(settings HWND registration) did not publish the expected marker.");
            RemovePropW(windowHandle, SettingsWindowPropertyName);
            return false;
        }

        _windowPropertyRegistered = true;
        return true;
    }

    private void UnregisterSettingsWindow()
    {
        if (!_windowPropertyRegistered || _windowHandle == 0)
        {
            _windowPropertyRegistered = false;
            _windowHandle = 0;
            return;
        }

        var windowHandle = _windowHandle;
        _windowPropertyRegistered = false;
        _windowHandle = 0;

        if (_windowReadinessPublished)
        {
            RemovePropW(windowHandle, SettingsWindowReadinessPropertyName);
            if (IsWindow(windowHandle) != 0 &&
                GetPropW(windowHandle, SettingsWindowReadinessPropertyName) != nint.Zero)
            {
                Debug.WriteLine("RemovePropW(settings HWND readiness) did not clear the marker.");
            }
            _windowReadinessPublished = false;
        }
        RemovePropW(windowHandle, SettingsWindowPropertyName);
        if (IsWindow(windowHandle) != 0 &&
            GetPropW(windowHandle, SettingsWindowPropertyName) != nint.Zero)
        {
            Debug.WriteLine("RemovePropW(settings HWND registration) did not clear the marker.");
        }
    }

    private void PublishSettingsWindowReadiness()
    {
        if (!_windowPropertyRegistered || _windowReadinessPublished || _windowHandle == 0)
        {
            return;
        }

        if (!SetPropW(_windowHandle, SettingsWindowReadinessPropertyName,
                      SettingsWindowReadinessMarker))
        {
            Debug.WriteLine($"SetPropW(settings HWND readiness) failed: {Marshal.GetLastWin32Error()}");
            return;
        }

        if (GetPropW(_windowHandle, SettingsWindowReadinessPropertyName) !=
            SettingsWindowReadinessMarker)
        {
            Debug.WriteLine("SetPropW(settings HWND readiness) did not publish the expected marker.");
            RemovePropW(_windowHandle, SettingsWindowReadinessPropertyName);
            return;
        }

        _windowReadinessPublished = true;
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetDpiForWindow(nint hwnd);

    [DllImport("user32.dll", EntryPoint = "IsWindow", ExactSpelling = true)]
    private static extern int IsWindow(nint hWnd);

    [DllImport("user32.dll", EntryPoint = "SetPropW", ExactSpelling = true,
        CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetPropW(nint hWnd, string lpString, nint hData);

    [DllImport("user32.dll", EntryPoint = "GetPropW", ExactSpelling = true,
        CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint GetPropW(nint hWnd, string lpString);

    [DllImport("user32.dll", EntryPoint = "RemovePropW", ExactSpelling = true,
        CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint RemovePropW(nint hWnd, string lpString);

}
