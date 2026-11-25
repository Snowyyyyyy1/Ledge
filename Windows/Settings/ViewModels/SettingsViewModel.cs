using System.ComponentModel;
using System.Runtime.CompilerServices;
using Ledge.Settings.Bridge;
using Ledge.Settings.Models;

namespace Ledge.Settings.ViewModels;

public sealed class SettingsViewModel : INotifyPropertyChanged
{
    public const int MaxAutomaticLoadRetries = 6;
    private const int MaxCloseFlushPasses = 4;

    private readonly INativeBridge _nativeBridge;
    private readonly object _loadGate = new();
    private AppConfig _config = new();
    private bool _isDirty;
    // Counts in-flight native operations. A load may overlap a stow (stow needs
    // only a connection), so the first one to finish must not clear the other.
    private int _busyOperations;
    private bool _isBusy => _busyOperations > 0;
    private long _mutationGeneration;
    private long _launchAtLoginMutationGeneration;
    private long? _pendingLaunchAtLoginRefreshGeneration;
    private bool? _lastKnownConnectionState;
    private bool _hasLoadedConfig;
    private Task? _loadTask;
    private int _loadRetryAttempt;
    private DateTime _nextLoadRetryUtc = DateTime.MinValue;
    private CancellationToken _lifetimeCancellationToken;
    private bool _automaticRetryExhausted;
    private bool _retriesStopped;
    private bool _saveQueued;
    private TaskCompletionSource<bool>? _saveIdleCompletion;
    private PendingNativeAppAddition? _pendingNativeAppAddition;
    private string _statusMessage = Strings.Get("LoadingSettings");
    private string? _applyWarning;
    private string _savedLanguage = "system";

