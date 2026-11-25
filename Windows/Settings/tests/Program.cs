using Ledge.Settings;
using Ledge.Settings.Bridge;
using Ledge.Settings.Models;
using Ledge.Settings.ViewModels;

static void Expect(bool condition, string message)
{
    if (!condition)
    {
        throw new InvalidOperationException(message);
    }
}

Strings.Configure("zh-Hans");

var invalid = new AppConfig
{
    HoverDelayMs = 9999,
    HoverToleranceX = -10,
    HoverToleranceY = 400,
    CollapseDwellMs = -1,
    SlideDurationMs = 900,
    AnimationStyle = "unknown",
    IndicatorOpacity = 0.1,
    IndicatorIconSize = 100,
    IndicatorRailWidth = 100,
    IndicatorCustomColor = "bad",
    RevealHotkeyModifiers = 0,
    RevealHotkeyVirtualKey = 0,
    StowHotkeyModifiers = 0,
    StowHotkeyVirtualKey = 0,
    Language = "unknown",
    UpdateCheckFrequency = "hourly",
};

var normalized = invalid.NormalizeCopy();
Expect(normalized.HoverDelayMs == 800, "hoverDelayMs upper bound drifted");
Expect(normalized.HoverToleranceX == 0, "hoverToleranceX lower bound drifted");
Expect(normalized.HoverToleranceY == 100, "hoverToleranceY upper bound drifted");
Expect(normalized.CollapseDwellMs == 0, "collapseDwellMs lower bound drifted");
Expect(normalized.SlideDurationMs == 500, "slideDurationMs upper bound drifted");
Expect(normalized.AnimationStyle == "classic", "animationStyle fallback drifted");
Expect(normalized.IndicatorOpacity == 0.2, "indicatorOpacity lower bound drifted");
Expect(normalized.IndicatorIconSize == 64, "indicatorIconSize upper bound drifted");
Expect(normalized.IndicatorRailWidth == 12, "indicatorRailWidth upper bound drifted");
Expect(normalized.IndicatorCustomColor == "#0A84FF", "indicator color fallback drifted");
Expect(normalized.RevealHotkeyModifiers == AppConfig.DefaultModifiers, "reveal modifiers fallback drifted");
Expect(normalized.RevealHotkeyVirtualKey == 0x53, "reveal key fallback drifted");
Expect(normalized.StowHotkeyModifiers == AppConfig.DefaultModifiers, "stow modifiers fallback drifted");
Expect(normalized.StowHotkeyVirtualKey == 0xDC, "stow key fallback drifted");
Expect(normalized.Language == "system", "language fallback drifted");
Expect(normalized.UpdateCheckFrequency == "weekly", "update check frequency fallback drifted");
Expect(new AppConfig().UpdateCheckFrequency == "weekly", "update check frequency default must match macOS");
Expect(!new AppConfig().PinnedWindowOutline, "pinned outline default must match macOS (off)");

Expect(NativeBridgeProtocol.Version == 1, "protocol version drifted");
Expect(NativeBridgeProtocol.CopyDataId == 0x4C454447, "WM_COPYDATA identifier drifted");
Expect(NativeBridgeProtocol.ApplyPrefix == "LEDGE_SETTINGS_APPLY_V1\n", "apply prefix drifted");
Expect(NativeBridgeProtocol.ResetCommand == "LEDGE_SETTINGS_RESET_V1", "reset command drifted");
Expect(NativeBridgeProtocol.AddForegroundManagedAppCommand == "LEDGE_SETTINGS_ADD_FOREGROUND_MANAGED_APP_V1",
    "add foreground managed application command drifted");
Expect(NativeBridgeProtocol.ApplyStatusCommand == "LEDGE_SETTINGS_APPLY_STATUS_V1",
    "apply status command drifted");
Expect(NativeBridgeProtocol.StowPreviousForegroundCommand == "LEDGE_SETTINGS_STOW_PREVIOUS_FOREGROUND_V1",
    "stow previous foreground command drifted");
Expect((ulong)NativeBridgeProtocol.StowPreviousForegroundResult.Unsupported == 0 &&
       (ulong)NativeBridgeProtocol.StowPreviousForegroundResult.Stowed == 1 &&
       (ulong)NativeBridgeProtocol.StowPreviousForegroundResult.NoUsableTarget == 2,
    "stow result codes drifted from ledge::settings_protocol::StowPreviousForegroundResult");
Expect((ulong)NativeBridgeProtocol.SettingsApplyResult.Applied == 1 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.AppliedHotkeysUnavailable == 2 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable == 3 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.RejectedNotReady == 4 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.RejectedMalformedPayload == 5 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.RejectedHotkeyConflict == 6 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.RejectedHotkeyRegistration == 7 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.RejectedLaunchAtLogin == 8 &&
       (ulong)NativeBridgeProtocol.SettingsApplyResult.RejectedConfigSave == 9,
    "apply result codes drifted from ledge::settings_protocol::SettingsApplyResult");
Expect(NativeBridgeProtocol.DescribeApplyResult(NativeBridgeProtocol.SettingsApplyResult.Applied) is null &&
       NativeBridgeProtocol.DescribeApplyResult(NativeBridgeProtocol.SettingsApplyResult.None) is null,
    "a plain success must not invent a status message");
Expect(NativeBridgeProtocol.DescribeApplyResult(
        (NativeBridgeProtocol.SettingsApplyResult)1234) is null,
    "an unknown result from a newer native build must not be guessed at");

var rejectionMessages = new List<string>();
foreach (var code in new[]
{
    NativeBridgeProtocol.SettingsApplyResult.RejectedNotReady,
    NativeBridgeProtocol.SettingsApplyResult.RejectedMalformedPayload,
    NativeBridgeProtocol.SettingsApplyResult.RejectedHotkeyConflict,
    NativeBridgeProtocol.SettingsApplyResult.RejectedHotkeyRegistration,
    NativeBridgeProtocol.SettingsApplyResult.RejectedLaunchAtLogin,
    NativeBridgeProtocol.SettingsApplyResult.RejectedConfigSave,
})
{
    var message = NativeBridgeProtocol.DescribeApplyResult(code);
    Expect(!string.IsNullOrWhiteSpace(message), $"apply result {code} must explain itself");
    rejectionMessages.Add(message!);
}
Expect(rejectionMessages.Distinct().Count() == rejectionMessages.Count,
    "every rejection reason must produce its own message");
Expect(NativeBridgeProtocol.DescribeApplyResult(
            NativeBridgeProtocol.SettingsApplyResult.RejectedHotkeyRegistration)!.Contains("快捷键"),
    "a hotkey registration failure must name the shortcut");
Expect(NativeBridgeProtocol.DescribeApplyResult(
            NativeBridgeProtocol.SettingsApplyResult.RejectedConfigSave)!.Contains("配置文件"),
    "a configuration-save failure must name the file it could not write");

var shutdownBridge = new NativeBridge(0, null);
shutdownBridge.Shutdown();
var shutdownResult = await shutdownBridge.WriteConfigResultAsync(new AppConfig());
Expect(shutdownResult.Status == NativeBridge.NativeBridgeCommandStatus.CanceledBeforeSend,
    "a shutdown bridge must reject writes before starting native transport");
Expect(!shutdownResult.MessageStarted,
    "a shutdown bridge must not report a native message after shutdown");

var sourceConfig = new AppConfig
{
    HoverDelayMs = 315,
    HoverToleranceX = 8,
    HoverToleranceY = 14,
    CollapseDwellMs = 275,
    SlideDurationMs = 180,
    AnimationStyle = "easeOut",
    IndicatorShowTab = false,
    IndicatorOpacity = 0.75,
    IndicatorIconSize = 48,
    IndicatorRailWidth = 5,
    IndicatorUsesCustomColor = true,
    IndicatorCustomColor = "#12ABEF",
    RevealHotkeyEnabled = true,
    RevealHotkeyVirtualKey = 0x4C,
    StowHotkeyEnabled = false,
    LaunchAtLogin = true,
    Language = "en",
    UpdateCheckFrequency = "everyLaunch",
    PinnedWindowOutline = true,
};
var applyPayload = NativeBridgeProtocol.BuildApplyPayload(sourceConfig);
Expect(applyPayload.StartsWith(NativeBridgeProtocol.ApplyPrefix, StringComparison.Ordinal),
    "apply payload prefix drifted");
var roundTrip = AppConfig.ParseNativeKeyValue(applyPayload);
Expect(roundTrip.HoverDelayMs == 315, "hoverDelayMs round-trip drifted");
Expect(roundTrip.AnimationStyle == "easeOut", "animationStyle round-trip drifted");
Expect(!roundTrip.IndicatorShowTab, "indicatorShowTab round-trip drifted");
Expect(roundTrip.IndicatorIconSize == 48, "indicatorIconSize round-trip drifted");
Expect(roundTrip.IndicatorCustomColor == "#12ABEF", "indicator color round-trip drifted");
Expect(roundTrip.StowHotkeyVirtualKey == 0xDC, "disabled stow key normalization drifted");
Expect(roundTrip.LaunchAtLogin, "launchAtLogin round-trip drifted");
Expect(roundTrip.Language == "en", "language round-trip drifted");
Expect(roundTrip.UpdateCheckFrequency == "everyLaunch", "update check frequency round-trip drifted");
Expect(roundTrip.PinnedWindowOutline, "pinned outline round-trip drifted");
Expect(AppConfig.ParseNativeKeyValue("version=1\nupdateCheckFrequency=hourly\n").UpdateCheckFrequency == "weekly",
    "unknown update check frequency must not be accepted from Native");

sourceConfig.ManagedProcessPaths = [@"C:\Apps\Demo.exe", @"c:/apps/demo.exe", @"bad;path"];
var managedRoundTrip = AppConfig.ParseNativeKeyValue(sourceConfig.ToNativeKeyValue());
Expect(managedRoundTrip.ManagedProcessPaths.Count == 1, "managed application paths must be deduplicated and sanitized");
Expect(string.Equals(managedRoundTrip.ManagedProcessPaths[0], @"C:\Apps\Demo.exe", StringComparison.OrdinalIgnoreCase),
    "managed application path round-trip drifted");

var pathCases = new[]
{
    (Input: @"C:\Apps\Demo.exe", Accepted: true, Expected: @"C:\Apps\Demo.exe"),
    (Input: @"c:/apps/demo.exe", Accepted: true, Expected: @"c:\apps\demo.exe"),
    (Input: @"\\server/share/Demo.exe", Accepted: true, Expected: @"\\server\share\Demo.exe"),
    (Input: @"C:Apps\Demo.exe", Accepted: false, Expected: string.Empty),
    (Input: @"\Apps\Demo.exe", Accepted: false, Expected: string.Empty),
    (Input: @"/Apps/Demo.exe", Accepted: false, Expected: string.Empty),
    (Input: @"relative\Demo.exe", Accepted: false, Expected: string.Empty),
    (Input: @".\Demo.exe", Accepted: false, Expected: string.Empty),
    (Input: @"..\Demo.exe", Accepted: false, Expected: string.Empty),
    (Input: @"\\server", Accepted: false, Expected: string.Empty),
    (Input: @"\\?\C:\Apps\Demo.exe", Accepted: false, Expected: string.Empty),
};
foreach (var pathCase in pathCases)
{
    var accepted = AppConfig.TryNormalizeWindowsProcessPath(pathCase.Input, out var path);
    Expect(accepted == pathCase.Accepted, $"path acceptance drifted for '{pathCase.Input}'");
    if (accepted)
    {
        Expect(path == pathCase.Expected, $"path separator normalization drifted for '{pathCase.Input}'");
    }
}

