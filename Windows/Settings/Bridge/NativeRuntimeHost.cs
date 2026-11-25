using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;

namespace Ledge.Settings.Bridge;

/// <summary>
/// Owns the in-process LedgeNative.dll handle and its dedicated native loop
/// thread. Callbacks are never allowed to touch WinUI directly.
/// </summary>
public sealed class NativeRuntimeHost : IDisposable, INativeRuntimeEndpoint
{
    private const string NativeDll = "LedgeNative.dll";
    private const int DefaultStopTimeoutMilliseconds = 5000;
    private const int ReadyPollMilliseconds = 20;

    private readonly object _gate = new();
    private readonly DispatcherQueue _dispatcherQueue;
    private readonly string _configPath;
    private readonly NativeEventCallback _callback;
    private readonly NativeRuntimeLifecycle _lifecycle = new();
    private readonly NativeRuntimeCompletionBarrier _runCompletion = new();
    private NativeHostCallbacks _callbacks;
    private nint _handle;
    private nint _messageWindowHandle;
    private Thread? _nativeThread;
    private bool _disposed;
    private bool _stopRequestAccepted;

    public NativeRuntimeHost(string? configPath, DispatcherQueue dispatcherQueue)
    {
        _configPath = ResolveConfigPath(configPath);
        _dispatcherQueue = dispatcherQueue;
        _callback = OnNativeEvent;
    }

    public string ConfigPath => _configPath;

    public NativeRuntimeState State
    {
        get { lock (_gate) return _lifecycle.State; }
    }

    public nint MessageWindowHandle
    {
        get { lock (_gate) return _messageWindowHandle; }
    }

    public bool IsRunning
    {
        get
        {
            lock (_gate)
            {
                return IsRuntimeLive();
            }
        }
    }

    /// <summary>
    /// Reads the native settings-open gate without discovering or guessing a window.
    /// The native side owns the authoritative state for update/maintenance gating.
    /// </summary>
    public bool IsSettingsOpen
    {
        get
        {
            lock (_gate)
            {
                return !_disposed && _handle != 0 && NativeApi.IsSettingsOpen(_handle) != 0;
            }
        }
    }

    public event EventHandler<NativeRuntimeEventArgs>? EventReceived;
    public event EventHandler<NativeRuntimeResult>? RunCompleted;

    public void Start()
    {
        lock (_gate)
        {
            ThrowIfDisposed();
            if (!_lifecycle.TryStart())
            {
                throw new InvalidOperationException($"Native runtime cannot start from state {State}.");
            }

            try
            {
                var abiVersion = NativeApi.GetAbiVersion();
                if (abiVersion != NativeApi.AbiVersion)
                {
                    throw new InvalidOperationException(
                        $"LedgeNative.dll ABI mismatch: expected {NativeApi.AbiVersion}, got {abiVersion}.");
                }

                var nativeThread = new Thread(RunNativeLoop)
                {
                    IsBackground = false,
                    Name = "Ledge Native Runtime",
                };
                // Native taskbar initialization requires STA on this message-loop thread.
                // The separate UI Automation collection worker remains MTA.
                if (OperatingSystem.IsWindows())
                {
                    nativeThread.SetApartmentState(ApartmentState.STA);
                }

                _callbacks = new NativeHostCallbacks
                {
                    StructSize = (uint)Marshal.SizeOf<NativeHostCallbacks>(),
                    UserData = 0,
                    OnEvent = _callback,
                };
                _handle = NativeApi.Create(ref _callbacks, _configPath);
                if (_handle == 0)
                {
                    throw new InvalidOperationException("LedgeNative.dll refused to create the embedded runtime.");
                }

                nativeThread.Start();
                // Publish only a successfully started thread. Start failures
                // must not leave cleanup waiting on a producer that never ran.
                _nativeThread = nativeThread;
            }
            catch
            {
                _lifecycle.MarkFailed();
                throw;
            }
        }
    }

    public async Task<bool> WaitUntilReadyAsync(TimeSpan timeout,
                                                 CancellationToken cancellationToken = default)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            cancellationToken.ThrowIfCancellationRequested();
            nint handle;
            lock (_gate)
            {
                if (_lifecycle.State is NativeRuntimeState.Failed or NativeRuntimeState.Stopped or
                    NativeRuntimeState.Destroyed || _handle == 0)
                {
                    return false;
                }

                handle = _handle;
                var messageWindow = NativeApi.GetMessageWindow(handle);
                if (messageWindow != 0)
                {
                    _messageWindowHandle = messageWindow;
                    // A stop requested during startup wins: Starting -> StopRequested
                    // makes MarkRunning refuse, and the runtime is on its way out.
                    _lifecycle.MarkRunning();
                    return _lifecycle.State == NativeRuntimeState.Running;
                }
            }

