using Ledge.Settings.Bridge;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using System.Globalization;

namespace Ledge.Settings;

public partial class App : Application
{
    public static MainWindow? MainAppWindow { get; private set; }

    private NativeRuntimeHost? _nativeRuntime;
    private Window? _lifetimeWindow;
    private Microsoft.UI.Windowing.AppWindow? _lifetimeAppWindow;
    private bool _validateRuntime;
    private int _runtimeValidationStage;
    private readonly NativeRuntimeShutdownGate _shutdownGate = new();

    public App()
    {
        UnhandledException += App_UnhandledException;
        try
        {
            var launch = NativeLaunchOptions.Parse(Environment.GetCommandLineArgs());
            Strings.Configure(Strings.ReadPersistedLanguage(NativeBridge.ResolveConfigPath(launch.ConfigPath)));
            StartupDiagnostics.EnsureResourceClosure();
            InitializeComponent();
        }
        catch (Exception exception)
        {
            StartupDiagnostics.RecordException("application-initialize", exception);
            StartupDiagnostics.ShowStartupError(
                Strings.Format("LedgeCouldNotInitializeNNN", exception.Message) +
                Strings.Get("DiagnosticsWereWrittenToLOCALAPPDATALedgeLedge"));
            throw;
        }
    }

    private static void App_UnhandledException(object sender,
                                                Microsoft.UI.Xaml.UnhandledExceptionEventArgs args)
    {
        args.Handled = false;
        StartupDiagnostics.RecordException("unhandled-xaml-exception", args.Exception);
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var launch = NativeLaunchOptions.Parse(Environment.GetCommandLineArgs());
        StartupDiagnostics.ConfigureValidationDirectory(launch.ValidateRuntime, launch.ConfigPath);
        if (launch.ValidateStartup && !launch.ValidateRuntime)
        {
            // This flag intentionally validates only WinUI resource loading. It
            // must not claim that the native tray/runtime was initialized.
            StartupDiagnostics.RecordEvent(
                "startup-validation",
                "WinUI startup validation completed after resource preflight and InitializeComponent; native runtime was not started.");
            Environment.ExitCode = 0;
            Environment.Exit(0);
            return;
        }

        if (_nativeRuntime is not null)
        {
            MainAppWindow?.ActivateExistingWindow();
            return;
        }

        try
        {
            _validateRuntime = launch.ValidateRuntime;
            var dispatcherQueue = DispatcherQueue.GetForCurrentThread()
                ?? throw new InvalidOperationException("WinUI dispatcher queue is unavailable.");
            _nativeRuntime = new NativeRuntimeHost(launch.ConfigPath, dispatcherQueue);
            _nativeRuntime.EventReceived += NativeRuntime_EventReceived;
            _nativeRuntime.RunCompleted += NativeRuntime_RunCompleted;
            _nativeRuntime.Start();
            CreateLifetimeWindow();
            _ = StartNativeRuntimeAsync(launch);
        }
        catch (Exception exception)
        {
            _ = HandleRuntimeStartupFailureAsync(exception, launch.ValidateRuntime);
        }
    }

    private async Task StartNativeRuntimeAsync(NativeLaunchOptions launch)
    {
        try
        {
            if (_nativeRuntime is null)
            {
                throw new InvalidOperationException("Native runtime host was not created.");
            }

            var ready = await _nativeRuntime.WaitUntilReadyAsync(TimeSpan.FromSeconds(15))
                .ConfigureAwait(true);
            var startupDecision = NativeRuntimeStartupPolicy.Decide(ready, _nativeRuntime.State);
            if (startupDecision == NativeRuntimeStartupDecision.CompletedBeforeReady)
            {
                // RunCompleted is dispatched separately and may run before or
                // after this continuation. The terminal state is authoritative:
                // duplicate --settings forwarding and other clean early exits
                // must not be reported as readiness failures.
                StartupDiagnostics.RecordEvent(
                    "native-runtime-completed-before-ready",
                    $"Native runtime completed before readiness; state={_nativeRuntime.State}");
                return;
            }

            if (startupDecision == NativeRuntimeStartupDecision.Failed)
            {
                throw new TimeoutException("LedgeNative.dll did not publish its native message window.");
            }

            StartupDiagnostics.RecordEvent(
                "native-runtime-ready",
                $"Embedded native runtime ready; messageWindow=0x{_nativeRuntime.MessageWindowHandle.ToInt64():X}; " +
                $"configPath={_nativeRuntime.ConfigPath}; validation={launch.ValidateRuntime}");

            if (launch.OpenSettings || launch.ValidateRuntime)
            {
                // Opening Settings is still a native request. This exercises
                // the same callback/dispatcher path used by the tray and hotkey.
                if (!_nativeRuntime.RequestSettings())
                {
                    throw new InvalidOperationException("LedgeNative.dll rejected the initial settings request.");
                }
            }
        }
        catch (Exception exception)
        {
            await HandleRuntimeStartupFailureAsync(exception, launch.ValidateRuntime).ConfigureAwait(true);
        }
    }

