using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Ledge.Settings.Models;

namespace Ledge.Settings.Bridge;

public sealed class NativeBridge : INativeBridge
{
    private const uint WmCopyData = 0x004A;
    private const uint SmtoBlock = 0x0001;
    private const uint SmtoAbortIfHung = 0x0002;
    private const uint SendTimeoutMilliseconds = 2000;

    private readonly string _configPath;
    private readonly INativeRuntimeEndpoint? _runtimeHost;
    private readonly object _commandGate = new();
    private nint _nativeWindowHandle;
    private nint _senderWindowHandle;
    private bool _isShutdown;

    public NativeBridge(nint nativeWindowHandle, string? configPath)
    {
        _nativeWindowHandle = nativeWindowHandle;
        _configPath = ResolveConfigPath(configPath);
    }

    public NativeBridge(INativeRuntimeEndpoint runtimeHost)
    {
        _runtimeHost = runtimeHost ?? throw new ArgumentNullException(nameof(runtimeHost));
        _nativeWindowHandle = runtimeHost.MessageWindowHandle;
        _configPath = ResolveConfigPath(runtimeHost.ConfigPath);
    }

    public NativeBridgeDescriptor Descriptor => CreateDescriptor();

    public bool AttachSenderWindow(nint senderWindowHandle)
    {
        lock (_commandGate)
        {
            if (Volatile.Read(ref _isShutdown) || senderWindowHandle == 0)
            {
                return false;
            }

            if (_runtimeHost is null)
            {
                var connected = _nativeWindowHandle != 0;
                _senderWindowHandle = connected ? senderWindowHandle : 0;
                return connected;
            }

            _nativeWindowHandle = _runtimeHost.MessageWindowHandle;
            var registered = _nativeWindowHandle != 0 && _runtimeHost.IsRunning &&
                             _runtimeHost.RegisterSettingsWindow(
                                 senderWindowHandle, checked((uint)Environment.ProcessId));
            if (!registered)
            {
                // Do not leave a sender HWND behind: IsConnected and command
                // dispatch must remain false until native accepted registration.
                _senderWindowHandle = 0;
                System.Diagnostics.Debug.WriteLine("Native rejected the settings HWND registration.");
                return false;
            }

            _senderWindowHandle = senderWindowHandle;
            return true;
        }
    }

    public Task<bool> DetachSenderWindowAsync()
    {
        // Capture the exact identity before scheduling. Even an unexpected
        // Window.Closed followed by Shutdown must unregister this HWND.
        var sender = Volatile.Read(ref _senderWindowHandle);
        return Task.Run(() =>
        {
            lock (_commandGate)
            {
                if (sender == 0) return true;
                if (_runtimeHost is not null && _runtimeHost.IsRunning && _runtimeHost.MessageWindowHandle != 0)
                {
                    var unregistered = _runtimeHost.UnregisterSettingsWindow(
                        sender, checked((uint)Environment.ProcessId));
                    // Native can finish Run while this worker is waiting. Its
                    // cached HWND can outlive Run, but a terminal runtime has
                    // no live registration left to remove. StopRequested still
                    // counts as running: a live refusal must remain retryable.
                    if (!unregistered && _runtimeHost.IsRunning && _runtimeHost.MessageWindowHandle != 0)
                    {
                        return false;
                    }
                }
                Interlocked.CompareExchange(ref _senderWindowHandle, IntPtr.Zero, sender);
                return true;
            }
        });
    }

    public void Shutdown()
    {
        // Do not wait on _commandGate here. An in-flight SendMessageTimeout is
        // intentionally bounded but synchronous; holding the WinUI close path
        // behind that lock made closing Settings visibly hang for its timeout.
        // A command that already captured its HWND may finish in the worker;
        // commands that have not started observe the shutdown flag and abort.
        Volatile.Write(ref _isShutdown, true);
        Volatile.Write(ref _nativeWindowHandle, IntPtr.Zero);
        Volatile.Write(ref _senderWindowHandle, IntPtr.Zero);
    }