    public SettingsViewModel(INativeBridge nativeBridge)
    {
        _nativeBridge = nativeBridge;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    // The macOS settings model applies valid changes as soon as the user
    // changes a control. MainWindow debounces this event so slider drags do
    // not flood the synchronous WM_COPYDATA bridge.
    public event EventHandler? SettingsChanged;

    public IReadOnlyList<SelectionOption<string>> AnimationStyles { get; } =
    [
        new(Strings.Get("Classic"), "classic"),
        new(Strings.Get("Linear"), "linear"),
        new(Strings.Get("EaseIn"), "easeIn"),
        new(Strings.Get("EaseOut"), "easeOut"),
        new(Strings.Get("SystemDefault"), "systemDefault"),
        new(Strings.Get("SmoothSpring"), "smoothSpring"),
        new(Strings.Get("Snappy"), "snappy"),
        new(Strings.Get("NotchDrop"), "notchDrop"),
    ];

    private static readonly SelectionOption<uint>[] HotkeyKeyValues =
    [
        new("S", 0x53),
        new("\\", 0xDC),
        new("Space", 0x20),
        new("L", 0x4C),
        new("K", 0x4B),
    ];

    public IReadOnlyList<SelectionOption<uint>> HotkeyKeys { get; } = HotkeyKeyValues;

    public string BridgeStatus => _nativeBridge.Descriptor.IsConnected
        ? Strings.Get("ConnectedToLedgeNative")
        : Strings.Get("NotConnectedToLedgeNative");

    // MainWindow binds its lifetime token when it starts the initial load.
    // Pages use this token for operations that originate from page-level
    // event handlers, so closing the window cancels the same in-flight work.
    public CancellationToken LifetimeCancellationToken => _lifetimeCancellationToken;

    public int AutomaticLoadRetryAttempt => _loadRetryAttempt;

    public bool AutomaticRetryExhausted => _automaticRetryExhausted;

    public string StatusMessage
    {
        get => _statusMessage;
        private set
        {
            SetState(ref _statusMessage, value);
            Raise(nameof(HasStatusToShow));
        }
    }

    // Routine load and save notes. Saving is automatic, so a bar that always
    // says "saved" is noise; the window shows the status bar only for the rest:
    // a refused change, a failed load, a lost connection or a pending restart.
    private static readonly string[] RoutineStatusKeys =
    [
        "LoadingSettings",
        "SettingsLoadedFromLedgeNativeChangesApply",
        "ChangesSyncAutomaticallyWhenYouStopEditing",
        "SyncingChanges",
        "SettingsSyncedToLedgeNativeAndTook",
        "EarlierChangesSyncedChangesMadeDuringThe",
        "ConnectedToLedgeNative090",
        "ReconnectedToLedgeNativeSyncingPendingChanges",
        "InteractionIndicatorAndShortcutDefaultsRestoredSyncing",
    ];

    // Before the first load the window has not registered as a sender yet, so the
    // bridge reads as disconnected; a failed load has its own message anyway.
    public bool HasStatusToShow =>
        (_hasLoadedConfig && !_nativeBridge.Descriptor.IsConnected) ||
        !RoutineStatusKeys.Any(key => Strings.Get(key) == _statusMessage);

    public bool HasLoadedConfig => _hasLoadedConfig;

    public bool CanApply => _hasLoadedConfig && _isDirty && !_isBusy && _pendingNativeAppAddition is null &&
                            _nativeBridge.Descriptor.IsConnected && _config.Validate().Count == 0 &&
                            !HasHotkeyConflict;

    public bool RequiresNativeRefresh => _pendingNativeAppAddition is not null;

    public bool CanAddForegroundApplication => _hasLoadedConfig && !_isBusy && !_isDirty &&
                                                _pendingNativeAppAddition is null &&
                                                _nativeBridge.Descriptor.IsConnected;

    // Stowing does not touch managedProcessPaths, so unlike adding an
    // application it stays available while the user has unsaved edits.
    public bool CanStowPreviousForeground => !_isBusy && _nativeBridge.Descriptor.IsConnected;

    // Edge presets (2026-10-16 redesign), the same values as macOS EdgePresets.swift.
    // A preset is not stored: it is read back from the values it sets, and any
    // other combination shows as custom. Balanced is the factory default.
    private const string CustomPreset = "custom";

    private static readonly (string Id, string Label, string Summary, int HoverDelayMs, int CollapseDwellMs,
        double Tolerance)[] FeelValues =
    [
        ("quick", "FeelQuick", "FeelQuickSummary", 0, 150, 8),
        ("balanced", "FeelBalanced", "FeelBalancedSummary", 150, 220, 12),
        ("steady", "FeelSteady", "FeelSteadySummary", 300, 450, 24),
    ];

    private static readonly (string Id, string Label, int Milliseconds)[] MotionValues =
    [
        ("off", "MotionOff", 0),
        ("fast", "MotionFast", 120),
        ("medium", "MotionMedium", 220),
        ("slow", "MotionSlow", 360),
    ];

    public IReadOnlyList<SelectionOption<string>> FeelPresets { get; } =
        [.. FeelValues.Select(feel => new SelectionOption<string>(Strings.Get(feel.Label), feel.Id))];

    public IReadOnlyList<SelectionOption<string>> MotionPresets { get; } =
        [.. MotionValues.Select(motion => new SelectionOption<string>(Strings.Get(motion.Label), motion.Id))];

    public string FeelPreset
    {
        get
        {
            foreach (var feel in FeelValues)
            {
                if (feel.HoverDelayMs == _config.HoverDelayMs && feel.CollapseDwellMs == _config.CollapseDwellMs &&
                    feel.Tolerance == Math.Round(_config.HoverToleranceX) &&
                    feel.Tolerance == Math.Round(_config.HoverToleranceY))
                {
                    return feel.Id;
                }
            }
            return CustomPreset;
        }
        set
        {
            foreach (var feel in FeelValues)
            {
                if (feel.Id != value || feel.Id == FeelPreset) continue;
                _config.HoverDelayMs = feel.HoverDelayMs;
                _config.CollapseDwellMs = feel.CollapseDwellMs;
                _config.HoverToleranceX = feel.Tolerance;
                _config.HoverToleranceY = feel.Tolerance;
                foreach (var name in new[]
                {
                    nameof(HoverDelayMs), nameof(HoverDelayLabel), nameof(CollapseDwellMs), nameof(CollapseDwellLabel),
                    nameof(HoverToleranceX), nameof(HoverToleranceXLabel),
                    nameof(HoverToleranceY), nameof(HoverToleranceYLabel), nameof(FeelPreset), nameof(FeelSummary),
                })
                {
                    Raise(name);
                }
                MarkDirty();
            }
        }
    }

    public string FeelSummary =>
        Strings.Get(FeelValues.FirstOrDefault(feel => feel.Id == FeelPreset).Summary ?? "FeelCustomSummary");

    public string MotionPreset
    {
        get => MotionValues.FirstOrDefault(motion => motion.Milliseconds == _config.SlideDurationMs).Id ?? CustomPreset;
        set
        {
            foreach (var motion in MotionValues)
            {
                if (motion.Id == value) SlideDurationMs = motion.Milliseconds;
            }
        }
    }

    public string MotionSummary => MotionPreset == CustomPreset
        ? Strings.Format("MotionCustomFormat", _config.SlideDurationMs)
        : Strings.Get("MotionSummary");

    // One choice per shortcut: "Off" is the first option, so a shortcut no longer
    // needs a separate switch beside its key picker. Zero is never a valid key.
    public IReadOnlyList<SelectionOption<uint>> HotkeyChoices { get; } =
    [
        new(Strings.Get("Off"), 0),
        .. HotkeyKeyValues.Select(key => new SelectionOption<uint>("Ctrl + Alt + " + key.DisplayName, key.Value)),
    ];

    public uint RevealHotkeyChoice
    {
        get => _config.RevealHotkeyEnabled ? _config.RevealHotkeyVirtualKey : 0;
        set
        {
            if (value == 0)
            {
                RevealHotkeyEnabled = false;
                return;
            }
            RevealHotkeyVirtualKey = value;
            RevealHotkeyEnabled = true;
        }
    }

    public uint StowHotkeyChoice
    {
        get => _config.StowHotkeyEnabled ? _config.StowHotkeyVirtualKey : 0;
        set
        {
            if (value == 0)
            {
                StowHotkeyEnabled = false;
                return;
            }
            StowHotkeyVirtualKey = value;
            StowHotkeyEnabled = true;
        }
    }

    public double HoverDelayMs
    {
        get => _config.HoverDelayMs;
        set => Update(_config.HoverDelayMs, (int)Math.Round(value), v => _config.HoverDelayMs = v,
            nameof(HoverDelayMs), nameof(HoverDelayLabel), nameof(FeelPreset), nameof(FeelSummary));
    }

    public string HoverDelayLabel => $"{_config.HoverDelayMs} ms";

    public double HoverToleranceX
    {
        get => _config.HoverToleranceX;
        set => Update(_config.HoverToleranceX, value, v => _config.HoverToleranceX = v,
            nameof(HoverToleranceX), nameof(HoverToleranceXLabel), nameof(FeelPreset), nameof(FeelSummary));
    }

    public string HoverToleranceXLabel => $"{_config.HoverToleranceX:0} px";

    public double HoverToleranceY
    {
        get => _config.HoverToleranceY;
        set => Update(_config.HoverToleranceY, value, v => _config.HoverToleranceY = v,
            nameof(HoverToleranceY), nameof(HoverToleranceYLabel), nameof(FeelPreset), nameof(FeelSummary));
    }

    public string HoverToleranceYLabel => $"{_config.HoverToleranceY:0} px";

    public double CollapseDwellMs
    {
        get => _config.CollapseDwellMs;
        set => Update(_config.CollapseDwellMs, (int)Math.Round(value), v => _config.CollapseDwellMs = v,
            nameof(CollapseDwellMs), nameof(CollapseDwellLabel), nameof(FeelPreset), nameof(FeelSummary));
    }

    public string CollapseDwellLabel => $"{_config.CollapseDwellMs} ms";

    public double SlideDurationMs
    {
        get => _config.SlideDurationMs;
        set => Update(_config.SlideDurationMs, (int)Math.Round(value), v => _config.SlideDurationMs = v,
            nameof(SlideDurationMs), nameof(SlideDurationLabel), nameof(MotionPreset), nameof(MotionSummary));
    }

    public string SlideDurationLabel => _config.SlideDurationMs == 0 ? Strings.Get("Off") : $"{_config.SlideDurationMs} ms";

    public string AnimationStyle
    {
        get => _config.AnimationStyle;
        set => Update(_config.AnimationStyle, value ?? "classic", v => _config.AnimationStyle = v, nameof(AnimationStyle));
    }

    public IReadOnlyList<SelectionOption<string>> Languages { get; } =
    [
        new(Strings.Get("LanguageSystem"), "system"),
        new(Strings.Get("LanguageChinese"), "zh-Hans"),
        new(Strings.Get("LanguageEnglish"), "en"),
    ];

    public string Language
    {
        get => _config.Language;
        set => Update(_config.Language, value ?? "system", v => _config.Language = v, nameof(Language));
    }

    public IReadOnlyList<SelectionOption<string>> UpdateCheckFrequencies { get; } =
    [
        new(Strings.Get("UpdateCheckNever"), "never"),
        new(Strings.Get("UpdateCheckEveryLaunch"), "everyLaunch"),
        new(Strings.Get("UpdateCheckWeekly"), "weekly"),
    ];

    public string UpdateCheckFrequency
    {
        get => _config.UpdateCheckFrequency;
        set => Update(_config.UpdateCheckFrequency, value ?? "weekly",
            v => _config.UpdateCheckFrequency = v, nameof(UpdateCheckFrequency));
    }

    public bool IndicatorShowTab
    {
        get => _config.IndicatorShowTab;
        set => Update(_config.IndicatorShowTab, value, v => _config.IndicatorShowTab = v, nameof(IndicatorShowTab));
    }

    public double IndicatorOpacity
    {
        get => _config.IndicatorOpacity;
        set => Update(_config.IndicatorOpacity, value, v => _config.IndicatorOpacity = v,
            nameof(IndicatorOpacity), nameof(IndicatorOpacityLabel));
    }

    public string IndicatorOpacityLabel => $"{_config.IndicatorOpacity:P0}";

    public double IndicatorIconSize
    {
        get => _config.IndicatorIconSize;
        set => Update(_config.IndicatorIconSize, value, v => _config.IndicatorIconSize = v,
            nameof(IndicatorIconSize), nameof(IndicatorIconSizeLabel));
    }

    public string IndicatorIconSizeLabel => $"{_config.IndicatorIconSize:0} px";

    public double IndicatorRailWidth
    {
        get => _config.IndicatorRailWidth;
        set => Update(_config.IndicatorRailWidth, value, v => _config.IndicatorRailWidth = v,
            nameof(IndicatorRailWidth), nameof(IndicatorRailWidthLabel));
    }

    public string IndicatorRailWidthLabel => $"{_config.IndicatorRailWidth:0} px";

    public bool IndicatorUsesCustomColor
    {
        get => _config.IndicatorUsesCustomColor;
        set => Update(_config.IndicatorUsesCustomColor, value, v => _config.IndicatorUsesCustomColor = v,
            nameof(IndicatorUsesCustomColor));
    }

    public bool PinnedWindowOutline
    {
        get => _config.PinnedWindowOutline;
        set => Update(_config.PinnedWindowOutline, value, v => _config.PinnedWindowOutline = v,
            nameof(PinnedWindowOutline));
    }

    public string IndicatorCustomColor
    {
        get => _config.IndicatorCustomColor;
        set => Update(_config.IndicatorCustomColor, value?.Trim() ?? string.Empty, v => _config.IndicatorCustomColor = v,
            nameof(IndicatorCustomColor), nameof(IndicatorColorError));
    }

    public string IndicatorColorError => _config.Validate().FirstOrDefault() ?? string.Empty;

    public bool RevealHotkeyEnabled
    {
        get => _config.RevealHotkeyEnabled;
        set => Update(_config.RevealHotkeyEnabled, value, v => _config.RevealHotkeyEnabled = v,
            nameof(RevealHotkeyEnabled), nameof(RevealHotkeyChoice), nameof(HotkeyConflictWarning));
    }

    public uint RevealHotkeyVirtualKey
    {
        get => _config.RevealHotkeyVirtualKey;
        set => Update(_config.RevealHotkeyVirtualKey, value, v => _config.RevealHotkeyVirtualKey = v,
            nameof(RevealHotkeyVirtualKey), nameof(RevealHotkeyChoice), nameof(HotkeyConflictWarning));
    }

    public bool StowHotkeyEnabled
    {
        get => _config.StowHotkeyEnabled;
        set => Update(_config.StowHotkeyEnabled, value, v => _config.StowHotkeyEnabled = v,
            nameof(StowHotkeyEnabled), nameof(StowHotkeyChoice), nameof(HotkeyConflictWarning));
    }

    public uint StowHotkeyVirtualKey
    {
        get => _config.StowHotkeyVirtualKey;
        set => Update(_config.StowHotkeyVirtualKey, value, v => _config.StowHotkeyVirtualKey = v,
            nameof(StowHotkeyVirtualKey), nameof(StowHotkeyChoice), nameof(HotkeyConflictWarning));
    }

    private bool HasHotkeyConflict =>
        _config.RevealHotkeyEnabled && _config.StowHotkeyEnabled &&
        _config.RevealHotkeyVirtualKey == _config.StowHotkeyVirtualKey;

    public string HotkeyConflictWarning => HasHotkeyConflict
            ? Strings.Get("TheTwoActionsNeedDifferentShortcuts")
            : string.Empty;

    public bool LaunchAtLogin
    {
        get => _config.LaunchAtLogin;
        set => Update(_config.LaunchAtLogin, value, v =>
        {
            _launchAtLoginMutationGeneration++;
            _config.LaunchAtLogin = v;
        }, nameof(LaunchAtLogin));
    }

    public IReadOnlyList<string> ManagedProcessPaths => _config.ManagedProcessPaths;

    public bool HasManagedProcessPaths => _config.ManagedProcessPaths.Count > 0;

    public string ManagedApplicationEmptyMessage => HasManagedProcessPaths
        ? string.Empty
        : Strings.Get("NoAppsYetAddAnActiveApp");

    // Applications Native has recorded as explicitly stowed. They are listed
    // separately from ManagedProcessPaths on purpose: an explicit stow is a
    // temporary action, so this list only ever offers a colour override and
    // never becomes an automatic-takeover opt-in. Managed apps are already
    // listed above with the same colour button.
    public IReadOnlyList<string> StowedApplicationPaths =>
        _config.KnownAppPaths
            .Where(path => !_config.ManagedProcessPaths.Contains(path, StringComparer.OrdinalIgnoreCase))
            .ToList();

    public bool HasStowedApplicationPaths => StowedApplicationPaths.Count > 0;

    public string StowedApplicationEmptyMessage => HasStowedApplicationPaths
        ? string.Empty
        : Strings.Get("NoRecordedAppsYetStowAWindow");

    public async Task AddForegroundManagedAppAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return;
        }