var invalidVersionRejected = false;
try
{
    _ = AppConfig.ParseNativeKeyValue("version=1\nversion=1\n");
}
catch (FormatException)
{
    invalidVersionRejected = true;
}
Expect(invalidVersionRejected, "duplicate config versions must be rejected");

var retryBridge = new FakeNativeBridge { FailReads = true };
var retryViewModel = new SettingsViewModel(retryBridge);
await retryViewModel.LoadAsync();
retryBridge.FailReads = false;
await retryViewModel.LoadAsync();
Expect(retryBridge.ReadCount == 2, "a failed settings load must remain retryable");

var boundedRetryBridge = new FakeNativeBridge { FailReads = true };
var boundedRetryViewModel = new SettingsViewModel(boundedRetryBridge);
for (var attempt = 0; attempt < SettingsViewModel.MaxAutomaticLoadRetries; attempt++)
{
    await boundedRetryViewModel.LoadForAutomaticRetryAsync();
}
Expect(boundedRetryBridge.ReadCount == SettingsViewModel.MaxAutomaticLoadRetries,
    "automatic retry count must stop at the configured maximum");
Expect(boundedRetryViewModel.AutomaticRetryExhausted,
    "automatic retry exhaustion must be observable");
var readsAfterExhaustion = boundedRetryBridge.ReadCount;
await boundedRetryViewModel.LoadForAutomaticRetryAsync();
Expect(boundedRetryBridge.ReadCount == readsAfterExhaustion,
    "automatic retries must not continue after exhaustion");
Expect(SettingsViewModel.AutomaticRetryDelayMilliseconds(1) == 500,
    "automatic retry initial delay drifted");
Expect(SettingsViewModel.AutomaticRetryDelayMilliseconds(6) == 16000,
    "automatic retry backoff drifted");
Expect(SettingsViewModel.AutomaticRetryDelayMilliseconds(7) == 30000,
    "automatic retry maximum delay drifted");
boundedRetryBridge.FailReads = false;
await boundedRetryViewModel.LoadAsync();
Expect(!boundedRetryViewModel.AutomaticRetryExhausted,
    "an explicit successful load must clear retry exhaustion");