    public Task<NativeBridgeSnapshot> ReadConfigAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return ReadConfigCoreAsync(cancellationToken);
    }

    public async Task WriteConfigAsync(AppConfig config, CancellationToken cancellationToken = default)
    {
        var result = await WriteConfigResultAsync(config, cancellationToken).ConfigureAwait(false);
        result.ThrowIfUnsuccessful(cancellationToken);
    }

    public async Task ResetInteractionAsync(CancellationToken cancellationToken = default)
    {
        var result = await ResetInteractionResultAsync(cancellationToken).ConfigureAwait(false);
        result.ThrowIfUnsuccessful(cancellationToken);
    }

    public async Task AddForegroundManagedAppAsync(CancellationToken cancellationToken = default)
    {
        var result = await AddForegroundManagedAppResultAsync(cancellationToken).ConfigureAwait(false);
        result.ThrowIfUnsuccessful(cancellationToken);
    }

    public async Task<NativeBridgeProtocol.StowPreviousForegroundResult> StowPreviousForegroundAsync(
        CancellationToken cancellationToken = default)
    {
        // Zero is not a rejection here: it is how a native build that predates
        // this command answers, and the caller must be able to say so instead
        // of reporting a stow that never happened.
        var result = await SendCommandAsync(NativeBridgeProtocol.StowPreviousForegroundCommand,
            cancellationToken, rejectOnZeroResult: false).ConfigureAwait(false);
        // Only a successfully delivered reply can describe protocol support.
        // Preserve transport failures and cancellation for the page's handlers.
        result.ThrowIfUnsuccessful(cancellationToken);
        return Enum.IsDefined(typeof(NativeBridgeProtocol.StowPreviousForegroundResult),
            (ulong)result.NativeResult)
            ? (NativeBridgeProtocol.StowPreviousForegroundResult)result.NativeResult
            : NativeBridgeProtocol.StowPreviousForegroundResult.Unsupported;
    }

    // The result APIs preserve the existing INativeBridge methods while making
    // the cancellation boundary explicit for callers that need to distinguish
    // "not sent" from "completed after cancellation".
    public async Task<NativeBridgeCommandResult> WriteConfigResultAsync(
        AppConfig config,
        CancellationToken cancellationToken = default)
    {
        var normalized = config.NormalizeCopy();
        var sent = await SendCommandAsync(NativeBridgeProtocol.BuildApplyPayload(normalized),
            cancellationToken).ConfigureAwait(false);
        return await ExplainRejectedWriteAsync(sent,
            () => ReadApplyStatusAsync(cancellationToken)).ConfigureAwait(false);
    }

    // Kept independent of HWND transport so failure classification is testable.
    internal static async Task<NativeBridgeCommandResult> ExplainRejectedWriteAsync(
        NativeBridgeCommandResult sent,
        Func<Task<NativeBridgeProtocol.SettingsApplyResult>> readStatus)
    {
        if (sent.Status != NativeBridgeCommandStatus.Failed || !sent.NativeRejected)
        {
            return sent;
        }

        // Only an acknowledged zero reply proves rejection. A transport timeout
        // may not have reached Native; querying last-status would explain a
        // different write. Native records why for an actual refusal, so a
        // rejection can name the subsystem that failed instead of reporting a
        // blanket payload rejection for every reason.
        try
        {
            var status = await readStatus().ConfigureAwait(false);
            // A delivered zero reply is a rejection, never an accepted warning.
            // Older/unknown or stale success status cannot explain it.
            var explanation = status is >= NativeBridgeProtocol.SettingsApplyResult.RejectedNotReady
                and <= NativeBridgeProtocol.SettingsApplyResult.RejectedConfigSave
                ? NativeBridgeProtocol.DescribeApplyResult(status) : null;
            return explanation is null ? sent : sent with { ErrorMessage = explanation };
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception)
        {
            return sent;
        }
    }

    // Returns the outcome of the most recent settings command. None means the
    // native side has nothing to report (older build, or no command yet).
    public async Task<NativeBridgeProtocol.SettingsApplyResult> ReadApplyStatusAsync(
        CancellationToken cancellationToken = default)
    {
        // Zero is a valid reply here ("no information"), unlike every other
        // command where zero means the payload was rejected.
        var result = await SendCommandAsync(NativeBridgeProtocol.ApplyStatusCommand, cancellationToken,
            rejectOnZeroResult: false).ConfigureAwait(false);
        if (result.Status != NativeBridgeCommandStatus.Sent)
        {
            return NativeBridgeProtocol.SettingsApplyResult.None;
        }
        return Enum.IsDefined(typeof(NativeBridgeProtocol.SettingsApplyResult), (ulong)result.NativeResult)
            ? (NativeBridgeProtocol.SettingsApplyResult)result.NativeResult
            : NativeBridgeProtocol.SettingsApplyResult.None;
    }

    public Task<NativeBridgeCommandResult> ResetInteractionResultAsync(
        CancellationToken cancellationToken = default) =>
        SendCommandAsync(NativeBridgeProtocol.ResetCommand, cancellationToken);

    public Task<NativeBridgeCommandResult> AddForegroundManagedAppResultAsync(
        CancellationToken cancellationToken = default) =>
        SendCommandAsync(NativeBridgeProtocol.AddForegroundManagedAppCommand, cancellationToken);

    private Task<NativeBridgeCommandResult> SendCommandAsync(
        string payload,
        CancellationToken cancellationToken,
        bool rejectOnZeroResult = true)
    {
        // Do not pass the token to Task.Run. Once the delegate starts, it owns
        // a synchronous SendMessageTimeout call that cannot be interrupted.
        // The worker checks the token again immediately before sending.
        if (cancellationToken.IsCancellationRequested)
        {
            return Task.FromResult(NativeBridgeCommandResult.CanceledBeforeSend());
        }

        return Task.Run(
            () => SendCommand(payload, cancellationToken, rejectOnZeroResult),
            CancellationToken.None);
    }

    private async Task<NativeBridgeSnapshot> ReadConfigCoreAsync(CancellationToken cancellationToken)
    {
        if (!File.Exists(_configPath))
        {
            throw new FileNotFoundException(Strings.Get("NativeConfigurationFileWasNotFound"), _configPath);
        }

        var serialized = await File.ReadAllTextAsync(_configPath, Encoding.UTF8, cancellationToken);
        var config = AppConfig.ParseNativeKeyValue(serialized);
        var isConnected = IsConnected;
        return new NativeBridgeSnapshot(
            config,
            IsConnected: isConnected,
            Message: isConnected
                ? Strings.Get("SettingsLoadedFromLedgeNativeChangesApply")
                : Strings.Get("NotConnectedToLedgeNativeOpenSettings"));
    }

    private NativeBridgeCommandResult SendCommand(string payload, CancellationToken cancellationToken,
                                                  bool rejectOnZeroResult)
    {
        lock (_commandGate)
        {
            if (Volatile.Read(ref _isShutdown) || cancellationToken.IsCancellationRequested)
            {
                return NativeBridgeCommandResult.CanceledBeforeSend();
            }

            var nativeWindowHandle = _runtimeHost?.MessageWindowHandle ??
                                     Volatile.Read(ref _nativeWindowHandle);
            if (nativeWindowHandle != 0)
            {
                Volatile.Write(ref _nativeWindowHandle, nativeWindowHandle);
            }
            var senderWindowHandle = Volatile.Read(ref _senderWindowHandle);
            if (nativeWindowHandle == 0 || senderWindowHandle == 0 ||
                IsWindow(nativeWindowHandle) == 0)
            {
                return NativeBridgeCommandResult.Failed(
                    Strings.Get("ThisSettingsWindowIsNotConnectedTo"));
            }

            nint textPointer = 0;
            nint dataPointer = 0;
            var messageStarted = false;
            try
            {
                var payloadBytes = checked((payload.Length + 1) * sizeof(char));
                if (payloadBytes > NativeBridgeProtocol.MaxPayloadBytes)
                {
                    return NativeBridgeCommandResult.Failed(Strings.Get("TheSettingsPayloadExceedsTheNativeCommunication"));
                }

                textPointer = Marshal.StringToHGlobalUni(payload);
                dataPointer = Marshal.AllocHGlobal(Marshal.SizeOf<CopyDataStruct>());
                var data = new CopyDataStruct
                {
                    DataId = (nuint)NativeBridgeProtocol.CopyDataId,
                    DataSize = checked((uint)payloadBytes),
                    Data = textPointer,
                };
                Marshal.StructureToPtr(data, dataPointer, false);

                // This is the last cancellation checkpoint before the native
                // synchronous call. A cancellation racing after this point is
                // reported as CompletedAfterCancellation or Failed, never as a
                // pre-send cancellation.
                if (cancellationToken.IsCancellationRequested)
                {
                    return NativeBridgeCommandResult.CanceledBeforeSend();
                }

                messageStarted = true;
                var sent = SendMessageTimeout(
                    nativeWindowHandle,
                    WmCopyData,
                    senderWindowHandle,
                    dataPointer,
                    SmtoBlock | SmtoAbortIfHung,
                    SendTimeoutMilliseconds,
                    out var result);

                if (sent == 0)
                {
                    var errorCode = Marshal.GetLastWin32Error();
                    return NativeBridgeCommandResult.Failed(
                        Strings.Get("SendingSettingsToNativeTimedOutOr"),
                        errorCode,
                        messageStarted);
                }
                if (rejectOnZeroResult && result == 0)
                {
                    return NativeBridgeCommandResult.Rejected();
                }

                return cancellationToken.IsCancellationRequested
                    ? NativeBridgeCommandResult.CompletedAfterCancellation()
                    : NativeBridgeCommandResult.Sent(result);
            }
            catch (Exception exception)
            {
                return NativeBridgeCommandResult.Failed(
                    exception.Message,
                    exception is Win32Exception win32Exception ? win32Exception.NativeErrorCode : null,
                    messageStarted);
            }
            finally
            {
                if (dataPointer != 0)
                {
                    Marshal.FreeHGlobal(dataPointer);
                }
                if (textPointer != 0)
                {
                    Marshal.FreeHGlobal(textPointer);
                }
            }
        }
    }

    private bool IsConnected
    {
        get
        {
            if (Volatile.Read(ref _isShutdown)) return false;
            var nativeWindowHandle = _runtimeHost?.MessageWindowHandle ??
                                     Volatile.Read(ref _nativeWindowHandle);
            var senderWindowHandle = Volatile.Read(ref _senderWindowHandle);
            if (_runtimeHost is not null && !_runtimeHost.IsRunning)
            {
                return false;
            }
            return nativeWindowHandle != 0 && senderWindowHandle != 0 &&
                   IsWindow(nativeWindowHandle) != 0;
        }
    }

    private NativeBridgeDescriptor CreateDescriptor()
    {
        var nativeWindowHandle = Volatile.Read(ref _nativeWindowHandle);
        return new NativeBridgeDescriptor(
            Transport: "WM_COPYDATA / UTF-16",
            Endpoint: nativeWindowHandle == 0
                ? Strings.Get("NoNativeWindowHandleWasProvided")
                : $"HWND 0x{nativeWindowHandle.ToInt64():X}",
            ProtocolVersion: NativeBridgeProtocol.Version,
            IsConnected: IsConnected);
    }

    internal static string ResolveConfigPath(string? path)
    {
        if (!string.IsNullOrWhiteSpace(path))
        {
            return Path.GetFullPath(path);
        }

        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return Path.Combine(localAppData, "Ledge", "config.v1.ini");
    }

    public enum NativeBridgeCommandStatus
    {
        Sent,
        CanceledBeforeSend,
        CompletedAfterCancellation,
        Failed,
    }

    public sealed record NativeBridgeCommandResult(
        NativeBridgeCommandStatus Status,
        string? ErrorMessage = null,
        int? Win32ErrorCode = null,
        bool MessageStarted = false,
        nuint NativeResult = 0,
        bool NativeRejected = false)
    {
        public bool IsSuccess => Status == NativeBridgeCommandStatus.Sent;

        public bool IsCancellation =>
            Status is NativeBridgeCommandStatus.CanceledBeforeSend
                or NativeBridgeCommandStatus.CompletedAfterCancellation;

        public static NativeBridgeCommandResult Sent(nuint nativeResult = 0) =>
            new(NativeBridgeCommandStatus.Sent, NativeResult: nativeResult);

        public static NativeBridgeCommandResult CanceledBeforeSend() =>
            new(NativeBridgeCommandStatus.CanceledBeforeSend);

        public static NativeBridgeCommandResult CompletedAfterCancellation() =>
            new(NativeBridgeCommandStatus.CompletedAfterCancellation, MessageStarted: true);

        public static NativeBridgeCommandResult Failed(
            string errorMessage,
            int? win32ErrorCode = null,
            bool messageStarted = false) =>
            new(NativeBridgeCommandStatus.Failed, errorMessage, win32ErrorCode, messageStarted);

        public static NativeBridgeCommandResult Rejected() =>
            new(NativeBridgeCommandStatus.Failed, Strings.Get("NativeRejectedTheSettingsPayload"),
                MessageStarted: true, NativeRejected: true);

        public void ThrowIfUnsuccessful(CancellationToken cancellationToken)
        {
            switch (Status)
            {
                case NativeBridgeCommandStatus.Sent:
                    return;
                case NativeBridgeCommandStatus.CanceledBeforeSend:
                    throw new OperationCanceledException(
                        Strings.Get("TheSettingsWindowClosedBeforeTheNative"),
                        cancellationToken.IsCancellationRequested
                            ? cancellationToken
                            : new CancellationToken(canceled: true));
                case NativeBridgeCommandStatus.CompletedAfterCancellation:
                    throw new NativeBridgeCommandException(this);
                case NativeBridgeCommandStatus.Failed:
                    throw new NativeBridgeCommandException(this);
                default:
                    throw new InvalidOperationException(Strings.Get("UnknownNativeSettingsResult"));
            }
        }
    }

    public sealed class NativeBridgeCommandException : Exception
    {
        public NativeBridgeCommandResult Result { get; }

        public NativeBridgeCommandException(NativeBridgeCommandResult result)
            : base(BuildMessage(result))
        {
            Result = result;
        }

        private static string BuildMessage(NativeBridgeCommandResult result) =>
            result.Status == NativeBridgeCommandStatus.CompletedAfterCancellation
                ? Strings.Get("TheNativeWriteCompletedWhileSettingsClosed")
                : result.ErrorMessage ?? Strings.Get("SendingSettingsToNativeFailed");
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CopyDataStruct
    {
        public nuint DataId;
        public uint DataSize;
        public nint Data;
    }

    [DllImport("user32.dll", EntryPoint = "IsWindow", ExactSpelling = true, SetLastError = true)]
    private static extern int IsWindow(nint hWnd);

    [DllImport("user32.dll", EntryPoint = "SendMessageTimeoutW", ExactSpelling = true, SetLastError = true)]
    private static extern nint SendMessageTimeout(
        nint hWnd,
        uint message,
        nint wParam,
        nint lParam,
        uint flags,
        uint timeout,
        out nuint result);
}