    private void NativeRuntime_RunCompleted(object? sender, NativeRuntimeResult result)
    {
        StartupDiagnostics.RecordEvent("native-run-completed", $"result={result.Result}; state={result.State}");
        if (ShutdownStarted)
        {
            return;
        }

        if (_validateRuntime)
        {
            _ = FailRuntimeValidationAsync("native runtime completed before validation finished");
            return;
        }

        // Native may stop from its tray/update path without synchronously
        // waiting on WinUI. RunCompleted is the worker-completion boundary;
        // NativeStopped above is only an informational callback.
        _ = ExitAfterNativeRunAsync(result);
    }

    private async Task ExitAfterNativeRunAsync(NativeRuntimeResult result)
    {
        if (!TryBeginShutdown())
        {
            return;
        }
        if (MainAppWindow is { } window)
        {
            await window.CloseForHostShutdownAsync().ConfigureAwait(true);
        }

        // RunCompleted is raised only after Run returned. The shared shutdown
        // helper joins before destroying the opaque native handle; a bounded
        // StopAsync timeout is only diagnostic and is followed by WaitForExitAsync.
        var stopResult = await ShutdownNativeRuntimeAsync().ConfigureAwait(true);
        Environment.ExitCode = stopResult.Result == NativeRuntimeHostResult.Ok &&
                               result.Result == NativeRuntimeHostResult.Ok ? 0 : 1;
        Environment.Exit(Environment.ExitCode);
    }

    private void NativeRuntime_EventReceived(object? sender, NativeRuntimeEventArgs args)
    {
        if (ShutdownStarted)
        {
            return;
        }

        StartupDiagnostics.RecordEvent(
            $"native-event-{args.Event}",
            string.IsNullOrWhiteSpace(args.Message) ? "native callback received" : args.Message);

        switch (args.Event)
        {
            case NativeRuntimeEvent.SettingsRequested:
                OpenSettingsWindow();
                break;
            case NativeRuntimeEvent.NativeStopped:
                // Informational only. Process exit is gated by RunCompleted,
                // after the blocking native loop has actually returned.
                StartupDiagnostics.RecordEvent("native-runtime-stopped", args.Message);
                break;
            case NativeRuntimeEvent.SettingsCloseRequested:
                _ = CloseSettingsForNativeRequestAsync();
                break;
            case NativeRuntimeEvent.Error:
                StartupDiagnostics.RecordEvent("native-runtime-error", args.Message);
                break;
        }
    }

    private async Task CloseSettingsForNativeRequestAsync()
    {
        if (MainAppWindow is not { } window)
        {
            StartupDiagnostics.RecordEvent("settings-close-requested",
                "Native requested settings close, but no settings HWND is active.");
            return;
        }

        try
        {
            // This is a callback-to-dispatcher handoff only. The settings
            // window flushes its pending save and unregisters its exact HWND;
            // native cleanup remains owned by RunCompleted/StopAsync.
            await window.CloseForHostShutdownAsync().ConfigureAwait(true);
        }
        catch (Exception exception)
        {
            StartupDiagnostics.RecordException("settings-close-requested", exception);
        }
    }