            await Task.Delay(ReadyPollMilliseconds, cancellationToken).ConfigureAwait(false);
        }

        return false;
    }

    /// <summary>
    /// Waits for the native Run call to return and then performs the existing
    /// join-and-destroy completion path. This is intentionally unbounded: a
    /// prior StopAsync timeout is only a diagnostic deadline, not permission
    /// to abandon the native handle or lose the late completion.
    /// </summary>
    public async Task<NativeRuntimeResult> WaitForExitAsync()
    {
        return await CompleteStoppedRunAsync(_runCompletion.WaitAsync()).ConfigureAwait(false);
    }

    public bool RequestSettings() => InvokeRequest(NativeApi.RequestSettings);

    public bool RegisterSettingsWindow(nint windowHandle, uint processId)
    {
        if (windowHandle == 0 || processId == 0)
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed || _handle == 0 || !IsRuntimeLive())
            {
                return false;
            }

            return NativeApi.RegisterSettingsWindow(_handle, windowHandle, processId) == NativeResult.Ok;
        }
    }

    public bool UnregisterSettingsWindow(nint windowHandle, uint processId)
    {
        if (windowHandle == 0 || processId == 0)
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed || _handle == 0 || !IsRuntimeLive())
            {
                return false;
            }

            return NativeApi.UnregisterSettingsWindow(_handle, windowHandle, processId) == NativeResult.Ok;
        }
    }

    public async Task<NativeRuntimeResult> StopAsync(
        TimeSpan? timeout = null,
        CancellationToken cancellationToken = default)
    {
        var deadline = DateTime.UtcNow + (timeout ?? TimeSpan.FromMilliseconds(DefaultStopTimeoutMilliseconds));
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            Task<NativeRuntimeResult> completion;
            lock (_gate)
            {
                if (_disposed || _lifecycle.State == NativeRuntimeState.Destroyed ||
                    _lifecycle.State == NativeRuntimeState.Created ||
                    (_lifecycle.State == NativeRuntimeState.Failed && _nativeThread is null))
                {
                    return new NativeRuntimeResult(NativeRuntimeHostResult.Ok, _lifecycle.State);
                }

                completion = _runCompletion.WaitAsync();
                if (_lifecycle.State != NativeRuntimeState.Failed &&
                    !_stopRequestAccepted && _handle != 0)
                {
                    var requestResult = NativeApi.RequestStop(_handle);
                    if (requestResult is NativeResult.Ok or NativeResult.Stopping)
                    {
                        _stopRequestAccepted = true;
                        _lifecycle.TryRequestStop();
                    }
                }
            }

            if (completion.IsCompleted)
            {
                return await CompleteStoppedRunAsync(completion).ConfigureAwait(false);
            }

            if (DateTime.UtcNow >= deadline)
            {
                // Fail closed. The native thread remains alive and owns the
                // handle; there is deliberately no force-termination fallback.
                return new NativeRuntimeResult(NativeRuntimeHostResult.Timeout, State,
                    "Native runtime did not stop before the bounded deadline.");
            }

            await Task.Delay(ReadyPollMilliseconds, cancellationToken).ConfigureAwait(false);
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }

            if (IsRuntimeLive())
            {
                throw new InvalidOperationException("StopAsync must complete before disposing the native runtime.");
            }

            if (_handle != 0)
            {
                NativeApi.Destroy(_handle);
                _handle = 0;
            }

            _messageWindowHandle = 0;
            _lifecycle.TryDestroy();
            _disposed = true;
        }
    }

    private async Task<NativeRuntimeResult> CompleteStoppedRunAsync(
        Task<NativeRuntimeResult> completion)
    {
        var result = await completion.ConfigureAwait(false);
        Thread? nativeThread;
        lock (_gate)
        {
            nativeThread = _nativeThread;
        }

        // RunNativeLoop completes only after the blocking native Run call has
        // returned. Join is still required before destroying the opaque handle.
        if (nativeThread is not null && nativeThread != Thread.CurrentThread)
        {
            nativeThread.Join();
        }

        lock (_gate)
        {
            if (_handle != 0)
            {
                NativeApi.Destroy(_handle);
                _handle = 0;
            }

            _messageWindowHandle = 0;
            _lifecycle.TryDestroy();
        }

        return result;
    }

    private void RunNativeLoop()
    {
        NativeRuntimeResult result;
        try
        {
            var nativeResult = NativeApi.Run(ReadHandle());
            lock (_gate)
            {
                if (nativeResult == NativeResult.Ok)
                {
                    _lifecycle.MarkStopped();
                }
                else
                {
                    _lifecycle.MarkFailed();
                }

                result = new NativeRuntimeResult(MapResult(nativeResult), _lifecycle.State);
            }
        }
        catch (Exception exception)
        {
            lock (_gate)
            {
                _lifecycle.MarkFailed();
                result = new NativeRuntimeResult(NativeRuntimeHostResult.InternalError,
                    _lifecycle.State, exception.Message);
            }
        }

        // The native stopped callback is dispatched by OnNativeEvent before
        // Run returns. Publish completion only now, after the blocking call has
        // returned; the completion path joins before destroying the handle.
        _runCompletion.TrySetResult(result);
        Dispatch(() => RunCompleted?.Invoke(this, result));
    }

    private nint ReadHandle()
    {
        lock (_gate)
        {
            return _handle;
        }
    }

    private bool InvokeRequest(Func<nint, NativeResult> request)
    {
        lock (_gate)
        {
            if (_disposed || _handle == 0 || !IsRuntimeLive())
            {
                return false;
            }

            return request(_handle) is NativeResult.Ok or NativeResult.Stopping;
        }
    }

    // Started and not yet stopped: the native thread may still call back.
    private bool IsRuntimeLive() => _lifecycle.State is NativeRuntimeState.Starting or
        NativeRuntimeState.Running or NativeRuntimeState.StopRequested;

    private static NativeRuntimeHostResult MapResult(NativeResult result) => result switch
    {
        NativeResult.Ok => NativeRuntimeHostResult.Ok,
        NativeResult.InvalidArgument => NativeRuntimeHostResult.InvalidArgument,
        NativeResult.NotReady => NativeRuntimeHostResult.NotReady,
        NativeResult.AlreadyRunning => NativeRuntimeHostResult.AlreadyRunning,
        NativeResult.Stopping => NativeRuntimeHostResult.Stopping,
        NativeResult.Timeout => NativeRuntimeHostResult.Timeout,
        NativeResult.Rejected => NativeRuntimeHostResult.Rejected,
        _ => NativeRuntimeHostResult.InternalError,
    };

    private void OnNativeEvent(nint userData, uint eventCode, nint messagePointer)
    {
        var message = messagePointer == 0 ? string.Empty : Marshal.PtrToStringUTF8(messagePointer) ?? string.Empty;
        var nativeEvent = Enum.IsDefined(typeof(NativeRuntimeEvent), (int)eventCode)
            ? (NativeRuntimeEvent)eventCode
            : NativeRuntimeEvent.Error;
        Dispatch(() => EventReceived?.Invoke(this, new NativeRuntimeEventArgs(nativeEvent, message)));
    }

    private void Dispatch(Action action)
    {
        if (_dispatcherQueue.TryEnqueue(() => action()))
        {
            return;
        }

        StartupDiagnostics.RecordEvent("native-callback-dropped", "WinUI dispatcher was unavailable.");
    }

    private static string ResolveConfigPath(string? path)
    {
        if (!string.IsNullOrWhiteSpace(path))
        {
            return Path.GetFullPath(path);
        }

        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return Path.Combine(localAppData, "Ledge", "config.v1.ini");
    }

    private void ThrowIfDisposed()
    {
        if (_disposed)
        {
            throw new ObjectDisposedException(nameof(NativeRuntimeHost));
        }
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate void NativeEventCallback(nint userData, uint eventCode, nint messageUtf8);

    [StructLayout(LayoutKind.Sequential)]
    private struct NativeHostCallbacks
    {
        public uint StructSize;
        public nint UserData;
        public NativeEventCallback? OnEvent;
    }

    private enum NativeResult
    {
        Ok = 0,
        InvalidArgument = 1,
        NotReady = 2,
        AlreadyRunning = 3,
        Stopping = 4,
        Timeout = 5,
        Rejected = 6,
        InternalError = 7,
    }

    private static class NativeApi
    {
        public const uint AbiVersion = 1;

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_get_abi_version")]
        public static extern uint GetAbiVersion();

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_create",
            CharSet = CharSet.Unicode)]
        public static extern nint Create(ref NativeHostCallbacks callbacks, string configPath);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_run")]
        public static extern NativeResult Run(nint handle);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_request_stop")]
        public static extern NativeResult RequestStop(nint handle);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_request_settings")]
        public static extern NativeResult RequestSettings(nint handle);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_register_settings_window")]
        public static extern NativeResult RegisterSettingsWindow(nint handle, nint windowHandle, uint processId);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_unregister_settings_window")]
        public static extern NativeResult UnregisterSettingsWindow(nint handle, nint windowHandle, uint processId);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_is_settings_open")]
        public static extern int IsSettingsOpen(nint handle);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_get_message_window")]
        public static extern nint GetMessageWindow(nint handle);

        [DllImport(NativeDll, CallingConvention = CallingConvention.Cdecl,
            ExactSpelling = true, EntryPoint = "ledge_native_destroy")]
        public static extern void Destroy(nint handle);
    }
}

public enum NativeRuntimeEvent
{
    SettingsRequested = 1,
    SettingsRegistered = 2,
    SettingsUnregistered = 3,
    NativeStopped = 4,
    Error = 5,
    SettingsCloseRequested = 6,
}

public sealed record NativeRuntimeEventArgs(NativeRuntimeEvent Event, string Message);