        if (!_hasLoadedConfig)
        {
            StatusMessage = Strings.Get("NativeSettingsHaveNotLoadedReloadOr");
            return;
        }
        if (_isBusy) return;
        if (_pendingNativeAppAddition is not null)
        {
            StatusMessage = Strings.Get("TheNewlyAddedAppHasNotBeen");
            return;
        }
        if (_isDirty)
        {
            StatusMessage = Strings.Get("ApplyOrDiscardCurrentSettingsChangesBefore");
            return;
        }

        // The native command persists immediately. Snapshot the currently
        // edited application list so a concurrent local edit can be merged
        // with that one native-side addition instead of being overwritten by
        // a full configuration reload.
        var submittedGeneration = _mutationGeneration;
        var submittedPaths = _config.ManagedProcessPaths.ToList();
        var nativeAdditionSucceeded = false;

        _busyOperations++;
        StatusMessage = Strings.Get("AddingTheActiveApp");
        RaiseBusyGatedCommands();
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            await _nativeBridge.AddForegroundManagedAppAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            nativeAdditionSucceeded = true;

            var snapshot = await _nativeBridge.ReadConfigAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            var nativeConfig = snapshot.Config.NormalizeCopy();
            if (!CanPublishState(cancellationToken))
            {
                return;
            }