    private async void OpenSettingsWindow()
    {
        if (ShutdownStarted || _nativeRuntime is null)
        {
            return;
        }

        if (MainAppWindow is { } existingWindow)
        {
            existingWindow.ActivateExistingWindow();
            return;
        }

        // Only a committed Native configuration selects the next window's language.
        // Keep the current window stable while the new preference is saving.
        Strings.Configure(Strings.ReadPersistedLanguage(_nativeRuntime.ConfigPath));
        foreach (var resource in Strings.GetAll()) Resources[resource.Key] = resource.Value;
        var bridge = new NativeBridge(_nativeRuntime);
        MainWindow? window = null;
        try
        {
            window = new MainWindow(bridge);
            MainAppWindow = window;
            window.ReadyForInteraction += SettingsWindow_ReadyForInteraction;
            window.Closed += SettingsWindow_Closed;
            window.Activate();
        }
        catch (Exception exception)
        {
            // Activate() can throw after the window was published. Drop it, or
            // every later request would re-activate a window whose bridge is shut down.
            if (window is not null) DetachSettingsWindow(window);
            try { await bridge.DetachSenderWindowAsync(); }
            catch (Exception cleanupFailure) { StartupDiagnostics.RecordException("settings-open-cleanup", cleanupFailure); }
            finally { bridge.Shutdown(); }
            StartupDiagnostics.RecordException("settings-window-open", exception);
            if (_validateRuntime)
            {
                _ = FailRuntimeValidationAsync($"settings window open failed: {exception.Message}");
            }
        }
    }

    private void SettingsWindow_ReadyForInteraction(object? sender, EventArgs args)
    {
        if (!_validateRuntime || sender is not MainWindow window || ShutdownStarted)
        {
            return;
        }

        if (_runtimeValidationStage == 0)
        {
            _runtimeValidationStage = 1;
            _ = RunFirstCloseStepAsync(window);
        }
        else if (_runtimeValidationStage == 2)
        {
            _runtimeValidationStage = 3;
            _ = CompleteRuntimeValidationAsync(window);
        }
    }

    private async Task RunFirstCloseStepAsync(MainWindow window)
    {
        await Task.Delay(250).ConfigureAwait(true);
        if (!ShutdownStarted && ReferenceEquals(MainAppWindow, window))
        {
            await window.CloseForHostShutdownAsync().ConfigureAwait(true);
        }
    }

    private void DetachSettingsWindow(MainWindow window)
    {
        window.ReadyForInteraction -= SettingsWindow_ReadyForInteraction;
        window.Closed -= SettingsWindow_Closed;
        if (ReferenceEquals(MainAppWindow, window))
        {
            MainAppWindow = null;
        }
    }

    private void SettingsWindow_Closed(object sender, WindowEventArgs args)
    {
        if (sender is MainWindow window)
        {
            DetachSettingsWindow(window);
        }

        if (_validateRuntime && _runtimeValidationStage == 1 && !ShutdownStarted)
        {
            _runtimeValidationStage = 2;
            if (_nativeRuntime?.RequestSettings() != true)
            {
                _ = FailRuntimeValidationAsync("native runtime rejected settings reopen request");
            }
        }
    }

    private async Task CompleteRuntimeValidationAsync(MainWindow window)
    {
        await Task.Delay(250).ConfigureAwait(true);
        if (!TryBeginShutdown())
        {
            return;
        }

        try
        {
            await window.CloseForHostShutdownAsync().ConfigureAwait(true);
            var result = await ShutdownNativeRuntimeAsync().ConfigureAwait(true);
            StartupDiagnostics.WriteRuntimeValidationReport(new RuntimeValidationReport(
                Success: result.Result == NativeRuntimeHostResult.Ok,
                Stage: "tray-init-settings-open-close-reopen-safe-exit",
                Error: result.Result == NativeRuntimeHostResult.Ok
                    ? null
                    : result.Message ?? "native runtime stop failed",
                NativeState: result.State.ToString()));
            Environment.ExitCode = result.Result == NativeRuntimeHostResult.Ok ? 0 : 1;
            Environment.Exit(Environment.ExitCode);
        }
        catch (Exception exception)
        {
            await FailRuntimeValidationOwnedAsync(exception.Message).ConfigureAwait(true);
        }
    }

    private async Task FailRuntimeValidationAsync(string message)
    {
        if (!TryBeginShutdown())
        {
            return;
        }

        await FailRuntimeValidationOwnedAsync(message).ConfigureAwait(true);
    }

    private async Task FailRuntimeValidationOwnedAsync(string message)
    {
        StartupDiagnostics.RecordEvent("runtime-validation-failed", message);
        StartupDiagnostics.WriteRuntimeValidationReport(new RuntimeValidationReport(
            Success: false,
            Stage: "tray-init-settings-open-close-reopen-safe-exit",
            Error: message,
            NativeState: _nativeRuntime?.State.ToString()));
        await ShutdownNativeRuntimeAsync().ConfigureAwait(true);
        Environment.ExitCode = 1;
        Environment.Exit(1);
    }