var cancellationBridge = new FakeNativeBridge
{
    ReadStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    ReadGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var lifetimeCancellation = new CancellationTokenSource();
var cancellationViewModel = new SettingsViewModel(cancellationBridge);
var pendingLoad = cancellationViewModel.LoadAsync(lifetimeCancellation.Token);
await cancellationBridge.ReadStarted.Task;
lifetimeCancellation.Cancel();
var cancellationObserved = false;
try
{
    await pendingLoad;
}
catch (OperationCanceledException)
{
    cancellationObserved = true;
}
Expect(cancellationObserved, "settings load must observe the window lifetime cancellation token");
cancellationViewModel.StopRetries();
lifetimeCancellation.Dispose();

var lateLoadBridge = new FakeNativeBridge
{
    ReadStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    ReadGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    IgnoreReadCancellation = true,
};
var lateLoadViewModel = new SettingsViewModel(lateLoadBridge);
var lateLoadNotificationsAfterStop = 0;
var lateLoadStopped = false;
lateLoadViewModel.PropertyChanged += (_, _) =>
{
    if (lateLoadStopped)
    {
        lateLoadNotificationsAfterStop++;
    }
};
var lateLoad = lateLoadViewModel.LoadAsync();
await lateLoadBridge.ReadStarted.Task;
var statusBeforeStop = lateLoadViewModel.StatusMessage;
lateLoadStopped = true;
lateLoadViewModel.StopRetries();
lateLoadBridge.ReadGate.SetResult(true);
await lateLoad;
Expect(lateLoadViewModel.StatusMessage == statusBeforeStop,
    "a late settings load completion must not update status after shutdown begins");
Expect(lateLoadNotificationsAfterStop == 0,
    "a late settings load completion must not publish property changes after shutdown begins");

var inheritedTokenBridge = new FakeNativeBridge
{
    Config = new AppConfig { ManagedProcessPaths = [@"C:\Apps\Existing.exe"] },
    AddGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    AddStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
using var inheritedLifetimeCancellation = new CancellationTokenSource();
var inheritedTokenViewModel = new SettingsViewModel(inheritedTokenBridge);
await inheritedTokenViewModel.LoadAsync(inheritedLifetimeCancellation.Token);
Expect(inheritedTokenViewModel.LifetimeCancellationToken == inheritedLifetimeCancellation.Token,
    "the settings view model must expose the window lifetime token to pages");
var inheritedOperationNotificationsAfterCancel = 0;
var inheritedOperationCanceled = false;
inheritedTokenViewModel.PropertyChanged += (_, _) =>
{
    if (inheritedOperationCanceled)
    {
        inheritedOperationNotificationsAfterCancel++;
    }
};
var inheritedAdd = inheritedTokenViewModel.AddForegroundManagedAppAsync();
await inheritedTokenBridge.AddStarted.Task;
var addStatusBeforeCancel = inheritedTokenViewModel.StatusMessage;
inheritedOperationCanceled = true;
inheritedLifetimeCancellation.Cancel();
var addCancellationObserved = false;
try
{
    await inheritedAdd;
}
catch (OperationCanceledException)
{
    addCancellationObserved = true;
}
Expect(addCancellationObserved,
    "an application addition without an explicit token must inherit the window lifetime token");
Expect(inheritedTokenViewModel.StatusMessage == addStatusBeforeCancel,
    "a canceled application addition must not update status after window shutdown");
Expect(inheritedOperationNotificationsAfterCancel == 0,
    "a canceled application addition must not publish property changes after window shutdown");
Expect(!inheritedTokenViewModel.RequiresNativeRefresh,
    "a canceled application addition must not create a stale refresh requirement");
Expect(!inheritedTokenViewModel.ManagedProcessPaths.Any(path =>
        string.Equals(path, @"C:\Apps\Foreground.exe", StringComparison.OrdinalIgnoreCase)),
    "a canceled application addition must not copy native state into the closed view model");

var refreshCancellationBridge = new FakeNativeBridge
{
    Config = new AppConfig { ManagedProcessPaths = [@"C:\Apps\Existing.exe"] },
};
using var refreshLifetimeCancellation = new CancellationTokenSource();
var refreshCancellationViewModel = new SettingsViewModel(refreshCancellationBridge);
await refreshCancellationViewModel.LoadAsync(refreshLifetimeCancellation.Token);
refreshCancellationBridge.FailNextRead = true;
await refreshCancellationViewModel.AddForegroundManagedAppAsync();
Expect(refreshCancellationViewModel.RequiresNativeRefresh,
    "the refresh cancellation test requires a pending native application addition");
refreshCancellationBridge.ReadStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
refreshCancellationBridge.ReadGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
var refreshNotificationsAfterCancel = 0;
var refreshOperationCanceled = false;
refreshCancellationViewModel.PropertyChanged += (_, _) =>
{
    if (refreshOperationCanceled)
    {
        refreshNotificationsAfterCancel++;
    }
};
var refreshOperation = refreshCancellationViewModel.RefreshNativeApplicationListAsync();
await refreshCancellationBridge.ReadStarted.Task;
var refreshStatusBeforeCancel = refreshCancellationViewModel.StatusMessage;
refreshOperationCanceled = true;
refreshLifetimeCancellation.Cancel();
var refreshCancellationObserved = false;
try
{
    await refreshOperation;
}
catch (OperationCanceledException)
{
    refreshCancellationObserved = true;
}
Expect(refreshCancellationObserved,
    "an application-list refresh without an explicit token must inherit the window lifetime token");
Expect(refreshCancellationViewModel.RequiresNativeRefresh,
    "a canceled application-list refresh must preserve the safety lock for the native addition");
Expect(refreshCancellationViewModel.StatusMessage == refreshStatusBeforeCancel,
    "a canceled application-list refresh must not update status after window shutdown");
Expect(refreshNotificationsAfterCancel == 0,
    "a canceled application-list refresh must not publish property changes after window shutdown");

var saveBridge = new FakeNativeBridge { FailWrites = true };
var saveViewModel = new SettingsViewModel(saveBridge);
await saveViewModel.LoadAsync();
saveViewModel.HoverDelayMs = 315;
var canApplyNotifications = 0;
saveViewModel.PropertyChanged += (_, eventArgs) =>
{
    if (eventArgs.PropertyName == nameof(SettingsViewModel.CanApply))
    {
        canApplyNotifications++;
    }
};
await saveViewModel.SaveAsync();
Expect(saveViewModel.CanApply, "a failed save must leave valid edits applicable");
Expect(canApplyNotifications >= 2, "a failed save must notify when Apply becomes available again");

var liveApplyBridge = new FakeNativeBridge();
var liveApplyViewModel = new SettingsViewModel(liveApplyBridge);
await liveApplyViewModel.LoadAsync();
var settingsChangedNotifications = 0;
liveApplyViewModel.SettingsChanged += (_, _) => settingsChangedNotifications++;
liveApplyViewModel.HoverDelayMs = 315;
Expect(settingsChangedNotifications == 1,
    "a valid settings edit must publish one debounced live-apply request");
await liveApplyViewModel.SaveAsync();
Expect(liveApplyBridge.WriteCount == 1,
    "the live-apply request must send the updated configuration through the bridge");
Expect(!liveApplyViewModel.CanApply,
    "a successful live apply must clear the pending-change state");

var cleanApplyViewModel = new SettingsViewModel(new FakeNativeBridge());
await cleanApplyViewModel.LoadAsync();
cleanApplyViewModel.HoverDelayMs = 315;
await cleanApplyViewModel.SaveAsync();
Expect(cleanApplyViewModel.StatusMessage.Contains("已保存并立即生效"),
    "a fully applied configuration must keep the plain sync message");

var hotkeyWarningBridge = new FakeNativeBridge
{
    ApplyStatus = NativeBridgeProtocol.SettingsApplyResult.AppliedHotkeysUnavailable,
};
var hotkeyWarningViewModel = new SettingsViewModel(hotkeyWarningBridge);
await hotkeyWarningViewModel.LoadAsync();
Expect(hotkeyWarningViewModel.StatusMessage.Contains("全局快捷键"),
    "a global hotkey another application owns must be reported when settings load, not only after a write");
hotkeyWarningViewModel.HoverDelayMs = 315;
await hotkeyWarningViewModel.SaveAsync();
Expect(hotkeyWarningBridge.WriteCount == 1 && !hotkeyWarningViewModel.CanApply,
    "a warned apply must still commit the configuration");
Expect(hotkeyWarningViewModel.StatusMessage.Contains("全局快捷键"),
    "a committed apply whose global hotkey is unavailable must say the shortcut is not live");

var closeFlushBridge = new FakeNativeBridge
{
    WriteStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    WriteGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var closeFlushViewModel = new SettingsViewModel(closeFlushBridge);
await closeFlushViewModel.LoadAsync();
closeFlushViewModel.HoverDelayMs = 315;
var inFlightSave = closeFlushViewModel.SaveAsync();
await closeFlushBridge.WriteStarted.Task;
closeFlushViewModel.HoverDelayMs = 320;
var finalFlush = closeFlushViewModel.FlushPendingSaveAsync();
closeFlushBridge.WriteGate.SetResult(true);
await inFlightSave;
Expect(await finalFlush,
    "a close flush must report success after the final snapshot is committed");
Expect(closeFlushBridge.WriteCount == 2,
    "closing while a save is in flight must send the newer final configuration");
Expect(closeFlushBridge.Config.HoverDelayMs == 320,
    "the final close flush must commit edits made during an in-flight save");

var closeFlushRaceBridge = new FakeNativeBridge
{
    WriteStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    WriteGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var closeFlushRaceViewModel = new SettingsViewModel(closeFlushRaceBridge);
await closeFlushRaceViewModel.LoadAsync();
closeFlushRaceViewModel.HoverDelayMs = 315;
var firstWriteGate = closeFlushRaceBridge.WriteGate;
closeFlushRaceBridge.WriteStartedCallback = writeCount =>
{
    if (writeCount == 1)
    {
        // Keep the first request blocked, but let the follow-up close flush
        // requests run without sharing its gate.
        closeFlushRaceBridge.WriteGate = null;
    }
    else if (writeCount == 2)
    {
        // Simulate a final UI mutation arriving while the second snapshot is
        // in flight. FlushPendingSaveAsync must send a third snapshot.
        closeFlushRaceViewModel.HoverDelayMs = 325;
    }
};
var closeRaceSave = closeFlushRaceViewModel.SaveAsync();
await closeFlushRaceBridge.WriteStarted.Task;
closeFlushRaceViewModel.HoverDelayMs = 320;
var closeRaceFlush = closeFlushRaceViewModel.FlushPendingSaveAsync();
firstWriteGate!.SetResult(true);
await closeRaceSave;
Expect(await closeRaceFlush,
    "a close flush must report success once concurrent mutations settle");
Expect(closeFlushRaceBridge.WriteCount == 3,
    "a mutation during the final close flush must trigger one more snapshot");
Expect(closeFlushRaceBridge.Config.HoverDelayMs == 325,
    "the close flush must commit the newest mutation, not the older in-flight snapshot");
Expect(!closeFlushRaceViewModel.CanApply,
    "a stable close flush must leave no pending settings mutation");

var reentrantCloseBridge = new FakeNativeBridge
{
    WriteStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    WriteGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var reentrantCloseViewModel = new SettingsViewModel(reentrantCloseBridge);
await reentrantCloseViewModel.LoadAsync();
reentrantCloseViewModel.HoverDelayMs = 315;
var reentrantFirstSave = reentrantCloseViewModel.SaveAsync();
await reentrantCloseBridge.WriteStarted.Task;
reentrantCloseViewModel.HoverDelayMs = 320;
Task? reentrantSecondSave = null;
reentrantCloseViewModel.PropertyChanged += (_, eventArgs) =>
{
    if (eventArgs.PropertyName == nameof(SettingsViewModel.CanApply) &&
        reentrantCloseViewModel.CanApply && reentrantSecondSave is null)
    {
        reentrantSecondSave = reentrantCloseViewModel.SaveAsync();
    }
};
var reentrantCloseFlush = reentrantCloseViewModel.FlushPendingSaveAsync();
reentrantCloseBridge.WriteGate.SetResult(true);
await reentrantFirstSave;
Expect(reentrantSecondSave is not null,
    "the close waiter regression must start another save from a state notification");
await reentrantSecondSave!;
Expect(await reentrantCloseFlush.WaitAsync(TimeSpan.FromSeconds(5)),
    "a reentrant save must not orphan the completion awaited by the close flush");
Expect(reentrantCloseBridge.Config.HoverDelayMs == 320,
    "the close waiter must drain the reentrant final snapshot");

var failedCloseBridge = new FakeNativeBridge { FailWrites = true };
var failedCloseViewModel = new SettingsViewModel(failedCloseBridge);
await failedCloseViewModel.LoadAsync();
failedCloseViewModel.HoverDelayMs = 315;
Expect(!await failedCloseViewModel.FlushPendingSaveAsync(),
    "a failed write must refuse close rather than treating a bounded flush as success");
Expect(failedCloseBridge.WriteCount == 1,
    "a failed close write must not immediately repeat the same failing snapshot");
Expect(failedCloseViewModel.CanApply && failedCloseViewModel.HoverDelayMs == 315,
    "a refused close must preserve the editable unsaved configuration");
failedCloseViewModel.ReportCloseFailure(failedCloseViewModel.StatusMessage);
Expect(failedCloseViewModel.StatusMessage.Contains("write failed"),
    "close failure feedback must retain the actual save error");
failedCloseViewModel.HoverDelayMs = 320;
failedCloseBridge.FailWrites = false;
Expect(await failedCloseViewModel.FlushPendingSaveAsync(),
    "a later close attempt must be able to save after a write failure");
Expect(failedCloseBridge.Config.HoverDelayMs == 320,
    "retrying close must commit edits made after the previous refused close");

var invalidCloseBridge = new FakeNativeBridge();
var invalidCloseViewModel = new SettingsViewModel(invalidCloseBridge);
await invalidCloseViewModel.LoadAsync();
invalidCloseViewModel.IndicatorUsesCustomColor = true;
invalidCloseViewModel.IndicatorCustomColor = "invalid";
Expect(!invalidCloseViewModel.CanApply,
    "the invalid close regression must exercise dirty state that CanApply hides");
Expect(!await invalidCloseViewModel.FlushPendingSaveAsync(),
    "validation failure must refuse close even when CanApply is false");
Expect(invalidCloseBridge.WriteCount == 0 &&
       invalidCloseViewModel.IndicatorCustomColor == "invalid",
    "a validation-blocked close must neither write nor discard the invalid edit");

var boundedCloseBridge = new FakeNativeBridge();
var boundedCloseViewModel = new SettingsViewModel(boundedCloseBridge);
await boundedCloseViewModel.LoadAsync();
boundedCloseViewModel.HoverDelayMs = 315;
boundedCloseBridge.WriteStartedCallback = _ => boundedCloseViewModel.HoverDelayMs += 5;
Expect(!await boundedCloseViewModel.FlushPendingSaveAsync(),
    "a close flush reaching its pass limit with newer edits must refuse close");
Expect(boundedCloseBridge.WriteCount == 4 && boundedCloseViewModel.CanApply,
    "continuous mutation must remain bounded without clearing pending changes");
Expect(boundedCloseBridge.Config.HoverDelayMs != boundedCloseViewModel.HoverDelayMs,
    "the bounded close regression must leave a genuinely uncommitted edit");
boundedCloseBridge.WriteStartedCallback = null;
Expect(await boundedCloseViewModel.FlushPendingSaveAsync(),
    "a subsequent stable flush must save the retained edit");
Expect(boundedCloseBridge.Config.HoverDelayMs == boundedCloseViewModel.HoverDelayMs,
    "the retry must persist the latest retained value");

var canceledCloseBridge = new FakeNativeBridge
{
    WriteStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    WriteGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var canceledCloseViewModel = new SettingsViewModel(canceledCloseBridge);
await canceledCloseViewModel.LoadAsync();
canceledCloseViewModel.HoverDelayMs = 315;
using var closeAttemptCancellation = new CancellationTokenSource();
var canceledFlush = canceledCloseViewModel.FlushPendingSaveAsync(closeAttemptCancellation.Token);
await canceledCloseBridge.WriteStarted.Task;
closeAttemptCancellation.Cancel();
var closeCancellationObserved = false;
try
{
    await canceledFlush;
}
catch (OperationCanceledException)
{
    closeCancellationObserved = true;
}
Expect(closeCancellationObserved && canceledCloseViewModel.CanApply,
    "canceling a close attempt must preserve dirty state and not report success");
canceledCloseBridge.WriteGate = null;
Expect(await canceledCloseViewModel.FlushPendingSaveAsync(),
    "canceling one close attempt must not cancel the view model lifetime");
Expect(canceledCloseBridge.Config.HoverDelayMs == 315,
    "a retry after canceled close must commit the preserved edit");

var busyCloseBridge = new FakeNativeBridge
{
    AddStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    AddGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var busyCloseViewModel = new SettingsViewModel(busyCloseBridge);
await busyCloseViewModel.LoadAsync();
var closePendingAddition = busyCloseViewModel.AddForegroundManagedAppAsync();
await busyCloseBridge.AddStarted.Task;
Expect(await busyCloseViewModel.FlushPendingSaveAsync(),
    "closing while a native command is in flight must succeed when nothing is unsaved");
busyCloseBridge.AddGate.SetResult(true);
await closePendingAddition;
Expect(await busyCloseViewModel.FlushPendingSaveAsync() && busyCloseBridge.WriteCount == 0,
    "an idle clean close must succeed without writing a redundant configuration");

var busyDirtyBridge = new FakeNativeBridge
{
    AddStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    AddGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var busyDirtyViewModel = new SettingsViewModel(busyDirtyBridge);
await busyDirtyViewModel.LoadAsync();
var dirtyPendingAddition = busyDirtyViewModel.AddForegroundManagedAppAsync();
await busyDirtyBridge.AddStarted.Task;
busyDirtyViewModel.HoverDelayMs = 315;
Expect(!await busyDirtyViewModel.FlushPendingSaveAsync(),
    "a close with a real unsaved edit must still be refused while a native command owns the model");
busyDirtyBridge.AddGate.SetResult(true);
await dirtyPendingAddition;
Expect(await busyDirtyViewModel.FlushPendingSaveAsync() && busyDirtyBridge.Config.HoverDelayMs == 315,
    "the refused close must commit the edit once the native command has finished");

var saveCancellationBridge = new FakeNativeBridge
{
    WriteStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    WriteGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
using var saveLifetimeCancellation = new CancellationTokenSource();
var saveCancellationViewModel = new SettingsViewModel(saveCancellationBridge);
await saveCancellationViewModel.LoadAsync(saveLifetimeCancellation.Token);
saveCancellationViewModel.HoverDelayMs = 315;
var saveNotificationsAfterCancel = 0;
var saveOperationCanceled = false;
saveCancellationViewModel.PropertyChanged += (_, _) =>
{
    if (saveOperationCanceled)
    {
        saveNotificationsAfterCancel++;
    }
};
var pendingSave = saveCancellationViewModel.SaveAsync();
await saveCancellationBridge.WriteStarted.Task;
var saveStatusBeforeCancel = saveCancellationViewModel.StatusMessage;
saveOperationCanceled = true;
saveLifetimeCancellation.Cancel();
var saveCancellationObserved = false;
try
{
    await pendingSave;
}
catch (OperationCanceledException)
{
    saveCancellationObserved = true;
}
Expect(saveCancellationObserved,
    "a save without an explicit token must inherit the window lifetime token");
Expect(saveCancellationBridge.Config.HoverDelayMs != 315,
    "a canceled save must not commit configuration after window shutdown");
Expect(saveCancellationViewModel.StatusMessage == saveStatusBeforeCancel,
    "a canceled save must not update status after window shutdown");
Expect(saveNotificationsAfterCancel == 0,
    "a canceled save must not publish property changes after window shutdown");

var applicationsBridge = new FakeNativeBridge
{
    Config = new AppConfig { ManagedProcessPaths = [@"C:\Apps\Existing.exe"] },
    AddGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
    AddStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously),
};
var applicationsViewModel = new SettingsViewModel(applicationsBridge);
await applicationsViewModel.LoadAsync();
var addingForeground = applicationsViewModel.AddForegroundManagedAppAsync();
await applicationsBridge.AddStarted.Task;
applicationsViewModel.HoverDelayMs = 315;
applicationsBridge.AddGate.SetResult(true);
await addingForeground;
Expect(applicationsViewModel.HoverDelayMs == 315,
    "an in-flight app addition must not overwrite later local edits");
Expect(applicationsViewModel.ManagedProcessPaths.Any(path =>
        string.Equals(path, @"C:\Apps\Foreground.exe", StringComparison.OrdinalIgnoreCase)),
    "the foreground application addition must remain visible after a concurrent edit");
Expect(applicationsViewModel.CanApply,
    "a concurrent edit during app addition must remain applicable");

var refreshBridge = new FakeNativeBridge
{
    Config = new AppConfig { ManagedProcessPaths = [@"C:\Apps\Existing.exe"] },
};
var refreshViewModel = new SettingsViewModel(refreshBridge);
await refreshViewModel.LoadAsync();
refreshBridge.FailNextRead = true;
await refreshViewModel.AddForegroundManagedAppAsync();
Expect(refreshViewModel.RequiresNativeRefresh,
    "a native app addition with a failed read must require a refresh");
refreshViewModel.HoverDelayMs = 315;
Expect(!refreshViewModel.CanApply,
    "a stale full configuration must not be applicable after a native app addition");
Expect(!refreshViewModel.CanAddForegroundApplication,
    "a stale native application list must reject another foreground-app addition");
Expect(!await refreshViewModel.FlushPendingSaveAsync(),
    "close must be refused when native-refresh protection blocks unsaved edits");
var writesBeforeRefresh = refreshBridge.WriteCount;
var additionsBeforeRefresh = refreshBridge.AddCount;
await refreshViewModel.SaveAsync();
await refreshViewModel.AddForegroundManagedAppAsync();
Expect(refreshBridge.WriteCount == writesBeforeRefresh,
    "a pending native application refresh must block full-config writes");
Expect(refreshBridge.AddCount == additionsBeforeRefresh,
    "a pending native application refresh must block another native addition");
await refreshViewModel.RefreshNativeApplicationListAsync();
Expect(!refreshViewModel.RequiresNativeRefresh,
    "a successful follow-up read must unblock configuration apply");
Expect(refreshViewModel.ManagedProcessPaths.Any(path =>
        string.Equals(path, @"C:\Apps\Foreground.exe", StringComparison.OrdinalIgnoreCase)),
    "a refreshed application list must retain the native-side addition");
Expect(refreshViewModel.CanApply,
    "a refresh must preserve later local edits and make them applicable again");

var appColors = AppConfig.ParseNativeKeyValue("version=1\n" +
    "appIndicatorColor=#aabbcc|C:/Apps/Editor.exe\n" +
    "appIndicatorColor=#123456|c:\\apps\\EDITOR.EXE\n" +
    "appIndicatorColor=#BAD|C:\\Apps\\Editor.exe\n" +
    "appIndicatorColor=#654321|\\\\server\\share\\Other.exe\n");
Expect(appColors.ApplicationIndicatorColors.Count == 2 &&
    appColors.ApplicationIndicatorColors[@"C:\Apps\Editor.exe"] == "#123456",
    "case-insensitive duplicate executable colors use the last valid entry");
var colorsRoundtrip = AppConfig.ParseNativeKeyValue(appColors.ToNativeKeyValue());
Expect(colorsRoundtrip.ApplicationIndicatorColors.Count == 2 &&
    colorsRoundtrip.ApplicationIndicatorColors[@"\\SERVER\SHARE\other.exe"] == "#654321",
    "repeated appIndicatorColor records survive protocol roundtrip including UNC identity");
var colorsCopy = appColors.Copy();
colorsCopy.ApplicationIndicatorColors.Clear();
Expect(appColors.ApplicationIndicatorColors.Count == 2, "config copies must not alias color overrides");
foreach (var invalidPath in new[] { "relative.exe", @"C:relative.exe", @"C:\", @"\\server\share.exe",
    @"C:\bad|app.exe", @"C:\bad?app.exe", @"C:\bad:app.exe", "C:\\Apps\\evil\n.exe", @"C:\Apps\folder\",
    @"C:\Apps\foo.txt", @"C:\Apps\tool.com" })
{
    Expect(!AppConfig.TryNormalizeApplicationIndicatorColor(invalidPath, "#123456", out _, out _),
        $"invalid override executable path must be rejected: {invalidPath}");
}
foreach (var invalidColor in new[] { "red", "#12345", "#1234567", "#GGHHII", "#123456\n", " #123456" })
    Expect(!AppConfig.TryNormalizeApplicationIndicatorColor(@"C:\App.exe", invalidColor, out _, out _),
        "invalid override colors must be rejected");
var rawColors = new AppConfig { ApplicationIndicatorColors = new()
{
    [@"C:/Apps/Editor.exe"] = "#abcdef",
    [@"c:\apps\EDITOR.exe"] = "#112233",
    ["relative.exe"] = "#445566",
    [@"C:\Bad.exe"] = "invalid",
} };
Expect(rawColors.Validate().Count == 2, "validation reports invalid overrides before normalization");
var normalizedColors = rawColors.NormalizeCopy();
Expect(normalizedColors.ApplicationIndicatorColors.Count == 1 &&
    normalizedColors.ApplicationIndicatorColors[@"C:\Apps\Editor.exe"] == "#112233",
    "normalization rejects invalid overrides and merges canonical executable identity");
var colorBridge = new FakeNativeBridge { Config = new AppConfig
{
    ManagedProcessPaths = [@"C:\Apps\Editor.exe", @"C:\Apps\Other.exe"],
    IndicatorUsesCustomColor = true, IndicatorCustomColor = "#AABBCC",
    ApplicationIndicatorColors = new(StringComparer.OrdinalIgnoreCase) { [@"C:\Apps\Other.exe"] = "#445566" },
} };
var colorVm = new SettingsViewModel(colorBridge);
await colorVm.LoadAsync();
Expect(colorVm.GetEffectiveApplicationIndicatorColor(@"C:\Apps\Editor.exe") == "#AABBCC",
    "picker and swatch follow enabled global custom color when no override exists");
Expect(colorVm.GetEffectiveApplicationIndicatorColor(@"C:\Apps\Other.exe") == "#445566",
    "per-app color takes priority over global custom color");
foreach (var malformedFallback in new[] { "XAABBCC", "# AABBC", "#GGHHII" })
{
    colorVm.IndicatorCustomColor = malformedFallback;
    Expect(colorVm.GetEffectiveApplicationIndicatorColor(@"C:\Apps\Editor.exe") is null,
        "malformed global color must not be passed to swatch or picker");
}
colorVm.IndicatorCustomColor = "#AABBCC";
colorVm.IndicatorUsesCustomColor = false;
Expect(colorVm.GetEffectiveApplicationIndicatorColor(@"C:\Apps\Editor.exe") is null,
    "disabled global color leaves icon-derived default");
colorVm.IndicatorUsesCustomColor = true;
await colorVm.SaveAsync();
Expect(AppConfig.TryNormalizeApplicationIndicatorColor(@"C:\Apps\tool.EXE", "#123456", out _, out _) &&
    !AppConfig.TryNormalizeApplicationIndicatorColor(@"É:\Apps\tool.exe", "#123456", out _, out _),
    "Native-compatible paths accept case-insensitive exe suffixes and require ASCII drive letters");
var colorChangeEvents = 0;
colorVm.SettingsChanged += (_, _) => colorChangeEvents++;
Expect(!colorVm.SetApplicationIndicatorColor(@"C:\Apps\Editor.exe", "bad") && !colorVm.CanApply,
    "invalid color must not dirty config");
Expect(colorVm.SetApplicationIndicatorColor(@"c:/apps/EDITOR.exe", "#abcdef") && colorVm.CanApply && colorChangeEvents == 1,
    "confirmed color edits normalize identity and enter the autosave pipeline");
colorBridge.WriteGate = new(TaskCreationOptions.RunContinuationsAsynchronously);
colorBridge.WriteStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
var colorSave = colorVm.SaveAsync();
await colorBridge.WriteStarted.Task;
colorVm.SetApplicationIndicatorColor(@"C:\Apps\Editor.exe", "#123456");
colorBridge.WriteGate.SetResult(true);
await colorSave;
Expect(colorVm.GetApplicationIndicatorColor(@"C:\Apps\Editor.exe") == "#123456" && colorVm.CanApply,
    "in-flight save completion must not overwrite a later color edit");
await colorVm.SaveAsync();
Expect(colorBridge.Config.ApplicationIndicatorColors[@"C:\Apps\Editor.exe"] == "#123456",
    "color edit reaches native config on save");
colorVm.SetApplicationIndicatorColor(@"C:\Apps\Editor.exe", null);
await colorVm.SaveAsync();
Expect(!colorBridge.Config.ApplicationIndicatorColors.ContainsKey(@"C:\Apps\Editor.exe") &&
    colorBridge.Config.IndicatorUsesCustomColor && colorBridge.Config.IndicatorCustomColor == "#AABBCC",
    "follow default removes only the override and preserves global custom fallback");
colorVm.RemoveManagedProcessPath(@"c:\apps\OTHER.exe");
await colorVm.SaveAsync();
Expect(colorBridge.Config.ApplicationIndicatorColors.Count == 0,
    "removing an application also removes its case-insensitive color override");
var listRaises = new List<string>();
colorVm.PropertyChanged += (_, e) =>
{
    if (e.PropertyName is nameof(SettingsViewModel.ManagedProcessPaths) or
        nameof(SettingsViewModel.StowedApplicationPaths)) listRaises.Add(e.PropertyName!);
};
colorVm.SetApplicationIndicatorColor(@"C:\Apps\Editor.exe", "#0F0F0F");
await colorVm.SaveAsync();
colorVm.HoverDelayMs += 10;
await colorVm.SaveAsync();
Expect(listRaises.Count == 0,
    "autosave and colour edits must not rebuild unchanged application lists");
// Editor.exe stays colourable below through KnownAppPaths (explicitly stowed).
colorVm.RemoveManagedProcessPath(@"C:\Apps\Editor.exe");
Expect(listRaises.Contains(nameof(SettingsViewModel.ManagedProcessPaths)),
    "removing an application still refreshes the managed list");
listRaises.Clear();
await colorVm.SaveAsync();
Expect(listRaises.Count == 0,
    "the save after a removal does not rebuild the list a second time");

var resetColors = new AppConfig
{
    ManagedProcessPaths = [@"C:\Apps\Editor.exe"],
    LaunchAtLogin = true,
    Language = "en",
    IndicatorUsesCustomColor = true,
    IndicatorCustomColor = "#AABBCC",
    PinnedWindowOutline = true,
    ApplicationIndicatorColors = new(StringComparer.OrdinalIgnoreCase)
    {
        [@"C:\Apps\Editor.exe"] = "#123456",
        [@"C:\Apps\Unmanaged.exe"] = "#654321",
    },
};
resetColors.ResetInteraction();
Expect(!resetColors.PinnedWindowOutline, "interaction reset turns the pinned outline off like macOS");
Expect(resetColors.ApplicationIndicatorColors.Count == 0 && !resetColors.IndicatorUsesCustomColor &&
    resetColors.IndicatorCustomColor == new AppConfig().IndicatorCustomColor,
    "interaction reset restores global indicator defaults and clears every per-app override");
Expect(resetColors.ManagedProcessPaths.SequenceEqual(new[] { @"C:\Apps\Editor.exe" }) &&
    resetColors.LaunchAtLogin && resetColors.Language == "en",
    "interaction reset preserves managed applications and unrelated general settings");
Expect(!resetColors.ToNativeKeyValue().Contains("appIndicatorColor=") &&
    AppConfig.ParseNativeKeyValue(resetColors.ToNativeKeyValue()).ApplicationIndicatorColors.Count == 0,
    "reset protocol roundtrip must not resurrect color overrides");
colorVm.SetApplicationIndicatorColor(@"C:\Apps\Editor.exe", "#112233");
await colorVm.SaveAsync();
var changesBeforeReset = colorChangeEvents;
colorVm.ResetInteraction();
Expect(colorVm.GetApplicationIndicatorColor(@"C:\Apps\Editor.exe") is null &&
    colorVm.GetEffectiveApplicationIndicatorColor(@"C:\Apps\Editor.exe") is null &&
    colorVm.CanApply && colorChangeEvents == changesBeforeReset + 1,
    "ViewModel reset clears effective custom colors and enters the autosave pipeline");
await colorVm.SaveAsync();
Expect(colorBridge.Config.ApplicationIndicatorColors.Count == 0 && !colorBridge.Config.IndicatorUsesCustomColor,
    "saved interaction reset sends cleared overrides to Native");

// Native records every explicit stow under its own repeated `knownApp=` key.
// The companion reads that record to offer a per-app colour and must never
// write it back, so an older companion cannot erase the colour entry points.
var knownAppPayload = new System.Text.StringBuilder("version=1\n");
knownAppPayload.Append("knownApp=C:/Apps/WeChat.exe\n");
knownAppPayload.Append("knownApp=c:\\apps\\WECHAT.exe\n");
knownAppPayload.Append("knownApp=//server/share/Tool.exe\n");
knownAppPayload.Append("knownApp=relative.exe\n");
knownAppPayload.Append("knownApp=\n");
for (var index = 0; index < AppConfig.MaxKnownAppPaths + 5; index++)
    knownAppPayload.Append("knownApp=C:\\Apps\\Extra").Append(index).Append(".exe\n");
var knownApps = AppConfig.ParseNativeKeyValue(knownAppPayload.ToString());
Expect(knownApps.KnownAppPaths.Count == AppConfig.MaxKnownAppPaths &&
    knownApps.KnownAppPaths[0] == @"C:\Apps\Extra5.exe" &&
    knownApps.KnownAppPaths[^1] == @"C:\Apps\Extra54.exe",
    "knownApp records deduplicate, reject invalid paths, and stay bounded like native");
Expect(!knownApps.ToNativeKeyValue().Contains("knownApp=") &&
    AppConfig.ParseNativeKeyValue(knownApps.ToNativeKeyValue()).KnownAppPaths.Count == 0,
    "the companion must never write the native-owned knownApp records back");
var knownAppsCopy = knownApps.Copy();
knownAppsCopy.KnownAppPaths.Clear();
Expect(knownApps.KnownAppPaths.Count == AppConfig.MaxKnownAppPaths,
    "config copies must not alias the stowed-application record");

// Colouring an explicitly stowed app must not be a hidden route into
// automatic takeover: the override is written, managedProcessPaths is not.
var stowedBridge = new FakeNativeBridge { Config = new AppConfig
{
    ManagedProcessPaths = [@"C:\Apps\Editor.exe"],
    KnownAppPaths = [@"C:\Apps\WeChat.exe"],
} };
var stowedVm = new SettingsViewModel(stowedBridge);
await stowedVm.LoadAsync();
Expect(stowedVm.StowedApplicationPaths.SequenceEqual(new[] { @"C:\Apps\WeChat.exe" }),
    "the stowed list shows explicitly stowed apps without repeating the managed ones");
Expect(stowedVm.SetApplicationIndicatorColor(@"c:/apps/WECHAT.exe", "#123456"),
    "an explicitly stowed application must be colour-overridable from the settings page");
await stowedVm.SaveAsync();
Expect(stowedBridge.Config.ApplicationIndicatorColors[@"C:\Apps\WeChat.exe"] == "#123456" &&
    !stowedBridge.Config.ManagedProcessPaths.Contains(@"C:\Apps\WeChat.exe", StringComparer.OrdinalIgnoreCase),
    "colouring a stowed application writes only appIndicatorColor, never managedProcessPaths");
Expect(stowedBridge.Config.ManagedProcessPaths.Contains(@"C:\Apps\Editor.exe", StringComparer.OrdinalIgnoreCase),
    "a colour edit must not disturb the existing automatic-takeover list");
Expect(!stowedVm.SetApplicationIndicatorColor(@"C:\Apps\NeverSeen.exe", "#123456"),
    "an application outside both lists stays non-editable");

// The Settings action stows what was in front before Settings opened. Native
// resolves that target and answers with an explicit outcome, so the page can
// report "nothing to stow" and "your native build is older" instead of
// presenting either as a successful stow.
var stowActionBridge = new FakeNativeBridge { Config = new AppConfig() };
var stowActionVm = new SettingsViewModel(stowActionBridge);
await stowActionVm.LoadAsync();
Expect(stowActionVm.CanStowPreviousForeground && !stowActionVm.CanApply,
    "a connected bridge must offer the stow action without dirtying the configuration");
await stowActionVm.StowPreviousForegroundAsync();
Expect(stowActionBridge.StowCount == 1 &&
    stowActionVm.StatusMessage == "已收纳设置窗口打开前的前台窗口。" &&
    stowActionVm.StowedApplicationPaths.Contains(@"C:\Apps\Stowed.exe"),
    "the stow action reports the native reply and lists the newly stowed application");
Expect(!stowActionVm.CanApply,
    "merging the stowed-application record must not ask the user to apply a change the companion never sends");
stowActionBridge.StowResult = NativeBridgeProtocol.StowPreviousForegroundResult.NoUsableTarget;
await stowActionVm.StowPreviousForegroundAsync();
Expect(stowActionVm.StatusMessage == "没有可收纳的前台窗口：它可能已关闭，或 Ledge 没有记录到它。",
    "an unusable remembered target must be reported instead of guessed around");
stowActionBridge.StowResult = NativeBridgeProtocol.StowPreviousForegroundResult.Unsupported;
await stowActionVm.StowPreviousForegroundAsync();
Expect(stowActionVm.StatusMessage.Contains("版本较旧"),
    "an older native build must never be reported as a successful stow");

// The stow itself can succeed while the follow-up read of the record fails:
// the page must say the window moved *and* that the list is stale.
stowActionBridge.StowResult = NativeBridgeProtocol.StowPreviousForegroundResult.Stowed;
stowActionBridge.FailNextRead = true;
await stowActionVm.StowPreviousForegroundAsync();
Expect(stowActionVm.StatusMessage.StartsWith("已收纳设置窗口打开前的前台窗口。") &&
    stowActionVm.StatusMessage.Contains("应用列表未刷新"),
    "a failed stow-record refresh must not be reported as a failed stow");
stowActionBridge.IsConnected = false;
stowActionVm.RefreshBridgeStatus();
Expect(!stowActionVm.CanStowPreviousForeground,
    "a disconnected bridge must disable the stow action");

// A one-shot autosave timer can expire while a non-save bridge action is busy.
// Completing the action must schedule another timer, not strand the dirty edit.
foreach (var action in new[] { "stow", "add", "refresh" })
{
    var bridge = new FakeNativeBridge
    {
        Config = new AppConfig { KnownAppPaths = [@"C:\Apps\Foreground.exe"] },
    };
    var vm = new SettingsViewModel(bridge);
    await vm.LoadAsync();
    Task pending;
    var gate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    var started = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    if (action == "stow")
    {
        bridge.StowGate = gate;
        bridge.StowStarted = started;
        pending = vm.StowPreviousForegroundAsync();
    }
    else if (action == "add")
    {
        bridge.AddGate = gate;
        bridge.AddStarted = started;
        pending = vm.AddForegroundManagedAppAsync();
    }
    else
    {
        bridge.FailNextRead = true;
        await vm.AddForegroundManagedAppAsync();
        bridge.ReadGate = gate;
        bridge.ReadStarted = started;
        pending = vm.RefreshNativeApplicationListAsync();
    }
    await started.Task;
    vm.HoverDelayMs = 317;
    await vm.SaveAsync(); // Models the single-shot timer firing during the action.
    var resumed = 0;
    var actionNotifications = new HashSet<string>();
    vm.PropertyChanged += (_, e) => actionNotifications.Add(e.PropertyName!);
    vm.SettingsChanged += (_, _) => resumed++;
    gate.SetResult(true);
    await pending;
    Expect(resumed == 1, $"{action} must resume the autosave timer for in-flight edits");
    if (action != "stow")
    {
        Expect(!vm.StowedApplicationPaths.Contains(@"C:\Apps\Foreground.exe") &&
               actionNotifications.Contains(nameof(SettingsViewModel.StowedApplicationPaths)) &&
               actionNotifications.Contains(nameof(SettingsViewModel.HasStowedApplicationPaths)) &&
               actionNotifications.Contains(nameof(SettingsViewModel.StowedApplicationEmptyMessage)),
            $"{action} readback must update the filtered stowed-list bindings after a concurrent edit");
    }
    await vm.SaveAsync();
    Expect(bridge.Config.HoverDelayMs == 317, $"{action} must preserve the queued edit");
}

var listBridge = new FakeNativeBridge
{
    Config = new AppConfig
    {
        ManagedProcessPaths = [@"C:\Apps\Existing.exe"],
        KnownAppPaths = [@"C:\Apps\Existing.exe"],
    },
};
var listVm = new SettingsViewModel(listBridge);
await listVm.LoadAsync();
var listNotifications = new HashSet<string>();
listVm.PropertyChanged += (_, e) => listNotifications.Add(e.PropertyName!);
listVm.RemoveManagedProcessPath(@"C:\Apps\Existing.exe");
Expect(listVm.StowedApplicationPaths.Contains(@"C:\Apps\Existing.exe") &&
       listNotifications.Contains(nameof(SettingsViewModel.StowedApplicationPaths)) &&
       listNotifications.Contains(nameof(SettingsViewModel.HasStowedApplicationPaths)) &&
       listNotifications.Contains(nameof(SettingsViewModel.StowedApplicationEmptyMessage)),
    "removal from automatic takeover must immediately update all stowed-list bindings");

// 2026-10-16 settings redesign: presets read back from the values they set,
// one choice per shortcut, and adding a running app as a local edit.
var presetBridge = new FakeNativeBridge { Config = new AppConfig() };
var presetVm = new SettingsViewModel(presetBridge);
await presetVm.LoadAsync();
Expect(presetVm.FeelPreset == "balanced", "the factory edge values must read as the balanced feel");
Expect(!presetVm.HasStatusToShow, "a routine load must not show the status bar");
var presetNotifications = new HashSet<string>();
presetVm.PropertyChanged += (_, e) => presetNotifications.Add(e.PropertyName!);
presetVm.FeelPreset = "quick";
Expect(presetVm.HoverDelayMs == 0 && presetVm.CollapseDwellMs == 150 &&
       presetVm.HoverToleranceX == 8 && presetVm.HoverToleranceY == 8 && presetVm.FeelPreset == "quick",
    "choosing a feel must set all four values");
Expect(presetNotifications.Contains(nameof(SettingsViewModel.HoverDelayMs)) &&
       presetNotifications.Contains(nameof(SettingsViewModel.FeelSummary)),
    "choosing a feel must refresh the sliders it moved");
presetVm.HoverDelayMs = 317;
Expect(presetVm.FeelPreset == "custom" && presetVm.FeelSummary == Strings.Get("FeelCustomSummary"),
    "a value off every preset must read as custom");
presetVm.FeelPreset = "custom";
Expect(presetVm.HoverDelayMs == 317, "the custom placeholder must not overwrite values");
presetVm.MotionPreset = "slow";
Expect(presetVm.SlideDurationMs == 360 && presetVm.MotionPreset == "slow", "choosing a motion must set the duration");
presetVm.SlideDurationMs = 333;
Expect(presetVm.MotionPreset == "custom" && presetVm.MotionSummary.Contains("333"),
    "an off-preset duration must read as custom and name its value");
presetVm.StowHotkeyChoice = 0;
Expect(!presetVm.StowHotkeyEnabled && presetVm.StowHotkeyChoice == 0, "the off choice must disable the shortcut");
presetVm.StowHotkeyChoice = 0x4C;
Expect(presetVm.StowHotkeyEnabled && presetVm.StowHotkeyVirtualKey == 0x4C, "a key choice must enable the shortcut");
Expect(presetVm.HotkeyChoices.Skip(1).Select(choice => choice.Value)
           .SequenceEqual(presetVm.HotkeyKeys.Select(key => key.Value)),
    "the shortcut choices must cover exactly the keys a config can hold");
Expect(presetVm.AddManagedProcessPath(@"C:\Apps\New.exe") &&
       presetVm.ManagedProcessPaths.Contains(@"C:\Apps\New.exe"), "a running app must be addable");
Expect(!presetVm.AddManagedProcessPath(@"c:\apps\NEW.exe"), "adding the same app twice must be refused");
Expect(!presetVm.AddManagedProcessPath(@"Apps\Relative.exe"), "a relative path must be refused");
await presetVm.SaveAsync();
Expect(presetBridge.Config.ManagedProcessPaths.Contains(@"C:\Apps\New.exe") &&
       presetBridge.Config.StowHotkeyVirtualKey == 0x4C && presetBridge.Config.SlideDurationMs == 333,
    "local edits must save through the normal apply path");
Expect(!presetVm.HasStatusToShow, "a routine save must not show the status bar");
presetVm.IndicatorCustomColor = "bad";
Expect(presetVm.HasStatusToShow, "a refused change must show the status bar");
presetVm.IndicatorCustomColor = "#0A84FF";
await presetVm.SaveAsync();
Expect(!presetVm.HasStatusToShow, "a valid save must hide the status bar again");
presetBridge.IsConnected = false;
presetVm.RefreshBridgeStatus();
Expect(presetVm.HasStatusToShow, "a lost connection must show the status bar");
var unloadedVm = new SettingsViewModel(new FakeNativeBridge { IsConnected = false });
Expect(!unloadedVm.HasStatusToShow, "the window must not flash the status bar before the first load");

var disconnectedStowBridge = new NativeBridge(0, null);
var stowTransportFailure = false;
try
{
    await disconnectedStowBridge.StowPreviousForegroundAsync();
}
catch (NativeBridge.NativeBridgeCommandException)
{
    stowTransportFailure = true;
}
Expect(stowTransportFailure, "stow transport failure must not be returned as an unsupported command");
using var canceledStowToken = new CancellationTokenSource();
canceledStowToken.Cancel();
var stowCanceled = false;
try
{
    await disconnectedStowBridge.StowPreviousForegroundAsync(canceledStowToken.Token);
}
catch (OperationCanceledException)
{
    stowCanceled = true;
}
Expect(stowCanceled, "stow pre-send cancellation must propagate like the other bridge actions");

var unreadBridge = new FakeNativeBridge
{
    FailReads = true,
    Config = new AppConfig { IndicatorOpacity = 0.4 },
};
var unreadVm = new SettingsViewModel(unreadBridge);
await unreadVm.LoadAsync();
unreadVm.HoverDelayMs = 315;
Expect(!unreadVm.CanApply && !unreadVm.CanAddForegroundApplication,
    "a failed initial read must not enable writes of default settings");
await unreadVm.SaveAsync();
Expect(!await unreadVm.FlushPendingSaveAsync() && unreadBridge.WriteCount == 0 &&
       unreadBridge.Config.IndicatorOpacity == 0.4,
    "manual save and close-flush must never replace unread native settings with defaults");
await unreadVm.AddForegroundManagedAppAsync();
Expect(unreadBridge.AddCount == 0, "adding an app must not bypass the initial-read guard");
unreadBridge.FailReads = false;
await unreadVm.LoadAsync();
Expect(unreadVm.HasLoadedConfig && unreadVm.CanAddForegroundApplication &&
       unreadVm.IndicatorOpacity == 0.4,
    "a successful retry must unlock the editor with the actual native configuration");

var lateStatusBridge = new FakeNativeBridge
{
    StatusStarted = new(TaskCreationOptions.RunContinuationsAsynchronously),
    StatusGate = new(TaskCreationOptions.RunContinuationsAsynchronously),
};
var lateStatusVm = new SettingsViewModel(lateStatusBridge);
var lateStatusLoad = lateStatusVm.LoadAsync();
await lateStatusBridge.StatusStarted.Task;
lateStatusVm.StopRetries();
var lateStatusMessage = lateStatusVm.StatusMessage;
var lateStatusNotifications = 0;
lateStatusVm.PropertyChanged += (_, _) => lateStatusNotifications++;
lateStatusBridge.StatusGate.SetResult(true);
await lateStatusLoad;
Expect(lateStatusVm.StatusMessage == lateStatusMessage && lateStatusNotifications == 0,
    "a late load-status reply after shutdown must not publish settings state");


// Native may accept unrelated settings while persisting the actual Run-entry
// state rather than the unchanged launch-at-login value in our submission.
foreach (var warning in new[]
{
    NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable,
    NativeBridgeProtocol.SettingsApplyResult.AppliedHotkeysUnavailable,
})
{
    var bridge = new FakeNativeBridge
    {
        Config = new AppConfig { LaunchAtLogin = true },
        EffectiveLaunchAtLogin = false,
        ApplyStatus = warning,
    };
    var vm = new SettingsViewModel(bridge);
    await vm.LoadAsync();
    vm.HoverDelayMs = 318;
    await vm.SaveAsync();
    Expect(!vm.LaunchAtLogin && !vm.CanApply && bridge.Config.HoverDelayMs == 318,
        "accepted warnings must reconcile the persisted login value, even when a hotkey warning takes priority");
    vm.HoverDelayMs = 319;
    await vm.SaveAsync();
    Expect(!bridge.LastSubmittedConfig!.LaunchAtLogin,
        "the next unrelated save must not resubmit the stale requested login value");
}

var loginReadFailureBridge = new FakeNativeBridge
{
    Config = new AppConfig { LaunchAtLogin = true },
    EffectiveLaunchAtLogin = false,
    ApplyStatus = NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable,
};
var loginReadFailureVm = new SettingsViewModel(loginReadFailureBridge);
await loginReadFailureVm.LoadAsync();
loginReadFailureVm.HoverDelayMs = 318;
loginReadFailureBridge.FailReads = true;
await loginReadFailureVm.SaveAsync();
Expect(loginReadFailureBridge.WriteCount == 1 && loginReadFailureVm.CanApply &&
       loginReadFailureVm.StatusMessage.Contains("已应用"),
    "failed readback must retain a retry and acknowledge the already-accepted write");
await loginReadFailureVm.SaveAsync();
Expect(loginReadFailureBridge.WriteCount == 1,
    "an unresolved effective login value must be read before another full-config write");
loginReadFailureBridge.FailReads = false;
await loginReadFailureVm.SaveAsync();
Expect(!loginReadFailureVm.LaunchAtLogin && !loginReadFailureVm.CanApply &&
       !loginReadFailureBridge.LastSubmittedConfig!.LaunchAtLogin,
    "readback retry must recover without resubmitting stale login state");

// Preserve edits during readback, including toggling away and back to the
// submitted login value. Value equality alone cannot recognize that intent.
foreach (var editLogin in new[] { false, true })
{
    var bridge = new FakeNativeBridge
    {
        Config = new AppConfig { LaunchAtLogin = true },
        EffectiveLaunchAtLogin = false,
        ApplyStatus = NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable,
    };
    var vm = new SettingsViewModel(bridge);
    await vm.LoadAsync();
    bridge.ReadGate = new(TaskCreationOptions.RunContinuationsAsynchronously);
    bridge.ReadStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
    vm.HoverDelayMs = 318;
    var save = vm.SaveAsync();
    await bridge.ReadStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
    vm.HoverDelayMs = 319;
    if (editLogin)
    {
        vm.LaunchAtLogin = false;
        vm.LaunchAtLogin = true;
    }
    bridge.ReadGate.SetResult(true);
    await save;
    Expect(vm.HoverDelayMs == 319 && vm.LaunchAtLogin == editLogin && vm.CanApply,
        "readback must merge only the unedited login field and preserve later edits");
}


// A readback that finishes after shutdown must not publish its reconciled field.
var canceledLoginBridge = new FakeNativeBridge
{
    Config = new AppConfig { LaunchAtLogin = true },
    EffectiveLaunchAtLogin = false,
    ApplyStatus = NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable,
};
var canceledLoginVm = new SettingsViewModel(canceledLoginBridge);
using var canceledLoginLifetime = new CancellationTokenSource();
await canceledLoginVm.LoadAsync(canceledLoginLifetime.Token);
canceledLoginBridge.ReadGate = new(TaskCreationOptions.RunContinuationsAsynchronously);
canceledLoginBridge.ReadStarted = new(TaskCreationOptions.RunContinuationsAsynchronously);
canceledLoginBridge.IgnoreReadCancellation = true;
canceledLoginVm.HoverDelayMs = 318;
var canceledLoginSave = canceledLoginVm.SaveAsync();
await canceledLoginBridge.ReadStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
canceledLoginLifetime.Cancel();
var canceledLoginNotifications = 0;
canceledLoginVm.PropertyChanged += (_, _) => canceledLoginNotifications++;
canceledLoginBridge.ReadGate.SetResult(true);
var canceledLoginObserved = false;
try { await canceledLoginSave; }
catch (OperationCanceledException) { canceledLoginObserved = true; }
Expect(canceledLoginObserved && canceledLoginNotifications == 0 && canceledLoginVm.LaunchAtLogin,
    "canceled readback must not publish the effective login field into a closed settings window");

// Transport failures leave application outcome uncertain. The previous apply
// status belongs to another command and must never rewrite this error.
foreach (int? error in new int?[] { 1460, 0, null })
{
    var failed = NativeBridge.NativeBridgeCommandResult.Failed(
        "transport outcome unknown", error, messageStarted: true);
    var statusQueries = 0;
    var explained = await NativeBridge.ExplainRejectedWriteAsync(failed, () =>
    {
        statusQueries++;
        return Task.FromResult(NativeBridgeProtocol.SettingsApplyResult.RejectedHotkeyConflict);
    });
    Expect(statusQueries == 0 && explained == failed,
        "a timeout/transport failure must preserve its error without querying stale apply status");
}
foreach (var notRejected in new[]
{
    NativeBridge.NativeBridgeCommandResult.Sent(1),
    NativeBridge.NativeBridgeCommandResult.CanceledBeforeSend(),
    NativeBridge.NativeBridgeCommandResult.CompletedAfterCancellation(),
})
{
    var unchanged = await NativeBridge.ExplainRejectedWriteAsync(notRejected,
        () => throw new InvalidOperationException("non-rejections must not query status"));
    Expect(unchanged == notRejected, "success and cancellation results must retain their original outcome");
}
var rejectedWrite = NativeBridge.NativeBridgeCommandResult.Rejected();
var rejectedQueries = 0;
var explainedRejection = await NativeBridge.ExplainRejectedWriteAsync(rejectedWrite, () =>
{
    rejectedQueries++;
    return Task.FromResult(NativeBridgeProtocol.SettingsApplyResult.RejectedConfigSave);
});
Expect(rejectedQueries == 1 && explainedRejection.NativeRejected &&
       explainedRejection.ErrorMessage!.Contains("配置文件"),
    "an acknowledged zero apply reply must still receive specific rejection diagnostics");
foreach (var staleStatus in new[]
{
    NativeBridgeProtocol.SettingsApplyResult.Applied,
    NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable,
    NativeBridgeProtocol.SettingsApplyResult.AppliedHotkeysUnavailable,
    NativeBridgeProtocol.SettingsApplyResult.None,
    (NativeBridgeProtocol.SettingsApplyResult)999,
})
{
    var explained = await NativeBridge.ExplainRejectedWriteAsync(rejectedWrite,
        () => Task.FromResult(staleStatus));
    Expect(explained == rejectedWrite,
        "success warnings or unknown status must not relabel a rejected write as applied");
}
var failedStatusRead = await NativeBridge.ExplainRejectedWriteAsync(rejectedWrite,
    () => Task.FromException<NativeBridgeProtocol.SettingsApplyResult>(new IOException("status read failed")));
Expect(failedStatusRead == rejectedWrite,
    "best-effort rejection diagnostics must preserve the acknowledged rejection when status lookup fails");

var lifecycle = new NativeRuntimeLifecycle();
Expect(lifecycle.State == NativeRuntimeState.Created, "native lifecycle must start in Created");
Expect(!lifecycle.TryRequestStop(), "native lifecycle must reject stop before start");
Expect(lifecycle.TryStart() && lifecycle.State == NativeRuntimeState.Starting,
    "native lifecycle must enter Starting exactly once");
Expect(lifecycle.MarkRunning() && lifecycle.State == NativeRuntimeState.Running,
    "native lifecycle must publish Running after readiness");
Expect(lifecycle.TryRequestStop() && lifecycle.State == NativeRuntimeState.StopRequested,
    "native lifecycle must record an accepted stop request");
Expect(lifecycle.MarkStopped() && lifecycle.State == NativeRuntimeState.Stopped,
    "native lifecycle must publish Stopped after Run returns");
Expect(lifecycle.TryDestroy() && lifecycle.State == NativeRuntimeState.Destroyed,
    "native lifecycle must allow destroy only after stop");
Expect(!lifecycle.TryDestroy(), "native lifecycle must reject duplicate destroy");

// NativeRuntimeHost publishes Stopped only after NativeApi.Run returns Ok;
// NativeStopped is merely an earlier informational callback. Model the two
// dispatcher schedules with real policy, gate, and terminal-destroy actions.
foreach (var runCompletedFirst in new[] { true, false })
{
    var startupLifecycle = new NativeRuntimeLifecycle();
    Expect(startupLifecycle.TryStart(), "startup race fixture must enter Starting");
    Expect(startupLifecycle.MarkStopped(), "startup race fixture must publish Stopped");
    var shutdownGate = new NativeRuntimeShutdownGate();
    var shutdownCount = 0;
    NativeRuntimeStartupDecision? decision = null;

    void ShutdownOnce()
    {
        if (!shutdownGate.TryClaim())
        {
            return;
        }

        shutdownCount++;
        Expect(startupLifecycle.TryDestroy(),
            "the single shutdown owner must destroy a completed native runtime");
    }

    void StartupContinuation()
    {
        decision = NativeRuntimeStartupPolicy.Decide(false, startupLifecycle.State);
        if (decision == NativeRuntimeStartupDecision.Failed)
        {
            ShutdownOnce();
        }
    }

    void RunCompletedCallback()
    {
        ShutdownOnce();
    }

    if (runCompletedFirst)
    {
        RunCompletedCallback();
        StartupContinuation();
    }
    else
    {
        StartupContinuation();
        RunCompletedCallback();
    }

    Expect(decision == NativeRuntimeStartupDecision.CompletedBeforeReady,
        $"readiness=false + terminal state must bypass startup failure when runCompletedFirst={runCompletedFirst}");
    Expect(shutdownCount == 1,
        $"only one shutdown owner is allowed when runCompletedFirst={runCompletedFirst}");
    Expect(startupLifecycle.State == NativeRuntimeState.Destroyed,
        $"the shutdown owner must reach Destroyed when runCompletedFirst={runCompletedFirst}");
}

var failedLifecycle = new NativeRuntimeLifecycle();
Expect(failedLifecycle.TryStart(), "failure fixture must enter Starting");
Expect(failedLifecycle.MarkFailed(), "failure fixture must publish Failed");
Expect(NativeRuntimeStartupPolicy.Decide(false, failedLifecycle.State) ==
       NativeRuntimeStartupDecision.Failed,
    "a failed native run must remain a startup failure");
var failedShutdownGate = new NativeRuntimeShutdownGate();
var failedShutdownCount = 0;
if (failedShutdownGate.TryClaim())
{
    failedShutdownCount++;
    Expect(failedLifecycle.TryDestroy(),
        "the failure shutdown owner must destroy the failed native runtime");
}
Expect(!failedShutdownGate.TryClaim(), "a failed run must still reject duplicate shutdown");
Expect(failedShutdownCount == 1 && failedLifecycle.State == NativeRuntimeState.Destroyed,
    "failed startup cleanup must destroy exactly once");

Expect(NativeRuntimeStartupPolicy.Decide(true, NativeRuntimeState.Running) ==
       NativeRuntimeStartupDecision.Ready,
    "a ready runtime must remain a successful startup");

var stopDuringStartup = new NativeRuntimeLifecycle();
Expect(stopDuringStartup.TryStart() && stopDuringStartup.TryRequestStop(),
    "stop-during-startup fixture must reach StopRequested from Starting");
Expect(!stopDuringStartup.MarkRunning() && stopDuringStartup.State == NativeRuntimeState.StopRequested,
    "a stop requested during startup must not be overwritten by readiness");
Expect(NativeRuntimeStartupPolicy.Decide(false, stopDuringStartup.State) ==
       NativeRuntimeStartupDecision.CompletedBeforeReady,
    "a stop requested before readiness is a clean early exit, not a startup failure");

// Portable completion-barrier coverage: a waiter must remain pending until the
// producer publishes the actual terminal result, and duplicate completion must
// be rejected. This does not instantiate WinUI or fake a native host.
var completionBarrier = new NativeRuntimeCompletionBarrier();
var completionWaiter = completionBarrier.WaitAsync();
Expect(!completionWaiter.IsCompleted,
    "completion barrier must not complete before the native terminal result");
try
{
    await completionWaiter.WaitAsync(TimeSpan.FromMilliseconds(10));
    Expect(false, "an unpublished completion must reach the diagnostic deadline");
}
catch (TimeoutException)
{
    // The deadline cancels only this bounded wait, not the completion signal.
}
Expect(!completionWaiter.IsCompleted,
    "a stop deadline must neither cancel the late completion nor synthesize success");
var completedResult = new NativeRuntimeResult(
    NativeRuntimeHostResult.Ok, NativeRuntimeState.Stopped, "completed");
Expect(completionBarrier.TrySetResult(completedResult),
    "completion barrier must accept the first terminal result");
var observedResult = await completionWaiter;
Expect(observedResult == completedResult,
    "completion barrier must deliver the actual terminal result");
Expect(!completionBarrier.TrySetResult(new NativeRuntimeResult(
        NativeRuntimeHostResult.InternalError, NativeRuntimeState.Failed, "late")),
    "completion barrier must reject a duplicate late result");

// Resource/locale resolution is independent of system preference or registry writes.
var systemUiCulture = System.Globalization.CultureInfo.CurrentUICulture;
Expect(Strings.ResolveCulture("system", System.Globalization.CultureInfo.GetCultureInfo("zh-CN")).Name == "zh-Hans",
    "system Chinese must select the supported Chinese resources");
Expect(Strings.ResolveCulture("system", System.Globalization.CultureInfo.GetCultureInfo("fr-FR")).Name == "en",
    "unsupported system languages must fall back to English");
Expect(Strings.ResolveCulture("en", System.Globalization.CultureInfo.GetCultureInfo("zh-CN")).Name == "en",
    "explicit English must override the system resource selection");
Strings.Configure("en");
var englishResources = Strings.GetAll().ToDictionary(pair => pair.Key, pair => pair.Value);
Expect(englishResources["SettingsWindowTitle"] == "Ledge Settings", "English title did not resolve");
Expect(englishResources.Count >= 190, "settings resource inventory is incomplete");
Strings.Configure("zh-Hans");
var chineseResources = Strings.GetAll().ToDictionary(pair => pair.Key, pair => pair.Value);
Expect(chineseResources.Keys.Order().SequenceEqual(englishResources.Keys.Order()), "locale resource keys differ");
Expect(chineseResources["SettingsWindowTitle"] == "Ledge 设置", "Chinese satellite did not resolve");
Expect(System.Globalization.CultureInfo.CurrentUICulture == systemUiCulture,
    "settings language selection must not change the system/thread UI culture");
var languageBridge = new FakeNativeBridge { Config = new AppConfig { Language = "zh-Hans" } };
var languageViewModel = new SettingsViewModel(languageBridge);
await languageViewModel.LoadAsync();
languageViewModel.Language = "en";
Expect(languageBridge.Config.Language == "zh-Hans", "editing language must not persist it before Apply");
await languageViewModel.SaveAsync();
Expect(languageBridge.LastSubmittedConfig?.Language == "en", "language must pass through Native Apply");
Expect(languageViewModel.StatusMessage == chineseResources["LanguageSavedReopen"],
    "committed language change must explain settings reopen");
Expect(Strings.Get("SettingsWindowTitle") == "Ledge 设置", "Apply must not replace the current resource context");
languageBridge.FailWrites = true;
languageViewModel.Language = "system";
await languageViewModel.SaveAsync();
Expect(languageBridge.Config.Language == "en", "failed Apply must preserve the committed language");
Expect(languageViewModel.Language == "system" && languageViewModel.CanApply,
    "failed language Apply must remain editable and retryable");

// Native unregister waits off the calling thread and retains exact HWND identity.
var closeEndpoint = new FakeRuntimeEndpoint();
var closeBridge = new NativeBridge(closeEndpoint);
Expect(closeBridge.AttachSenderWindow((nint)77), "fake settings registration failed");
closeEndpoint.BlockUnregister = true;
var detach = closeBridge.DetachSenderWindowAsync();
await closeEndpoint.UnregisterEntered.Task.WaitAsync(TimeSpan.FromSeconds(2));
try
{
    Expect(!detach.IsCompleted, "unregister must finish before close proceeds to teardown");
    Expect(closeEndpoint.LastWindow == (nint)77 && closeEndpoint.LastProcess == (uint)Environment.ProcessId,
        "unregister must carry the registered exact HWND and PID");
    closeBridge.Shutdown();
}
finally
{
    closeEndpoint.ReleaseUnregister.Set();
}
Expect(await detach, "a captured unregister must complete even after Shutdown clears bridge identity");

var retryEndpoint = new FakeRuntimeEndpoint { UnregisterSucceeds = false };
var detachRetryBridge = new NativeBridge(retryEndpoint);
Expect(detachRetryBridge.AttachSenderWindow((nint)88), "retry settings registration failed");
Expect(!await detachRetryBridge.DetachSenderWindowAsync(), "failed unregister must not be reported as success");
retryEndpoint.UnregisterSucceeds = true;
Expect(await detachRetryBridge.DetachSenderWindowAsync(), "failed unregister must preserve sender identity for retry");
Expect(retryEndpoint.UnregisterCount == 2 && retryEndpoint.LastWindow == (nint)88,
    "unregister retry lost exact identity");
Expect(await detachRetryBridge.DetachSenderWindowAsync() && retryEndpoint.UnregisterCount == 2,
    "successful unregister must be idempotent");
detachRetryBridge.Shutdown();

// RunCompleted is terminal even before NativeRuntimeHost clears its cached HWND.
var stoppedCloseEndpoint = new FakeRuntimeEndpoint { UnregisterSucceeds = false };
var stoppedCloseBridge = new NativeBridge(stoppedCloseEndpoint);
Expect(stoppedCloseBridge.AttachSenderWindow((nint)99), "stopped test registration failed");
stoppedCloseEndpoint.IsRunning = false;
Expect(await stoppedCloseBridge.DetachSenderWindowAsync(),
    "settings close after Native RunCompleted must not wait for an impossible unregister");
Expect(stoppedCloseEndpoint.UnregisterCount == 0, "terminal runtime must not receive unregister");
Expect(await stoppedCloseBridge.DetachSenderWindowAsync(), "terminal detach must clear sender and remain idempotent");
stoppedCloseBridge.Shutdown();

var missingWindowEndpoint = new FakeRuntimeEndpoint { UnregisterSucceeds = false };
var missingWindowBridge = new NativeBridge(missingWindowEndpoint);
Expect(missingWindowBridge.AttachSenderWindow((nint)100), "missing-window test registration failed");
missingWindowEndpoint.MessageWindowHandle = 0;
Expect(await missingWindowBridge.DetachSenderWindowAsync() && missingWindowEndpoint.UnregisterCount == 0,
    "an absent native message endpoint has no remote registration to remove");
missingWindowBridge.Shutdown();

var stoppingDuringDetachEndpoint = new FakeRuntimeEndpoint { UnregisterSucceeds = false };
var stoppingDuringDetachBridge = new NativeBridge(stoppingDuringDetachEndpoint);
Expect(stoppingDuringDetachBridge.AttachSenderWindow((nint)101), "concurrent-stop test registration failed");
stoppingDuringDetachEndpoint.OnUnregister = () => stoppingDuringDetachEndpoint.IsRunning = false;
Expect(await stoppingDuringDetachBridge.DetachSenderWindowAsync(),
    "Run completing during a refused unregister must allow settings teardown");
Expect(stoppingDuringDetachEndpoint.UnregisterCount == 1 &&
       await stoppingDuringDetachBridge.DetachSenderWindowAsync() && stoppingDuringDetachEndpoint.UnregisterCount == 1,
    "concurrent terminal detach must clear exact sender and remain idempotent");
stoppingDuringDetachBridge.Shutdown();

var disappearingDuringDetachEndpoint = new FakeRuntimeEndpoint { UnregisterSucceeds = false };
var disappearingDuringDetachBridge = new NativeBridge(disappearingDuringDetachEndpoint);
Expect(disappearingDuringDetachBridge.AttachSenderWindow((nint)102), "concurrent-HWND test registration failed");
disappearingDuringDetachEndpoint.OnUnregister = () => disappearingDuringDetachEndpoint.MessageWindowHandle = 0;
Expect(await disappearingDuringDetachBridge.DetachSenderWindowAsync(),
    "native message HWND disappearing during unregister must allow settings teardown");
disappearingDuringDetachBridge.Shutdown();

// A stow may start before the first load (it needs only a connection). A
// load that runs to completion meanwhile must not report the model idle
// while the stow is still in flight: that would admit a second native write.
{
    var bridge = new FakeNativeBridge();
    var vm = new SettingsViewModel(bridge);
    var stowGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    var stowStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    bridge.StowGate = stowGate;
    bridge.StowStarted = stowStarted;
    var pendingStow = vm.StowPreviousForegroundAsync();
    await stowStarted.Task;
    await vm.LoadAsync();
    Expect(!vm.CanStowPreviousForeground,
        "a load that finishes during an in-flight stow must not clear the busy state");
    stowGate.SetResult(true);
    await pendingStow;
    Expect(vm.CanStowPreviousForeground && bridge.StowCount == 1,
        "the model must become idle again once both overlapping operations finish");
}

Console.WriteLine("Ledge.Settings protocol checks passed.");

sealed class FakeNativeBridge : INativeBridge
{
    public bool IsConnected { get; set; } = true;
    public bool FailReads { get; set; }
    public bool FailNextRead { get; set; }
    public bool FailWrites { get; set; }
    public bool? EffectiveLaunchAtLogin { get; set; }
    public AppConfig? LastSubmittedConfig { get; private set; }
    public bool IgnoreReadCancellation { get; set; }
    public int ReadCount { get; private set; }
    public int WriteCount { get; private set; }
    public int AddCount { get; private set; }
    public int StowCount { get; private set; }
    public AppConfig Config { get; set; } = new();
    public NativeBridgeProtocol.SettingsApplyResult ApplyStatus { get; set; } =
        NativeBridgeProtocol.SettingsApplyResult.Applied;
    public NativeBridgeProtocol.StowPreviousForegroundResult StowResult { get; set; } =
        NativeBridgeProtocol.StowPreviousForegroundResult.Stowed;
    public TaskCompletionSource<bool>? AddStarted { get; set; }
    public TaskCompletionSource<bool>? AddGate { get; set; }
    public TaskCompletionSource<bool>? StowStarted { get; set; }
    public TaskCompletionSource<bool>? StowGate { get; set; }
    public TaskCompletionSource<bool>? ReadStarted { get; set; }
    public TaskCompletionSource<bool>? ReadGate { get; set; }
    public TaskCompletionSource<bool>? WriteStarted { get; set; }
    public TaskCompletionSource<bool>? WriteGate { get; set; }
    public Action<int>? WriteStartedCallback { get; set; }
    public TaskCompletionSource<bool>? StatusStarted { get; set; }
    public TaskCompletionSource<bool>? StatusGate { get; set; }

    public NativeBridgeDescriptor Descriptor => new(
        Transport: "test",
        Endpoint: "test",
        ProtocolVersion: NativeBridgeProtocol.Version,
        IsConnected: IsConnected);

    public void Shutdown()
    {
    }

    public async Task<NativeBridgeSnapshot> ReadConfigAsync(CancellationToken cancellationToken = default)
    {
        ReadCount++;
        ReadStarted?.TrySetResult(true);
        if (ReadGate is not null)
        {
            if (IgnoreReadCancellation)
            {
                await ReadGate.Task;
            }
            else
            {
                await ReadGate.Task.WaitAsync(cancellationToken);
            }
        }
        if (FailReads || FailNextRead)
        {
            FailNextRead = false;
            throw new InvalidOperationException("read failed");
        }

        return new NativeBridgeSnapshot(Config.Copy(), IsConnected, "loaded");
    }

    public async Task WriteConfigAsync(AppConfig config, CancellationToken cancellationToken = default)
    {
        WriteCount++;
        WriteStarted?.TrySetResult(true);
        var writeGate = WriteGate;
        WriteStartedCallback?.Invoke(WriteCount);
        if (writeGate is not null)
        {
            await writeGate.Task.WaitAsync(cancellationToken);
        }
        if (FailWrites)
        {
            throw new InvalidOperationException("write failed");
        }

        LastSubmittedConfig = config.Copy();
        Config = config.Copy();
        if (EffectiveLaunchAtLogin is bool effective) Config.LaunchAtLogin = effective;
    }

    public Task ResetInteractionAsync(CancellationToken cancellationToken = default) => Task.CompletedTask;

    public async Task<NativeBridgeProtocol.SettingsApplyResult> ReadApplyStatusAsync(
        CancellationToken cancellationToken = default)
    {
        StatusStarted?.TrySetResult(true);
        // Deliberately non-cooperative, to exercise the post-await lifetime guard.
        if (StatusGate is not null) await StatusGate.Task;
        return ApplyStatus;
    }

    public async Task AddForegroundManagedAppAsync(CancellationToken cancellationToken = default)
    {
        AddCount++;
        Config.ManagedProcessPaths.Add(@"C:\Apps\Foreground.exe");
        Config = Config.NormalizeCopy();
        AddStarted?.TrySetResult(true);
        if (AddGate is not null)
        {
            await AddGate.Task.WaitAsync(cancellationToken);
        }
    }

    public async Task<NativeBridgeProtocol.StowPreviousForegroundResult> StowPreviousForegroundAsync(
        CancellationToken cancellationToken = default)
    {
        StowCount++;
        StowStarted?.TrySetResult(true);
        if (StowGate is not null)
        {
            await StowGate.Task.WaitAsync(cancellationToken);
        }
        if (StowResult == NativeBridgeProtocol.StowPreviousForegroundResult.Stowed)
        {
            // Native persists the record before answering; mirror that so the
            // view model's follow-up read has something new to merge.
            Config.KnownAppPaths.Add(@"C:\Apps\Stowed.exe");
            Config = Config.NormalizeCopy();
        }
        return StowResult;
    }
}

sealed class FakeRuntimeEndpoint : INativeRuntimeEndpoint
{
    public string ConfigPath => Path.Combine(Path.GetTempPath(), "ledge-protocol-nonexistent-config.ini");
    public nint MessageWindowHandle { get; set; } = (nint)123;
    public bool IsRunning { get; set; } = true;
    public Action? OnUnregister { get; set; }
    public bool UnregisterSucceeds { get; set; } = true;
    public bool BlockUnregister { get; set; }
    public int UnregisterCount { get; private set; }
    public nint LastWindow { get; private set; }
    public uint LastProcess { get; private set; }
    public TaskCompletionSource<bool> UnregisterEntered { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public ManualResetEventSlim ReleaseUnregister { get; } = new(false);
    public bool RegisterSettingsWindow(nint windowHandle, uint processId) => true;
    public bool UnregisterSettingsWindow(nint windowHandle, uint processId)
    {
        UnregisterCount++;
        OnUnregister?.Invoke();
        LastWindow = windowHandle;
        LastProcess = processId;
        UnregisterEntered.TrySetResult(true);
        if (BlockUnregister && !ReleaseUnregister.Wait(TimeSpan.FromSeconds(5))) return false;
        return UnregisterSucceeds;
    }
}