            if (_mutationGeneration == submittedGeneration)
            {
                _config = nativeConfig;
                _isDirty = false;
                StatusMessage = Strings.Get("AddedTheActiveApp");
                RaiseAllSettings();
            }
            else
            {
                var newlyAddedPaths = nativeConfig.ManagedProcessPaths.Where(nativePath =>
                    !submittedPaths.Any(submittedPath =>
                        string.Equals(submittedPath, nativePath, StringComparison.OrdinalIgnoreCase)));
                _config.ManagedProcessPaths = [.. _config.ManagedProcessPaths.Concat(newlyAddedPaths)];
                _config = _config.NormalizeCopy();
                _isDirty = true;
                StatusMessage = Strings.Get("AddedTheActiveAppOtherChangesMade");
                RaiseManagedApplicationLists();
                Raise(nameof(CanApply));
            }

            _hasLoadedConfig = true;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // Window shutdown owns cancellation. Do not create a pending
            // refresh state or publish an error after the page has closed.
            throw;
        }
        catch (Exception exception)
        {
            if (!CanPublishState(cancellationToken))
            {
                return;
            }

            if (nativeAdditionSucceeded)
            {
                // Native has already persisted the new app. Do not permit a
                // stale full-config Apply to erase it before the next read can
                // merge that addition with any local edits made in flight.
                _pendingNativeAppAddition = new PendingNativeAppAddition(
                    submittedGeneration, submittedPaths);
                Raise(nameof(RequiresNativeRefresh));
                Raise(nameof(CanApply));
                Raise(nameof(CanAddForegroundApplication));
            }
            StatusMessage = nativeAdditionSucceeded
                ? Strings.Format("AddedTheActiveAppButTheList", exception.Message)
                : Strings.Format("CouldNotAddTheActiveApp", exception.Message);
        }
        finally
        {
            _busyOperations--;
            if (CanPublishState(cancellationToken))
            {
                RaiseBusyGatedCommands();
                RefreshBridgeStatus();
                ResumePendingChangesAfterAction(cancellationToken);
            }
        }

    }

    public async Task RefreshNativeApplicationListAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return;
        }

        if (_isBusy) return;
        if (_pendingNativeAppAddition is null)
        {
            StatusMessage = Strings.Get("TheAppListIsAlreadyUpTo");
            return;
        }

        var pendingAddition = _pendingNativeAppAddition;
        _busyOperations++;
        StatusMessage = Strings.Get("ReloadingTheAppList");
        RaiseBusyGatedCommands();
        try
        {
            var snapshot = await _nativeBridge.ReadConfigAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            var nativeConfig = snapshot.Config.NormalizeCopy();
            if (!CanPublishState(cancellationToken))
            {
                return;
            }

            if (_mutationGeneration == pendingAddition.SubmittedGeneration)
            {
                _config = nativeConfig;
                _isDirty = false;
                RaiseAllSettings();
            }
            else
            {
                var newlyAddedPaths = nativeConfig.ManagedProcessPaths.Where(nativePath =>
                    !pendingAddition.SubmittedPaths.Any(submittedPath =>
                        string.Equals(submittedPath, nativePath, StringComparison.OrdinalIgnoreCase)));
                _config.ManagedProcessPaths = [.. _config.ManagedProcessPaths.Concat(newlyAddedPaths)];
                _config = _config.NormalizeCopy();
                _isDirty = true;
                RaiseManagedApplicationLists();
            }

            _pendingNativeAppAddition = null;
            _hasLoadedConfig = true;
            StatusMessage = _isDirty
                ? Strings.Get("TheAppListRefreshedLocalChangesRemain")
                : Strings.Get("TheAppListRefreshed");
            Raise(nameof(RequiresNativeRefresh));
            Raise(nameof(CanApply));
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception exception)
        {
            if (CanPublishState(cancellationToken))
            {
                StatusMessage = Strings.Format("CouldNotRefreshTheAppListApply", exception.Message);
            }
        }
        finally
        {
            _busyOperations--;
            if (CanPublishState(cancellationToken))
            {
                RaiseBusyGatedCommands();
                RefreshBridgeStatus();
                ResumePendingChangesAfterAction(cancellationToken);
            }
        }
    }

    // Stows the window that was frontmost before this settings window took the
    // foreground. The native side owns that capture (the same last-usable-
    // foreground rule the tray row and the global stow hotkey use); the
    // companion must never substitute "whatever is active now", which would be
    // Ledge's own settings surface.
    public async Task StowPreviousForegroundAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return;
        }

        if (_isBusy) return;

        _busyOperations++;
        RaiseBusyGatedCommands();
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            var result = await _nativeBridge.StowPreviousForegroundAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (!CanPublishState(cancellationToken))
            {
                return;
            }

            var stowMessage = NativeBridgeProtocol.DescribeStowPreviousForegroundResult(result);
            StatusMessage = stowMessage;
            if (result == NativeBridgeProtocol.StowPreviousForegroundResult.Stowed)
            {
                try
                {
                    await MergeStowedApplicationPathsAsync(cancellationToken);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    throw;
                }
                catch (Exception exception)
                {
                    // Native already stowed the window; only the follow-up read
                    // of the stowed-application record failed. Report that
                    // truthfully instead of claiming the stow did not happen.
                    if (CanPublishState(cancellationToken))
                    {
                        StatusMessage = Strings.Format("AppListDidNotRefresh", stowMessage, exception.Message);
                    }
                }
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // Window shutdown owns cancellation. Do not publish state after the
            // page has closed.
            throw;
        }
        catch (Exception exception)
        {
            if (CanPublishState(cancellationToken))
            {
                StatusMessage = Strings.Format("CouldNotStowTheActiveWindow", exception.Message);
            }
        }
        finally
        {
            _busyOperations--;
            if (CanPublishState(cancellationToken))
            {
                RaiseBusyGatedCommands();
                RefreshBridgeStatus();
                ResumePendingChangesAfterAction(cancellationToken);
            }
        }
    }

    private void ResumePendingChangesAfterAction(CancellationToken cancellationToken)
    {
        // The one-shot debounce may have fired while this action was busy, or
        // while a native app addition was waiting for its readback. Resume only
        // after that readback is safe; never write a stale application list.
        if (_hasLoadedConfig && _isDirty && !_isBusy && _pendingNativeAppAddition is null &&
            CanPublishState(cancellationToken))
        {
            _saveQueued = false;
            SettingsChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    // Native persisted the newly stowed application before answering. Merge
    // only the paths that were not listed yet instead of reloading the whole
    // configuration: knownAppPaths is not part of the apply payload, so this
    // must not clear the user's unsaved edits or mark the configuration dirty.
    private async Task MergeStowedApplicationPathsAsync(CancellationToken cancellationToken)
    {
        var snapshot = await _nativeBridge.ReadConfigAsync(cancellationToken);
        cancellationToken.ThrowIfCancellationRequested();
        if (!CanPublishState(cancellationToken))
        {
            return;
        }

        var known = _config.KnownAppPaths;
        var additions = snapshot.Config.NormalizeCopy().KnownAppPaths
            .Where(path => !known.Contains(path, StringComparer.OrdinalIgnoreCase))
            .ToList();
        if (additions.Count == 0)
        {
            return;
        }

        _config.KnownAppPaths = [.. known, .. additions];
        Raise(nameof(StowedApplicationPaths));
        Raise(nameof(HasStowedApplicationPaths));
        Raise(nameof(StowedApplicationEmptyMessage));
    }

    // Adding from the running-apps list is a local edit like removing one: the
    // path is already known here, so it saves through the normal Apply path
    // instead of asking Native which window was in front.
    public bool AddManagedProcessPath(string? processPath)
    {
        if (!_hasLoadedConfig || _pendingNativeAppAddition is not null ||
            !AppConfig.TryNormalizeWindowsProcessPath(processPath, out var normalized) ||
            _config.ManagedProcessPaths.Contains(normalized, StringComparer.OrdinalIgnoreCase))
            return false;

        var candidate = _config.Copy();
        candidate.ManagedProcessPaths.Add(normalized);
        _config = candidate.NormalizeCopy();
        RaiseManagedApplicationLists();
        MarkDirty();
        return true;
    }

    public void RemoveManagedProcessPath(string? processPath)
    {
        if (string.IsNullOrWhiteSpace(processPath)) return;

        var candidate = _config.Copy();
        var removed = candidate.ManagedProcessPaths.RemoveAll(path =>
            string.Equals(path, processPath, StringComparison.OrdinalIgnoreCase));
        if (removed == 0) return;

        candidate.ApplicationIndicatorColors.Remove(processPath);
        _config = candidate.NormalizeCopy();
        RaiseManagedApplicationLists();
        MarkDirty();
    }

    // A managed-list edit can also move a path in or out of the stowed list,
    // which hides the paths already managed.
    private void RaiseManagedApplicationLists()
    {
        Raise(nameof(ManagedProcessPaths));
        Raise(nameof(HasManagedProcessPaths));
        Raise(nameof(ManagedApplicationEmptyMessage));
        Raise(nameof(StowedApplicationPaths));
        Raise(nameof(HasStowedApplicationPaths));
        Raise(nameof(StowedApplicationEmptyMessage));
    }

    public string? GetApplicationIndicatorColor(string processPath) =>
        _config.ApplicationIndicatorColors.GetValueOrDefault(processPath);

    // Null means icon-derived color, which the companion does not sample.
    public string? GetEffectiveApplicationIndicatorColor(string processPath)
    {
        var overrideColor = GetApplicationIndicatorColor(processPath);
        if (overrideColor is not null) return overrideColor;
        var fallback = IndicatorCustomColor;
        return IndicatorUsesCustomColor && fallback.Length == 7 && fallback[0] == '#' &&
            fallback.AsSpan(1).IndexOfAnyExcept("0123456789abcdefABCDEF") < 0
            ? fallback : null;
    }

    public bool SetApplicationIndicatorColor(string processPath, string? color)
    {
        if (!AppConfig.TryNormalizeApplicationIndicatorColor(processPath, color ?? "#000000",
                out var executable, out var hex) ||
            !IsColourableApplicationPath(executable)) return false;
        var current = GetApplicationIndicatorColor(executable);
        if (current == (color is null ? null : hex)) return true;
        if (color is null) _config.ApplicationIndicatorColors.Remove(executable);
        else _config.ApplicationIndicatorColors[executable] = hex;
        // The page repaints the edited colour button itself. Raising the
        // lists here rebuilt every row for a single-row change.
        MarkDirty();
        return true;
    }

    // An application is colourable when the indicator can actually show it:
    // either it is in the automatic-takeover list, or Ledge has stowed it
    // explicitly at least once. Colouring an explicitly stowed app must not
    // add it to managedProcessPaths - that would silently turn a one-off
    // "move this out of my way" into "take this over at every screen edge".
    private bool IsColourableApplicationPath(string executable) =>
        _config.ManagedProcessPaths.Contains(executable, StringComparer.OrdinalIgnoreCase) ||
        _config.KnownAppPaths.Contains(executable, StringComparer.OrdinalIgnoreCase);

    // Every bindable property that gates on _isBusy must be re-raised wherever
    // that flag flips: a binding whose dependency changes without a
    // notification keeps its previous value. The stow action proved it -
    // CanStowPreviousForeground was only re-raised on a connection change, so a
    // window whose first load finished after the bridge status timer had
    // already reported "connected" left "stow the pre-settings window"
    // permanently disabled (Windows, 2026-09-11; bridge text was 已连接 and the
    // control still reported enabled=False over UIA for 20+ seconds).
    private void RaiseBusyGatedCommands()
    {
        Raise(nameof(CanApply));
        Raise(nameof(CanAddForegroundApplication));
        Raise(nameof(CanStowPreviousForeground));
    }

    public void RefreshBridgeStatus()
    {
        if (_retriesStopped || _lifetimeCancellationToken.IsCancellationRequested)
        {
            return;
        }

        var isConnected = _nativeBridge.Descriptor.IsConnected;
        var previousConnectionState = _lastKnownConnectionState;
        var connectionChanged = previousConnectionState != isConnected;
        _lastKnownConnectionState = isConnected;

        if (connectionChanged)
        {
            Raise(nameof(BridgeStatus));
            Raise(nameof(HasStatusToShow));
            Raise(nameof(CanApply));
            Raise(nameof(CanAddForegroundApplication));
            Raise(nameof(CanStowPreviousForeground));
            if (previousConnectionState == false && isConnected && !_hasLoadedConfig)
            {
                ResetAutomaticRetryBudget();
            }
        }

        // A failed initial read should not leave the window pinned to defaults.
        // The bridge status timer is a bounded retry driver. Reconnects reset
        // the budget, while a permanently unavailable Native process stops
        // automatic reads after MaxAutomaticLoadRetries attempts.
        if (isConnected && !_hasLoadedConfig && !_isBusy &&
            !_automaticRetryExhausted &&
            _loadTask is { IsCompleted: true } && DateTime.UtcNow >= _nextLoadRetryUtc)
        {
            _ = ObserveAutomaticLoadAsync();
            return;
        }

        if (_isBusy || !connectionChanged)
        {
            return;
        }

        StatusMessage = isConnected
            ? _isDirty
                ? Strings.Get("ReconnectedToLedgeNativeSyncingPendingChanges")
                : _applyWarning ?? Strings.Get("ConnectedToLedgeNative090")
            : Strings.Get("DisconnectedFromLedgeNativeReopenSettingsFrom");

        if (isConnected && connectionChanged && _isDirty)
        {
            SettingsChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    public Task LoadAsync(CancellationToken cancellationToken = default)
    {
        if (_retriesStopped)
        {
            return Task.CompletedTask;
        }

        if (cancellationToken.CanBeCanceled)
        {
            _lifetimeCancellationToken = cancellationToken;
        }
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return Task.CompletedTask;
        }

        ResetAutomaticRetryBudget();
        return LoadCoreIfNeededAsync(cancellationToken, automaticRetry: false);
    }

    // Explicitly exposed as a small testable seam for the bounded retry
    // policy. The status timer is the only production caller.
    public Task LoadForAutomaticRetryAsync(CancellationToken cancellationToken = default)
    {
        if (_retriesStopped || _automaticRetryExhausted)
        {
            return Task.CompletedTask;
        }

        if (cancellationToken.CanBeCanceled)
        {
            _lifetimeCancellationToken = cancellationToken;
        }
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return Task.CompletedTask;
        }
        return LoadCoreIfNeededAsync(cancellationToken, automaticRetry: true);
    }

    public void StopRetries()
    {
        _retriesStopped = true;
        _nextLoadRetryUtc = DateTime.MaxValue;
    }

    private async Task ObserveAutomaticLoadAsync()
    {
        try
        {
            await LoadForAutomaticRetryAsync(_lifetimeCancellationToken);
        }
        catch (OperationCanceledException)
        {
            // Window shutdown owns cancellation; no UI state should be
            // updated after Closed has started.
        }
        catch (Exception) when (_retriesStopped || _lifetimeCancellationToken.IsCancellationRequested)
        {
            // A non-cooperative bridge can fail after the window has closed.
            // Keep that late failure out of the fire-and-forget retry path.
        }
    }

    private Task LoadCoreIfNeededAsync(CancellationToken cancellationToken, bool automaticRetry)
    {
        lock (_loadGate)
        {
            if (_hasLoadedConfig)
            {
                return Task.CompletedTask;
            }

            if (_loadTask is { IsCompleted: false })
            {
                return _loadTask;
            }

            _loadTask = LoadCoreAsync(cancellationToken, automaticRetry);
            return _loadTask;
        }
    }

    private async Task LoadCoreAsync(CancellationToken cancellationToken, bool automaticRetry)
    {
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return;
        }

        _busyOperations++;
        RaiseBusyGatedCommands();
        try
        {
            var snapshot = await _nativeBridge.ReadConfigAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (!CanPublishState(cancellationToken))
            {
                return;
            }
            var applyWarning = await RefreshApplyWarningAsync(cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (!CanPublishState(cancellationToken))
            {
                return;
            }
            _config = snapshot.Config.NormalizeCopy();
            _savedLanguage = _config.Language;
            _isDirty = false;
            _hasLoadedConfig = true;
            ResetAutomaticRetryBudget();
            _mutationGeneration++;
            StatusMessage = applyWarning ?? snapshot.Message;
            RaiseAllSettings();
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception exception)
        {
            if (!CanPublishState(cancellationToken))
            {
                return;
            }

            if (automaticRetry)
            {
                _loadRetryAttempt++;
                if (_loadRetryAttempt >= MaxAutomaticLoadRetries)
                {
                    _automaticRetryExhausted = true;
                    _nextLoadRetryUtc = DateTime.MaxValue;
                    StatusMessage = Strings.Format("CouldNotLoadSettingsAutomaticRetriesStopped", exception.Message);
                    Raise(nameof(AutomaticLoadRetryAttempt));
                    Raise(nameof(AutomaticRetryExhausted));
                }
                else
                {
                    var delayMs = AutomaticRetryDelayMilliseconds(_loadRetryAttempt);
                    _nextLoadRetryUtc = DateTime.UtcNow.AddMilliseconds(delayMs);
                    StatusMessage = Strings.Format("CouldNotLoadSettingsRetryingInSeconds", exception.Message, Math.Ceiling(delayMs / 1000d), _loadRetryAttempt, MaxAutomaticLoadRetries);
                    Raise(nameof(AutomaticLoadRetryAttempt));
                }
            }
            else
            {
                StatusMessage = Strings.Format("CouldNotLoadSettingsTryAgainLater", exception.Message);
            }
        }
        finally
        {
            _busyOperations--;
            if (CanPublishState(cancellationToken))
            {
                RaiseBusyGatedCommands();
                RefreshBridgeStatus();
            }
        }
    }

    public static int AutomaticRetryDelayMilliseconds(int attempt) =>
        attempt is < 1 ? 500 : Math.Min(30000, 500 * (1 << Math.Min(attempt - 1, 6)));

    // A global hotkey another application owns, or a login item the system
    // refuses to store, is invisible in the configuration file itself. Native
    // reports those separately so the settings window can name what is not
    // actually live instead of silently showing the requested value. The value
    // is kept because the bridge status refresh republishes the status line.
    private async Task<string?> RefreshApplyWarningAsync(CancellationToken cancellationToken)
    {
        NativeBridgeProtocol.SettingsApplyResult status;
        try
        {
            status = await _nativeBridge.ReadApplyStatusAsync(cancellationToken);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception)
        {
            // Best effort: a bridge that cannot answer must never turn a
            // successful load or save into a failure.
            return _applyWarning;
        }

        cancellationToken.ThrowIfCancellationRequested();
        if (!CanPublishState(cancellationToken))
        {
            return _applyWarning;
        }

        _applyWarning = status is NativeBridgeProtocol.SettingsApplyResult.AppliedHotkeysUnavailable
            or NativeBridgeProtocol.SettingsApplyResult.AppliedLaunchAtLoginUnavailable
            ? NativeBridgeProtocol.DescribeApplyResult(status)
            : null;
        return _applyWarning;
    }

    private void ResetAutomaticRetryBudget()
    {
        if (_loadRetryAttempt == 0 && !_automaticRetryExhausted && _nextLoadRetryUtc == DateTime.MinValue)
        {
            return;
        }

        _loadRetryAttempt = 0;
        _automaticRetryExhausted = false;
        _nextLoadRetryUtc = DateTime.MinValue;
        Raise(nameof(AutomaticLoadRetryAttempt));
        Raise(nameof(AutomaticRetryExhausted));
    }

    public async Task SaveAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);
        if (!CanPublishState(cancellationToken))
        {
            return;
        }

        if (!_hasLoadedConfig)
        {
            StatusMessage = Strings.Get("NativeSettingsHaveNotLoadedChangesWere");
            return;
        }

        if (_isBusy)
        {
            _saveQueued = true;
            return;
        }
        if (_pendingNativeAppAddition is not null)
        {
            StatusMessage = Strings.Get("TheNewlyAddedAppHasNotBeen096");
            return;
        }

        var errors = _config.Validate();
        if (errors.Count > 0)
        {
            StatusMessage = errors[0];
            Raise(nameof(CanApply));
            return;
        }
        if (HasHotkeyConflict)
        {
            StatusMessage = HotkeyConflictWarning;
            Raise(nameof(CanApply));
            return;
        }

        // Keep the submitted snapshot separate from the live editing model.
        // The user can still adjust a slider while the bridge is in flight;
        // those newer edits must not be cleared when this request completes.
        var submittedGeneration = _mutationGeneration;
        var submittedConfig = _config.NormalizeCopy();
        var languageChanged = submittedConfig.Language != _savedLanguage;
        var submittedLoginGeneration = _launchAtLoginMutationGeneration;

        _busyOperations++;
        var saveIdleCompletion = new TaskCompletionSource<bool>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        _saveIdleCompletion = saveIdleCompletion;
        StatusMessage = Strings.Get("SyncingChanges");
        RaiseBusyGatedCommands();
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            // A previous accepted warning may still be awaiting readback. Do
            // not send its stale login value again if the read failed.
            if (_pendingLaunchAtLoginRefreshGeneration is not null)
            {
                await ReconcileLaunchAtLoginAsync(submittedConfig, submittedLoginGeneration, cancellationToken);
                if (!CanPublishState(cancellationToken)) return;
            }
            await _nativeBridge.WriteConfigAsync(submittedConfig, cancellationToken);
            _savedLanguage = submittedConfig.Language;
            cancellationToken.ThrowIfCancellationRequested();
            var applyWarning = await RefreshApplyWarningAsync(cancellationToken);
            if (!CanPublishState(cancellationToken)) return;
            if (applyWarning is not null)
            {
                // Native reports only one warning; unavailable hotkeys take
                // priority over a simultaneous login-item fallback.
                _pendingLaunchAtLoginRefreshGeneration = submittedLoginGeneration;
                await ReconcileLaunchAtLoginAsync(submittedConfig, submittedLoginGeneration, cancellationToken);
            }
            if (!CanPublishState(cancellationToken))
            {
                return;
            }

            if (_mutationGeneration == submittedGeneration)
            {
                _config = submittedConfig;
                _isDirty = false;
                StatusMessage = !_nativeBridge.Descriptor.IsConnected
                    ? Strings.Get("ChangesHaveNotBeenSentOpenSettings")
                    : applyWarning ?? Strings.Get(languageChanged ? "LanguageSavedReopen" : "SettingsSyncedToLedgeNativeAndTook");
                RaiseAllSettings();
            }
            else
            {
                _isDirty = true;
                StatusMessage = Strings.Get("EarlierChangesSyncedChangesMadeDuringThe");
                Raise(nameof(CanApply));
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception exception)
        {
            if (CanPublishState(cancellationToken))
            {
                if (_pendingLaunchAtLoginRefreshGeneration is not null)
                {
                    _isDirty = true;
                    StatusMessage = Strings.Format("SettingsAppliedButTheCurrentStartupState", exception.Message);
                }
                else
                {
                    StatusMessage = Strings.Format("CouldNotApplySettings", exception.Message);
                }
            }
        }
        finally
        {
            _busyOperations--;
            // Notifications below can start another save. Clear this operation's
            // slot first and signal its own waiter, never the next save's waiter.
            _saveIdleCompletion = null;
            var shouldRetryQueuedSave = _saveQueued && _isDirty &&
                                         CanPublishState(cancellationToken);
            _saveQueued = false;
            if (CanPublishState(cancellationToken))
            {
                RaiseBusyGatedCommands();
                RefreshBridgeStatus();
            }
            if (shouldRetryQueuedSave)
            {
                SettingsChanged?.Invoke(this, EventArgs.Empty);
            }

            saveIdleCompletion.TrySetResult(true);
        }
    }

    private async Task ReconcileLaunchAtLoginAsync(AppConfig submittedConfig,
        long submittedLoginGeneration, CancellationToken cancellationToken)
    {
        var pendingGeneration = _pendingLaunchAtLoginRefreshGeneration;
        var snapshot = await _nativeBridge.ReadConfigAsync(cancellationToken);
        cancellationToken.ThrowIfCancellationRequested();
        if (!CanPublishState(cancellationToken)) return;

        // Never reload the full config: sliders and other fields may have
        // changed while Native was answering. A field generation also preserves
        // a user's off/on toggle back to the original submitted value.
        if (submittedLoginGeneration == pendingGeneration)
            submittedConfig.LaunchAtLogin = snapshot.Config.LaunchAtLogin;
        _pendingLaunchAtLoginRefreshGeneration = null;
        if (_launchAtLoginMutationGeneration == pendingGeneration)
        {
            _config.LaunchAtLogin = snapshot.Config.LaunchAtLogin;
            Raise(nameof(LaunchAtLogin));
        }
    }

    // Only true authorizes closing. CanApply is not a dirty-state check:
    // validation errors and pending native refreshes can make it false too.
    public async Task<bool> FlushPendingSaveAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken = ResolveOperationCancellationToken(cancellationToken);

        for (var pass = 0; pass < MaxCloseFlushPasses; pass++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!CanPublishState(cancellationToken))
            {
                return false;
            }

            if (_isBusy)
            {
                var saveIdle = _saveIdleCompletion;
                if (saveIdle is null)
                {
                    // A load or a native application command owns the model.
                    // When nothing is unsaved there is nothing to protect, so
                    // the close must succeed: the old refusal claimed "unsaved
                    // changes are kept" for an edit that did not exist, and a
                    // close requested by Native has no second click to escape
                    // with.
                    return !_isDirty;
                }
                await saveIdle.Task.WaitAsync(cancellationToken);
            }

            if (_isDirty && !_isBusy)
            {
                var generationBeforeSave = _mutationGeneration;
                await SaveAsync(cancellationToken);
                if (_isDirty && _mutationGeneration == generationBeforeSave)
                {
                    // SaveAsync reports write/validation failures in StatusMessage.
                    // Do not hammer the same rejected snapshot on every pass.
                    return false;
                }
            }

            // A control change can race the bridge completion. Re-check the
            // mutation state and send another snapshot instead of destroying
            // the settings HWND with a newer edit still marked dirty.
            cancellationToken.ThrowIfCancellationRequested();
            if (!_isBusy && !_isDirty && CanPublishState(cancellationToken))
            {
                return true;
            }
        }

        return false;
    }

    public void ReportTerminalCloseFailure(string reason) => StatusMessage = reason;

    public void ReportCloseFailure(string reason)
    {
        StatusMessage = Strings.Format("SettingsStayedOpenUnsavedChangesWereKept", reason);
    }

    private CancellationToken ResolveOperationCancellationToken(CancellationToken cancellationToken) =>
        cancellationToken.CanBeCanceled ? cancellationToken : _lifetimeCancellationToken;

    private bool CanPublishState(CancellationToken cancellationToken) =>
        !_retriesStopped && !cancellationToken.IsCancellationRequested;

    public void ResetInteraction()
    {
        _config.ResetInteraction();
        RaiseAllSettings();
        MarkDirty();
        StatusMessage = Strings.Get("InteractionIndicatorAndShortcutDefaultsRestoredSyncing");
    }

    private void Update<T>(T current, T value, Action<T> assign, params string[] propertyNames)
    {
        if (EqualityComparer<T>.Default.Equals(current, value))
        {
            return;
        }

        assign(value);
        foreach (var propertyName in propertyNames)
        {
            Raise(propertyName);
        }
        MarkDirty();
    }

    private void MarkDirty()
    {
        _mutationGeneration++;
        _isDirty = true;
        var validation = _config.Validate();
        StatusMessage = validation.Count > 0
            ? validation[0]
            : HasHotkeyConflict
                ? HotkeyConflictWarning
                : Strings.Get("ChangesSyncAutomaticallyWhenYouStopEditing");
        Raise(nameof(CanApply));
        Raise(nameof(CanAddForegroundApplication));
        if (_hasLoadedConfig)
        {
            SettingsChanged?.Invoke(this, EventArgs.Empty);
        }
    }

    private void RaiseAllSettings()
    {
        foreach (var name in new[]
        {
            nameof(HoverDelayMs), nameof(HoverDelayLabel),
            nameof(HoverToleranceX), nameof(HoverToleranceXLabel),
            nameof(HoverToleranceY), nameof(HoverToleranceYLabel),
            nameof(CollapseDwellMs), nameof(CollapseDwellLabel),
            nameof(SlideDurationMs), nameof(SlideDurationLabel), nameof(AnimationStyle), nameof(Language), nameof(UpdateCheckFrequency),
            nameof(FeelPreset), nameof(FeelSummary), nameof(MotionPreset), nameof(MotionSummary),
            nameof(IndicatorShowTab), nameof(IndicatorOpacity), nameof(IndicatorOpacityLabel),
            nameof(IndicatorIconSize), nameof(IndicatorIconSizeLabel),
            nameof(IndicatorRailWidth), nameof(IndicatorRailWidthLabel),
            nameof(IndicatorUsesCustomColor), nameof(IndicatorCustomColor), nameof(IndicatorColorError),
            nameof(PinnedWindowOutline),
            nameof(RevealHotkeyEnabled), nameof(RevealHotkeyVirtualKey),
            nameof(StowHotkeyEnabled), nameof(StowHotkeyVirtualKey), nameof(HotkeyConflictWarning),
            nameof(RevealHotkeyChoice), nameof(StowHotkeyChoice),
            nameof(LaunchAtLogin),
            nameof(ManagedProcessPaths), nameof(HasManagedProcessPaths), nameof(ManagedApplicationEmptyMessage),
            nameof(StowedApplicationPaths), nameof(HasStowedApplicationPaths),
            nameof(StowedApplicationEmptyMessage),
            nameof(HasLoadedConfig), nameof(RequiresNativeRefresh), nameof(CanApply), nameof(CanAddForegroundApplication),
            nameof(CanStowPreviousForeground),
        })
        {
            if (name == nameof(ManagedProcessPaths) && SameList(_raisedManagedPaths, ManagedProcessPaths)) continue;
            if (name == nameof(StowedApplicationPaths) && SameList(_raisedStowedPaths, StowedApplicationPaths)) continue;
            Raise(name);
        }
    }

    private void SetState<T>(ref T storage, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(storage, value))
        {
            return;
        }
        storage = value;
        Raise(propertyName);
    }

    private void Raise(string? propertyName)
    {
        // Remember the list contents the page was last told about, so a later
        // RaiseAllSettings can tell a real list change from an unchanged one.
        if (propertyName == nameof(ManagedProcessPaths)) _raisedManagedPaths = [.. ManagedProcessPaths];
        else if (propertyName == nameof(StowedApplicationPaths)) _raisedStowedPaths = [.. StowedApplicationPaths];
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }

    // Raising a list property makes its ItemsControl rebuild every row and the
    // page recreate every colour button. RaiseAllSettings runs after each
    // autosave, so raising unchanged lists made the application lists flicker
    // and drop keyboard focus after every slider or toggle edit.
    private string[]? _raisedManagedPaths;
    private string[]? _raisedStowedPaths;

    private static bool SameList(string[]? raised, IReadOnlyList<string> current) =>
        raised is not null && raised.SequenceEqual(current, StringComparer.Ordinal);

    private sealed record PendingNativeAppAddition(long SubmittedGeneration,
                                                   IReadOnlyList<string> SubmittedPaths);
}

public sealed record SelectionOption<T>(string DisplayName, T Value);