    private async Task<NativeRuntimeResult> ShutdownNativeRuntimeAsync()
    {
        var runtime = _nativeRuntime;
        if (runtime is null)
        {
            _lifetimeAppWindow?.Hide();
            return new NativeRuntimeResult(NativeRuntimeHostResult.Ok, NativeRuntimeState.Destroyed);
        }

        var result = await runtime.StopAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(true);
        if (result.Result == NativeRuntimeHostResult.Timeout)
        {
            StartupDiagnostics.RecordEvent("native-runtime-stop-timeout",
                "Native worker did not join before the bounded deadline; waiting for the real completion barrier.");
            result = await runtime.WaitForExitAsync().ConfigureAwait(true);
        }

        runtime.Dispose();
        _lifetimeAppWindow?.Hide();
        return result;
    }

    private async Task HandleRuntimeStartupFailureAsync(Exception exception, bool validation)
    {
        // RunCompleted and the readiness continuation are separate dispatcher
        // paths. Whichever path claims shutdown first owns StopAsync/Dispose;
        // the other path must become a no-op.
        if (!TryBeginShutdown())
        {
            return;
        }

        StartupDiagnostics.RecordException("native-runtime-start", exception);
        await ShutdownNativeRuntimeAsync().ConfigureAwait(true);

        if (validation)
        {
            StartupDiagnostics.WriteRuntimeValidationReport(new RuntimeValidationReport(
                Success: false,
                Stage: "native-runtime-start",
                Error: exception.Message,
                NativeState: _nativeRuntime?.State.ToString()));
            Environment.ExitCode = 1;
            Environment.Exit(1);
            return;
        }

        StartupDiagnostics.ShowStartupError(
            Strings.Format("LedgeNativeCouldNotStartNN", exception.Message) +
            Strings.Get("DiagnosticsWereWrittenToLOCALAPPDATALedgeLedge"));
        Environment.ExitCode = 1;
        Environment.Exit(1);
    }

    private bool ShutdownStarted => _shutdownGate.IsClaimed;

    private bool TryBeginShutdown() => _shutdownGate.TryClaim();

    private void CreateLifetimeWindow()
    {
        _lifetimeWindow = new Window { Title = "Ledge" };
        var handle = WinRT.Interop.WindowNative.GetWindowHandle(_lifetimeWindow);
        var id = Microsoft.UI.Win32Interop.GetWindowIdFromWindow(handle);
        _lifetimeAppWindow = Microsoft.UI.Windowing.AppWindow.GetFromWindowId(id);
        _lifetimeAppWindow.Hide();
        StartupDiagnostics.RecordEvent("host-lifetime-window", $"hidden HWND=0x{handle.ToInt64():X}, windowId={id.Value}");
    }

    private sealed record NativeLaunchOptions(
        string? ConfigPath,
        bool ValidateStartup,
        bool ValidateRuntime,
        bool OpenSettings)
    {
        public static NativeLaunchOptions Parse(string[] args)
        {
            string? configPath = null;
            var validateStartup = false;
            var validateRuntime = false;
            var openSettings = false;
            for (var index = 1; index < args.Length; index++)
            {
                if (string.Equals(args[index], "--validate-startup", StringComparison.OrdinalIgnoreCase))
                {
                    validateStartup = true;
                    continue;
                }

                if (string.Equals(args[index], "--validate-runtime", StringComparison.OrdinalIgnoreCase))
                {
                    validateRuntime = true;
                    continue;
                }

                if (string.Equals(args[index], "--settings", StringComparison.OrdinalIgnoreCase))
                {
                    openSettings = true;
                    continue;
                }

                if (string.Equals(args[index], "--background", StringComparison.OrdinalIgnoreCase))
                {
                    openSettings = false;
                    continue;
                }

                if (string.Equals(args[index], "--config", StringComparison.OrdinalIgnoreCase) &&
                    index + 1 < args.Length)
                {
                    configPath = args[++index];
                }
            }

            return new NativeLaunchOptions(configPath, validateStartup, validateRuntime, openSettings);
        }
    }

    private sealed record RuntimeValidationReport(
        bool Success,
        string Stage,
        string? Error,
        string? NativeState);
}
